#!/bin/sh
# kernel/libcamera-gbos/gbos_ev_hook.h on the build machine: a fake "vendor" library built like
# Google's camera.libcamera_hal_base.so (BIND_NOW, RELRO, CameraMetadata::addEntry exported and
# called through the PLT) gets its GOT slot hooked; its static-metadata calls then carry the
# exposure-compensation range -6..6 and step 1/3, a result's AE_EXPOSURE_COMPENSATION (added right
# after the aberration mode) the last requested value while a camera streams, a template's stays 0,
# other entries pass unchanged, and a slot that does not hold the real addEntry is left alone.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT HUP INT TERM
cat > "$t/fake.cpp" <<'X'
#include <stddef.h>
#include <stdint.h>
#include <string.h>
class CameraMetadata { public: bool addEntry(uint32_t tag, const void *data, size_t count, size_t size); };
int32_t g_seen[16][3]; int g_n;
__attribute__((noinline)) bool CameraMetadata::addEntry(uint32_t tag, const void *data, size_t count, size_t size)
{
	int32_t v[2] = { 0, 0 };
	memcpy(v, data, count * size < 8 ? count * size : 8);
	g_seen[g_n][0] = (int32_t)tag; g_seen[g_n][1] = v[0]; g_seen[g_n][2] = v[1]; g_n++;
	return true;
}
extern "C" void build(void *self)
{
	CameraMetadata *m = (CameraMetadata *)self;
	int32_t range[2] = { 0, 0 }, step[2] = { 0, 1 }, zero = 0, mode = 1;
	m->addEntry(0x10015, range, 2, 4);		/* static: range */
	m->addEntry(0x10016, step, 1, 8);		/* static: step */
	m->addEntry(0x10003, &mode, 1, 4);		/* template: AE mode, then EV 0 */
	m->addEntry(0x10001, &zero, 1, 4);
	m->addEntry(0x00003, &mode, 1, 4);		/* result: aberration mode, then EV */
	m->addEntry(0x10001, &zero, 1, 4);
	m->addEntry(0x10014, range, 2, 4);		/* something else */
}
X
cat > "$t/test.cpp" <<'X'
#include <stdio.h>
#include <sstream>
#include <string>
#define GBOS_EV_LIBRARY "libcamera.libcamera_hal_base.so"
#define GBOS_EV_LIBRARY_PATH "libcamera.libcamera_hal_base.so"
#define GBOS_EV_LOG(warn, msg) do { std::ostringstream o_; o_ << msg; printf("%s%s\n", warn ? "W: " : "", o_.str().c_str()); } while (0)
#include "gbos_ev_hook.h"
extern "C" void build(void *self);
extern int32_t g_seen[16][3]; extern int g_n;
int main(int argc, char **)
{
	bool tamper = argc > 1;
	if (tamper) {	/* someone else hooked it first: must be left alone */
		gbos_ev::HookSearch h{ "_ZN14CameraMetadata8addEntryEjPKvmm", nullptr, 0, false };
		dl_iterate_phdr(gbos_ev::findSlot, &h);
		if (!h.found) return 10;
		void **slot = (void **)h.slot; long pg = sysconf(_SC_PAGESIZE);
		mprotect((void *)(h.slot & ~(uintptr_t)(pg - 1)), pg, PROT_READ | PROT_WRITE);
		static void *other = (void *)&main; void *real = *slot; *slot = other;
		bool on = gbos_ev::hookExposureCompensation();
		*slot = real;
		return on ? 11 : 0;
	}
	if (!gbos_ev::hookExposureCompensation()) return 1;
	gbos_ev::gLastEv = 4;
	gbos_ev::gStreaming = 1;
	char self[64];
	build(self);
	const int32_t want[7][3] = { { 0x10015, -6, 6 }, { 0x10016, 1, 3 }, { 0x10003, 1, 0 }, { 0x10001, 0, 0 },
				     { 3, 1, 0 }, { 0x10001, 4, 0 }, { 0x10014, 0, 0 } };
	if (g_n != 7) return 2;
	for (int i = 0; i < 7; i++)
		for (int k = 0; k < 3; k++)
			if (g_seen[i][k] != want[i][k]) { printf("entry %d field %d: %d\n", i, k, g_seen[i][k]); return 3; }
	gbos_ev::gStreaming = 0;	/* not streaming: a result's EV stays 0 */
	g_n = 0;
	build(self);
	if (g_seen[5][1] != 0) return 4;
	puts("LIBCAMERA_GBOS_EV_HOOK_TEST_PASS");
	return 0;
}
X
g++ -O2 -fPIC -shared -Wl,-soname,libcamera.libcamera_hal_base.so -Wl,-z,now -Wl,-z,relro \
	-o "$t/libcamera.libcamera_hal_base.so" "$t/fake.cpp"
g++ -O2 -Wall -Wextra -std=c++17 -I"$ROOT/kernel/libcamera-gbos" -o "$t/test" "$t/test.cpp" \
	-L"$t" -lcamera.libcamera_hal_base -ldl -Wl,-rpath,"$t"
"$t/test" tamper | grep -q "does not hold the vendor's addEntry" || { echo "tampered slot was touched" >&2; exit 1; }
"$t/test"
