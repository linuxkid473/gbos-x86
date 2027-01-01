// SPDX-License-Identifier: Apache-2.0
// On-demand Intel IPU7 (libcamhal) -> v4l2loopback (1920x1080 YUYV) camera feeder for gbOS86.
// - Isolates every camera session in a forked child process (clean libcamhal state + kernel FD close).
// - Cycles Intel CVS (INTC10DE:00) release on close / acquire on open so the Lattice NX33 MIPI CSI-2
//   mux resets cleanly between sessions and hardware privacy LED is guaranteed OFF while idle.
// - Primes v4l2loopback with studio-black YUYV (never 0x00 bright green) and monitors live frame
//   luminance (Y_min/Y_max/Y_avg) to guard against stuck all-white / all-black / stalled streams.
#include <atomic>
#include <dirent.h>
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
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "ICamera.h"
#include "Parameters.h"

using namespace icamera;

#define V4L2LOOPBACK_CID_BASE      (V4L2_CID_USER_BASE | 0xf000)
#define CID_READERS                (V4L2LOOPBACK_CID_BASE + 4)
#define V4L2LOOPBACK_EVENT_BASE    (V4L2_EVENT_PRIVATE_START)
#define V4L2LOOPBACK_EVENT_OFFSET  0x08E00000
#define V4L2_EVENT_PRI_CLIENT_USAGE \
    (V4L2LOOPBACK_EVENT_BASE + V4L2LOOPBACK_EVENT_OFFSET + 1)

static volatile sig_atomic_t g_stop = 0;
static volatile pid_t g_child_pid = -1;

static void on_sig(int) {
    g_stop = 1;
    pid_t pid = g_child_pid;
    if (pid > 0) {
        kill(pid, SIGTERM);
    }
}

static std::atomic<int> g_session_phase(0); /* 0=idle, 1=starting/stopping, 2=streaming */
static std::atomic<long long> g_last_progress_ms(0);

static long long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL;
}

