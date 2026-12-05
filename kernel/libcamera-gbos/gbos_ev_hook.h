/* SPDX-License-Identifier: LGPL-2.1-or-later */
#ifndef GBOS_EV_HOOK_H
#define GBOS_EV_HOOK_H

#include <atomic>
#include <dlfcn.h>
#include <elf.h>
#include <errno.h>
#include <link.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
/*
 * Exposure compensation (the app's brightness slider). Google's adapter fixes
 * ANDROID_CONTROL_AE_COMPENSATION_RANGE at {0, 0} (step {0, 1}), never translates the request's
 * ANDROID_CONTROL_AE_EXPOSURE_COMPENSATION and reports 0 in every result (camera_capabilities.cpp,
 * camera_device.cpp), so no app shows the slider. The plugin, loaded into the same process before
 * any camera's static metadata is built, points the vendor library's GOT slot of
 * CameraMetadata::addEntry (called through the PLT: 187 calls, BIND_NOW, the slot in RELRO) at a
 * hook that turns those three entries into range {-6, 6}, step 1/3 (+-2 EV, the Intel profiles'
 * evRange/evStep) and the value the bridge applies. The slot is only written when it holds the
 * real addEntry (the symbol from the same library), so another Google build is left alone. The
 * value comes from the request's Android settings: the libcamera Request's cookie is the adapter's
 * Camera3RequestDescriptor, whose settings_ (a CameraMetadata) is at offset 0x20 (frameNumber_,
 * then a std::vector; processControls reads `movq 0x20(%r14), %rdi` before every settings
 * lookup), read with the vendor's exported CameraMetadata::getEntry. Declared here as there.
 *
 * The includer defines GBOS_EV_LOG(is_warning, stream expression). tools/test_libcamera_gbos_ev_hook.sh
 * runs this against a fake vendor library on the build machine.
 */
struct camera_metadata_ro_entry {
	size_t index;
	uint32_t tag;
	uint8_t type;
	size_t count;
	union {
		const uint8_t *u8;
		const int32_t *i32;
		const float *f;
		const int64_t *i64;
		const double *d;
		const void *r;
	} data;
};

class CameraMetadata
{
public:
	bool getEntry(uint32_t tag, camera_metadata_ro_entry *entry) const;
};



#ifndef GBOS_EV_LIBRARY
#define GBOS_EV_LIBRARY "camera.libcamera_hal_base.so"
#define GBOS_EV_LIBRARY_PATH "/vendor/lib64/hw/camera.libcamera_hal_base.so"
#endif

