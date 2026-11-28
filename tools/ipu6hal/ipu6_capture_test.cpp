// One-shot capture through Intel's IPU6 camera HAL (libcamhal, Tiger Lake), for the Latitude 7320
// front camera with the OV5678's Windows tuning (tools/ipu6hal). Runs inside the small Linux root
// on the laptop (CAMERA_CFG_PATH=/etc/camera/ipu6/). Opens the camera whose sensor name contains
// NAME (default "ov5675"), streams FRAMES frames of WxH NV12 so AE/AWB settle, writes frames
// 3, 30 and the last to OUTDIR (.nv12: Y then interleaved UV, rows of width bytes; and the whole
// buffer as .buf), and prints each step. NV12, not YUYV: Windows' graph 100004 outputs
// YUV420_8_SP, and YUYV buffers came back garbled (boot 35).
//
//   ipu6_capture_test [NAME] [W] [H] [FRAMES] [OUTDIR]     (defaults: ov5675 1920 1080 90 /out)
// Built in gbos-ipu6hal (from the repo root):
//   docker run --rm -v $PWD/build/intel/out:/out -v $PWD/tools/ipu6hal:/tool:ro gbos-ipu6hal \
//     g++ -O2 -Wall -I/out/prefix/include/libcamhal/api \
//     -I/out/prefix/include/libcamhal/utils -I/out/prefix/include/libcamhal/linux -o /out/ipu6_capture_test \
//     /tool/ipu6_capture_test.cpp -L/out/prefix/lib -lcamhal -Wl,--allow-shlib-undefined
#include <linux/videodev2.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "ICamera.h"

using namespace icamera;

