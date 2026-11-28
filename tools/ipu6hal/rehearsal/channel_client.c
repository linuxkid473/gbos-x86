// Plays the gbOS libcamera plugin's side of the frame channel (kernel/libcamera-gbos/gbos_ipu6.cpp):
// connect to @gbos-camera:CHANNEL, check the hello as the plugin does, read N frames and check the
// stub's YUYV content and the slot sequence numbers.   channel_client CHANNEL N
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include "ipu6-channel.h"
int main(int argc, char** argv) {
    if (argc != 3) return 2;
    int want = atoi(argv[2]);
    struct sockaddr_un a = {0};
    a.sun_family = AF_UNIX;
    int n = snprintf(a.sun_path + 1, sizeof(a.sun_path) - 1, "%s%s", IPU6_CHANNEL_PREFIX, argv[1]);
    int s = socket(AF_UNIX, SOCK_SEQPACKET, 0);
    if (connect(s, (struct sockaddr*)&a, offsetof(struct sockaddr_un, sun_path) + 1 + n)) { perror("connect"); return 1; }
    struct ipu6_channel_hello h;
    char ctl[CMSG_SPACE(sizeof(int))];
    struct iovec iov = {&h, sizeof h};
    struct msghdr m = {0};
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    m.msg_control = ctl;
    m.msg_controllen = sizeof ctl;
    if (recvmsg(s, &m, 0) != sizeof h) { printf("FAIL hello\n"); return 1; }
    int fd;
    memcpy(&fd, CMSG_DATA(CMSG_FIRSTHDR(&m)), sizeof fd);
    uint64_t need = (uint64_t)h.header_bytes + (uint64_t)h.slots * h.slot_bytes;
    if (h.magic != IPU6_CHANNEL_MAGIC || h.version != IPU6_CHANNEL_VERSION || h.slots != IPU6_CHANNEL_SLOTS ||
        h.width < 2 || h.height < 2 || (h.width & 1) || h.header_bytes < sizeof(struct ipu6_channel_shared) ||
        h.slot_bytes < (uint64_t)h.width * h.height * 2 || need > h.map_bytes) { printf("FAIL bad hello\n"); return 1; }
    unsigned char* map = mmap(0, h.map_bytes, PROT_READ, MAP_SHARED, fd, 0);
    struct ipu6_channel_shared* sh = (void*)map;
    int bad = 0;
    uint64_t last = 0;
    for (int i = 0; i < want; i++) {
        struct ipu6_channel_frame f;
        if (recv(s, &f, sizeof f, 0) != sizeof f || f.magic != IPU6_CHANNEL_MAGIC) { printf("FAIL frame msg\n"); return 1; }
        const unsigned char* p = map + h.header_bytes + (size_t)f.slot * h.slot_bytes;
        if (__atomic_load_n(&sh->seq[f.slot], __ATOMIC_ACQUIRE) != f.seq) bad++;
        unsigned char y0 = p[0];
        for (unsigned y = 0; y < h.height; y += 97) {
            const unsigned char* r = p + (size_t)y * h.width * 2;
            for (unsigned x = 0; x < h.width * 2; x += 4)
                if (r[x] != (unsigned char)(y0 + y) || r[x + 1] != 100 || r[x + 2] != r[x] || r[x + 3] != 200) { bad++; break; }
        }
        if (f.seq != last + 1) bad++;
        last = f.seq;
        if (i == 0)
            printf("hello %ux%u slots %u; frame seq %llu exp %d gain %.2f\n", h.width, h.height, h.slots,
                   (unsigned long long)f.seq, f.exposure_us, f.analogue_gain);
    }
    printf("%s: %s %d frames, %d bad\n", bad ? "FAIL" : "PASS", argv[1], want, bad);
    return bad != 0;
}
