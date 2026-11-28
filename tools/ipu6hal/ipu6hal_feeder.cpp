// Feeds Intel's IPU6 camera HAL (libcamhal, graph 100204 with the OV5678's Windows tuning) into
// the gbOS libcamera plugin over the frame channel (kernel/ipu6-channel.h), in place of the
// ipu6-loopback bridge: Google's camera HAL then shows Intel's processed picture as "camera0".
// Runs inside the small Linux root on the laptop (tools/ipu6hal/make_root.sh), started by
// tools/ipu6hal/feeder_run.sh.
//
// Listens on "\0gbos-camera:<CHANNEL>" at once (the plugin registers a camera only while its
// channel exists). Streams only while a client is connected: on connect it opens the camera,
// configures one WxH NV12 stream and starts it; each frame is converted to YUYV into the next
// shared-memory slot and announced with its timestamp, exposure and gain. IDLE_S seconds after
// the client leaves it stops and closes the camera (0 = never). A frame that does not come within
// 5 s ends the process (status 3), as the bridge does, for its supervisor.
//
// Media links: Intel's HAL enables its sensor's CSI2 -> ISYS Capture link and leaves it enabled on
// close, and our ipu6-loopback bridge refuses a CSI2 whose output is already linked (boots 31-40:
// no camera at all after a HAL test). So the feeder disables that CSI2's capture links when it
// starts (a killed bridge leaves its link too), after every stop and on exit; --release-links
// NAME does only that (for the startup script's fallback to the bridge after a killed feeder).
// The profiles set resetLinkRoute false, so the HAL never touches the other camera's links.
//
//   ipu6hal_feeder [--idle-stop S] [--af continuous] [NAME] [W] [H] [CHANNEL]
//                                          (defaults: 3, AF as the HAL's default, ov5675 1920 1080 camera0)
// --af continuous: continuous-video autofocus (the rear's VCM). The HAL's default is AUTO, which
// only moves the lens on an AF trigger, and nothing here sends one.
// --enhance C,S: the ISP's manual contrast and saturation (each -128..127, 0 = the tuning's own;
// IntelCCATypes.h manual_contrast/manual_saturation), for a picture that looks flat. Sharpness
// stays 0, which is also the HAL's default edge strength (PSysProcessor EXTREME_STRENGTH_LEVEL2).
//   ipu6hal_feeder --release-links NAME
//
// Prints "bridge active: ..." once it listens (the startup script waits for that line, as for
// ipu6-loopback).
//
// Built in gbos-ipu6hal (from the repo root):
//   docker run --rm -v $PWD/build/intel/out:/out -v $PWD/tools/ipu6hal:/tool:ro
//     -v $PWD/kernel:/kernel:ro gbos-ipu6hal
//     g++ -O2 -Wall -I/kernel -I/out/prefix/include/libcamhal/api
//     -I/out/prefix/include/libcamhal/utils -I/out/prefix/include/libcamhal/linux
//     -o /out/ipu6hal_feeder /tool/ipu6hal_feeder.cpp -L/out/prefix/lib -lcamhal
//     -Wl,--allow-shlib-undefined
#include <errno.h>
#include <fcntl.h>
#include <linux/media.h>
#include <linux/videodev2.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include "ICamera.h"
#include "ipu6-channel.h"

using namespace icamera;

