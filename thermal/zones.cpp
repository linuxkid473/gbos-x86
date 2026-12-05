#include "zones.h"

#include <dirent.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdlib>
#include <fstream>
#include <limits>
#include <map>

namespace gbos_thermal {
namespace {

const float kNaN = std::numeric_limits<float>::quiet_NaN();

bool ReadFile(const std::string& path, std::string* out) {
    std::ifstream f(path);
    if (!f) return false;
    std::getline(f, *out);
    if (f.bad()) return false;  // EIO etc.: the zone is skipped, not an error worth a log line
    while (!out->empty() && isspace(static_cast<unsigned char>(out->back()))) out->pop_back();
    while (!out->empty() && isspace(static_cast<unsigned char>((*out)[0]))) out->erase(0, 1);
    return true;
}

bool ReadInt(const std::string& path, long long* out) {
    std::string s;
    if (!ReadFile(path, &s) || s.empty()) return false;
    char* end = nullptr;
    *out = strtoll(s.c_str(), &end, 10);
    return end && *end == '\0';
}

// Numbers N of the entries "<prefix>N" in `root`, ascending.
std::vector<int> ListNumbered(const std::string& root, const std::string& prefix) {
    std::vector<int> v;
    DIR* d = opendir(root.c_str());
    if (!d) return v;  // no /sys/class/thermal at all: no zones, not an error
    while (const dirent* e = readdir(d)) {
        std::string n = e->d_name;
        if (n.size() > prefix.size() && n.compare(0, prefix.size(), prefix) == 0 &&
            std::all_of(n.begin() + prefix.size(), n.end(), [](char c) { return isdigit(c); })) {
            v.push_back(atoi(n.c_str() + prefix.size()));
        }
    }
    closedir(d);
    std::sort(v.begin(), v.end());
    return v;
}

std::string Lower(std::string s) {
    for (char& c : s) c = static_cast<char>(tolower(static_cast<unsigned char>(c)));
    return s;
}

bool Has(const std::string& s, const char* part) { return s.find(part) != std::string::npos; }

// Throttling levels LIGHT..EMERGENCY used when the kernel gives no passive/hot trip point.
// Two shelves: things a person touches (skin, battery) and everything else.
void DefaultHot(int type, float hot[kSeverityCount]) {
    static const float kTouch[] = {40, 43, 46, 50, 55};
    static const float kChip[] = {80, 85, 90, 95, 100};
    const float* t = (type == kSkin || type == kBattery) ? kTouch : kChip;
    for (int i = 0; i < 5; i++) hot[kLight + i] = t[i];
}

// The kernel's own trip points decide the levels when they exist: lowest passive trip is LIGHT
// (the kernel starts throttling there), lowest hot trip is EMERGENCY, critical (where the
// kernel powers off by itself) is SHUTDOWN. Levels in between stay NaN, which the AIDL allows.
void FillThresholds(const std::string& dir, int type, float hot[kSeverityCount]) {
    float passive = kNaN, hot_trip = kNaN, critical = kNaN;
    for (int i = 0; i < 32; i++) {
        std::string base = dir + "/trip_point_" + std::to_string(i);
        std::string ttype;
        long long mdeg;
        if (!ReadFile(base + "_type", &ttype) || !ReadInt(base + "_temp", &mdeg)) continue;
        float c = static_cast<float>(mdeg) / 1000.0f;
        float* slot = ttype == "passive" ? &passive : ttype == "hot" ? &hot_trip
                    : ttype == "critical" ? &critical : nullptr;
        if (slot && (std::isnan(*slot) || c < *slot)) *slot = c;
    }
    for (int i = 0; i < kSeverityCount; i++) hot[i] = kNaN;
    if (!std::isnan(passive) || !std::isnan(hot_trip)) {
        hot[kLight] = passive;
        hot[kEmergency] = hot_trip;
    } else {
        DefaultHot(type, hot);
        for (int i = kLight; i <= kEmergency; i++) {
            if (!std::isnan(critical) && hot[i] >= critical) hot[i] = kNaN;
        }
    }
    hot[kShutdown] = critical;
}

}  // namespace

int ClassifyZone(const std::string& sysfs_type) {
    std::string t = Lower(sysfs_type);
    if (Has(t, "skin") || t == "tskn") return kSkin;
    if (Has(t, "bat") || t == "chrg" || Has(t, "charger")) return kBattery;
    if (Has(t, "gpu")) return kGpu;
    if (Has(t, "wifi") || Has(t, "wlan")) return kWifi;
    if (t == "ambf" || Has(t, "ambient")) return kAmbient;
    if (Has(t, "cpu") || Has(t, "x86_pkg") || Has(t, "coretemp") || Has(t, "package")) return kCpu;
    if (Has(t, "soc")) return kSoc;
    return kUnknown;
}

int SeverityFor(const Zone& z) {
    for (int i = kShutdown; i > kNone; i--) {
        if (!std::isnan(z.hot[i]) && z.celsius >= z.hot[i]) return i;
    }
    return kNone;
}

std::vector<Zone> ReadZones(const std::string& root) {
    std::vector<Zone> zones;
    std::map<std::string, int> seen;
    for (int n : ListNumbered(root, "thermal_zone")) {
        std::string dir = root + "/thermal_zone" + std::to_string(n);
        std::string type, mode;
        long long mdeg;
        if (!ReadFile(dir + "/type", &type) || type.empty()) continue;
        if (ReadFile(dir + "/mode", &mode) && mode == "disabled") continue;
        if (!ReadInt(dir + "/temp", &mdeg)) continue;  // INT3400 and friends have no temperature
        Zone z;
        z.name = type;
        if (seen[type]++ > 0) z.name += "-" + std::to_string(n);  // names must be unique per type
        z.type = ClassifyZone(type);
        z.celsius = static_cast<float>(mdeg) / 1000.0f;
        FillThresholds(dir, z.type, z.hot);
        z.severity = SeverityFor(z);
        zones.push_back(z);
    }
    return zones;
}

std::vector<Cooling> ReadCooling(const std::string& root) {
    std::vector<Cooling> out;
    for (int n : ListNumbered(root, "cooling_device")) {
        std::string dir = root + "/cooling_device" + std::to_string(n);
        std::string type;
        long long cur;
        if (!ReadFile(dir + "/type", &type) || !ReadInt(dir + "/cur_state", &cur)) continue;
        std::string t = Lower(type);
        Cooling c;
        if (Has(t, "fan")) c.type = kFan;
        else if (t == "processor") c.type = kCoolCpu;
        else continue;  // intel_powerclamp, Rapl, TCC and the like: nothing Android reads
        c.name = type + std::to_string(n);
        c.value = cur;
        out.push_back(c);
    }
    return out;
}

}  // namespace gbos_thermal
