// Fake libcamhal for rehearsing ipu6hal_feeder on a PC (tools/ipu6hal/rehearsal/run.sh): one camera
// whose name is $STUB_CAMERA (default "ov5675-uf"), NV12 frames at 30 fps on the first stream: row
// y of frame n has luma (y + n) & 255, chroma U 100 / V 200; other streams (still output, still
// pipe) are filled when dequeued, with luma 50 + stream id and the same chroma. AE converges at
// the 5th frame after each start. $STUB_REFUSE_STILL=1 refuses any configuration with more than one stream. Reports a
// re-queued buffer that would be a raw-reprocessing request in Intel's HAL (sequence >= 0 &&
// timestamp > 0) and every set_parameters.
#include <deque>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "ICamera.h"
namespace icamera {
static long seq, g_start;
static int g_af = -1, g_ae = -1, g_trigger = -1, g_awb = -1, g_ev, g_iso;
static bool g_aelock, g_awblock;
static int64_t g_exp;
static camera_window_list_t g_regions;
static camera_image_enhancement_t g_enh;
static bool g_enh_set;
Parameters::Parameters() {}
Parameters::~Parameters() {}
int Parameters::getExposureTime(int64_t& e) const { e = 12345; return 0; }
int Parameters::getSensitivityIso(int& i) const { i = getenv("STUB_ISO") ? atoi(getenv("STUB_ISO")) : 400; return 0; }
int Parameters::getFrameRate(float& f) const { f = 30.0f; return 0; }
int Parameters::getAeState(camera_ae_state_t& s) const { s = seq - g_start < 5 ? AE_STATE_NOT_CONVERGED : AE_STATE_CONVERGED; return 0; }
int Parameters::getAwbState(camera_awb_state_t& s) const { s = AWB_STATE_CONVERGED; return 0; }
int Parameters::getColorGains(camera_color_gains_t& g) const {
    g.color_gains_rggb[0] = 2.0f; g.color_gains_rggb[1] = g.color_gains_rggb[2] = 1.0f; g.color_gains_rggb[3] = 1.5f;
    return 0;
}
int Parameters::getLensState(bool& m) const { m = false; return 0; }
int Parameters::setAfMode(camera_af_mode_t m) { g_af = (int)m; return 0; }
int Parameters::setFocusDistance(float) { return 0; }
int Parameters::setAfTrigger(camera_af_trigger_t t) { g_trigger = (int)t; return 0; }
int Parameters::setAfRegions(camera_window_list_t r) { g_regions = r; return 0; }
int Parameters::setAeMode(camera_ae_mode_t m) { g_ae = (int)m; return 0; }
int Parameters::setExposureTime(int64_t e) { g_exp = e; return 0; }
int Parameters::setSensitivityIso(int32_t i) { g_iso = i; return 0; }
int Parameters::setAeLock(bool l) { g_aelock = l; return 0; }
int Parameters::setAwbLock(bool l) { g_awblock = l; return 0; }
int Parameters::setAwbMode(camera_awb_mode_t m) { g_awb = (int)m; return 0; }
int Parameters::setAeCompensation(int ev) { g_ev = ev; return 0; }
int Parameters::setFpsRange(camera_range_t) { return 0; }
int Parameters::setImageEnhancement(camera_image_enhancement_t e) { g_enh = e; g_enh_set = true; return 0; }
// AF searches for frames 1-19 after each start or trigger, then succeeds.
static long g_af_from;
int Parameters::getAfState(camera_af_state_t& st) const { st = seq - g_af_from < 20 ? AF_STATE_LOCAL_SEARCH : AF_STATE_SUCCESS; return 0; }
int Parameters::getFocusDistance(float& d) const { d = 2.5f; return 0; }
static std::deque<camera_buffer_t*> q[3];
static stream_t g_s[3];
static int g_n;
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
void camera_device_close(int) { fprintf(stderr, "STUB close\n"); for (auto& x : q) x.clear(); }
int camera_device_config_streams(int, stream_config_t* l) {
    if (l->num_streams > 1 && getenv("STUB_REFUSE_STILL")) { fprintf(stderr, "STUB config refused\n"); return -22; }
    g_n = l->num_streams;
    for (int i = 0; i < g_n; i++) {
        l->streams[i].id = i;
        g_s[i] = l->streams[i];
        fprintf(stderr, "STUB config stream %d %dx%d usage %d\n", i, g_s[i].width, g_s[i].height, g_s[i].usage);
    }
    return 0;
}
int camera_device_start(int) { started = true; g_af_from = g_start = seq; fprintf(stderr, "STUB start\n"); return 0; }
int camera_device_stop(int) { started = false; fprintf(stderr, "STUB stop\n"); return 0; }
int camera_stream_qbuf(int, camera_buffer_t** b, int n, const Parameters*) {
    for (int i = 0; i < n; i++) {
        if (b[i]->sequence >= 0 && b[i]->timestamp > 0) fprintf(stderr, "STUB REPROCESS REQUEST\n");
        int id = b[i]->s.id;
        if (id < 0 || id >= g_n) { fprintf(stderr, "STUB qbuf for unknown stream %d\n", id); return -1; }
        q[id].push_back(b[i]);
        if (id == 2 || (id == 1 && g_s[1].usage == CAMERA_STREAM_STILL_CAPTURE))
            fprintf(stderr, "STUB still buffer queued on stream %d\n", id);
    }
    return 0;
}
int camera_stream_dqbuf(int, int id, camera_buffer_t** b, Parameters*) {
    if (!started || id < 0 || id >= g_n || q[id].empty()) {
        fprintf(stderr, "STUB dqbuf with nothing queued on stream %d\n", id);
        sleep(10);
        return -1;
    }
    if (id == 0) usleep(33333);
    camera_buffer_t* x = q[id].front();
    q[id].pop_front();
    int w = g_s[id].width, h = g_s[id].height;
    unsigned char* p = (unsigned char*)x->addr;
    for (int y = 0; y < h; y++) memset(p + (size_t)y * w, id == 0 ? (y + seq) & 255 : 50 + id, w);
    for (size_t k = 0; k < (size_t)w * h / 2; k += 2) { p[(size_t)w * h + k] = 100; p[(size_t)w * h + k + 1] = 200; }
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    x->timestamp = t.tv_sec * 1000000000ull + t.tv_nsec;
    x->sequence = id == 0 ? seq++ : seq - 1;
    *b = x;
    return 0;
}
int camera_get_parameters(int, Parameters&, int64_t) { return 0; }
int camera_set_parameters(int, const Parameters&) {
    fprintf(stderr, "STUB set_parameters af=%s ae=%d exp=%lld iso=%d aelock=%d awblock=%d awb=%d ev=%d trigger=%d regions=%zu",
            g_af == AF_MODE_CONTINUOUS_VIDEO ? "continuous-video" : g_af == AF_MODE_CONTINUOUS_PICTURE ? "continuous-picture" :
            g_af == AF_MODE_AUTO ? "auto" : g_af == AF_MODE_OFF ? "off" : "other",
            g_ae, (long long)g_exp, g_iso, g_aelock, g_awblock, g_awb, g_ev, g_trigger, g_regions.size());
    if (!g_regions.empty())
        fprintf(stderr, " region=%d,%d-%d,%d", g_regions[0].left, g_regions[0].top, g_regions[0].right, g_regions[0].bottom);
    fprintf(stderr, "\n");
    if (g_trigger == AF_TRIGGER_START) g_af_from = seq;
    if (g_enh_set)
        fprintf(stderr, "STUB enhancement contrast=%d saturation=%d sharpness=%d\n", g_enh.contrast,
                g_enh.saturation, g_enh.sharpness);
    g_regions.clear();
    g_af = -1;
    return 0;
}
int get_frame_size(int, int, int w, int h, int, int*) { return w * h * 3 / 2; }
}
namespace icamera {
int Parameters::getSensorActiveArraySize(camera_coordinate_system_t&) const { return -1; }
int Parameters::getLensMinFocusDistance(float&) const { return -1; }
int Parameters::getSupportedSensorExposureTimeRange(camera_range_t&) const { return -1; }
int Parameters::getSupportedSensorSensitivityRange(camera_range_t&) const { return -1; }
}
