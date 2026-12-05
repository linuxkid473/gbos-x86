// gbOS86 open thermal HAL: android.hardware.thermal.IThermal/default (AIDL version 3), NDK backend.
//
// Stands in for Google's Pixel thermal HAL, which on a laptop with no (or different) thermal zones
// logged thousands of failed sensor reads. This one reads /sys/class/thermal directly, and when
// there is nothing to read it answers with empty lists and stays quiet.
//
// Written from the public IThermal.aidl and AOSP's example HAL (hardware/interfaces/thermal/aidl/
// default); no code from Google's closed binary. It only reports: it never throttles anything.
#define LOG_TAG "gbos-thermal-hal"

#include <aidl/android/hardware/thermal/BnThermal.h>
#include <android/log.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <mutex>
#include <thread>

#include "binder_platform.h"
#include "zones.h"

// GBOS_THERMAL_TRACE=1 in the environment also prints every log line (and the steps of main) to stderr, for the
// QEMU test where there is no logd to read them from.
static bool Trace() {
    static const bool on = getenv("GBOS_THERMAL_TRACE") != nullptr;
    return on;
}
#define LOGI(...) do { __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__); if (Trace()) { fprintf(stderr, "hal: " __VA_ARGS__); fputc('\n', stderr); } } while (0)
#define LOGE(...) do { __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__); if (Trace()) { fprintf(stderr, "hal ERROR: " __VA_ARGS__); fputc('\n', stderr); } } while (0)
#define STEP(msg) do { if (Trace()) fprintf(stderr, "hal step: %s\n", msg); } while (0)

namespace aidl::android::hardware::thermal {
namespace {

namespace gt = gbos_thermal;

// zones.h repeats these numbers so it can be built without AIDL; make sure they never drift.
static_assert(static_cast<int>(TemperatureType::CPU) == gt::kCpu);
static_assert(static_cast<int>(TemperatureType::GPU) == gt::kGpu);
static_assert(static_cast<int>(TemperatureType::BATTERY) == gt::kBattery);
static_assert(static_cast<int>(TemperatureType::SKIN) == gt::kSkin);
static_assert(static_cast<int>(TemperatureType::SOC) == gt::kSoc);
static_assert(static_cast<int>(TemperatureType::WIFI) == gt::kWifi);
static_assert(static_cast<int>(TemperatureType::AMBIENT) == gt::kAmbient);
static_assert(static_cast<int>(TemperatureType::UNKNOWN) == gt::kUnknown);
static_assert(static_cast<int>(CoolingType::FAN) == gt::kFan);
static_assert(static_cast<int>(CoolingType::CPU) == gt::kCoolCpu);
static_assert(static_cast<int>(ThrottlingSeverity::SHUTDOWN) == gt::kShutdown);
static_assert(static_cast<int>(ThrottlingSeverity::NONE) == gt::kNone);

constexpr auto kPollInterval = std::chrono::seconds(10);

Temperature ToTemperature(const gt::Zone& z) {
    Temperature t;
    t.type = static_cast<TemperatureType>(z.type);
    t.name = z.name;
    t.value = z.celsius;
    t.throttlingStatus = static_cast<ThrottlingSeverity>(z.severity);
    return t;
}

TemperatureThreshold ToThreshold(const gt::Zone& z) {
    TemperatureThreshold t;
    t.type = static_cast<TemperatureType>(z.type);
    t.name = z.name;
    t.hotThrottlingThresholds.assign(z.hot, z.hot + gt::kSeverityCount);
    t.coldThrottlingThresholds.assign(gt::kSeverityCount, std::nanf(""));
    return t;
}

template <class T>
bool SameBinder(const std::shared_ptr<T>& a, const std::shared_ptr<T>& b) {
    return a == b || (a && b && a->asBinder() == b->asBinder());
}

ndk::ScopedAStatus BadArg(const char* why) {
    return ndk::ScopedAStatus::fromExceptionCodeWithMessage(EX_ILLEGAL_ARGUMENT, why);
}

class Thermal : public BnThermal {
  public:
    explicit Thermal(std::string root) : root_(std::move(root)) {
        poller_ = std::thread([this] { PollLoop(); });
    }
    ~Thermal() override {
        {
            std::lock_guard<std::mutex> l(mu_);
            stop_ = true;
        }
        cv_.notify_all();
        poller_.join();
    }

