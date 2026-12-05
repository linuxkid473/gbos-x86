// Test client for thermal/qemu_test.sh: asks android.hardware.thermal.IThermal/default what it knows and prints
// "TEST_*" lines the host script greps. Not shipped to the stick.
#include <aidl/android/hardware/thermal/BnThermalChangedCallback.h>
#include <aidl/android/hardware/thermal/IThermal.h>

#include <cstdio>
#include <string>

#include "binder_platform.h"

using namespace aidl::android::hardware::thermal;

namespace {
class Cb : public BnThermalChangedCallback {
  public:
    ndk::ScopedAStatus notifyThrottling(const Temperature&) override { return ndk::ScopedAStatus::ok(); }
    ndk::ScopedAStatus notifyThresholdChanged(const TemperatureThreshold&) override {
        return ndk::ScopedAStatus::ok();
    }
};
}  // namespace

int main() {
    if (!AServiceManager_waitForService) { puts("TEST_FAIL no waitForService"); return 1; }
    ndk::SpAIBinder b(AServiceManager_waitForService("android.hardware.thermal.IThermal/default"));
    auto t = IThermal::fromBinder(b);
    if (!t) { puts("TEST_FAIL service not found"); return 1; }
    int32_t ver = 0;
    t->getInterfaceVersion(&ver);
    printf("TEST_VERSION %d\n", ver);

    std::vector<Temperature> temps;
    if (!t->getTemperatures(&temps).isOk()) { puts("TEST_FAIL getTemperatures"); return 1; }
    printf("TEST_TEMPS %zu\n", temps.size());
    for (const auto& x : temps)
        printf("TEST_TEMP name=%s type=%d value=%.2f status=%d\n", x.name.c_str(), static_cast<int>(x.type), x.value,
               static_cast<int>(x.throttlingStatus));

    std::vector<TemperatureThreshold> th;
    if (!t->getTemperatureThresholds(&th).isOk()) { puts("TEST_FAIL getTemperatureThresholds"); return 1; }
    printf("TEST_THRESHOLDS %zu\n", th.size());
    for (const auto& x : th) {
        printf("TEST_THRESHOLD name=%s n=%zu", x.name.c_str(), x.hotThrottlingThresholds.size());
        for (float f : x.hotThrottlingThresholds) printf(" %.2f", f);
        puts("");
    }

    std::vector<Temperature> cpu;
    if (!t->getTemperaturesWithType(TemperatureType::CPU, &cpu).isOk()) { puts("TEST_FAIL withType"); return 1; }
    printf("TEST_CPU_TEMPS %zu\n", cpu.size());

    std::vector<CoolingDevice> cd;
    if (!t->getCoolingDevices(&cd).isOk()) { puts("TEST_FAIL getCoolingDevices"); return 1; }
    printf("TEST_COOLING %zu\n", cd.size());
    for (const auto& x : cd) printf("TEST_COOL name=%s type=%d value=%lld\n", x.name.c_str(), static_cast<int>(x.type), static_cast<long long>(x.value));

    auto cb = ndk::SharedRefBase::make<Cb>();
    printf("TEST_REGISTER %d\n", t->registerThermalChangedCallback(cb).isOk());
    printf("TEST_REGISTER_AGAIN_REJECTED %d\n", !t->registerThermalChangedCallback(cb).isOk());
    printf("TEST_UNREGISTER %d\n", t->unregisterThermalChangedCallback(cb).isOk());
    float f;
    printf("TEST_FORECAST_UNSUPPORTED %d\n", !t->forecastSkinTemperature(60, &f).isOk());
    puts("TEST_DONE");
    return 0;
}
