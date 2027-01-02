/*
 * patch_inputflinger_scroll.c
 *
 * Patches Android 17 libinputflinger.so in-memory so TouchpadInputMapper::reconfigure()
 * does not overwrite gestureProp.Scroll_X_Out_Scale and gestureProp.Scroll_Y_Out_Scale
 * loaded from /data/system/devices/idc/Vendor_<vid>_Product_<pid>.idc back to 1.0.
 *
 * Exits 0 and writes <out_path> ONLY when both unique x86-64 instruction sequences
 * in TouchpadInputMapper::reconfigure() match once; otherwise exits non-zero untouched.
 */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/*
 * Sequence 1 ("Scroll X Out Scale" -> setRealValues({1.0})):
 *   49 bc 00 00 00 00 00 00 f0 3f   movabs $0x3ff0000000000000, %r12
 *   4c 89 20                        mov    %r12, (%rax)
 *   48 89 8d f8 fe ff ff            mov    %rcx, -0x108(%rbp)
 *   48 8d b5 f0 fe ff ff            lea    -0x110(%rbp), %rsi
 *   48 89 df                        mov    %rbx, %rdi
 *   e8 xx xx xx xx                  call   GesturesProp::setRealValues
 */
static const uint8_t kPrefix1[] = {
    0x49, 0xbc, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xf0, 0x3f,
    0x4c, 0x89, 0x20,
    0x48, 0x89, 0x8d, 0xf8, 0xfe, 0xff, 0xff,
    0x48, 0x8d, 0xb5, 0xf0, 0xfe, 0xff, 0xff,
    0x48, 0x89, 0xdf,
    0xe8
};

/*
 * Sequence 2 ("Scroll Y Out Scale" -> setRealValues({1.0}), ~176 bytes after Seq 1):
 *   48 89 8d 00 ff ff ff            mov    %rcx, -0x100(%rbp)
 *   4c 89 20                        mov    %r12, (%rax)
 *   48 89 8d f8 fe ff ff            mov    %rcx, -0x108(%rbp)
 *   48 8d b5 f0 fe ff ff            lea    -0x110(%rbp), %rsi
 *   48 89 df                        mov    %rbx, %rdi
 *   e8 xx xx xx xx                  call   GesturesProp::setRealValues
 */
static const uint8_t kPrefix2[] = {
    0x48, 0x89, 0x8d, 0x00, 0xff, 0xff, 0xff,
    0x4c, 0x89, 0x20,
    0x48, 0x89, 0x8d, 0xf8, 0xfe, 0xff, 0xff,
    0x48, 0x8d, 0xb5, 0xf0, 0xfe, 0xff, 0xff,
    0x48, 0x89, 0xdf,
    0xe8
};

static ssize_t find_unique(const uint8_t *buf, size_t len, const uint8_t *pat, size_t plen, size_t extra) {
    ssize_t found = -1;
    if (len < plen + extra) return -1;
    size_t limit = len - plen - extra;
    for (size_t i = 0; i <= limit; i++) {
        if (buf[i] == pat[0] && memcmp(buf + i, pat, plen) == 0) {
            if (found != -1) return -2; /* ambiguous */
            found = (ssize_t)i;
        }
    }
    return found;
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: %s <in_libinputflinger.so> <out_libinputflinger.so>\n", argv[0]);
        return 2;
    }
    int fd = open(argv[1], O_RDONLY);
    if (fd < 0) {
        perror("open input");
        return 1;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size <= 0 || st.st_size > (64 * 1024 * 1024)) {
        close(fd);
        fprintf(stderr, "invalid input size\n");
        return 1;
    }
    size_t len = (size_t)st.st_size;
    uint8_t *buf = (uint8_t *)malloc(len);
    if (!buf) {
        close(fd);
        return 1;
    }
    size_t off = 0;
    while (off < len) {
        ssize_t r = read(fd, buf + off, len - off);
        if (r <= 0) { free(buf); close(fd); return 1; }
        off += (size_t)r;
    }
    close(fd);

    ssize_t p1 = find_unique(buf, len, kPrefix1, sizeof(kPrefix1), 4);
    ssize_t p2 = find_unique(buf, len, kPrefix2, sizeof(kPrefix2), 4);
    if (p1 < 0 || p2 < 0 || p2 <= p1 || (p2 - p1) > 512) {
        fprintf(stderr, "pattern mismatch (p1=%zd p2=%zd); leaving unpatched\n", p1, p2);
        free(buf);
        return 1;
    }

    size_t call1 = (size_t)p1 + sizeof(kPrefix1) - 1; /* offset of 0xe8 */
    size_t call2 = (size_t)p2 + sizeof(kPrefix2) - 1; /* offset of 0xe8 */
    memset(buf + call1, 0x90, 5);
    memset(buf + call2, 0x90, 5);

    int out = open(argv[2], O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out < 0) {
        perror("open output");
        free(buf);
        return 1;
    }
    off = 0;
    while (off < len) {
        ssize_t w = write(out, buf + off, len - off);
        if (w <= 0) { close(out); unlink(argv[2]); free(buf); return 1; }
        off += (size_t)w;
    }
    fchmod(out, 0644);
    close(out);
    free(buf);
    return 0;
}
