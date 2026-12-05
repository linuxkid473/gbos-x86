// Test helper for qemu_test.sh. Android's init normally owns the system-property area (/dev/__properties__);
// libbinder waits for "servicemanager.ready" in it before talking to servicemanager and, with no property
// area at all (a bare chroot in QEMU), the wait returns at once and loops. This writes the smallest valid
// /dev/__properties__/property_info (one default SELinux context, no per-property rules), creates the area
// and sets the properties, like init would. Written from the layout bionic's libpropertyinfoparser reads
// (AOSP system/core/property_service/libpropertyinfoparser): a header, a context table, a type table, a
// trie root with one default entry. Not shipped.
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Bionic's property-service side (what init uses). The NDK headers hide these; libc.so on the device exports them.
int __system_property_area_init(void) __attribute__((weak));
int __system_property_add(const char* name, unsigned int namelen, const char* value, unsigned int valuelen)
        __attribute__((weak));

#define CONTEXT "u:object_r:default_prop:s0"

static int write_property_info(const char* path) {
    uint32_t w[27] = {0};  // 108 bytes: 107 used, padded to a multiple of 4
    char* bytes = (char*)w;
    const uint32_t ctx_str = 80, name_str = 80 + sizeof(CONTEXT), size = name_str + 1;
    w[0] = 1;            // current_version
    w[1] = 1;            // minimum_supported_version
    w[2] = size;         // size of this file
    w[3] = 24;           // contexts_offset
    w[4] = 32;           // types_offset
    w[5] = 36;           // root_offset
    w[6] = 1;            // contexts: count
    w[7] = ctx_str;      //           offset of context 0
    w[8] = 0;            // types: count
    w[9] = 64;           // root: property_entry (the default entry)
    /* w[10..15]: no child nodes, prefixes or exact matches */
    w[16] = name_str;    // entry: name_offset ("")
    w[17] = 0;           //        namelen
    w[18] = 0;           //        context_index
    w[19] = 0xffffffffu; //        type_index (none)
    memcpy(bytes + ctx_str, CONTEXT, sizeof(CONTEXT));  // with its NUL; bytes[name_str] stays 0
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0444);
    if (fd < 0) return -1;
    int ok = write(fd, bytes, size) == (ssize_t)size;
    close(fd);
    return ok ? 0 : -1;
}

static int add(const char* k, const char* v) {
    if (__system_property_add(k, strlen(k), v, strlen(v)) != 0) { fprintf(stderr, "cannot set %s\n", k); return 1; }
    return 0;
}

int main(void) {
    if (!__system_property_area_init || !__system_property_add) { fprintf(stderr, "no property service API in this libc\n"); return 1; }
    mkdir("/dev/__properties__", 0711);
    if (write_property_info("/dev/__properties__/property_info") != 0) { perror("property_info"); return 1; }
    if (__system_property_area_init() != 0) { fprintf(stderr, "cannot create the property area\n"); return 1; }
    return add("servicemanager.ready", "true") | add("ro.property_service.version", "2");
}