static double now_s(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void stamp(void) {
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    printf("%02d:%02d:%02d ", tm.tm_hour, tm.tm_min, tm.tm_sec);
}
#define LOG(...) do { stamp(); printf(__VA_ARGS__); printf("\n"); } while (0)

// --- frame channel server (as kernel/ipu6-loopback.c's) ---
struct Channel {
    int fd = -1, client = -1, memfd = -1;
    unsigned char* map = nullptr;
    size_t map_bytes = 0, slot_bytes = 0;
    uint32_t width = 0, height = 0;
    uint64_t seq = 0;
    unsigned next_slot = 0;
};

static int channel_open(Channel& c, const char* name, uint32_t w, uint32_t h) {
    c.width = w;
    c.height = h;
    c.slot_bytes = ((size_t)w * h * 2 + 4095) & ~(size_t)4095;
    c.map_bytes = IPU6_CHANNEL_HEADER_BYTES + IPU6_CHANNEL_SLOTS * c.slot_bytes;
    c.memfd = memfd_create("gbos-camera-frames", MFD_CLOEXEC);
    if (c.memfd < 0 || ftruncate(c.memfd, (off_t)c.map_bytes)) { perror("frame channel: memfd"); return -1; }
    void* m = mmap(NULL, c.map_bytes, PROT_READ | PROT_WRITE, MAP_SHARED, c.memfd, 0);
    if (m == MAP_FAILED) { perror("frame channel: mmap"); return -1; }
    c.map = (unsigned char*)m;
    struct sockaddr_un a;
    memset(&a, 0, sizeof(a));
    a.sun_family = AF_UNIX;
    int n = snprintf(a.sun_path + 1, sizeof(a.sun_path) - 1, "%s%s", IPU6_CHANNEL_PREFIX, name);
    socklen_t len = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + n);
    c.fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (c.fd < 0 || bind(c.fd, (struct sockaddr*)&a, len) || listen(c.fd, 2)) {
        LOG("frame channel: cannot listen on @%s%s: %s", IPU6_CHANNEL_PREFIX, name, strerror(errno));
        return -1;
    }
    return 0;
}

static void channel_drop(Channel& c, const char* why) {
    if (c.client < 0) return;
    close(c.client);
    c.client = -1;
    LOG("frame channel: client %s", why);
}

static void channel_accept(Channel& c) {
    for (;;) {
        int s = accept4(c.fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
        if (s < 0) return;
        ipu6_channel_hello h = {};
        h.magic = IPU6_CHANNEL_MAGIC;
        h.version = IPU6_CHANNEL_VERSION;
        h.width = c.width;
        h.height = c.height;
        h.slots = IPU6_CHANNEL_SLOTS;
        h.slot_bytes = (uint32_t)c.slot_bytes;
        h.header_bytes = IPU6_CHANNEL_HEADER_BYTES;
        h.map_bytes = c.map_bytes;
        char control[CMSG_SPACE(sizeof(int))];
        memset(control, 0, sizeof(control));
        struct iovec iov = {&h, sizeof(h)};
        struct msghdr m = {};
        m.msg_iov = &iov;
        m.msg_iovlen = 1;
        m.msg_control = control;
        m.msg_controllen = sizeof(control);
        struct cmsghdr* cm = CMSG_FIRSTHDR(&m);
        cm->cmsg_level = SOL_SOCKET;
        cm->cmsg_type = SCM_RIGHTS;
        cm->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(cm), &c.memfd, sizeof(int));
        if (sendmsg(s, &m, MSG_NOSIGNAL) != (ssize_t)sizeof(h)) {
            LOG("frame channel: hello failed: %s", strerror(errno));
            close(s);
            continue;
        }
        channel_drop(c, "replaced by a new connection");
        c.client = s;
        c.seq = 0;
        ipu6_channel_shared* sh = (ipu6_channel_shared*)c.map;
        for (int k = 0; k < IPU6_CHANNEL_SLOTS; k++) __atomic_store_n(&sh->seq[k], 0, __ATOMIC_RELEASE);
        LOG("frame channel: client connected (%ux%u YUYV, %d slots)", c.width, c.height, IPU6_CHANNEL_SLOTS);
    }
}

// 1 while a client is connected. Waits up to wait_ms for a connection when there is none.
static int channel_readers(Channel& c, int wait_ms) {
    if (c.client < 0 && wait_ms > 0) {
        struct pollfd p = {c.fd, POLLIN, 0};
        poll(&p, 1, wait_ms);
    }
    channel_accept(c);
    if (c.client >= 0) {
        struct pollfd p = {c.client, POLLIN, 0};
        if (poll(&p, 1, 0) > 0) {
            char buf[64];
            ssize_t n = recv(c.client, buf, sizeof(buf), MSG_DONTWAIT);
            if ((p.revents & (POLLHUP | POLLERR)) || n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR))
                channel_drop(c, "disconnected");
        }
    }
    return c.client >= 0;
}

