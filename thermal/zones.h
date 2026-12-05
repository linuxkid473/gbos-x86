// Reads /sys/class/thermal into plain structs. No Android or Binder code in here, so the same
// file is built for the device (thermal_hal.cpp) and for the host test (test_zones.cpp).
//
// Written from the kernel's sysfs thermal documentation (Documentation/driver-api/thermal/
// sysfs-api.rst) and AOSP's public IThermal.aidl. Nothing here comes from Google's binaries.
#pragma once

#include <string>
#include <vector>

namespace gbos_thermal {

// Same numbers as android.hardware.thermal.TemperatureType / CoolingType / ThrottlingSeverity
// (version 3). thermal_hal.cpp static_asserts that they still match the generated AIDL enums.
enum TempType {
    kUnknown = -1, kCpu = 0, kGpu = 1, kBattery = 2, kSkin = 3, kSoc = 13, kWifi = 14, kAmbient = 18,
};
enum CoolType { kFan = 0, kCoolCpu = 2 };
enum Severity { kNone = 0, kLight, kModerate, kSevere, kCritical, kEmergency, kShutdown, kSeverityCount };

struct Zone {
    std::string name;       // sysfs "type" (made unique), e.g. "TCPU"
    int type = kUnknown;    // TempType
    float celsius = 0;
    // One slot per Severity, NaN when the level is not used (the AIDL says to send NaN then).
    float hot[kSeverityCount];
    int severity = kNone;   // highest level whose hot threshold is <= celsius
};

struct Cooling {
    std::string name;       // "<sysfs type><number>", e.g. "Fan0"
    int type = kFan;        // CoolType
    long long value = 0;    // cur_state
};

// `root` is /sys/class/thermal on a device. Zones that cannot be read (disabled, policy-only
// zones such as INT3400 that have no temperature, I/O errors) are left out, silently.
std::vector<Zone> ReadZones(const std::string& root);
std::vector<Cooling> ReadCooling(const std::string& root);

int ClassifyZone(const std::string& sysfs_type);
int SeverityFor(const Zone& z);

}  // namespace gbos_thermal
