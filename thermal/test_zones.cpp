// Host test for zones.cpp: builds fake /sys/class/thermal trees in a temp dir and checks what
// ReadZones/ReadCooling report. Run through thermal/test.sh (plain c++, no Android needed).
#include <sys/stat.h>
#include <unistd.h>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <string>

#include "zones.h"

using namespace gbos_thermal;

static int failures = 0;
#define CHECK(c)                                                         \
    do {                                                                 \
        if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); failures++; } \
    } while (0)

static std::string root;
static void Put(const std::string& rel, const std::string& body) {
    std::string path = root + "/" + rel;
    for (size_t p = path.find('/', root.size() + 1); p != std::string::npos; p = path.find('/', p + 1))
        mkdir(path.substr(0, p).c_str(), 0755);
    std::ofstream(path) << body << "\n";
}
static void Fresh() {
    std::string cmd = "rm -rf '" + root + "'; mkdir -p '" + root + "'";
    if (system(cmd.c_str()) != 0) exit(2);
}
static const Zone* Find(const std::vector<Zone>& v, const char* name) {
    for (const auto& z : v) if (z.name == name) return &z;
    return nullptr;
}

int main(int argc, char** argv) {
    char tmpl[] = "/tmp/gbos-thermal-test-XXXXXX";
    root = argc > 1 ? argv[1] : mkdtemp(tmpl);

    // 1. No /sys/class/thermal at all, and an empty one: empty lists, no crash.
    root += "/none";
    CHECK(ReadZones(root).empty());
    CHECK(ReadCooling(root).empty());
    Fresh();
    CHECK(ReadZones(root).empty());

    // 2. A Latitude 7320 like tree (zone names/trips from HANDOFF.md 2026-11-18).
    Fresh();
    Put("thermal_zone0/type", "INT3400 Thermal");       // policy zone: no temp file
    Put("thermal_zone1/type", "TSKN");
    Put("thermal_zone1/temp", "38050");
    Put("thermal_zone1/trip_point_0_type", "passive");
    Put("thermal_zone1/trip_point_0_temp", "45050");
    Put("thermal_zone1/trip_point_1_type", "hot");
    Put("thermal_zone1/trip_point_1_temp", "83050");
    Put("thermal_zone2/type", "TCPU");
    Put("thermal_zone2/temp", "112500");                // above the default levels
    Put("thermal_zone2/trip_point_0_type", "active");
    Put("thermal_zone2/trip_point_0_temp", "109050");
    Put("thermal_zone2/trip_point_1_type", "critical");
    Put("thermal_zone2/trip_point_1_temp", "125050");
    Put("thermal_zone3/type", "iwlwifi_1");
    Put("thermal_zone3/temp", "41000");
    Put("thermal_zone4/type", "TMEM");
    Put("thermal_zone4/temp", "not-a-number");           // unreadable: skipped
    Put("thermal_zone5/type", "AMBF");
    Put("thermal_zone5/temp", "30000");
    Put("thermal_zone5/mode", "disabled");               // disabled: skipped
    Put("thermal_zone10/type", "TSKN");                  // duplicate name, sorts after zone 5 numerically
    Put("thermal_zone10/temp", "50000");
    Put("thermal_zone10/trip_point_0_type", "passive");
    Put("thermal_zone10/trip_point_0_temp", "45000");
    Put("cooling_device0/type", "Processor");
    Put("cooling_device0/cur_state", "0");
    Put("cooling_device1/type", "Fan");
    Put("cooling_device1/cur_state", "3");
    Put("cooling_device2/type", "intel_powerclamp");
    Put("cooling_device2/cur_state", "-1");
    Put("cooling_device9/type", "Fan");                  // no cur_state: skipped
    Put("cooling_device_x/type", "Fan");                 // not a number: ignored
    Put("stray_file", "x");

    auto z = ReadZones(root);
    CHECK(z.size() == 4);
    const Zone* skin = Find(z, "TSKN");
    CHECK(skin && skin->type == kSkin && std::fabs(skin->celsius - 38.05f) < 0.001f);
    CHECK(skin && skin->severity == kNone);
    CHECK(skin && std::fabs(skin->hot[kLight] - 45.05f) < 0.001f);
    CHECK(skin && std::fabs(skin->hot[kEmergency] - 83.05f) < 0.001f);
    CHECK(skin && std::isnan(skin->hot[kNone]) && std::isnan(skin->hot[kModerate]) && std::isnan(skin->hot[kShutdown]));
    const Zone* cpu = Find(z, "TCPU");
    CHECK(cpu && cpu->type == kCpu && cpu->severity == kEmergency);  // 112.5 C: defaults up to 100, critical trip (SHUTDOWN) is 125.05
    const Zone* wifi = Find(z, "iwlwifi_1");
    CHECK(wifi && wifi->type == kWifi && wifi->severity == kNone);
    CHECK(wifi && wifi->hot[kLight] == 80 && wifi->hot[kEmergency] == 100 && std::isnan(wifi->hot[kShutdown]));
    const Zone* skin2 = Find(z, "TSKN-10");
    CHECK(skin2 && skin2->severity == kLight && std::isnan(skin2->hot[kEmergency]));
    CHECK(!Find(z, "TMEM") && !Find(z, "AMBF") && !Find(z, "INT3400 Thermal"));

    auto c = ReadCooling(root);
    CHECK(c.size() == 2);
    CHECK(c.size() == 2 && c[0].name == "Processor0" && c[0].type == kCoolCpu && c[0].value == 0);
    CHECK(c.size() == 2 && c[1].name == "Fan1" && c[1].type == kFan && c[1].value == 3);

    // 3. Severity follows the temperature.
    Put("thermal_zone1/temp", "45050");
    CHECK(Find(ReadZones(root), "TSKN")->severity == kLight);
    Put("thermal_zone1/temp", "90000");
    CHECK(Find(ReadZones(root), "TSKN")->severity == kEmergency);

    // 4. A zone with only a critical trip (97) keeps the defaults below it (80..95) and drops those at/above it.
    Fresh();
    Put("thermal_zone0/type", "acpitz");
    Put("thermal_zone0/temp", "92000");
    Put("thermal_zone0/trip_point_0_type", "critical");
    Put("thermal_zone0/trip_point_0_temp", "97000");
    z = ReadZones(root);
    CHECK(z.size() == 1 && z[0].type == kUnknown);
    CHECK(z.size() == 1 && z[0].hot[kLight] == 80 && z[0].hot[kSevere] == 90 && z[0].hot[kCritical] == 95 &&
          std::isnan(z[0].hot[kEmergency]) && z[0].hot[kShutdown] == 97);
    CHECK(z.size() == 1 && z[0].severity == kSevere);

    // 5. Classification of typical sysfs names.
    CHECK(ClassifyZone("x86_pkg_temp") == kCpu && ClassifyZone("TCPU") == kCpu);
    CHECK(ClassifyZone("BAT0") == kBattery && ClassifyZone("CHRG") == kBattery);
    CHECK(ClassifyZone("nvme") == kUnknown && ClassifyZone("TMEM") == kUnknown);
    CHECK(ClassifyZone("amdgpu") == kGpu && ClassifyZone("AMBF") == kAmbient);

    if (failures) { printf("%d check(s) failed\n", failures); return 1; }
    printf("THERMAL_ZONES_TEST_PASS\n");
    return 0;
}
