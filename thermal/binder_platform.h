// The three libbinder_ndk functions a HAL needs that the public NDK does not ship headers or link stubs for
// (they are "platform" API: android/binder_manager.h and android/binder_process.h in AOSP's
// frameworks/native/libs/binder/ndk/include_platform). Same signatures as there. The device's own
// /system/lib64/libbinder_ndk.so provides them at run time. They are declared weak so the link against the
// NDK's stub library (which lacks them) succeeds; main() checks they were found before using them.
#pragma once

#include <android/binder_ibinder.h>
#include <android/binder_status.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
binder_exception_t AServiceManager_addService(AIBinder* binder, const char* instance) __attribute__((weak));
bool ABinderProcess_setThreadPoolMaxThreadCount(uint32_t numThreads) __attribute__((weak));
void ABinderProcess_joinThreadPool(void) __attribute__((weak));
// Only the test client (test_client.cpp) uses this one.
AIBinder* AServiceManager_waitForService(const char* instance) __attribute__((weak));
#ifdef __cplusplus
}
#endif