// NV12 (Y rows, then interleaved UV rows, `stride` bytes apart) -> YUYV into the next slot.
static void channel_send(Channel& c, const unsigned char* nv12, int stride, ipu6_channel_frame f) {
    if (c.client < 0) return;
    ipu6_channel_shared* sh = (ipu6_channel_shared*)c.map;
    unsigned k = c.next_slot;
    c.next_slot = (k + 1) % IPU6_CHANNEL_SLOTS;
    __atomic_store_n(&sh->seq[k], 0, __ATOMIC_RELEASE);
    unsigned char* out = c.map + IPU6_CHANNEL_HEADER_BYTES + k * c.slot_bytes;
    const unsigned char* uvp = nv12 + (size_t)stride * c.height;
    for (uint32_t y = 0; y < c.height; y++) {
        const unsigned char* yr = nv12 + (size_t)y * stride;
        const unsigned char* uv = uvp + (size_t)(y / 2) * stride;
        unsigned char* o = out + (size_t)y * c.width * 2;
        for (uint32_t x = 0; x < c.width; x += 2) {
            o[0] = yr[x];
            o[1] = uv[x];
            o[2] = yr[x + 1];
            o[3] = uv[x + 1];
            o += 4;
        }
    }
    f.magic = IPU6_CHANNEL_MAGIC;
    f.slot = k;
    f.seq = ++c.seq;
    __atomic_store_n(&sh->seq[k], f.seq, __ATOMIC_RELEASE);
    if (send(c.client, &f, sizeof(f), MSG_DONTWAIT | MSG_NOSIGNAL) < 0 && errno != EAGAIN &&
        errno != EWOULDBLOCK && errno != EINTR)
        channel_drop(c, "gone (send failed)");
}

// --- media links ---
// The CSI2 -> ISYS Capture links of the sensor's CSI2 receiver, found once at start (the graph is
// static), so release_links() is only ioctls and also safe in the watchdog's signal handler.
static int g_media_fd = -1;
static media_link_desc g_rel[32];
static int g_nrel;

static int find_links(const char* sensor) {
    g_media_fd = open("/dev/media0", O_RDWR | O_CLOEXEC);
    if (g_media_fd < 0) { LOG("media links: /dev/media0: %s", strerror(errno)); return -1; }
    media_v2_topology t = {};
    if (ioctl(g_media_fd, MEDIA_IOC_G_TOPOLOGY, &t)) { LOG("media links: topology: %s", strerror(errno)); return -1; }
    media_v2_entity* ents = (media_v2_entity*)calloc(t.num_entities, sizeof(*ents));
    media_v2_pad* pads = (media_v2_pad*)calloc(t.num_pads, sizeof(*pads));
    media_v2_link* links = (media_v2_link*)calloc(t.num_links, sizeof(*links));
    if (!ents || !pads || !links) return -1;
    t.ptr_entities = (uintptr_t)ents;
    t.ptr_pads = (uintptr_t)pads;
    t.ptr_links = (uintptr_t)links;
    t.ptr_interfaces = 0;
    if (ioctl(g_media_fd, MEDIA_IOC_G_TOPOLOGY, &t)) { LOG("media links: topology: %s", strerror(errno)); return -1; }
    auto pad = [&](uint32_t id) -> media_v2_pad* {
        for (uint32_t i = 0; i < t.num_pads; i++) if (pads[i].id == id) return &pads[i];
        return nullptr;
    };
    auto ent = [&](uint32_t id) -> media_v2_entity* {
        for (uint32_t i = 0; i < t.num_entities; i++) if (ents[i].id == id) return &ents[i];
        return nullptr;
    };
    size_t n = strlen(sensor);
    uint32_t sensor_id = 0, csi_id = 0;
    for (uint32_t i = 0; i < t.num_entities; i++)
        if (!strncmp(ents[i].name, sensor, n) && ents[i].name[n] == ' ') sensor_id = ents[i].id;
    for (uint32_t i = 0; sensor_id && i < t.num_links; i++) {
        media_v2_pad *src = pad(links[i].source_id), *dst = pad(links[i].sink_id);
        if ((links[i].flags & MEDIA_LNK_FL_LINK_TYPE) != MEDIA_LNK_FL_DATA_LINK || !src || !dst ||
            src->entity_id != sensor_id || !(links[i].flags & MEDIA_LNK_FL_ENABLED))
            continue;
        media_v2_entity* e = ent(dst->entity_id);
        if (e && !strncmp(e->name, "Intel IPU6 CSI2 ", 16)) csi_id = e->id;
    }
    if (!csi_id) { LOG("media links: no CSI2 receiver linked to %s", sensor); return -1; }
    g_nrel = 0;
    for (uint32_t i = 0; i < t.num_links && g_nrel < 32; i++) {
        media_v2_pad *src = pad(links[i].source_id), *dst = pad(links[i].sink_id);
        if ((links[i].flags & MEDIA_LNK_FL_LINK_TYPE) != MEDIA_LNK_FL_DATA_LINK || !src || !dst ||
            src->entity_id != csi_id || (links[i].flags & MEDIA_LNK_FL_IMMUTABLE))
            continue;
        media_v2_entity* e = ent(dst->entity_id);
        if (!e || strncmp(e->name, "Intel IPU6 ISYS Capture ", 24)) continue;
        media_link_desc d = {};
        d.source.entity = csi_id;
        d.source.index = (uint16_t)src->index;
        d.source.flags = MEDIA_PAD_FL_SOURCE;
        d.sink.entity = e->id;
        d.sink.index = (uint16_t)dst->index;
        d.sink.flags = MEDIA_PAD_FL_SINK;
        d.flags = 0;
        g_rel[g_nrel++] = d;
    }
    free(ents);
    free(pads);
    free(links);
    return 0;
}