namespace gbos_ev {

constexpr uint32_t kTagColorCorrectionAberrationMode = 0x00000003;
constexpr uint32_t kTagAeExposureCompensation = 0x00010001;
constexpr uint32_t kTagAeCompensationRange = 0x00010015;
constexpr uint32_t kTagAeCompensationStep = 0x00010016;
constexpr int32_t kEvMin = -6, kEvMax = 6;	/* 1/3 EV steps */
constexpr size_t kSettingsOffset = 0x20;	/* Camera3RequestDescriptor::settings_ */

using AddEntryFn = bool (*)(void *self, uint32_t tag, const void *data, size_t count, size_t elementSize);
inline AddEntryFn gAddEntry;			/* the vendor's CameraMetadata::addEntry */
inline std::atomic<int32_t> gLastEv{ 0 };	/* last value an app asked for */
inline std::atomic<int> gStreaming{ 0 };	/* v2 cameras running */
inline thread_local void *tLastSelf;
inline thread_local uint32_t tLastTag;

inline bool addEntryHook(void *self, uint32_t tag, const void *data, size_t count, size_t elementSize)
{
	static const int32_t range[2] = { kEvMin, kEvMax };
	static const int32_t step[2] = { 1, 3 };
	int32_t ev;
	const bool afterAberration = self == tLastSelf && tLastTag == kTagColorCorrectionAberrationMode;

	tLastSelf = self;
	tLastTag = tag;
	if (tag == kTagAeCompensationRange && count == 2 && elementSize == 4 &&
	    !static_cast<const int32_t *>(data)[0] && !static_cast<const int32_t *>(data)[1])
		data = range;
	else if (tag == kTagAeCompensationStep && count == 1 && elementSize == 8 &&
		 !static_cast<const int32_t *>(data)[0])
		data = step;
	else if (tag == kTagAeExposureCompensation && count == 1 && elementSize == 4 && afterAberration &&
		 gStreaming.load() > 0 && !*static_cast<const int32_t *>(data)) {
		/* A result (results add it right after the aberration mode; templates do not). */
		ev = gLastEv.load();
		data = &ev;
	}
	return gAddEntry(self, tag, data, count, elementSize);
}

struct HookSearch {
	const char *symbol;
	void *real;
	uintptr_t slot;
	bool found;
};

inline int findSlot(struct dl_phdr_info *info, size_t, void *arg)
{
	HookSearch *h = static_cast<HookSearch *>(arg);
	if (!info->dlpi_name || !strstr(info->dlpi_name, GBOS_EV_LIBRARY))
		return 0;
	const ElfW(Dyn) *dyn = nullptr;
	for (int i = 0; i < info->dlpi_phnum; i++)
		if (info->dlpi_phdr[i].p_type == PT_DYNAMIC)
			dyn = reinterpret_cast<const ElfW(Dyn) *>(info->dlpi_addr + info->dlpi_phdr[i].p_vaddr);
	if (!dyn)
		return 1;
	const ElfW(Rela) *jmprel = nullptr;
	size_t pltsz = 0;
	const ElfW(Sym) *symtab = nullptr;
	const char *strtab = nullptr;
	/* Android's linker leaves these d_ptr values as link-time addresses (glibc's relocates them). */
	auto at = [info](ElfW(Addr) p) { return p >= info->dlpi_addr ? p : info->dlpi_addr + p; };
	for (const ElfW(Dyn) *d = dyn; d->d_tag != DT_NULL; d++) {
		if (d->d_tag == DT_JMPREL)
			jmprel = reinterpret_cast<const ElfW(Rela) *>(at(d->d_un.d_ptr));
		else if (d->d_tag == DT_PLTRELSZ)
			pltsz = d->d_un.d_val;
		else if (d->d_tag == DT_SYMTAB)
			symtab = reinterpret_cast<const ElfW(Sym) *>(at(d->d_un.d_ptr));
		else if (d->d_tag == DT_STRTAB)
			strtab = reinterpret_cast<const char *>(at(d->d_un.d_ptr));
	}
	if (!jmprel || !symtab || !strtab)
		return 1;
	for (size_t i = 0; i < pltsz / sizeof(ElfW(Rela)); i++) {
		if (ELF64_R_TYPE(jmprel[i].r_info) != R_X86_64_JUMP_SLOT)
			continue;
		const ElfW(Sym) &sym = symtab[ELF64_R_SYM(jmprel[i].r_info)];
		if (!strcmp(strtab + sym.st_name, h->symbol)) {
			h->slot = info->dlpi_addr + jmprel[i].r_offset;
			h->found = true;
			break;
		}
	}
	return 1;
}

/* Hooks addEntry once; true when the slider is enabled. */
inline bool hookExposureCompensation()
{
	static int done = -1;
	if (done >= 0)
		return done;
	done = 0;
	HookSearch h{ "_ZN14CameraMetadata8addEntryEjPKvmm", nullptr, 0, false };
	void *lib = dlopen(GBOS_EV_LIBRARY, RTLD_NOW | RTLD_NOLOAD);
	if (!lib)
		lib = dlopen(GBOS_EV_LIBRARY_PATH, RTLD_NOW | RTLD_NOLOAD);
	h.real = lib ? dlsym(lib, h.symbol) : nullptr;
	dl_iterate_phdr(findSlot, &h);
	if (!h.real || !h.found) {
		GBOS_EV_LOG(true, "exposure compensation: addEntry slot not found; slider stays off");
		return false;
	}
	void **slot = reinterpret_cast<void **>(h.slot);
	if (*slot != h.real) {
		GBOS_EV_LOG(true, "exposure compensation: addEntry slot does not hold the vendor's addEntry; not touched");
		return false;
	}
	long pg = sysconf(_SC_PAGESIZE);
	void *page = reinterpret_cast<void *>(h.slot & ~(uintptr_t)(pg - 1));
	if (mprotect(page, pg, PROT_READ | PROT_WRITE)) {
		GBOS_EV_LOG(true, "exposure compensation: mprotect failed (" << strerror(errno) << "); slider stays off");
		return false;
	}
	gAddEntry = reinterpret_cast<AddEntryFn>(h.real);
	__atomic_store_n(slot, reinterpret_cast<void *>(&addEntryHook), __ATOMIC_SEQ_CST);
	mprotect(page, pg, PROT_READ);
	GBOS_EV_LOG(false, "exposure compensation: on (range " << kEvMin << ".." << kEvMax << " x 1/3 EV)");
	done = 1;
	return true;
}

} /* namespace gbos_ev */

#endif