static void *child_watchdog_thread(void *) {
    while (!g_stop) {
        usleep(300000);
        int phase = g_session_phase.load();
        if (phase > 0) {
            long long limit_ms = (phase == 1) ? 7000LL : 2500LL;
            long long elapsed = now_ms() - g_last_progress_ms.load();
            if (elapsed > limit_ms) {
                fprintf(stderr,
                        "ipu7_v4l2_feeder[child]: stalled in phase %d (%lld ms > %lld ms), exiting\n",
                        phase, elapsed, limit_ms);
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
    if (ioctl(fd, VIDIOC_G_CTRL, &ctrl) < 0) return 1;
    return ctrl.value;
}

static void write_black_frame(int out_fd, int w, int h) {
    size_t sz = (size_t)w * (size_t)h * 2;
    uint8_t *blk = (uint8_t *)malloc(sz);
    if (!blk) return;
    /* Studio black in YUYV: Y=16 (0x10), U=128 (0x80), V=128 (0x80).
     * Avoids v4l2loopback's 0x00 buffer which decodes to bright green RGB(0,135,0).
     */
    for (size_t i = 0; i < sz; i += 2) {
        blk[i] = 0x10;
        blk[i + 1] = 0x80;
    }
    ssize_t wr = write(out_fd, blk, sz);
    (void)wr;
    free(blk);
}

static bool set_cvs_cmd(const char *cmd) {
    static const char * const paths[] = {
        "/sys/bus/i2c/devices/i2c-INTC10DE:00/cmd",
        "/sys/bus/platform/devices/INTC10DE:00/cmd",
    };
    size_t len = strlen(cmd);
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        int fd = open(paths[i], O_WRONLY);
        if (fd >= 0) {
            ssize_t wr = write(fd, cmd, len);
            close(fd);
            return wr == (ssize_t)len;
        }
    }
    return false;
}

struct FrameStats {
    uint8_t y_min;
    uint8_t y_max;
    uint8_t y_avg;
};

static FrameStats inspect_nv12_luma(const uint8_t *nv12, int w, int h, int stride) {
    uint8_t ymin = 255, ymax = 0;
    unsigned long ysum = 0, cnt = 0;
    int step_y = (h >= 32) ? (h / 16) : 1;
    int step_x = (w >= 32) ? (w / 16) : 1;
    for (int r = step_y / 2; r < h; r += step_y) {
        const uint8_t *row = nv12 + (size_t)r * stride;
        for (int c = step_x / 2; c < w; c += step_x) {
            uint8_t y = row[c];
            if (y < ymin) ymin = y;
            if (y > ymax) ymax = y;
            ysum += y;
            cnt++;
        }
    }
    FrameStats st = { ymin, ymax, (uint8_t)(cnt ? (ysum / cnt) : 0) };
    return st;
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

static int run_child_session(int cam_id, int out_fd, int w, int h, bool flip180, bool always_on) {
    pthread_t wd_tid;
    g_last_progress_ms.store(now_ms());
    g_session_phase.store(1);
    if (pthread_create(&wd_tid, nullptr, child_watchdog_thread, nullptr) == 0) {
        pthread_detach(wd_tid);
    }

    int r = camera_hal_init();
    if (r != 0) {
        fprintf(stderr, "ipu7_v4l2_feeder: camera_hal_init failed: %d\n", r);
        return 2;
    }

    int n = get_number_of_cameras();
    if (cam_id < 0 || cam_id >= n) {
        fprintf(stderr, "ipu7_v4l2_feeder: camera %d unavailable (found %d)\n", cam_id, n);
        camera_hal_deinit();
        return 2;
    }

    r = camera_device_open(cam_id);
    if (r != 0) {
        fprintf(stderr, "ipu7_v4l2_feeder: camera_device_open(%d) failed: %d\n", cam_id, r);
        camera_hal_deinit();
        return 2;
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
        camera_hal_deinit();
        return 2;
    }

    const int NBUF = 4;
    int stride = st.stride >= w ? st.stride : w;
    int buf_size = st.size > 0 ? st.size : (stride * h * 3 / 2);
    camera_buffer_t bufs[NBUF];
    void *mems[NBUF];
    memset(bufs, 0, sizeof(bufs));
    memset(mems, 0, sizeof(mems));
    for (int i = 0; i < NBUF; i++) {
        if (posix_memalign(&mems[i], 4096, (size_t)buf_size) != 0) {
            for (int j = 0; j < i; j++) free(mems[j]);
            camera_device_close(cam_id);
            camera_hal_deinit();
            return 2;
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
        camera_hal_deinit();
        for (int i = 0; i < NBUF; i++) free(mems[i]);
        return 2;
    }

    uint8_t *yuyv = (uint8_t *)malloc((size_t)w * h * 2);
    if (!yuyv) {
        camera_device_stop(cam_id);
        camera_device_close(cam_id);
        camera_hal_deinit();
        for (int i = 0; i < NBUF; i++) free(mems[i]);
        return 2;
    }

    fprintf(stderr, "ipu7_v4l2_feeder: session started %dx%d (stride=%d, buf=%d, flip180=%d)\n",
            w, h, stride, buf_size, flip180);
    fflush(stderr);

    g_last_progress_ms.store(now_ms());
    g_session_phase.store(2);

    unsigned long raw_frames = 0;
    unsigned long delivered = 0;
    int idle_frames = 0;
    int bad_flat_frames = 0;
    int exit_rc = 0;

    while (!g_stop) {
        if (!always_on && get_readers(out_fd) <= 0) {
            if (++idle_frames >= 25) { /* ~0.83 s at 30 fps with no reader -> close camera & LED off */
                fprintf(stderr, "ipu7_v4l2_feeder: no readers, stopping camera (delivered %lu frames)\n",
                        delivered);
                fflush(stderr);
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
        g_last_progress_ms.store(now_ms());
        raw_frames++;

        const uint8_t *nv12 = (const uint8_t *)out_buf->addr;
        FrameStats fst = inspect_nv12_luma(nv12, w, h, stride);
        bool is_flat_white = (fst.y_min >= 248);
        bool is_flat_zero  = (fst.y_max <= 2);

        /* Drop up to first 3 startup frames if 3A hasn't converged (avoids initial white flash) */
        if (raw_frames <= 3 && (is_flat_white || is_flat_zero)) {
            out_buf->sequence = -1;
            out_buf->timestamp = 0;
            camera_stream_qbuf(cam_id, &out_buf, 1);
            continue;
        }

        if (is_flat_white || is_flat_zero) {
            if (++bad_flat_frames >= 60) {
                fprintf(stderr,
                        "ipu7_v4l2_feeder: 60 consecutive flat frames (Y=%u..%u avg=%u), resetting sensor\n",
                        fst.y_min, fst.y_max, fst.y_avg);
                fflush(stderr);
                exit_rc = 2;
                out_buf->sequence = -1;
                out_buf->timestamp = 0;
                camera_stream_qbuf(cam_id, &out_buf, 1);
                break;
            }
        } else {
            bad_flat_frames = 0;
        }

        nv12_to_yuyv(nv12, yuyv, w, h, stride, flip180);
        ssize_t wr = write(out_fd, yuyv, (size_t)w * h * 2);
        (void)wr;
        delivered++;
        if (delivered == 1 || delivered == 15 || delivered % 150 == 0) {
            fprintf(stderr, "ipu7_v4l2_feeder: delivered %lu frames (Y=%u..%u avg=%u)\n",
                    delivered, fst.y_min, fst.y_max, fst.y_avg);
            fflush(stderr);
        }
        out_buf->sequence = -1;
        out_buf->timestamp = 0;
        camera_stream_qbuf(cam_id, &out_buf, 1);
    }

    g_last_progress_ms.store(now_ms());
    g_session_phase.store(1);

    free(yuyv);
    camera_device_stop(cam_id);
    camera_device_close(cam_id);
    camera_hal_deinit();
    g_session_phase.store(0);
    for (int i = 0; i < NBUF; i++) free(mems[i]);
    if (exit_rc != 0) return exit_rc;
    return (delivered > 0 || !always_on) ? 0 : 2;
}

static int probe_cameras(int cam_id, bool probe_only) {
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
    fflush(stderr);
    camera_hal_deinit();
    if (probe_only) return n > 0 ? 0 : 2;
    return (cam_id >= 0 && cam_id < n) ? 0 : 2;
}

int main(int argc, char **argv) {
    const char *out_dev = "/dev/video42";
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

    if (probe_only) {
        set_cvs_cmd("acquire\n");
        int prc = probe_cameras(cam_id, true);
        set_cvs_cmd("release\n");
        return prc;
    }

    /* Probe in an isolated child so parent stays free of libcamhal singletons */
    set_cvs_cmd("acquire\n");
    usleep(30000);
    pid_t probe_pid = fork();
    if (probe_pid == 0) {
        _exit(probe_cameras(cam_id, false));
    } else if (probe_pid > 0) {
        int pstatus = 0;
        waitpid(probe_pid, &pstatus, 0);
        if (!WIFEXITED(pstatus) || WEXITSTATUS(pstatus) != 0) {
            set_cvs_cmd("release\n");
            return 2;
        }
    }
    /* Release CVS while idle so Lattice MIPI mux stays reset and privacy LED stays hard OFF */
    if (!always_on) {
        set_cvs_cmd("release\n");
    }

    int out_fd = open(out_dev, O_RDWR);
    if (out_fd < 0) {
        fprintf(stderr, "ipu7_v4l2_feeder: open %s failed: %s\n", out_dev, strerror(errno));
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
        int saved_err = errno;
        struct v4l2_format cur = {};
        cur.type = V4L2_BUF_TYPE_VIDEO_OUTPUT;
        if (saved_err == EBUSY && ioctl(out_fd, VIDIOC_G_FMT, &cur) == 0 &&
            cur.fmt.pix.width == (uint32_t)w && cur.fmt.pix.height == (uint32_t)h &&
            cur.fmt.pix.pixelformat == V4L2_PIX_FMT_YUYV) {
            fprintf(stderr, "ipu7_v4l2_feeder: %s already configured %dx%d YUYV (EBUSY tolerated)\n",
                    out_dev, w, h);
        } else {
            fprintf(stderr, "ipu7_v4l2_feeder: VIDIOC_S_FMT %s failed: %s\n",
                    out_dev, strerror(saved_err));
            close(out_fd);
            return 1;
        }
    }

    write_black_frame(out_fd, w, h);

    bool has_ev = subscribe_client_usage(out_fd);
    fprintf(stderr, "ipu7_v4l2_feeder: ready on %s (%dx%d YUYV, fork+cvs-reset=1, event_wait=%d, readers=%d)\n",
            out_dev, w, h, has_ev, get_readers(out_fd));
    fflush(stderr);

    int consecutive_failures = 0;
    while (!g_stop) {
        if (always_on || get_readers(out_fd) > 0) {
            /* Acquire Lattice CVS ownership (req: 1 -> 0) and give ov02c10 40 ms to stabilize */
            set_cvs_cmd("acquire\n");
            usleep(40000);

            long long t0 = now_ms();
            pid_t pid = fork();
            if (pid == 0) {
                g_child_pid = -1;
                signal(SIGINT, on_sig);
                signal(SIGTERM, on_sig);
                int rc = run_child_session(cam_id, out_fd, w, h, flip180, always_on);
                _exit(rc);
            } else if (pid < 0) {
                fprintf(stderr, "ipu7_v4l2_feeder: fork failed: %s\n", strerror(errno));
                set_cvs_cmd("release\n");
                usleep(500000);
                continue;
            }

            g_child_pid = pid;
            int status = 0;
            while (waitpid(pid, &status, 0) < 0) {
                if (errno == EINTR) {
                    if (g_stop) kill(pid, SIGTERM);
                    continue;
                }
                break;
            }
            g_child_pid = -1;

            /* Always release CVS after child closes all V4L2 FDs so Lattice MIPI mux resets
             * cleanly for the next session and the webcam privacy LED is guaranteed OFF.
             */
            set_cvs_cmd("release\n");
            write_black_frame(out_fd, w, h);
            if (has_ev) drain_events(out_fd);

            int child_rc = WIFEXITED(status) ? WEXITSTATUS(status) : 2;
            if (child_rc == 0) {
                consecutive_failures = 0;
                if (!always_on) usleep(150000);
            } else {
                /* Drop any 3A cache written by an aborted/flat session so it cannot poison exposure */
                if (DIR *cd = opendir("/run/camera")) {
                    struct dirent *de;
                    while ((de = readdir(cd)) != NULL) {
                        size_t nl = strlen(de->d_name);
                        if (nl > 11 && !strcmp(de->d_name + nl - 11, "_VIDEO.aiqd")) {
                            char ap[256];
                            snprintf(ap, sizeof(ap), "/run/camera/%s", de->d_name);
                            unlink(ap);
                        }
                    }
                    closedir(cd);
                }
                consecutive_failures++;
                fprintf(stderr, "ipu7_v4l2_feeder: child session failed (rc=%d, fail=%d, dur=%lld ms)\n",
                        child_rc, consecutive_failures, now_ms() - t0);
                fflush(stderr);
                if (consecutive_failures >= 2) {
                    close(out_fd);
                    return 2;
                }
                usleep(250000);
            }
        } else if (has_ev) {
            struct pollfd pfd = {};
            pfd.fd = out_fd;
            pfd.events = POLLPRI;
            int pr = poll(&pfd, 1, -1); /* 0 wakeups/sec while idle */
            if (pr > 0) drain_events(out_fd);
        } else {
            usleep(100000);
        }
    }

    set_cvs_cmd("release\n");
    write_black_frame(out_fd, w, h);
    close(out_fd);
    return 0;
}
