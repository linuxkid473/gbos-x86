// SPDX-License-Identifier: Apache-2.0
// On-demand Intel IPU7 (libcamhal) -> v4l2loopback (1920x1080 YUYV) camera feeder for gbOS86.
#include <atomic>
#include <errno.h>
#include <fcntl.h>
#include <linux/videodev2.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#include "ICamera.h"
#include "Parameters.h"

using namespace icamera;

#define V4L2LOOPBACK_CID_BASE (V4L2_CID_USER_BASE | 0xf000)
#define CID_READERS           (V4L2LOOPBACK_CID_BASE + 4)
#define V4L2LOOPBACK_EVENT_BASE   (V4L2_EVENT_PRIVATE_START)
#define V4L2LOOPBACK_EVENT_OFFSET 0x08E00000
#define V4L2_EVENT_PRI_CLIENT_USAGE \
    (V4L2LOOPBACK_EVENT_BASE + V4L2LOOPBACK_EVENT_OFFSET + 1)

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int) { g_stop = 1; }

static std::atomic<int> g_session_active(0);
static std::atomic<long long> g_last_frame_ms(0);

static long long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL;
}

static void *watchdog_thread(void *) {
    while (!g_stop) {
        sleep(1);
        if (g_session_active.load()) {
            long long stalled = now_ms() - g_last_frame_ms.load();
            if (stalled > 5000) {
                fprintf(stderr, "ipu7_v4l2_feeder: camera stalled (%lld ms without frames), exiting to reset sensor\n", stalled);
                fflush(stderr);
                _exit(2);
            }
        }
    }
    return nullptr;
}

static bool subscribe_client_usage(int fd) {
    struct v4l2_event_subscription sub = {};
    sub.type = V4L2_EVENT_PRI_CLIENT_USAGE;
    return ioctl(fd, VIDIOC_SUBSCRIBE_EVENT, &sub) == 0;
}

static void drain_events(int fd) {
    struct pollfd pfd = {};
    pfd.fd = fd;
    pfd.events = POLLPRI;
    while (poll(&pfd, 1, 0) > 0 && (pfd.revents & POLLPRI)) {
        struct v4l2_event ev = {};
        if (ioctl(fd, VIDIOC_DQEVENT, &ev) < 0) break;
    }
}

static int get_readers(int fd) {
    struct v4l2_control ctrl = {};
    ctrl.id = CID_READERS;
    if (ioctl(fd, VIDIOC_G_CTRL, &ctrl) < 0) return 1; /* fallback: assume active */
    return ctrl.value;
}

static void nv12_to_yuyv(const uint8_t *nv12, uint8_t *yuyv, int w, int h, int stride, bool flip180) {
    const uint8_t *y_plane = nv12;
    const uint8_t *uv_plane = nv12 + (size_t)stride * h;
    for (int row = 0; row < h; row++) {
        int srow = flip180 ? (h - 1 - row) : row;
        const uint8_t *y_src = y_plane + (size_t)srow * stride;
        const uint8_t *uv_src = uv_plane + (size_t)(srow / 2) * stride;
        uint8_t *dst = yuyv + (size_t)row * w * 2;
        if (!flip180) {
            for (int x = 0; x < w; x += 2) {
                dst[0] = y_src[x];
                dst[1] = uv_src[x];
                dst[2] = y_src[x + 1];
                dst[3] = uv_src[x + 1];
                dst += 4;
            }
        } else {
            for (int x = 0; x < w; x += 2) {
                int sx0 = w - 1 - x;
                int sx1 = w - 2 - x;
                int suv = (sx1 & ~1);
                dst[0] = y_src[sx0];
                dst[1] = uv_src[suv];
                dst[2] = y_src[sx1];
                dst[3] = uv_src[suv + 1];
                dst += 4;
            }
        }
    }
}