    ndk::ScopedAStatus getCoolingDevices(std::vector<CoolingDevice>* out) override {
        return Cooling(-1, out);
    }
    ndk::ScopedAStatus getCoolingDevicesWithType(CoolingType type,
                                                 std::vector<CoolingDevice>* out) override {
        return Cooling(static_cast<int>(type), out);
    }
    ndk::ScopedAStatus getTemperatures(std::vector<Temperature>* out) override {
        return Temps(false, TemperatureType::UNKNOWN, out);
    }
    ndk::ScopedAStatus getTemperaturesWithType(TemperatureType type,
                                               std::vector<Temperature>* out) override {
        return Temps(true, type, out);
    }
    ndk::ScopedAStatus getTemperatureThresholds(std::vector<TemperatureThreshold>* out) override {
        return Thresholds(false, TemperatureType::UNKNOWN, out);
    }
    ndk::ScopedAStatus getTemperatureThresholdsWithType(
            TemperatureType type, std::vector<TemperatureThreshold>* out) override {
        return Thresholds(true, type, out);
    }

    ndk::ScopedAStatus registerThermalChangedCallback(
            const std::shared_ptr<IThermalChangedCallback>& cb) override {
        return AddCallback(cb, false, TemperatureType::UNKNOWN);
    }
    ndk::ScopedAStatus registerThermalChangedCallbackWithType(
            const std::shared_ptr<IThermalChangedCallback>& cb, TemperatureType type) override {
        return AddCallback(cb, true, type);
    }
    ndk::ScopedAStatus unregisterThermalChangedCallback(
            const std::shared_ptr<IThermalChangedCallback>& cb) override {
        if (!cb) return BadArg("Invalid nullptr callback");
        std::lock_guard<std::mutex> l(mu_);
        auto it = std::remove_if(cbs_.begin(), cbs_.end(),
                                 [&](const Sub& s) { return SameBinder(s.cb, cb); });
        if (it == cbs_.end()) return BadArg("Callback wasn't registered");
        cbs_.erase(it, cbs_.end());
        return ndk::ScopedAStatus::ok();
    }