// Disables every CSI2 -> capture link of our sensor; returns how many calls succeeded (-1: none known).
static int release_links(void) {
    if (g_media_fd < 0) return -1;
    int was = 0;
    for (int i = 0; i < g_nrel; i++) {
        // Disabling an already disabled link is harmless.
        if (ioctl(g_media_fd, MEDIA_IOC_SETUP_LINK, &g_rel[i]) == 0) was++;
    }
    return was;
}

// Picture statistics of an NV12 frame (every 8th pixel of every 8th row): luma 1st/50th/99th
// percentile and mean chroma distance from grey, to compare tunings in the logs.
static void picture_stats(const unsigned char* nv12, int w, int h, int stride, char* out, size_t n) {
    unsigned hist[256] = {0}, cnt = 0;
    double chroma = 0;
    unsigned ccnt = 0;
    const unsigned char* uvp = nv12 + (size_t)stride * h;
    for (int y = 0; y < h; y += 8) {
        for (int x = 0; x < w; x += 8) hist[nv12[(size_t)y * stride + x]]++, cnt++;
        if (y % 16 == 0) {
            const unsigned char* uv = uvp + (size_t)(y / 2) * stride;
            for (int x = 0; x < w; x += 16) {
                chroma += hypot(uv[x] - 128.0, uv[x + 1] - 128.0);
                ccnt++;
            }
        }
    }
    int q[3] = {-1, -1, -1};
    const double at[3] = {0.01, 0.50, 0.99};
    unsigned acc = 0;
    for (int v = 0; v < 256; v++) {
        acc += hist[v];
        for (int k = 0; k < 3; k++)
            if (q[k] < 0 && acc >= at[k] * cnt) q[k] = v;
    }
    snprintf(out, n, "luma p1 %d p50 %d p99 %d, chroma %.1f", q[0], q[1], q[2], ccnt ? chroma / ccnt : 0);
}

// --- the camera ---
enum { NBUF = 6 };
static camera_buffer_t g_bufs[NBUF];

static void on_alarm(int) {
    static const char msg[] = "no frame from the HAL for 5 s; exiting\n";
    ssize_t r = write(1, msg, sizeof(msg) - 1);
    (void)r;
    release_links();
    _exit(3);
}

static bool g_af_continuous;
static bool g_enhance;
static int g_contrast, g_saturation;