static int run_session(int cam_id, int out_fd, int w, int h, bool flip180) {
    int r = camera_device_open(cam_id);
    if (r != 0) {
        fprintf(stderr, "ipu7_v4l2_feeder: camera_device_open(%d) failed: %d\n", cam_id, r);
        return -1;
    }

    stream_t st = {};
    st.format = V4L2_PIX_FMT_NV12;
    st.width = w;
    st.height = h;
    st.memType = V4L2_MEMORY_USERPTR;
    st.streamType = CAMERA_STREAM_OUTPUT;
    st.usage = CAMERA_STREAM_PREVIEW;

    stream_config_t cfg = {};
    cfg.num_streams = 1;
    cfg.streams = &st;
    cfg.operation_mode = CAMERA_STREAM_CONFIGURATION_MODE_AUTO;

    r = camera_device_config_streams(cam_id, &cfg);
    if (r != 0) {
        fprintf(stderr, "ipu7_v4l2_feeder: config_streams(%dx%d NV12) failed: %d\n", w, h, r);
        camera_device_close(cam_id);
        return -1;
    }

    const int NBUF = 4;
    int stride = st.stride >= w ? st.stride : w;
    int buf_size = st.size > 0 ? st.size : (stride * h * 3 / 2);
    camera_buffer_t bufs[NBUF];
    void *mems[NBUF];
    memset(bufs, 0, sizeof(bufs));
    for (int i = 0; i < NBUF; i++) {
        if (posix_memalign(&mems[i], 4096, (size_t)buf_size) != 0) {
            camera_device_close(cam_id);
            return -1;
        }
        memset(mems[i], 0, (size_t)buf_size);
        bufs[i].s = st;
        bufs[i].s.size = buf_size;
        bufs[i].addr = mems[i];
        bufs[i].sequence = -1;
        bufs[i].timestamp = 0;
        camera_buffer_t *pb = &bufs[i];
        camera_stream_qbuf(cam_id, &pb, 1);
    }

    r = camera_device_start(cam_id);
    if (r != 0) {
        fprintf(stderr, "ipu7_v4l2_feeder: camera_device_start failed: %d\n", r);
        camera_device_close(cam_id);
        for (int i = 0; i < NBUF; i++) free(mems[i]);
        return -1;
    }

    uint8_t *yuyv = (uint8_t *)malloc((size_t)w * h * 2);
    fprintf(stderr, "ipu7_v4l2_feeder: session started %dx%d (stride=%d, buf=%d, flip180=%d)\n",
            w, h, stride, buf_size, flip180);

    g_last_frame_ms.store(now_ms());
    g_session_active.store(1);

    unsigned long frames = 0;
    int idle_frames = 0;
    while (!g_stop) {
        if (get_readers(out_fd) <= 0) {
            if (++idle_frames >= 45) { /* ~1.5s at 30fps with no reader -> close camera & turn LED off */
                fprintf(stderr, "ipu7_v4l2_feeder: no readers, stopping camera (delivered %lu frames)\n", frames);
                break;
            }
        } else {
            idle_frames = 0;
        }

        camera_buffer_t *out_buf = nullptr;
        r = camera_stream_dqbuf(cam_id, st.id, &out_buf, nullptr);
        if (r != 0 || !out_buf) {
            if (g_stop) break;
            fprintf(stderr, "ipu7_v4l2_feeder: dqbuf failed: %d\n", r);
            usleep(10000);
            continue;
        }
        g_last_frame_ms.store(now_ms());
        nv12_to_yuyv((const uint8_t *)out_buf->addr, yuyv, w, h, stride, flip180);
        ssize_t wr = write(out_fd, yuyv, (size_t)w * h * 2);
        (void)wr;
        if (++frames == 1 || frames % 300 == 0) {
            fprintf(stderr, "ipu7_v4l2_feeder: delivered %lu frames\n", frames);
        }
        out_buf->sequence = -1;
        out_buf->timestamp = 0;
        camera_stream_qbuf(cam_id, &out_buf, 1);
    }

    g_session_active.store(0);
    free(yuyv);
    camera_device_stop(cam_id);
    camera_device_close(cam_id);
    for (int i = 0; i < NBUF; i++) free(mems[i]);
    return 0;
}

