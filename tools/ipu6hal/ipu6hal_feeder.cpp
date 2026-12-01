// Feeds Intel's IPU6 camera HAL (libcamhal, with the Windows tuning) into the gbOS libcamera plugin
// over the frame channel (kernel/ipu6-channel.h), in place of the ipu6-loopback bridge. Runs inside
// the small Linux root on the laptop (tools/ipu6hal/make_root.sh), started by ipu6hal-camera.sh.
//
// Listens on "\0gbos-camera:<CHANNEL>" at once (the plugin registers a camera only while its
// channel exists). Streams only while a client is connected: on connect it opens the camera,
// configures the session's streams and starts them; IDLE_S seconds after the client leaves it
// stops and closes the camera (0 = never). A frame that does not come within 5 s ends the process
// (status 3), as the bridge does, for its supervisor.
//
// Channel versions (ipu6-channel.h): a client that sends no ipu6_channel_request within
// IPU6_CHANNEL_REQUEST_WAIT_MS is a v1 client (the plugins before 2026-11-29): YUYV slots of the
// first --preview size, v1 frames, no controls, exactly as before. A v2 client says what its
// streams need: the feeder picks the preview output by aspect (front: 1920x1080 for 16:9 only,
// else 1920x1440), serves NV12 slots (no YUYV round trip), takes the app's controls (AE/AWB lock
// and mode, manual exposure, EV, AF mode/trigger/region, frame rate) and still captures, and
// reports ISO, frame duration, white-balance gains and Android AE/AF/AWB states per frame.
//
// Stills (--still): "WxH:video" = a second output of the video pipe at the full working size
// (front: 2560x1920 next to the 1920x1440 preview, every frame; a still is a copy of the latest);
// "WxH+TWxTH:pipe" = Intel's still pipe (rear: 3264x2448 + the 448x336 thumbnail output Windows'
// settings define), run only for a frame whose request carries the still buffers. Every session
// layout is tried once at start (open + configure + close); a layout the HAL refuses is dropped and
// the probe says so, so the plugin never advertises a still size that cannot come.
//
// Dark first frames: the HAL's AE starts from its defaults at every open; frames are held back
// until AE reports converged, at most --settle frames (default 12, ~0.4 s).
//
// --rotate 180: the picture (preview and still) is turned in the copy into the slot, which is
// made anyway; AF regions are mirrored to match.
//
// Media links: Intel's HAL enables its sensor's CSI2 -> ISYS Capture link and leaves it enabled on
// close, and our ipu6-loopback bridge refuses a CSI2 whose output is already linked (boots 31-40).
// So the feeder disables that CSI2's capture links when it starts, after every stop and on exit;
// --release-links NAME does only that. The profiles set resetLinkRoute false, so the HAL never
// touches the other camera's links.
//
//   ipu6hal_feeder [--idle-stop S] [--af continuous] [--enhance C,S] [--lowlight LO,HI,EXTRA] [--rotate 0|180]
//                  [--preview WxH[,WxH...]] [--still SPEC] [--settle N] [--active WxH] NAME [W H] CHANNEL
//   ipu6hal_feeder --release-links NAME
// --af continuous: continuous-video AF when the client sends no AF mode (v1 clients); also marks
// the camera as having a focus motor. --active: the sensor's active array for AF regions when the
// HAL's capability has none. --enhance C,S: the ISP's manual contrast and saturation
// (-128..127, 0 = the tuning's own). --lowlight LO,HI,EXTRA: extra saturation in dim light, on top of
// --enhance's: 0 at ISO LO and below, rising evenly to EXTRA at ISO HI and above. Intel's tuning fades
// colour as the gain rises (Latitude 7320 front: chroma 8.5-9 at ISO 29, 3.2 at ISO 688 with the same
// +20; HANDOFF 2026-12-01). Follows a smoothed ISO in steps of 5, at most once every 15 frames, so the
// picture does not flicker; each change is logged.
//
// Prints "bridge active: ..." once it listens (the startup script waits for that line).
//
// Built in gbos-ipu6hal (tools/ipu6hal/build_pack.sh does it):
//   g++ -O2 -Wall -I/kernel -I/out/prefix/include/libcamhal/api -I/out/prefix/include/libcamhal/utils
//     -I/out/prefix/include/libcamhal/linux -o /out/ipu6hal_feeder /tool/ipu6hal_feeder.cpp
//     -L/out/prefix/lib -lcamhal -Wl,--allow-shlib-undefined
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

#include <algorithm>
#include <vector>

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

struct Size {
    int w = 0, h = 0;
};
static bool parse_size(const char* s, Size& z) {
    return sscanf(s, "%dx%d", &z.w, &z.h) == 2 && z.w >= 2 && z.h >= 2 && !(z.w & 1) && !(z.h & 1);
}

// --- configuration ---
enum StillKind { STILL_NONE, STILL_VIDEO, STILL_PIPE };
static std::vector<Size> g_previews;      // first = the v1 / default output
static StillKind g_still_kind = STILL_NONE;
static Size g_still, g_thumb;            // still output, still pipe's second output
static bool g_still_ok;                  // the still layout configured at start
static int g_rotate;
static bool g_af_continuous;             // focus motor; continuous AF by default
static bool g_enhance;
static int g_contrast, g_saturation;
static int g_ll_lo, g_ll_hi, g_ll_extra;  // --lowlight
static int g_ll_applied;                  // extra saturation in effect now
static int g_settle = 12;
static camera_coordinate_system_t g_active = {0, 0, 0, 0};
static float g_min_focus;
static camera_range_t g_exp_range = {100, 66666}, g_iso_range = {100, 1600};

// A session: what the camera is configured for while a client streams.
struct Session {
    Size preview;
    bool still = false;                  // the still output/pipe is configured
    bool nv12 = false;                   // v2 client: NV12 slots
    bool v2 = false;
    bool operator!=(const Session& o) const {
        return preview.w != o.preview.w || preview.h != o.preview.h || still != o.still || nv12 != o.nv12 || v2 != o.v2;
    }
};

// --- the app's controls (v2) ---
struct Controls {
    uint8_t ae_mode = 1, ae_lock = 0, awb_lock = 0, awb_mode = 1, af_mode = 255;  // 255: not set by the client
    int32_t exposure_us = 0, iso = 0, ev = 0;
    float focus_distance = 0;
    uint16_t region[4] = {0, 0, 0, 0};
    int32_t fd_min = 0, fd_max = 0;
    uint8_t af_trigger = 0;              // pending trigger to apply (0: none)
    uint32_t af_trigger_id = 0;
    bool dirty = true;
};
static Controls g_ctl;
static std::vector<uint32_t> g_still_cookies;

// --- frame channel server ---
struct Channel {
    int fd = -1, client = -1, memfd = -1;
    unsigned char* map = nullptr;
    size_t map_bytes = 0, slot_bytes = 0, still_offset = 0, still_bytes = 0;
    uint64_t seq = 0, still_seq = 0;
    unsigned next_slot = 0;
    Session want;                        // the connected client's session
    bool client_v2 = false;
};

