// Fake libcamhal for rehearsing ipu6hal_feeder on a PC (tools/ipu6hal/rehearsal/run.sh): one camera
// whose name is $STUB_CAMERA (default "ov5675-uf"), NV12 frames at 30 fps: row y of frame n has
// luma (y + n) & 255, chroma U 100 / V 200. Reports a re-queued buffer that would be a
// raw-reprocessing request in Intel's HAL (sequence >= 0 && timestamp > 0).
#include <deque>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "ICamera.h"
namespace icamera {
Parameters::Parameters() {}
Parameters::~Parameters() {}
int Parameters::getExposureTime(int64_t& e) const { e = 12345; return 0; }
int Parameters::getSensitivityGain(float& g) const { g = 6.0f; return 0; }
static int g_af = -1;
static long seq;
int Parameters::setAfMode(camera_af_mode_t m) { g_af = (int)m; return 0; }
static camera_image_enhancement_t g_enh;
static bool g_enh_set;
int Parameters::setImageEnhancement(camera_image_enhancement_t e) { g_enh = e; g_enh_set = true; return 0; }
int Parameters::getAfState(camera_af_state_t& st) const { st = seq < 20 ? AF_STATE_LOCAL_SEARCH : AF_STATE_SUCCESS; return 0; }
int Parameters::getFocusDistance(float& d) const { d = 2.5f; return 0; }
static std::deque<camera_buffer_t*> q;
static stream_t g_s;
static bool started;
int camera_hal_init() { return 0; }
int camera_hal_deinit() { return 0; }
int get_number_of_cameras() { return 1; }
int get_camera_info(int, camera_info_t& i) {
    i = camera_info_t();
    i.name = getenv("STUB_CAMERA") ? getenv("STUB_CAMERA") : "ov5675-uf";
    return 0;
}
int camera_device_open(int, int) { fprintf(stderr, "STUB open\n"); return 0; }
void camera_device_close(int) { fprintf(stderr, "STUB close\n"); q.clear(); }
int camera_device_config_streams(int, stream_config_t* l) { l->streams[0].id = 0; g_s = l->streams[0]; return 0; }
int camera_device_start(int) { started = true; fprintf(stderr, "STUB start\n"); return 0; }
int camera_device_stop(int) { started = false; fprintf(stderr, "STUB stop\n"); return 0; }
int camera_stream_qbuf(int, camera_buffer_t** b, int n, const Parameters*) {
    for (int i = 0; i < n; i++) {
        if (b[i]->sequence >= 0 && b[i]->timestamp > 0) fprintf(stderr, "STUB REPROCESS REQUEST\n");
        q.push_back(b[i]);
    }
    return 0;
}
int camera_stream_dqbuf(int, int, camera_buffer_t** b, Parameters*) {
    if (!started || q.empty()) { fprintf(stderr, "STUB dqbuf with nothing queued\n"); sleep(10); return -1; }
    usleep(33333);
    camera_buffer_t* x = q.front();
    q.pop_front();
    int w = g_s.width, h = g_s.height;
    unsigned char* p = (unsigned char*)x->addr;
    for (int y = 0; y < h; y++) memset(p + (size_t)y * w, (y + seq) & 255, w);
    for (size_t k = 0; k < (size_t)w * h / 2; k += 2) { p[(size_t)w * h + k] = 100; p[(size_t)w * h + k + 1] = 200; }
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    x->timestamp = t.tv_sec * 1000000000ull + t.tv_nsec;
    x->sequence = seq++;
    *b = x;
    return 0;
}
int camera_get_parameters(int, Parameters&, int64_t) { return 0; }
int camera_set_parameters(int, const Parameters&) {
    fprintf(stderr, "STUB set_parameters af=%s\n", g_af == AF_MODE_CONTINUOUS_VIDEO ? "continuous-video" : "other");
    if (g_enh_set)
        fprintf(stderr, "STUB enhancement contrast=%d saturation=%d sharpness=%d\n", g_enh.contrast,
                g_enh.saturation, g_enh.sharpness);
    return 0;
}
int get_frame_size(int, int, int w, int h, int, int*) { return w * h * 3 / 2; }
}