static int camera_start(int id, int w, int h, stream_t& s) {
    double t0 = now_s();
    int ret = camera_device_open(id);
    if (ret) { LOG("camera_device_open(%d): %d", id, ret); return -1; }
    s = stream_t();
    s.format = V4L2_PIX_FMT_NV12;
    s.width = w;
    s.height = h;
    s.memType = V4L2_MEMORY_USERPTR;
    s.streamType = CAMERA_STREAM_OUTPUT;
    s.usage = CAMERA_STREAM_PREVIEW;
    stream_config_t sc = {1, &s, CAMERA_STREAM_CONFIGURATION_MODE_AUTO};
    ret = camera_device_config_streams(id, &sc);
    if (ret) { LOG("config_streams %dx%d NV12: %d", w, h, ret); camera_device_close(id); return -1; }
    if (g_af_continuous || g_enhance) {
        Parameters p;
        if (g_af_continuous) p.setAfMode(AF_MODE_CONTINUOUS_VIDEO);
        if (g_enhance) {
            camera_image_enhancement_t e = {};
            e.contrast = g_contrast;
            e.saturation = g_saturation;
            p.setImageEnhancement(e);
        }
        ret = camera_set_parameters(id, p);
        if (ret) LOG("set_parameters (AF %d, contrast %d, saturation %d): %d", g_af_continuous,
                     g_contrast, g_saturation, ret);
    }
    for (int i = 0; i < NBUF; i++) {
        camera_buffer_t* b = &g_bufs[i];
        void* addr = b->addr;
        int size = b->s.size;
        *b = camera_buffer_t();
        b->addr = addr;
        b->s = s;
        b->s.size = size;
        b->sequence = -1;  // never a raw-reprocessing request (boots 32-39)
        ret = camera_stream_qbuf(id, &b, 1);
        if (ret) LOG("qbuf %d: %d", i, ret);
    }
    ret = camera_device_start(id);
    if (ret) { LOG("camera_device_start: %d", ret); camera_device_close(id); return -1; }
    LOG("camera started (%dx%d NV12, %.2f s)", w, h, now_s() - t0);
    return 0;
}

static void camera_end(int id) {
    alarm(0);
    camera_device_stop(id);
    camera_device_close(id);
    release_links();
}