static size_t page(size_t n) { return (n + 4095) & ~(size_t)4095; }

static int channel_open(Channel& c, const char* name) {
    size_t slot = 0;
    for (const Size& p : g_previews) slot = std::max(slot, (size_t)p.w * p.h * 2);  // YUYV (v1) is the larger
    c.slot_bytes = page(slot);
    c.still_offset = IPU6_CHANNEL_HEADER_BYTES + IPU6_CHANNEL_SLOTS * c.slot_bytes;
    c.still_bytes = g_still_kind != STILL_NONE ? page((size_t)g_still.w * g_still.h * 3 / 2) : 0;
    c.map_bytes = c.still_offset + c.still_bytes;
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
    if (c.fd < 0 || bind(c.fd, (struct sockaddr*)&a, len) || listen(c.fd, 4)) {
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

static double aspect(const Size& s) { return (double)s.w / s.h; }

// The session for a request: the preview whose aspect is nearest the client's (4:3 wins a tie,
// it holds every other crop), the still layout if the client has a stream above the preview.
static Session pick(const ipu6_channel_request* r) {
    Session s;
    s.preview = g_previews[0];
    if (!r) return s;
    s.v2 = true;
    s.nv12 = r->flags & IPU6_CHANNEL_REQ_NV12;
    s.still = g_still_ok && r->still_width > 0;
    if (s.still && g_still_kind == STILL_VIDEO) {
        // The still is the video pipe's main output: the preview is the other output, same aspect.
        double best = 1e9;
        for (const Size& p : g_previews)
            if (fabs(aspect(p) - aspect(g_still)) < best) best = fabs(aspect(p) - aspect(g_still)), s.preview = p;
        return s;
    }
    if (r->width > 0 && r->height > 0) {
        Size want{(int)r->width, (int)r->height};
        double best = 1e9;
        for (const Size& p : g_previews) {
            double d = fabs(aspect(p) - aspect(want));
            if (d < best - 0.01 || (fabs(d - best) <= 0.01 && aspect(p) < aspect(s.preview))) best = d, s.preview = p;
        }
    }
    return s;
}

static void fill_hello2(const Channel& c, const Session& s, ipu6_channel_hello2& h, bool probe) {
    memset(&h, 0, sizeof(h));
    h.base.magic = IPU6_CHANNEL_MAGIC;
    h.base.version = IPU6_CHANNEL_VERSION_2;
    h.base.width = (uint32_t)s.preview.w;
    h.base.height = (uint32_t)s.preview.h;
    h.base.slots = probe ? 0 : IPU6_CHANNEL_SLOTS;
    h.base.slot_bytes = probe ? 0 : (uint32_t)c.slot_bytes;
    h.base.header_bytes = probe ? 0 : IPU6_CHANNEL_HEADER_BYTES;
    h.base.map_bytes = probe ? 0 : c.map_bytes;
    h.format = s.nv12 ? IPU6_CHANNEL_FMT_NV12 : IPU6_CHANNEL_FMT_YUYV;
    h.stride = (uint32_t)(s.nv12 ? s.preview.w : s.preview.w * 2);
    h.caps = IPU6_CHANNEL_CAP_CONTROLS | (g_af_continuous ? IPU6_CHANNEL_CAP_AF : 0) |
             (s.still ? IPU6_CHANNEL_CAP_STILL : 0);
    if (s.still) {
        h.still_width = (uint32_t)g_still.w;
        h.still_height = (uint32_t)g_still.h;
        h.still_stride = (uint32_t)g_still.w;
        h.still_offset = c.still_offset;
        h.still_bytes = (uint32_t)c.still_bytes;
    }
    for (const Size& p : g_previews) {
        h.max_width = std::max(h.max_width, (uint32_t)p.w);
        h.max_height = std::max(h.max_height, (uint32_t)p.h);
    }
    if (g_still_ok) {
        h.max_still_width = (uint32_t)g_still.w;
        h.max_still_height = (uint32_t)g_still.h;
    }
    h.rotation = (uint32_t)g_rotate;
    h.min_focus_dioptres = g_af_continuous ? g_min_focus : 0;
    h.exposure_min_us = (int32_t)g_exp_range.min;
    h.exposure_max_us = (int32_t)g_exp_range.max;
    h.iso_min = g_iso_range.min;
    h.iso_max = g_iso_range.max;
}

static bool send_with_fd(int s, const void* data, size_t n, int fd) {
    char control[CMSG_SPACE(sizeof(int))];
    memset(control, 0, sizeof(control));
    struct iovec iov = {(void*)data, n};
    struct msghdr m = {};
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    if (fd >= 0) {
        m.msg_control = control;
        m.msg_controllen = sizeof(control);
        struct cmsghdr* cm = CMSG_FIRSTHDR(&m);
        cm->cmsg_level = SOL_SOCKET;
        cm->cmsg_type = SCM_RIGHTS;
        cm->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(cm), &fd, sizeof(int));
    }
    return sendmsg(s, &m, MSG_NOSIGNAL) == (ssize_t)n;
}

static void handle_control(const ipu6_channel_control& k);

static void channel_accept(Channel& c) {
    for (;;) {
        int s = accept4(c.fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
        if (s < 0) return;
        // A v2 client sends its request at once; a v1 client sends nothing.
        ipu6_channel_request r = {};
        bool v2 = false;
        struct pollfd p = {s, POLLIN, 0};
        if (poll(&p, 1, IPU6_CHANNEL_REQUEST_WAIT_MS) > 0) {
            ssize_t n = recv(s, &r, sizeof(r), MSG_DONTWAIT);
            v2 = n == (ssize_t)sizeof(r) && r.magic == IPU6_CHANNEL_REQUEST_MAGIC && r.version >= IPU6_CHANNEL_VERSION_2;
        }
        if (v2 && (r.flags & IPU6_CHANNEL_REQ_PROBE)) {
            ipu6_channel_hello2 h;
            fill_hello2(c, pick(&r), h, true);
            if (!send_with_fd(s, &h, sizeof(h), -1)) LOG("frame channel: probe answer failed: %s", strerror(errno));
            close(s);
            LOG("frame channel: probe answered (max %ux%u, still %ux%u, caps 0x%x)", h.max_width, h.max_height,
                h.max_still_width, h.max_still_height, h.caps);
            continue;
        }
        Session sess = pick(v2 ? &r : nullptr);
        bool ok;
        if (v2) {
            ipu6_channel_hello2 h;
            fill_hello2(c, sess, h, false);
            ok = send_with_fd(s, &h, sizeof(h), c.memfd);
        } else {
            ipu6_channel_hello h = {};
            h.magic = IPU6_CHANNEL_MAGIC;
            h.version = IPU6_CHANNEL_VERSION;
            h.width = (uint32_t)sess.preview.w;
            h.height = (uint32_t)sess.preview.h;
            h.slots = IPU6_CHANNEL_SLOTS;
            h.slot_bytes = (uint32_t)c.slot_bytes;
            h.header_bytes = IPU6_CHANNEL_HEADER_BYTES;
            h.map_bytes = c.map_bytes;
            ok = send_with_fd(s, &h, sizeof(h), c.memfd);
        }
        if (!ok) {
            LOG("frame channel: hello failed: %s", strerror(errno));
            close(s);
            continue;
        }
        channel_drop(c, "replaced by a new connection");
        c.client = s;
        c.client_v2 = v2;
        c.want = sess;
        c.seq = 0;
        ipu6_channel_shared* sh = (ipu6_channel_shared*)c.map;
        for (int k = 0; k < IPU6_CHANNEL_SLOTS; k++) __atomic_store_n(&sh->seq[k], 0, __ATOMIC_RELEASE);
        __atomic_store_n(&sh->still_seq, 0, __ATOMIC_RELEASE);
        g_ctl = Controls();
        g_still_cookies.clear();
        if (v2)
            LOG("frame channel: v2 client connected (streams up to %ux%u, still %ux%u): %dx%d %s%s", r.width, r.height,
                r.still_width, r.still_height, sess.preview.w, sess.preview.h, sess.nv12 ? "NV12" : "YUYV",
                sess.still ? (g_still_kind == STILL_PIPE ? " + still pipe" : " + still output") : "");
        else
            LOG("frame channel: v1 client connected (%dx%d YUYV, %d slots)", sess.preview.w, sess.preview.h, IPU6_CHANNEL_SLOTS);
    }
}

// 1 while a client is connected. Waits up to wait_ms for a connection when there is none. Reads
// the client's control messages.
static int channel_readers(Channel& c, int wait_ms) {
    if (c.client < 0 && wait_ms > 0) {
        struct pollfd p = {c.fd, POLLIN, 0};
        poll(&p, 1, wait_ms);
    }
    channel_accept(c);
    while (c.client >= 0) {
        struct pollfd p = {c.client, POLLIN, 0};
        if (poll(&p, 1, 0) <= 0) break;
        ipu6_channel_control k;
        ssize_t n = recv(c.client, &k, sizeof(k), MSG_DONTWAIT);
        if (n == (ssize_t)sizeof(k) && k.magic == IPU6_CHANNEL_CONTROL_MAGIC && c.client_v2) {
            handle_control(k);
            continue;
        }
        if ((p.revents & (POLLHUP | POLLERR)) || n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) {
            channel_drop(c, "disconnected");
            break;
        }
        if (n < 0) break;
    }
    return c.client >= 0;
}

// NV12 (Y rows, then interleaved UV rows, `stride` bytes apart) w x h into `out`, turned by
// g_rotate: NV12 at out_stride w, or YUYV.
static void copy_picture(const unsigned char* nv12, int stride, int w, int h, unsigned char* out, bool yuyv) {
    const unsigned char* uvp = nv12 + (size_t)stride * h;
    bool rot = g_rotate == 180;
    if (yuyv) {
        for (int y = 0; y < h; y++) {
            int sy = rot ? h - 1 - y : y;
            const unsigned char* yr = nv12 + (size_t)sy * stride;
            const unsigned char* uv = uvp + (size_t)(sy / 2) * stride;
            unsigned char* o = out + (size_t)y * w * 2;
            for (int x = 0; x < w; x += 2) {
                int sx = rot ? w - 2 - x : x;  // pixel pair sx, sx + 1 (reversed when turned)
                o[0] = yr[rot ? sx + 1 : sx];
                o[1] = uv[sx];
                o[2] = yr[rot ? sx : sx + 1];
                o[3] = uv[sx + 1];
                o += 4;
            }
        }
        return;
    }
    unsigned char* ouv = out + (size_t)w * h;
    if (!rot) {
        for (int y = 0; y < h; y++) memcpy(out + (size_t)y * w, nv12 + (size_t)y * stride, w);
        for (int y = 0; y < h / 2; y++) memcpy(ouv + (size_t)y * w, uvp + (size_t)y * stride, w);
        return;
    }
    for (int y = 0; y < h; y++) {
        const unsigned char* s = nv12 + (size_t)(h - 1 - y) * stride;
        unsigned char* d = out + (size_t)y * w;
        for (int x = 0; x < w; x++) d[x] = s[w - 1 - x];
    }
    for (int y = 0; y < h / 2; y++) {
        const unsigned char* s = uvp + (size_t)(h / 2 - 1 - y) * stride;
        unsigned char* d = ouv + (size_t)y * w;
        for (int x = 0; x < w; x += 2) {
            d[x] = s[w - 2 - x];
            d[x + 1] = s[w - 1 - x];
        }
    }
}

static void channel_message(Channel& c, const ipu6_channel_frame2& f) {
    ssize_t r = c.client_v2 ? send(c.client, &f, sizeof(f), MSG_DONTWAIT | MSG_NOSIGNAL)
                             : send(c.client, &f.base, sizeof(f.base), MSG_DONTWAIT | MSG_NOSIGNAL);
    if (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) channel_drop(c, "gone (send failed)");
}

static void channel_send(Channel& c, const Session& s, const unsigned char* nv12, int stride, ipu6_channel_frame2 f) {
    if (c.client < 0) return;
    ipu6_channel_shared* sh = (ipu6_channel_shared*)c.map;
    unsigned k = c.next_slot;
    c.next_slot = (k + 1) % IPU6_CHANNEL_SLOTS;
    __atomic_store_n(&sh->seq[k], 0, __ATOMIC_RELEASE);
    copy_picture(nv12, stride, s.preview.w, s.preview.h, c.map + IPU6_CHANNEL_HEADER_BYTES + k * c.slot_bytes, !s.nv12);
    f.base.magic = IPU6_CHANNEL_MAGIC;
    f.base.slot = k;
    f.base.seq = ++c.seq;
    __atomic_store_n(&sh->seq[k], f.base.seq, __ATOMIC_RELEASE);
    channel_message(c, f);
}

static void channel_send_still(Channel& c, const unsigned char* nv12, int stride, ipu6_channel_frame2 f, uint32_t cookie) {
    if (c.client < 0) return;
    ipu6_channel_shared* sh = (ipu6_channel_shared*)c.map;
    __atomic_store_n(&sh->still_seq, 0, __ATOMIC_RELEASE);
    if (nv12) copy_picture(nv12, stride, g_still.w, g_still.h, c.map + c.still_offset, false);
    f.base.magic = IPU6_CHANNEL_MAGIC;
    f.base.slot = 0;
    f.base.seq = ++c.still_seq;
    f.flags |= nv12 ? IPU6_CHANNEL_FRAME_STILL : IPU6_CHANNEL_FRAME_STILL_FAILED;
    f.cookie = cookie;
    __atomic_store_n(&sh->still_seq, f.base.seq, __ATOMIC_RELEASE);
    channel_message(c, f);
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
    for (int i = 0; i < g_nrel; i++)
        if (ioctl(g_media_fd, MEDIA_IOC_SETUP_LINK, &g_rel[i]) == 0) was++;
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
// Streams of a session: [0] preview, [1] still (video main output or still pipe), [2] thumbnail.
enum { NBUF = 6, NSTILLBUF = 2 };
struct Bufs {
    std::vector<camera_buffer_t> b;
    std::vector<void*> mem;
    int size = 0;
};
static Bufs g_b[3];
static stream_t g_streams[3];
static int g_nstreams;
static int g_id = -1;

static void on_alarm(int) {
    static const char msg[] = "no frame from the HAL for 5 s; exiting\n";
    ssize_t r = write(1, msg, sizeof(msg) - 1);
    (void)r;
    release_links();
    _exit(3);
}

static int alloc_bufs(Bufs& b, int n, int w, int h) {
    int size = get_frame_size(g_id, V4L2_PIX_FMT_NV12, w, h, 0, NULL);
    if (size < w * h * 3 / 2) size = w * h * 3 / 2;
    if (b.size >= size && (int)b.mem.size() >= n) return 0;
    for (void* m : b.mem) free(m);
    b.mem.assign(n, nullptr);
    b.b.assign(n, camera_buffer_t());
    for (int i = 0; i < n; i++) {
        if (posix_memalign(&b.mem[i], 4096, (size_t)size)) return -1;
        memset(b.mem[i], 0, (size_t)size);
    }
    b.size = size;
    return 0;
}

static stream_t make_stream(const Size& z, int usage) {
    stream_t s = stream_t();
    s.format = V4L2_PIX_FMT_NV12;
    s.width = z.w;
    s.height = z.h;
    s.memType = V4L2_MEMORY_USERPTR;
    s.streamType = CAMERA_STREAM_OUTPUT;
    s.usage = usage;
    return s;
}

// Configures the session's streams on an open camera. 0 or the HAL's error.
static int configure(const Session& s) {
    g_nstreams = 0;
    g_streams[g_nstreams++] = make_stream(s.preview, CAMERA_STREAM_PREVIEW);
    if (s.still && g_still_kind == STILL_VIDEO) g_streams[g_nstreams++] = make_stream(g_still, CAMERA_STREAM_PREVIEW);
    if (s.still && g_still_kind == STILL_PIPE) {
        g_streams[g_nstreams++] = make_stream(g_still, CAMERA_STREAM_STILL_CAPTURE);
        if (g_thumb.w) g_streams[g_nstreams++] = make_stream(g_thumb, CAMERA_STREAM_STILL_CAPTURE);
    }
    stream_config_t sc = {g_nstreams, g_streams, CAMERA_STREAM_CONFIGURATION_MODE_AUTO};
    return camera_device_config_streams(g_id, &sc);
}

static camera_af_mode_t hal_af_mode(uint8_t android) {
    switch (android) {
        case 0: return AF_MODE_OFF;
        case 1: return AF_MODE_AUTO;
        case 2: return AF_MODE_MACRO;
        case 3: return AF_MODE_CONTINUOUS_VIDEO;
        default: return AF_MODE_CONTINUOUS_PICTURE;
    }
}

static camera_awb_mode_t hal_awb_mode(uint8_t android) {
    switch (android) {  // ANDROID_CONTROL_AWB_MODE_*
        case 2: return AWB_MODE_INCANDESCENT;
        case 3: case 4: return AWB_MODE_FLUORESCENT;
        case 5: return AWB_MODE_DAYLIGHT;
        case 6: return AWB_MODE_FULL_OVERCAST;
        case 7: return AWB_MODE_SUNSET;
        case 8: return AWB_MODE_PARTLY_OVERCAST;
        default: return AWB_MODE_AUTO;
    }
}

// Every control in one Parameters: the HAL merges them, but AiqSetting resets an absent EV to 0.
// --lowlight: the extra saturation for this smoothed ISO, in steps of 5. Returns true when it changed
// (the caller then re-applies the parameters). At most one change every 15 frames.
static bool lowlight_update(int iso, long frame) {
    static float avg = 0;
    static long last = -1000;
    avg = avg > 0 ? avg * 0.9f + iso * 0.1f : iso;
    float t = (avg - g_ll_lo) / (float)(g_ll_hi - g_ll_lo);
    t = t < 0 ? 0 : t > 1 ? 1 : t;
    int want = (int)(t * g_ll_extra / 5.0f + 0.5f) * 5;
    if (want > g_ll_extra) want = g_ll_extra;
    if (want == g_ll_applied || (abs(want - g_ll_applied) < 5 && want != 0 && want != g_ll_extra) || frame - last < 15)
        return false;
    LOG("low light: ISO %d (smoothed %.0f) -> saturation %+d (%+d extra), frame %ld", iso, avg,
        std::clamp(g_saturation + want, -128, 127), want, frame);
    g_ll_applied = want;
    last = frame;
    return true;
}

static int apply_controls(void) {
    Parameters p;
    uint8_t af = g_ctl.af_mode != 255 ? g_ctl.af_mode : (g_af_continuous ? 3 : 0);
    if (g_af_continuous) {
        p.setAfMode(hal_af_mode(af));
        if (af == 0) p.setFocusDistance(g_ctl.focus_distance);
        if (g_ctl.af_trigger == 1) p.setAfTrigger(AF_TRIGGER_START);
        else if (g_ctl.af_trigger == 2) p.setAfTrigger(AF_TRIGGER_CANCEL);
        else p.setAfTrigger(AF_TRIGGER_IDLE);
        camera_window_list_t regions;
        if (g_ctl.region[2] > g_ctl.region[0] && g_ctl.region[3] > g_ctl.region[1] && g_active.right > g_active.left) {
            int aw = g_active.right - g_active.left, ah = g_active.bottom - g_active.top;
            int x0 = g_ctl.region[0], y0 = g_ctl.region[1], x1 = g_ctl.region[2], y1 = g_ctl.region[3];
            if (g_rotate == 180) {
                int t = 65535 - x1; x1 = 65535 - x0; x0 = t;
                t = 65535 - y1; y1 = 65535 - y0; y0 = t;
            }
            camera_window_t wdw = {g_active.left + (int)((int64_t)x0 * aw / 65535), g_active.top + (int)((int64_t)y0 * ah / 65535),
                                   g_active.left + (int)((int64_t)x1 * aw / 65535), g_active.top + (int)((int64_t)y1 * ah / 65535), 1};
            regions.push_back(wdw);
        }
        p.setAfRegions(regions);
    }
    p.setAeMode(g_ctl.ae_mode == 0 && g_ctl.exposure_us > 0 ? AE_MODE_MANUAL : AE_MODE_AUTO);
    if (g_ctl.ae_mode == 0 && g_ctl.exposure_us > 0) {
        p.setExposureTime(g_ctl.exposure_us);
        if (g_ctl.iso > 0) p.setSensitivityIso(g_ctl.iso);
    }
    p.setAeLock(g_ctl.ae_lock);
    p.setAwbLock(g_ctl.awb_lock);
    p.setAwbMode(hal_awb_mode(g_ctl.awb_mode));
    p.setAeCompensation(g_ctl.ev);
    if (g_ctl.fd_min > 0 && g_ctl.fd_max >= g_ctl.fd_min) {
        camera_range_t r = {1e6f / g_ctl.fd_max, 1e6f / g_ctl.fd_min};
        p.setFpsRange(r);
    }
    if (g_enhance) {
        camera_image_enhancement_t e = {};
        e.contrast = g_contrast;
        e.saturation = std::clamp(g_saturation + g_ll_applied, -128, 127);
        p.setImageEnhancement(e);
    }
    int ret = camera_set_parameters(g_id, p);
    if (ret) LOG("set_parameters (AF mode %d, AE mode %d, contrast %d, saturation %d): %d", af, g_ctl.ae_mode,
                 g_contrast, g_saturation + g_ll_applied, ret);
    return ret;
}

static int g_ctl_logs;
static void handle_control(const ipu6_channel_control& k) {
    Controls& c = g_ctl;
    if (k.set & IPU6_CHANNEL_CTL_AE) { c.ae_mode = k.ae_mode; c.exposure_us = k.exposure_us; c.iso = k.iso; }
    if (k.set & IPU6_CHANNEL_CTL_AE_LOCK) c.ae_lock = k.ae_lock;
    if (k.set & IPU6_CHANNEL_CTL_AWB) c.awb_mode = k.awb_mode;
    if (k.set & IPU6_CHANNEL_CTL_AWB_LOCK) c.awb_lock = k.awb_lock;
    if (k.set & IPU6_CHANNEL_CTL_AF_MODE) { c.af_mode = k.af_mode; c.focus_distance = k.focus_distance; }
    if (k.set & IPU6_CHANNEL_CTL_AF_REGION) memcpy(c.region, k.region, sizeof(c.region));
    if (k.set & IPU6_CHANNEL_CTL_EV) c.ev = k.ev;
    if (k.set & IPU6_CHANNEL_CTL_FPS) { c.fd_min = k.frame_duration_min_us; c.fd_max = k.frame_duration_max_us; }
    if ((k.set & IPU6_CHANNEL_CTL_AF_TRIGGER) && k.af_trigger) { c.af_trigger = k.af_trigger; c.af_trigger_id = k.af_trigger_id; }
    if ((k.set & IPU6_CHANNEL_CTL_STILL) && g_still_cookies.size() < 8) g_still_cookies.push_back(k.cookie);
    if (k.set & ~IPU6_CHANNEL_CTL_STILL) c.dirty = true;
    if (g_ctl_logs < 40 && (k.set & ~IPU6_CHANNEL_CTL_FPS)) {
        g_ctl_logs++;
        LOG("control 0x%x: AE mode %d lock %d exp %d iso %d ev %d, AWB mode %d lock %d, AF mode %d trigger %d region %u,%u-%u,%u%s",
            k.set, k.ae_mode, k.ae_lock, k.exposure_us, k.iso, k.ev, k.awb_mode, k.awb_lock, k.af_mode,
            (k.set & IPU6_CHANNEL_CTL_AF_TRIGGER) ? k.af_trigger : 0, k.region[0], k.region[1], k.region[2], k.region[3],
            (k.set & IPU6_CHANNEL_CTL_STILL) ? ", still" : "");
    }
}

static int qbuf_request(camera_buffer_t* preview, camera_buffer_t* still_main, camera_buffer_t* thumb) {
    camera_buffer_t* v[3];
    int n = 0;
    v[n++] = preview;
    if (still_main) v[n++] = still_main;
    if (thumb) v[n++] = thumb;
    for (int i = 0; i < n; i++) {
        // The HAL filled sequence/timestamp on dequeue; a re-queued buffer with both set is a
        // raw-reprocessing request (no new capture): clear them (boots 32-39).
        v[i]->sequence = -1;
        v[i]->timestamp = 0;
    }
    return camera_stream_qbuf(g_id, v, n);
}

static void reset_buf(camera_buffer_t& b, void* mem, const stream_t& s, int size) {
    b = camera_buffer_t();
    b.addr = mem;
    b.s = s;
    b.s.size = size;
    b.sequence = -1;
}

// Opens, configures and starts the camera for a session. A still layout the HAL refuses is
// dropped for the rest of the process and the session runs without it.
static int camera_start(Session& s) {
    double t0 = now_s();
    int ret = camera_device_open(g_id);
    if (ret) { LOG("camera_device_open(%d): %d", g_id, ret); return -1; }
    ret = configure(s);
    if (ret && s.still) {
        LOG("config_streams with the still layout: %d; stills off for this process", ret);
        g_still_ok = false;
        s.still = false;
        camera_device_close(g_id);
        release_links();
        if ((ret = camera_device_open(g_id))) { LOG("camera_device_open(%d): %d", g_id, ret); return -1; }
        ret = configure(s);
    }
    if (ret) { LOG("config_streams %dx%d NV12: %d", s.preview.w, s.preview.h, ret); camera_device_close(g_id); return -1; }
    for (int k = 0; k < g_nstreams; k++) {
        int n = k == 0 ? NBUF : (g_still_kind == STILL_VIDEO ? NBUF : NSTILLBUF);
        if (alloc_bufs(g_b[k], n, g_streams[k].width, g_streams[k].height)) { LOG("out of memory"); exit(5); }
        for (int i = 0; i < n; i++) reset_buf(g_b[k].b[i], g_b[k].mem[i], g_streams[k], g_b[k].size);
    }
    g_ctl.dirty = true;
    apply_controls();
    g_ctl.dirty = false;
    for (int i = 0; i < NBUF; i++) {
        ret = qbuf_request(&g_b[0].b[i], g_still_kind == STILL_VIDEO && s.still ? &g_b[1].b[i] : nullptr, nullptr);
        if (ret) LOG("qbuf %d: %d", i, ret);
    }
    ret = camera_device_start(g_id);
    if (ret) { LOG("camera_device_start: %d", ret); camera_device_close(g_id); return -1; }
    LOG("camera started (%dx%d NV12%s, %.2f s)", s.preview.w, s.preview.h,
        !s.still ? "" : g_still_kind == STILL_VIDEO ? " + still output" : " + still pipe", now_s() - t0);
    return 0;
}

static void camera_end(void) {
    alarm(0);
    camera_device_stop(g_id);
    camera_device_close(g_id);
    release_links();
}

// Tries a session layout without streaming (startup check).
static bool layout_ok(Session s) {
    if (camera_device_open(g_id)) return false;
    int ret = configure(s);
    camera_device_close(g_id);
    release_links();
    return ret == 0;
}

static uint8_t android_ae_state(bool converged) {
    if (g_ctl.ae_mode == 0 && g_ctl.exposure_us > 0) return 0;  // INACTIVE (manual)
    if (g_ctl.ae_lock) return 3;                                // LOCKED
    return converged ? 2 : 1;                                   // CONVERGED / SEARCHING
}

// Android's AF state machine over the HAL's AF results (ANDROID_CONTROL_AF_STATE_*).
struct AfMachine {
    uint8_t state = 0;
    long trigger_frame = -1;             // frame the last START was applied at (-1: none)
    uint8_t update(uint8_t mode, camera_af_state_t st, long frame) {
        bool searching = st == AF_STATE_LOCAL_SEARCH || st == AF_STATE_EXTENDED_SEARCH;
        if (!g_af_continuous || mode == 0) return state = 0;
        if (trigger_frame >= 0) {
            if (state == 4 || state == 5) return state;  // locked until CANCEL or a new START
            if (frame - trigger_frame < 3 || searching) return state = (mode == 1 || mode == 2) ? 3 : 1;
            if (st == AF_STATE_SUCCESS) return state = 4;
            if (st == AF_STATE_FAIL || frame - trigger_frame > 90) return state = 5;
            return state;
        }
        if (mode == 1 || mode == 2) return state = 0;
        return state = searching ? 1 : st == AF_STATE_SUCCESS ? 2 : st == AF_STATE_FAIL ? 6 : 0;
    }
};

int main(int argc, char** argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc == 3 && !strcmp(argv[1], "--release-links")) {
        if (find_links(argv[2])) return 1;
        LOG("media links: %d of %d capture links of %s's CSI2 receiver set disabled", release_links(), g_nrel, argv[2]);
        return 0;
    }
    int idle_s = 3;
    int a = 1;
    const char* still_spec = nullptr;
    for (;;) {
        if (argc > a + 1 && !strcmp(argv[a], "--idle-stop")) { idle_s = atoi(argv[a + 1]); a += 2; }
        else if (argc > a + 1 && !strcmp(argv[a], "--af")) { g_af_continuous = !strcmp(argv[a + 1], "continuous"); a += 2; }
        else if (argc > a + 1 && !strcmp(argv[a], "--rotate")) { g_rotate = atoi(argv[a + 1]) == 180 ? 180 : 0; a += 2; }
        else if (argc > a + 1 && !strcmp(argv[a], "--settle")) { g_settle = atoi(argv[a + 1]); a += 2; }
        else if (argc > a + 1 && !strcmp(argv[a], "--active")) {
            Size z;
            if (parse_size(argv[a + 1], z)) g_active = {0, 0, z.w, z.h};
            a += 2;
        }
        else if (argc > a + 1 && !strcmp(argv[a], "--still")) { still_spec = argv[a + 1]; a += 2; }
        else if (argc > a + 1 && !strcmp(argv[a], "--preview")) {
            char buf[128];
            snprintf(buf, sizeof(buf), "%s", argv[a + 1]);
            for (char* t = strtok(buf, ","); t; t = strtok(NULL, ",")) {
                Size z;
                if (!parse_size(t, z)) { LOG("bad --preview size %s", t); return 1; }
                g_previews.push_back(z);
            }
            a += 2;
        }
        else if (argc > a + 1 && !strcmp(argv[a], "--enhance")) {
            if (sscanf(argv[a + 1], "%d,%d", &g_contrast, &g_saturation) != 2 || g_contrast < -128 ||
                g_contrast > 127 || g_saturation < -128 || g_saturation > 127) {
                LOG("bad --enhance %s (want CONTRAST,SATURATION, each -128..127)", argv[a + 1]);
                return 1;
            }
            g_enhance = g_contrast || g_saturation || g_ll_extra;
            a += 2;
        }
        else if (argc > a + 1 && !strcmp(argv[a], "--lowlight")) {
            if (sscanf(argv[a + 1], "%d,%d,%d", &g_ll_lo, &g_ll_hi, &g_ll_extra) != 3 || g_ll_lo < 0 ||
                g_ll_hi <= g_ll_lo || g_ll_extra < 0 || g_ll_extra > 127) {
                LOG("bad --lowlight %s (want LO,HI,EXTRA: ISO LO < HI, EXTRA 0..127)", argv[a + 1]);
                return 1;
            }
            if (g_ll_extra) g_enhance = true;
            a += 2;
        }
        else break;
    }
    const char* want = argc > a ? argv[a] : "ov5675";
    const char* chan;
    if (argc == a + 4) {
        Size z{atoi(argv[a + 1]), atoi(argv[a + 2])};
        if (z.w < 2 || z.h < 2 || (z.w & 1) || (z.h & 1)) { LOG("bad size %dx%d", z.w, z.h); return 1; }
        if (g_previews.empty()) g_previews.push_back(z);
        chan = argv[a + 3];
    } else {
        chan = argc > a + 1 ? argv[a + 1] : "camera0";
    }
    if (g_previews.empty()) g_previews.push_back(Size{1920, 1080});
    if (still_spec) {
        char kind[16] = "";
        Size s, t;
        if (sscanf(still_spec, "%dx%d+%dx%d:%15s", &s.w, &s.h, &t.w, &t.h, kind) == 5 && !strcmp(kind, "pipe"))
            g_still_kind = STILL_PIPE, g_still = s, g_thumb = t;
        else if (sscanf(still_spec, "%dx%d:%15s", &s.w, &s.h, kind) == 3 && !strcmp(kind, "video"))
            g_still_kind = STILL_VIDEO, g_still = s;
        else if (sscanf(still_spec, "%dx%d:%15s", &s.w, &s.h, kind) == 3 && !strcmp(kind, "pipe"))
            g_still_kind = STILL_PIPE, g_still = s;
        else { LOG("bad --still %s (WxH:video or WxH[+TWxTH]:pipe)", still_spec); return 1; }
        if ((g_still.w & 1) || (g_still.h & 1) || g_still.w < 2) { LOG("bad --still size"); return 1; }
    }
    signal(SIGPIPE, SIG_IGN);
    signal(SIGALRM, on_alarm);
    if (find_links(want) == 0) LOG("media links: %d of %d capture links of %s's CSI2 receiver set disabled", release_links(), g_nrel, want);

    int ret = camera_hal_init();
    if (ret) { LOG("camera_hal_init: %d", ret); return 1; }
    int n = get_number_of_cameras();
    for (int i = 0; i < n; i++) {
        camera_info_t info = {};
        if (get_camera_info(i, info) == 0 && g_id < 0 && info.name && strstr(info.name, want)) {
            g_id = i;
            if (info.capability) {
                camera_coordinate_system_t act = {0, 0, 0, 0};
                if (info.capability->getSensorActiveArraySize(act) == 0 && act.right > act.left) g_active = act;
                info.capability->getLensMinFocusDistance(g_min_focus);
                info.capability->getSupportedSensorExposureTimeRange(g_exp_range);
                camera_range_t r;
                if (info.capability->getSupportedSensorSensitivityRange(r) == 0 && r.max > r.min) g_iso_range = r;
            }
        }
    }
    if (g_id < 0) { LOG("no camera named *%s*", want); camera_hal_deinit(); return 2; }
    if (g_af_continuous && g_min_focus <= 0) g_min_focus = 7.0f;
    if (g_exp_range.max <= g_exp_range.min) g_exp_range = {100, 66666};

    // Which layouts the HAL takes (open + configure + close each; no streaming).
    std::vector<Size> ok;
    for (const Size& p : g_previews) {
        Session s;
        s.preview = p;
        if (layout_ok(s)) ok.push_back(p);
        else LOG("layout %dx%d refused by the HAL; not used", p.w, p.h);
    }
    if (ok.empty()) { LOG("the HAL takes none of the preview layouts"); return 1; }
    g_previews = ok;
    if (g_still_kind != STILL_NONE) {
        Session s;
        s.preview = g_previews[0];
        s.still = true;
        if (g_still_kind == STILL_VIDEO) {
            for (const Size& p : g_previews)
                if (fabs(aspect(p) - aspect(g_still)) < 0.01) s.preview = p;
        }
        g_still_ok = layout_ok(s);
        LOG("still layout %dx%d (%s) with %dx%d: %s", g_still.w, g_still.h, g_still_kind == STILL_PIPE ? "still pipe" : "video output",
            s.preview.w, s.preview.h, g_still_ok ? "configures" : "REFUSED by the HAL; stills come from the preview");
    }

    Channel c;
    if (channel_open(c, chan)) return 1;
    char enh[128] = "", sizes[96] = "";
    if (g_enhance) snprintf(enh, sizeof(enh), ", contrast %+d, saturation %+d", g_contrast, g_saturation);
    if (g_ll_extra) snprintf(enh + strlen(enh), sizeof(enh) - strlen(enh), ", low light up to %+d more (ISO %d-%d)",
                             g_ll_extra, g_ll_lo, g_ll_hi);
    for (const Size& p : g_previews)
        snprintf(sizes + strlen(sizes), sizeof(sizes) - strlen(sizes), "%s%dx%d", sizes[0] ? "," : "", p.w, p.h);
    LOG("listening on @%s%s: camera %d (%s), preview %s, still %s, rotation %d, idle stop %d s, settle %d%s%s, active %dx%d",
        IPU6_CHANNEL_PREFIX, chan, g_id, want, sizes, g_still_ok ? still_spec : "none", g_rotate, idle_s, g_settle,
        g_af_continuous ? ", AF continuous" : "", enh, g_active.right - g_active.left, g_active.bottom - g_active.top);
    printf("bridge active: Intel IPU6 HAL, %s %dx%d NV12 via the frame channel @%s%s (channel v1/v2; "
           "camera opens when a client connects)\n", want, g_previews[0].w, g_previews[0].h, IPU6_CHANNEL_PREFIX, chan);

    bool streaming = false;
    Session cur;
    double idle_since = 0, t_report = 0;
    long frames = 0, frames_report = 0, sent = 0, held = 0;
    int af_state_log = -1, af_logs = 0;
    float focus = -1;
    AfMachine afm;
    bool settled = false;
    for (;;) {
        if (!streaming) {
            if (!channel_readers(c, 1000)) continue;
            cur = c.want;
            if (camera_start(cur)) {
                channel_drop(c, "dropped (camera did not start)");
                sleep(2);
                continue;
            }
            streaming = true;
            idle_since = 0;
            frames = frames_report = sent = held = 0;
            t_report = now_s();
            af_state_log = -1;
            af_logs = 0;
            afm = AfMachine();
            settled = g_settle <= 0;
        }
        camera_buffer_t* b = NULL;
        alarm(5);
        ret = camera_stream_dqbuf(g_id, g_streams[0].id, &b);
        alarm(0);
        if (ret || !b) { LOG("dqbuf: %d", ret); camera_end(); return 3; }
        camera_buffer_t* main_b = NULL;  // video-pipe still output of the same request
        if (cur.still && g_still_kind == STILL_VIDEO) {
            alarm(5);
            ret = camera_stream_dqbuf(g_id, g_streams[1].id, &main_b);
            alarm(0);
            if (ret || !main_b) { LOG("dqbuf (still output): %d", ret); camera_end(); return 3; }
            if (main_b->sequence != b->sequence && frames < 3) LOG("still output seq %ld vs preview %ld", (long)main_b->sequence, (long)b->sequence);
        }
        frames++;
        const int pstride = b->s.stride > 0 ? b->s.stride : cur.preview.w;
        bool have_client = channel_readers(c, 0);
        if (have_client && c.want != cur) {
            // A new client wants another layout: restart the camera for it.
            camera_end();
            streaming = false;
            LOG("restarting for the new client's layout after %ld frames", frames);
            continue;
        }
        if (have_client) {
            idle_since = 0;
            ipu6_channel_frame2 f = {};
            f.base.timestamp_ns = (int64_t)b->timestamp;
            f.base.frame_duration_us = 33333;
            f.base.analogue_gain = 1.0f;
            f.base.digital_gain = 1.0f;
            f.base.wb_gain_r = f.base.wb_gain_b = 1.0f;
            Parameters p;
            bool converged = true;
            camera_af_state_t st = AF_STATE_IDLE;
            if (camera_get_parameters(g_id, p, b->sequence) == 0) {
                int64_t exp = 0;
                int iso = 0;
                float fps = 0;
                camera_ae_state_t ae;
                camera_awb_state_t awb;
                camera_color_gains_t cg;
                bool moving = false;
                if (p.getExposureTime(exp) == 0 && exp > 0) f.base.exposure_us = (int32_t)exp;
                if (p.getSensitivityIso(iso) == 0 && iso > 0) f.iso = iso, f.base.analogue_gain = iso / 100.0f;
                if (g_ll_extra && iso > 0 && lowlight_update(iso, frames)) g_ctl.dirty = true;
                if (p.getFrameRate(fps) == 0 && fps > 1) f.base.frame_duration_us = (int32_t)(1e6f / fps);
                if (p.getAeState(ae) == 0) converged = ae == AE_STATE_CONVERGED;
                if (converged) f.flags |= IPU6_CHANNEL_FRAME_AE_CONVERGED;
                if (p.getAwbState(awb) == 0 && awb == AWB_STATE_CONVERGED) f.flags |= IPU6_CHANNEL_FRAME_AWB_CONVERGED;
                if (p.getColorGains(cg) == 0) {
                    float g = (cg.color_gains_rggb[1] + cg.color_gains_rggb[2]) / 2;
                    if (g > 0) f.base.wb_gain_r = cg.color_gains_rggb[0] / g, f.base.wb_gain_b = cg.color_gains_rggb[3] / g;
                }
                if (p.getLensState(moving) == 0 && moving) f.flags |= IPU6_CHANNEL_FRAME_LENS_MOVING;
                if (g_af_continuous && p.getAfState(st) == 0) {
                    p.getFocusDistance(focus);
                    f.focus_distance = focus;
                    if ((int)st != af_state_log && af_logs < 50) {
                        static const char* names[] = {"idle", "local search", "extended search", "success", "fail"};
                        LOG("AF %s, focus distance %.2f (frame %ld)", (unsigned)st < 5 ? names[st] : "?", focus, frames);
                        af_logs++;
                    }
                    af_state_log = (int)st;
                }
            }
            uint8_t af_mode = g_ctl.af_mode != 255 ? g_ctl.af_mode : (g_af_continuous ? 3 : 0);
            f.af_mode = af_mode;
            f.af_state = afm.update(af_mode, st, frames);
            f.ae_state = android_ae_state(converged);
            f.awb_state = g_ctl.awb_lock ? 3 : (f.flags & IPU6_CHANNEL_FRAME_AWB_CONVERGED) ? 2 : 1;
            f.af_trigger_id = g_ctl.af_trigger_id;
            char stats[96];
            if (frames == 1 || (frames == 60 && settled)) {
                picture_stats((const unsigned char*)b->addr, cur.preview.w, cur.preview.h, pstride, stats, sizeof(stats));
                LOG("frame %ld: %s, exposure %d us, ISO %d%s", frames, stats, f.base.exposure_us, f.iso,
                    converged ? ", AE converged" : "");
            }
            // Hold the first frames back until AE has converged (at most g_settle).
            if (!settled && (converged || frames > g_settle)) {
                settled = true;
                picture_stats((const unsigned char*)b->addr, cur.preview.w, cur.preview.h, pstride, stats, sizeof(stats));
                LOG("first frame sent: frame %ld (%ld held back, AE %s): %s", frames, held,
                    converged ? "converged" : "not converged yet", stats);
            }
            if (settled) {
                channel_send(c, cur, (const unsigned char*)b->addr, pstride, f);
                sent++;
            } else {
                held++;
            }
            // Stills: the video output is the latest frame; the pipe captures with the next request.
            if (!g_still_cookies.empty() && cur.v2) {
                if (!cur.still) {
                    for (uint32_t k : g_still_cookies) channel_send_still(c, nullptr, 0, f, k);
                    g_still_cookies.clear();
                } else if (g_still_kind == STILL_VIDEO && settled) {
                    int ss = main_b->s.stride > 0 ? main_b->s.stride : g_still.w;
                    for (uint32_t k : g_still_cookies) channel_send_still(c, (const unsigned char*)main_b->addr, ss, f, k);
                    LOG("still %dx%d delivered (frame %ld, %zu request(s))", g_still.w, g_still.h, frames, g_still_cookies.size());
                    g_still_cookies.clear();
                }
            }
            if (g_ctl.dirty) {
                bool trig = g_ctl.af_trigger != 0;
                if (g_ctl.af_trigger == 1) afm.trigger_frame = frames, afm.state = 0;
                if (g_ctl.af_trigger == 2) afm.trigger_frame = -1, afm.state = 0;
                apply_controls();
                g_ctl.af_trigger = 0;
                g_ctl.dirty = trig;  // the next frame sends AF_TRIGGER_IDLE (the HAL acts on a change)
            }
            if (frames % 900 == 0 || now_s() - t_report >= 30) {
                double dt = now_s() - t_report;
                picture_stats((const unsigned char*)b->addr, cur.preview.w, cur.preview.h, pstride, stats, sizeof(stats));
                LOG("%ld frames, %.1f fps, %s, exposure %d us, ISO %d, %d us/frame, WB R %.2f B %.2f, seq %lld%s", frames,
                    (frames - frames_report) / dt, stats, f.base.exposure_us, f.iso, f.base.frame_duration_us,
                    f.base.wb_gain_r, f.base.wb_gain_b, (long long)b->sequence,
                    g_af_continuous ? (focus >= 0 ? ", focus distance logged above" : ", no AF result yet") : "");
                t_report = now_s();
                frames_report = frames;
            }
        } else if (idle_s > 0) {
            if (!idle_since) idle_since = now_s();
            if (now_s() - idle_since >= idle_s) {
                camera_end();
                streaming = false;
                LOG("idle stop after %ld frames, %ld sent (no client for %d s)", frames, sent, idle_s);
                continue;
            }
        }
        // Still pipe: this request carries the still buffers when a still is wanted.
        camera_buffer_t* sb = NULL;
        camera_buffer_t* tb = NULL;
        bool pipe_still = cur.still && g_still_kind == STILL_PIPE && !g_still_cookies.empty() && settled;
        if (pipe_still) {
            sb = &g_b[1].b[0];
            if (g_thumb.w) tb = &g_b[2].b[0];
        }
        ret = qbuf_request(b, main_b, nullptr);
        if (ret) { LOG("re-qbuf: %d", ret); camera_end(); return 3; }
        if (pipe_still) {
            double t0 = now_s();
            camera_buffer_t* v[2] = {sb, tb};
            for (camera_buffer_t* x : v) if (x) x->sequence = -1, x->timestamp = 0;
            ret = camera_stream_qbuf(g_id, v, tb ? 2 : 1);
            camera_buffer_t* got = NULL;
            if (!ret) {
                alarm(5);
                ret = camera_stream_dqbuf(g_id, g_streams[1].id, &got);
                if (!ret && tb) {
                    camera_buffer_t* tgot = NULL;
                    ret = camera_stream_dqbuf(g_id, g_streams[2].id, &tgot);
                }
                alarm(0);
            }
            ipu6_channel_frame2 f = {};
            f.base.timestamp_ns = got ? (int64_t)got->timestamp : 0;
            Parameters p;
            int64_t exp = 0;
            int iso = 0;
            if (got && camera_get_parameters(g_id, p, got->sequence) == 0) {
                if (p.getExposureTime(exp) == 0) f.base.exposure_us = (int32_t)exp;
                if (p.getSensitivityIso(iso) == 0) f.iso = iso, f.base.analogue_gain = iso / 100.0f;
            }
            if (ret || !got) {
                LOG("still pipe capture failed (%d); answering from the preview", ret);
                for (uint32_t k : g_still_cookies) channel_send_still(c, nullptr, 0, f, k);
            } else {
                int ss = got->s.stride > 0 ? got->s.stride : g_still.w;
                for (uint32_t k : g_still_cookies) channel_send_still(c, (const unsigned char*)got->addr, ss, f, k);
                LOG("still %dx%d delivered (still pipe, %.2f s, %zu request(s))", g_still.w, g_still.h, now_s() - t0,
                    g_still_cookies.size());
            }
            g_still_cookies.clear();
            for (int k = 1; k < g_nstreams; k++) reset_buf(g_b[k].b[0], g_b[k].mem[0], g_streams[k], g_b[k].size);
        }
    }
}