int main(int argc, char **argv) {
    const char *out_dev = "/dev/video32";
    int cam_id = 0, w = 1920, h = 1080;
    bool probe_only = false, flip180 = false, always_on = false;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--probe")) probe_only = true;
        else if (!strcmp(argv[i], "--flip180")) flip180 = true;
        else if (!strcmp(argv[i], "--no-flip")) flip180 = false;
        else if (!strcmp(argv[i], "--always-on")) always_on = true;
        else if (!strcmp(argv[i], "--out") && i + 1 < argc) out_dev = argv[++i];
        else if (!strcmp(argv[i], "--camera") && i + 1 < argc) cam_id = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--width") && i + 1 < argc) w = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--height") && i + 1 < argc) h = atoi(argv[++i]);
    }

    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);

    int r = camera_hal_init();
    if (r != 0) {
        fprintf(stderr, "ipu7_v4l2_feeder: camera_hal_init failed: %d\n", r);
        return 1;
    }

    int n = get_number_of_cameras();
    fprintf(stderr, "ipu7_v4l2_feeder: cameras found: %d\n", n);
    for (int i = 0; i < n; i++) {
        camera_info_t info = {};
        if (get_camera_info(i, info) == 0) {
            fprintf(stderr, "  camera %d: name=%s facing=%d orientation=%d\n",
                    i, info.name ? info.name : "(null)", info.facing, info.orientation);
        }
    }
    if (probe_only) {
        camera_hal_deinit();
        return n > 0 ? 0 : 2;
    }
    if (cam_id < 0 || cam_id >= n) {
        fprintf(stderr, "ipu7_v4l2_feeder: invalid camera id %d (found %d)\n", cam_id, n);
        camera_hal_deinit();
        return 1;
    }

    int out_fd = open(out_dev, O_RDWR);
    if (out_fd < 0) {
        fprintf(stderr, "ipu7_v4l2_feeder: open %s failed: %s\n", out_dev, strerror(errno));
        camera_hal_deinit();
        return 1;
    }
    struct v4l2_format vfmt = {};
    vfmt.type = V4L2_BUF_TYPE_VIDEO_OUTPUT;
    vfmt.fmt.pix.width = (uint32_t)w;
    vfmt.fmt.pix.height = (uint32_t)h;
    vfmt.fmt.pix.pixelformat = V4L2_PIX_FMT_YUYV;
    vfmt.fmt.pix.field = V4L2_FIELD_NONE;
    vfmt.fmt.pix.bytesperline = (uint32_t)(w * 2);
    vfmt.fmt.pix.sizeimage = (uint32_t)(w * h * 2);
    if (ioctl(out_fd, VIDIOC_S_FMT, &vfmt) < 0) {
        fprintf(stderr, "ipu7_v4l2_feeder: VIDIOC_S_FMT %s failed: %s\n", out_dev, strerror(errno));
        close(out_fd);
        camera_hal_deinit();
        return 1;
    }

    bool has_ev = subscribe_client_usage(out_fd);
    pthread_t wd_tid;
    if (pthread_create(&wd_tid, nullptr, watchdog_thread, nullptr) == 0) {
        pthread_detach(wd_tid);
    }
    fprintf(stderr, "ipu7_v4l2_feeder: ready on %s (%dx%d YUYV, on-demand=%d, event_wait=%d, readers=%d)\n",
            out_dev, w, h, !always_on, has_ev, get_readers(out_fd));

    while (!g_stop) {
        if (always_on || get_readers(out_fd) > 0) {
            run_session(cam_id, out_fd, w, h, flip180);
            if (has_ev) drain_events(out_fd);
            if (!always_on) usleep(200000);
        } else if (has_ev) {
            struct pollfd pfd = {};
            pfd.fd = out_fd;
            pfd.events = POLLPRI;
            int pr = poll(&pfd, 1, -1); /* 0 wakeups/sec while idle! */
            if (pr > 0) drain_events(out_fd);
        } else {
            usleep(100000);
        }
    }

    close(out_fd);
    camera_hal_deinit();
    return 0;
}