static double now_s(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void save(const char* dir, const char* tag, const camera_buffer_t* b) {
    char path[512];
    snprintf(path, sizeof(path), "%s/ipu6hal-%dx%d-%s.nv12", dir, b->s.width, b->s.height, tag);
    FILE* f = fopen(path, "wb");
    if (!f) { printf("cannot write %s\n", path); return; }
    // NV12: height rows of Y, then height/2 rows of interleaved UV, each `stride` bytes apart.
    // The HAL reported stride 0 (boots 32-35): fall back to width.
    int stride = b->s.stride > 0 ? b->s.stride : b->s.width;
    for (int y = 0; y < b->s.height * 3 / 2; y++)
        fwrite((const char*)b->addr + (size_t)y * stride, 1, (size_t)b->s.width, f);
    fclose(f);
    // ...and the whole buffer as the HAL filled it, in case the layout is not plain NV12.
    snprintf(path, sizeof(path), "%s/ipu6hal-%dx%d-%s.buf", dir, b->s.width, b->s.height, tag);
    if ((f = fopen(path, "wb"))) {
        fwrite(b->addr, 1, (size_t)(b->s.size > 0 ? b->s.size : stride * b->s.height * 3 / 2), f);
        fclose(f);
    }
    printf("saved %s (format 0x%x, stride %d -> %d, size %d, seq %lld)\n", path, b->s.format,
           b->s.stride, stride, b->s.size, (long long)b->sequence);
}

int main(int argc, char** argv) {
    const char* want = argc > 1 ? argv[1] : "ov5675";
    int w = argc > 2 ? atoi(argv[2]) : 1920, h = argc > 3 ? atoi(argv[3]) : 1080;
    int frames = argc > 4 ? atoi(argv[4]) : 90;
    const char* outdir = argc > 5 ? argv[5] : "/out";
    setvbuf(stdout, NULL, _IOLBF, 0);

    double t0 = now_s();
    int ret = camera_hal_init();
    printf("camera_hal_init: %d (%.2f s)\n", ret, now_s() - t0);
    if (ret) return 1;
    int n = get_number_of_cameras(), id = -1;
    printf("cameras: %d\n", n);
    for (int i = 0; i < n; i++) {
        camera_info_t info = {};
        if (get_camera_info(i, info) == 0) {
            printf("  %d: name=%s facing=%d orientation=%d desc=%s\n", i, info.name ? info.name : "?",
                   info.facing, info.orientation, info.description ? info.description : "");
            if (id < 0 && info.name && strstr(info.name, want)) id = i;
        }
    }
    if (id < 0) { printf("no camera named *%s*\n", want); camera_hal_deinit(); return 2; }

    ret = camera_device_open(id);
    printf("camera_device_open(%d): %d\n", id, ret);
    if (ret) { camera_hal_deinit(); return 3; }

    stream_t s = {};
    s.format = V4L2_PIX_FMT_NV12;
    s.width = w;
    s.height = h;
    s.field = 0;
    s.memType = V4L2_MEMORY_USERPTR;
    s.streamType = CAMERA_STREAM_OUTPUT;
    s.usage = CAMERA_STREAM_PREVIEW;
    stream_config_t sc = {1, &s, CAMERA_STREAM_CONFIGURATION_MODE_AUTO};
    ret = camera_device_config_streams(id, &sc);
    printf("config_streams %dx%d NV12: %d (stream id %d, stride %d, size %d)\n", w, h, ret, s.id,
           s.stride, s.size);
    if (ret) { camera_device_close(id); camera_hal_deinit(); return 4; }

    int bpp = 0;
    int size = get_frame_size(id, V4L2_PIX_FMT_NV12, w, h, 0, &bpp);
    if (size <= 0) size = s.size > 0 ? s.size : w * h * 3 / 2;
    enum { NBUF = 6 };
    camera_buffer_t bufs[NBUF] = {};
    for (int i = 0; i < NBUF; i++) {
        bufs[i].s = s;
        bufs[i].s.size = size;
        if (posix_memalign(&bufs[i].addr, 4096, (size_t)size)) { printf("out of memory\n"); return 5; }
        memset(bufs[i].addr, 0, (size_t)size);
    }
    printf("frame size %d bytes, bpp %d\n", size, bpp);

    // Queue the buffers BEFORE starting: CameraDevice::start() waits up to 1 s for the first
    // request and then requires the BUFFER_READY state, which only a qbuf reaches (boot 31: start
    // after config returned -22).
    for (int i = 0; i < NBUF; i++) {
        camera_buffer_t* p = &bufs[i];
        ret = camera_stream_qbuf(id, &p, 1);
        if (ret) printf("qbuf %d: %d\n", i, ret);
    }
    t0 = now_s();
    ret = camera_device_start(id);
    printf("camera_device_start: %d (%.2f s)\n", ret, now_s() - t0);
    if (ret) { camera_device_close(id); camera_hal_deinit(); return 6; }
    int got = 0;
    double first = 0;
    for (int f = 0; f < frames; f++) {
        camera_buffer_t* b = NULL;
        ret = camera_stream_dqbuf(id, s.id, &b);
        if (ret || !b) { printf("dqbuf frame %d: %d\n", f, ret); break; }
        if (got++ == 0) { first = now_s(); printf("first frame after %.2f s\n", first - t0); }
        printf("frame %d: seq %lld ts %llu at %.3f s\n", f, (long long)b->sequence,
               (unsigned long long)b->timestamp, now_s() - t0);
        // Frame 3 too: before boot 32's stall (raw capture stopped after frame 9).
        if (f == 3) save(outdir, "f3", b);
        if (f == 30) save(outdir, "f30", b);
        if (f == frames - 1) save(outdir, "last", b);
        // The HAL filled sequence/timestamp on dequeue; RequestThread::handleRequest treats a
        // buffer with sequence >= 0 && timestamp > 0 as a raw-reprocessing request (reuses the
        // stored raw frame of that sequence, no new capture, no 3A). Boots 32-39 "stall": from
        // the 7th request on, every request reprocessed an old frame. A new capture needs -1/0.
        b->sequence = -1;
        b->timestamp = 0;
        ret = camera_stream_qbuf(id, &b, 1);
        if (ret) { printf("re-qbuf: %d\n", ret); break; }
    }
    if (got > 1) printf("frames: %d, %.1f fps\n", got, (got - 1) / (now_s() - first));

    camera_device_stop(id);
    camera_device_close(id);
    camera_hal_deinit();
    for (int i = 0; i < NBUF; i++) free(bufs[i].addr);
    printf("done\n");
    return got > 0 ? 0 : 7;
}
