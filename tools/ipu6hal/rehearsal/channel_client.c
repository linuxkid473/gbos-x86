// Plays the gbOS libcamera plugin's side of the frame channel (kernel/libcamera-gbos/gbos_ipu6.cpp)
// against ipu6hal_feeder with the stub HAL (stub_camhal.cpp):
//   channel_client CHANNEL N                      v1 client (the plugins before 2026-11-29): YUYV
//   channel_client CHANNEL N v2 W H SW SH         v2 client: request for streams up to WxH and a
//                                                 SWxSH still (0 0: none), NV12 slots; at frame 10
//                                                 AF mode auto + trigger + region + AE lock, at
//                                                 frame 20 a still (cookie 77)
//   channel_client CHANNEL probe                  v2 probe: prints the capabilities
// Checks the hello as the plugin does, the stub's picture in every slot (luma rising by one per row,
// falling with ROT=180 in the environment; chroma U 100 V 200), the slot sequence numbers, and for
// v2 the still (stub luma 51), the AF lock and the metadata.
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
    if (argc < 3) return 2;
    int probe = !strcmp(argv[2], "probe");
    int v2 = probe || (argc >= 8 && !strcmp(argv[3], "v2"));
    int want = probe ? 0 : atoi(argv[2]);
    int rot = getenv("ROT") && atoi(getenv("ROT")) == 180;
    struct sockaddr_un a = {0};
    a.sun_family = AF_UNIX;
    int n = snprintf(a.sun_path + 1, sizeof(a.sun_path) - 1, "%s%s", IPU6_CHANNEL_PREFIX, argv[1]);
    int s = socket(AF_UNIX, SOCK_SEQPACKET, 0);
    if (connect(s, (struct sockaddr*)&a, offsetof(struct sockaddr_un, sun_path) + 1 + n)) { perror("connect"); return 1; }
    if (v2) {
        struct ipu6_channel_request r = {0};
        r.magic = IPU6_CHANNEL_REQUEST_MAGIC;
        r.version = IPU6_CHANNEL_VERSION_2;
        r.flags = probe ? IPU6_CHANNEL_REQ_PROBE : IPU6_CHANNEL_REQ_NV12;
        if (!probe) {
            r.width = atoi(argv[4]);
            r.height = atoi(argv[5]);
            r.still_width = atoi(argv[6]);
            r.still_height = atoi(argv[7]);
        }
        if (send(s, &r, sizeof r, 0) != sizeof r) { printf("FAIL request\n"); return 1; }
    }
    struct ipu6_channel_hello2 h2;
    struct ipu6_channel_hello* h = &h2.base;
    char ctl[CMSG_SPACE(sizeof(int))];
    struct iovec iov = {&h2, sizeof h2};
    struct msghdr m = {0};
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    m.msg_control = ctl;
    m.msg_controllen = sizeof ctl;
    ssize_t got = recvmsg(s, &m, 0);
    if (probe) {
        if (got != sizeof h2 || h->version != IPU6_CHANNEL_VERSION_2) { printf("FAIL probe answer\n"); return 1; }
        printf("PROBE max %ux%u still %ux%u caps 0x%x rotation %u focus %.1f exposure %d-%d\n", h2.max_width,
               h2.max_height, h2.max_still_width, h2.max_still_height, h2.caps, h2.rotation, h2.min_focus_dioptres,
               h2.exposure_min_us, h2.exposure_max_us);
        char c;
        printf("%s\n", recv(s, &c, 1, 0) == 0 ? "PROBE closed by the feeder" : "FAIL probe connection stayed open");
        return 0;
    }
    if (got != (v2 ? (ssize_t)sizeof h2 : (ssize_t)sizeof *h)) { printf("FAIL hello size %zd\n", got); return 1; }
    int fd;
    memcpy(&fd, CMSG_DATA(CMSG_FIRSTHDR(&m)), sizeof fd);
    int nv12 = v2 && h2.format == IPU6_CHANNEL_FMT_NV12;
    uint64_t need = (uint64_t)h->header_bytes + (uint64_t)h->slots * h->slot_bytes;
    if (h->magic != IPU6_CHANNEL_MAGIC || h->version != (v2 ? IPU6_CHANNEL_VERSION_2 : IPU6_CHANNEL_VERSION) ||
        h->slots != IPU6_CHANNEL_SLOTS || h->width < 2 || h->height < 2 || (h->width & 1) ||
        h->header_bytes < sizeof(struct ipu6_channel_shared) ||
        h->slot_bytes < (uint64_t)h->width * h->height * (nv12 ? 1.5 : 2) || need > h->map_bytes ||
        (v2 && !nv12)) { printf("FAIL bad hello\n"); return 1; }
    unsigned char* map = mmap(0, h->map_bytes, PROT_READ, MAP_SHARED, fd, 0);
    struct ipu6_channel_shared* sh = (void*)map;
    int bad = 0, stills = 0, locked = 0, iso = 0;
    uint64_t last = 0;
    for (int i = 0; i < want || (v2 && h2.caps & IPU6_CHANNEL_CAP_STILL && !stills && i < want + 60); i++) {
        struct ipu6_channel_frame2 f2;
        struct ipu6_channel_frame* f = &f2.base;
        ssize_t k = recv(s, &f2, sizeof f2, 0);
        if (k != (v2 ? (ssize_t)sizeof f2 : (ssize_t)sizeof *f) || f->magic != IPU6_CHANNEL_MAGIC) { printf("FAIL frame msg %zd\n", k); return 1; }
        if (v2 && (f2.flags & (IPU6_CHANNEL_FRAME_STILL | IPU6_CHANNEL_FRAME_STILL_FAILED))) {
            const unsigned char* p = map + h2.still_offset;
            int ok = (f2.flags & IPU6_CHANNEL_FRAME_STILL) && f2.cookie == 77 &&
                     __atomic_load_n(&sh->still_seq, __ATOMIC_ACQUIRE) == f->seq && p[0] == 51 &&
                     p[(size_t)h2.still_width * h2.still_height - 1] == 51 &&
                     p[(size_t)h2.still_width * h2.still_height] == 100 && p[(size_t)h2.still_width * h2.still_height + 1] == 200;
            printf("still %ux%u cookie %u flags 0x%x: %s\n", h2.still_width, h2.still_height, f2.cookie, f2.flags, ok ? "ok" : "BAD");
            if (!ok) bad++;
            stills++;
            i--;
            continue;
        }
        const unsigned char* p = map + h->header_bytes + (size_t)f->slot * h->slot_bytes;
        if (__atomic_load_n(&sh->seq[f->slot], __ATOMIC_ACQUIRE) != f->seq) bad++;
        unsigned char y0 = p[0];
        for (unsigned y = 0; y < h->height; y += 97) {
            unsigned char ly = (unsigned char)(rot ? y0 - y : y0 + y);
            if (nv12) {
                const unsigned char* r = p + (size_t)y * h->width;
                const unsigned char* uv = p + (size_t)h->width * h->height + (size_t)(y / 2) * h->width;
                for (unsigned x = 0; x < h->width; x += 2)
                    if (r[x] != ly || r[x + 1] != ly || uv[x] != 100 || uv[x + 1] != 200) { bad++; break; }
            } else {
                const unsigned char* r = p + (size_t)y * h->width * 2;
                for (unsigned x = 0; x < h->width * 2; x += 4)
                    if (r[x] != ly || r[x + 1] != 100 || r[x + 2] != r[x] || r[x + 3] != 200) { bad++; break; }
            }
        }
        if (f->seq != last + 1) bad++;
        last = f->seq;
        if (v2) {
            if (f2.af_state == 4) locked++;
            iso = f2.iso;
        }
        if (i == 0)
            printf("hello %ux%u %s slots %u caps 0x%x; frame seq %llu exp %d gain %.2f\n", h->width, h->height,
                   nv12 ? "NV12" : "YUYV", h->slots, v2 ? h2.caps : 0, (unsigned long long)f->seq, f->exposure_us,
                   f->analogue_gain);
        if (v2 && i == 10) {
            struct ipu6_channel_control c = {0};
            c.magic = IPU6_CHANNEL_CONTROL_MAGIC;
            c.set = IPU6_CHANNEL_CTL_AF_MODE | IPU6_CHANNEL_CTL_AF_TRIGGER | IPU6_CHANNEL_CTL_AF_REGION | IPU6_CHANNEL_CTL_AE_LOCK;
            c.af_mode = 1;
            c.af_trigger = 1;
            c.af_trigger_id = 5;
            c.ae_lock = 1;
            c.region[0] = 0; c.region[1] = 0; c.region[2] = 32767; c.region[3] = 32767;
            send(s, &c, sizeof c, 0);
        }
        if (v2 && i == 20 && (h2.caps & IPU6_CHANNEL_CAP_STILL)) {
            struct ipu6_channel_control c = {0};
            c.magic = IPU6_CHANNEL_CONTROL_MAGIC;
            c.set = IPU6_CHANNEL_CTL_STILL;
            c.cookie = 77;
            send(s, &c, sizeof c, 0);
        }
    }
    if (v2) printf("v2: AF locked in %d frames, ISO %d, %d still(s)\n", locked, iso, stills);
    if (v2 && (h2.caps & IPU6_CHANNEL_CAP_STILL) && stills != 1) bad++;
    printf("%s: %s %d frames, %d bad\n", bad ? "FAIL" : "PASS", argv[1], want, bad);
    return bad != 0;
}