    // Cooling-device state is read on demand; this HAL never pushes cooling changes. The callback
    // is accepted (SystemServer registers one) and simply never called.
    ndk::ScopedAStatus registerCoolingDeviceChangedCallbackWithType(
            const std::shared_ptr<ICoolingDeviceChangedCallback>& cb, CoolingType) override {
        if (!cb) return BadArg("Invalid nullptr callback");
        std::lock_guard<std::mutex> l(mu_);
        if (std::any_of(cdev_cbs_.begin(), cdev_cbs_.end(),
                        [&](const auto& c) { return SameBinder(c, cb); })) {
            return BadArg("Callback already registered");
        }
        cdev_cbs_.push_back(cb);
        return ndk::ScopedAStatus::ok();
    }
    ndk::ScopedAStatus unregisterCoolingDeviceChangedCallback(
            const std::shared_ptr<ICoolingDeviceChangedCallback>& cb) override {
        if (!cb) return BadArg("Invalid nullptr callback");
        std::lock_guard<std::mutex> l(mu_);
        auto it = std::remove_if(cdev_cbs_.begin(), cdev_cbs_.end(),
                                 [&](const auto& c) { return SameBinder(c, cb); });
        if (it == cdev_cbs_.end()) return BadArg("Callback wasn't registered");
        cdev_cbs_.erase(it, cdev_cbs_.end());
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus forecastSkinTemperature(int32_t, float*) override {
        return ndk::ScopedAStatus::fromExceptionCode(EX_UNSUPPORTED_OPERATION);
    }

  private:
    struct Sub {
        std::shared_ptr<IThermalChangedCallback> cb;
        bool filtered;
        TemperatureType type;
    };

    ndk::ScopedAStatus Temps(bool filtered, TemperatureType type, std::vector<Temperature>* out) {
        out->clear();
        for (const auto& z : gt::ReadZones(root_)) {
            if (!filtered || z.type == static_cast<int>(type)) out->push_back(ToTemperature(z));
        }
        return ndk::ScopedAStatus::ok();
    }
    ndk::ScopedAStatus Thresholds(bool filtered, TemperatureType type,
                                  std::vector<TemperatureThreshold>* out) {
        out->clear();
        for (const auto& z : gt::ReadZones(root_)) {
            if (!filtered || z.type == static_cast<int>(type)) out->push_back(ToThreshold(z));
        }
        return ndk::ScopedAStatus::ok();
    }
    ndk::ScopedAStatus Cooling(int type, std::vector<CoolingDevice>* out) {
        out->clear();
        for (const auto& c : gt::ReadCooling(root_)) {
            if (type >= 0 && c.type != type) continue;
            CoolingDevice d;
            d.type = static_cast<CoolingType>(c.type);
            d.name = c.name;
            d.value = c.value;
            d.powerLimitMw = 0;  // not measured here
            d.powerMw = 0;
            d.timeWindowMs = 0;
            out->push_back(d);
        }
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus AddCallback(const std::shared_ptr<IThermalChangedCallback>& cb,
                                   bool filtered, TemperatureType type) {
        if (!cb) return BadArg("Invalid nullptr callback");
        {
            std::lock_guard<std::mutex> l(mu_);
            if (std::any_of(cbs_.begin(), cbs_.end(),
                            [&](const Sub& s) { return SameBinder(s.cb, cb); })) {
                return BadArg("Callback already registered");
            }
            cbs_.push_back({cb, filtered, type});
        }
        cv_.notify_all();  // the poller sleeps while nobody listens
        return ndk::ScopedAStatus::ok();
    }

    // Wakes every kPollInterval, but only reads sysfs while somebody has a callback registered.
    // With no zones the read finds nothing and the loop does nothing else: no log, no retry storm.
    void PollLoop() {
        std::map<std::string, int> last;  // zone name -> last reported severity
        std::unique_lock<std::mutex> l(mu_);
        while (!stop_) {
            if (cbs_.empty()) {
                last.clear();
                cv_.wait(l, [&] { return stop_ || !cbs_.empty(); });
                continue;
            }
            std::vector<Sub> subs = cbs_;
            l.unlock();
            for (const auto& z : gt::ReadZones(root_)) {
                int before = last.count(z.name) ? last[z.name] : gt::kNone;
                last[z.name] = z.severity;
                if (before == z.severity) continue;
                LOGI("%s: throttling level %d -> %d at %.1f C", z.name.c_str(), before, z.severity,
                     z.celsius);
                for (const auto& s : subs) {
                    if (s.filtered && static_cast<int>(s.type) != z.type) continue;
                    s.cb->notifyThrottling(ToTemperature(z));  // oneway: a dead client costs nothing
                }
            }
            l.lock();
            cv_.wait_for(l, kPollInterval, [&] { return stop_; });
        }
    }

    const std::string root_;
    std::mutex mu_;
    std::condition_variable cv_;
    bool stop_ = false;
    std::vector<Sub> cbs_;
    std::vector<std::shared_ptr<ICoolingDeviceChangedCallback>> cdev_cbs_;
    std::thread poller_;
};

}  // namespace
}  // namespace aidl::android::hardware::thermal

int main(int argc, char** argv) {
    const std::string root = argc > 1 ? argv[1] : "/sys/class/thermal";  // argv[1]: a fake tree, for tests

    if (Trace()) __android_log_set_logger(__android_log_stderr_logger);  // libbinder's own log lines too
    STEP("start");
    auto zones = gbos_thermal::ReadZones(root);
    auto cdevs = gbos_thermal::ReadCooling(root);
    if (zones.empty()) {
        LOGI("no readable thermal zones under %s: reporting empty lists, nothing to poll", root.c_str());
    } else {
        std::string names;
        for (const auto& z : zones) names += (names.empty() ? "" : ",") + z.name;
        LOGI("%zu thermal zone(s) (%s), %zu cooling device(s)", zones.size(), names.c_str(),
             cdevs.size());
    }

    if (!AServiceManager_addService || !ABinderProcess_setThreadPoolMaxThreadCount ||
        !ABinderProcess_joinThreadPool) {
        LOGE("this system's libbinder_ndk has no service-manager API");  // cannot happen on Android 10+
        return 1;
    }
    ABinderProcess_setThreadPoolMaxThreadCount(0);
    STEP("making the service");
    auto thermal = ndk::SharedRefBase::make<aidl::android::hardware::thermal::Thermal>(root);
    STEP("registering with servicemanager");
    const std::string instance =
            std::string(aidl::android::hardware::thermal::IThermal::descriptor) + "/default";
    binder_exception_t added = AServiceManager_addService(thermal->asBinder().get(), instance.c_str());
    if (added != STATUS_OK) {
        LOGE("cannot register %s (%d)", instance.c_str(), added);
        return 1;
    }
    STEP("registered, serving");
    ABinderProcess_joinThreadPool();
    return 1;  // joinThreadPool does not return
}