int main(int argc, char** argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc == 3 && !strcmp(argv[1], "--release-links")) {
        if (find_links(argv[2])) return 1;
        LOG("media links: %d of %d capture links of %s's CSI2 receiver set disabled", release_links(), g_nrel, argv[2]);
        return 0;
    }
    int idle_s = 3;
    int a = 1;
    for (;;) {
        if (argc > a + 1 && !strcmp(argv[a], "--idle-stop")) { idle_s = atoi(argv[a + 1]); a += 2; }
        else if (argc > a + 1 && !strcmp(argv[a], "--af")) { g_af_continuous = !strcmp(argv[a + 1], "continuous"); a += 2; }
        else if (argc > a + 1 && !strcmp(argv[a], "--enhance")) {
            if (sscanf(argv[a + 1], "%d,%d", &g_contrast, &g_saturation) != 2 || g_contrast < -128 ||
                g_contrast > 127 || g_saturation < -128 || g_saturation > 127) {
                LOG("bad --enhance %s (want CONTRAST,SATURATION, each -128..127)", argv[a + 1]);
                return 1;
            }
            g_enhance = g_contrast || g_saturation;
            a += 2;
        }
        else break;
    }
    const char* want = argc > a ? argv[a] : "ov5675";
    int w = argc > a + 1 ? atoi(argv[a + 1]) : 1920, h = argc > a + 2 ? atoi(argv[a + 2]) : 1080;
    const char* chan = argc > a + 3 ? argv[a + 3] : "camera0";
    signal(SIGPIPE, SIG_IGN);
    signal(SIGALRM, on_alarm);
    if (w < 2 || h < 2 || (w & 1) || (h & 1)) { LOG("bad size %dx%d", w, h); return 1; }
    if (find_links(want) == 0) LOG("media links: %d of %d capture links of %s's CSI2 receiver set disabled", release_links(), g_nrel, want);

    int ret = camera_hal_init();
    if (ret) { LOG("camera_hal_init: %d", ret); return 1; }
    int n = get_number_of_cameras(), id = -1;
    for (int i = 0; i < n; i++) {
        camera_info_t info = {};
        if (get_camera_info(i, info) == 0 && id < 0 && info.name && strstr(info.name, want)) id = i;
    }
    if (id < 0) { LOG("no camera named *%s*", want); camera_hal_deinit(); return 2; }

    int size = get_frame_size(id, V4L2_PIX_FMT_NV12, w, h, 0, NULL);
    if (size < w * h * 3 / 2) size = w * h * 3 / 2;
    for (int i = 0; i < NBUF; i++) {
        if (posix_memalign(&g_bufs[i].addr, 4096, (size_t)size)) { LOG("out of memory"); return 5; }
        memset(g_bufs[i].addr, 0, (size_t)size);
        g_bufs[i].s.size = size;
    }

    Channel c;
    if (channel_open(c, chan, (uint32_t)w, (uint32_t)h)) return 1;
    char enh[64] = "";
    if (g_enhance) snprintf(enh, sizeof(enh), ", contrast %+d, saturation %+d", g_contrast, g_saturation);
    LOG("listening on @%s%s: camera %d (%s), %dx%d, idle stop %d s%s%s", IPU6_CHANNEL_PREFIX, chan, id,
        want, w, h, idle_s, g_af_continuous ? ", AF continuous" : "", enh);
    printf("bridge active: Intel IPU6 HAL, %s %dx%d NV12 to YUYV via the frame channel @%s%s "
           "(camera opens when a client connects)\n", want, w, h, IPU6_CHANNEL_PREFIX, chan);

    bool streaming = false;
    stream_t s;
    double idle_since = 0, t_report = 0;
    long frames = 0, frames_report = 0;
    int af_state = -1, af_logs = 0;
    float focus = -1;
    for (;;) {
        if (!streaming) {
            if (!channel_readers(c, 1000)) continue;
            if (camera_start(id, w, h, s)) {
                channel_drop(c, "dropped (camera did not start)");
                sleep(2);
                continue;
            }
            streaming = true;
            idle_since = 0;
            frames = frames_report = 0;
            t_report = now_s();
            af_state = -1;
            af_logs = 0;
        }
        camera_buffer_t* b = NULL;
        alarm(5);
        ret = camera_stream_dqbuf(id, s.id, &b);
        alarm(0);
        if (ret || !b) { LOG("dqbuf: %d", ret); camera_end(id); return 3; }
        frames++;
        if (channel_readers(c, 0)) {
            idle_since = 0;
            ipu6_channel_frame f = {};
            f.timestamp_ns = (int64_t)b->timestamp;
            f.frame_duration_us = 33333;
            f.analogue_gain = 1.0f;
            f.digital_gain = 1.0f;
            f.wb_gain_r = f.wb_gain_b = 1.0f;
            Parameters p;
            if (camera_get_parameters(id, p, b->sequence) == 0) {
                int64_t exp = 0;
                float db = 0;
                if (p.getExposureTime(exp) == 0 && exp > 0) f.exposure_us = (int32_t)exp;
                if (p.getSensitivityGain(db) == 0) f.analogue_gain = powf(10.0f, db / 20.0f);
                camera_af_state_t st;
                if (g_af_continuous && p.getAfState(st) == 0) {
                    p.getFocusDistance(focus);
                    if ((int)st != af_state && af_logs < 50) {
                        static const char* names[] = {"idle", "local search", "extended search", "success", "fail"};
                        LOG("AF %s, focus distance %.2f (frame %ld)", (unsigned)st < 5 ? names[st] : "?", focus, frames);
                        af_logs++;
                    }
                    af_state = (int)st;
                }
            }
            channel_send(c, (const unsigned char*)b->addr, b->s.stride > 0 ? b->s.stride : w, f);
            if (frames == 60) {
                char st[96];
                picture_stats((const unsigned char*)b->addr, w, h, b->s.stride > 0 ? b->s.stride : w, st, sizeof(st));
                LOG("frame 60: %s, exposure %d us", st, f.exposure_us);
            }
            if (now_s() - t_report >= 30) {
                double dt = now_s() - t_report;
                char st[96];
                picture_stats((const unsigned char*)b->addr, w, h, b->s.stride > 0 ? b->s.stride : w, st, sizeof(st));
                LOG("%ld frames, %.1f fps, %s, exposure %d us, seq %lld%s", frames,
                    (frames - frames_report) / dt, st, f.exposure_us, (long long)b->sequence,
                    g_af_continuous ? (focus >= 0 ? ", focus distance logged above" : ", no AF result yet") : "");
                t_report = now_s();
                frames_report = frames;
            }
        } else if (idle_s > 0) {
            if (!idle_since) idle_since = now_s();
            if (now_s() - idle_since >= idle_s) {
                camera_end(id);
                streaming = false;
                LOG("idle stop after %ld frames (no client for %d s)", frames, idle_s);
                continue;
            }
        }
        // The HAL filled sequence/timestamp on dequeue; a re-queued buffer with both set is a
        // raw-reprocessing request (no new capture): clear them (boots 32-39).
        b->sequence = -1;
        b->timestamp = 0;
        ret = camera_stream_qbuf(id, &b, 1);
        if (ret) { LOG("re-qbuf: %d", ret); camera_end(id); return 3; }
    }
}
