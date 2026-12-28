// SPDX-License-Identifier: Apache-2.0
/*
 * Pure-C ONNX Runtime inference engine for gbos_face (Milestone 2B):
 *   1. YuNet (MIT)      - face detection + 5-point landmarks [1,3,640,640]
 *   2. SFace INT8 (AP2) - 128-D face embedding on Umeyama-aligned [1,3,112,112]
 *   3. OCEC-S (MIT)     - per-eye openness probability [2,3,24,40]
 *
 * Dynamically loads libonnxruntime.so so gbos_face still links cleanly with only
 * base Android libraries and gracefully degrades if models are absent.
 */
#ifndef GBOS_FACE_NN_H
#define GBOS_FACE_NN_H

#include <stdbool.h>
#include <stdint.h>
#include "gbos_face_policy.h"

#define FACE_NN_OK           0
#define FACE_NN_NO_FACE     -1
#define FACE_NN_EYES_CLOSED -2
#define FACE_NN_ERROR       -3

#define FACE_YUNET_MIN_SCORE 0.65f
#define FACE_EYE_MIN_SINGLE  0.15f
#define FACE_EYE_MIN_MEAN    0.20f
#define FACE_EYE_MIN_STRONG  0.25f

struct face_nn_result {
	float face_score;
	float eye_l;
	float eye_r;
	float bbox[4]; /* x, y, w, h in rotated frame coords */
	float feat[FACE_FEAT_DIM];
	int32_t infer_ms;
	int rot;
	float det_scale;
};

#ifndef GBOS_FACE_FREESTANDING_TEST

#include "onnxruntime_c_api.h"

void *dlopen(const char *filename, int flag);
void *dlsym(void *handle, const char *symbol);
const char *dlerror(void);
float sqrtf(float);
float expf(float);
#define RTLD_NOW   2
#define RTLD_LOCAL 0

struct face_nn_ctx {
	bool ready;
	void *dl;
	const OrtApi *ort;
	OrtEnv *env;
	OrtMemoryInfo *mem;
	OrtSession *yunet;
	OrtSession *sface;
	OrtSession *ocec;
	float *yunet_in;  /* 3 * 640 * 640 */
	float *sface_in;  /* 3 * 112 * 112 */
	float *ocec_in;   /* 2 * 3 * 24 * 40 */
	uint8_t *gray;    /* IR_WIDTH * IR_HEIGHT scratch */
	uint8_t *rot_gray;
	size_t gray_cap;
};

static struct face_nn_ctx g_nn;

static void nn_log_err(const char *where, OrtStatus *st)
{
	if (!st)
		return;
	const char *msg = g_nn.ort ? g_nn.ort->GetErrorMessage(st) : "?";
	LOGE("face_nn %s failed: %s", where, msg ? msg : "?");
	if (g_nn.ort)
		g_nn.ort->ReleaseStatus(st);
}

static int nn_init(const char *dir)
{
	char path[256];
	if (g_nn.ready)
		return 0;

	snprintf(path, sizeof(path), "%s/libonnxruntime.so", dir);
	g_nn.dl = dlopen(path, RTLD_NOW | RTLD_LOCAL);
	if (!g_nn.dl) {
		LOGE("face_nn dlopen(%s) failed: %s", path, dlerror());
		return -1;
	}
	const OrtApiBase *(*get_base)(void) =
		(const OrtApiBase *(*)(void))dlsym(g_nn.dl, "OrtGetApiBase");
	if (!get_base) {
		LOGE("face_nn missing OrtGetApiBase");
		return -1;
	}
	const OrtApiBase *base = get_base();
	g_nn.ort = base ? base->GetApi(ORT_API_VERSION) : NULL;
	if (!g_nn.ort) {
		LOGE("face_nn GetApi(%d) returned NULL", ORT_API_VERSION);
		return -1;
	}

	OrtStatus *st = g_nn.ort->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "gbos_face", &g_nn.env);
	if (st) { nn_log_err("CreateEnv", st); return -1; }

	st = g_nn.ort->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &g_nn.mem);
	if (st) { nn_log_err("CreateCpuMemoryInfo", st); return -1; }

	OrtSessionOptions *opts = NULL;
	st = g_nn.ort->CreateSessionOptions(&opts);
	if (st) { nn_log_err("CreateSessionOptions", st); return -1; }
	(void)g_nn.ort->SetIntraOpNumThreads(opts, 2);
	(void)g_nn.ort->SetSessionGraphOptimizationLevel(opts, ORT_ENABLE_ALL);

	snprintf(path, sizeof(path), "%s/face_detection_yunet_2023mar.onnx", dir);
	st = g_nn.ort->CreateSession(g_nn.env, path, opts, &g_nn.yunet);
	if (st) { nn_log_err("load yunet", st); g_nn.ort->ReleaseSessionOptions(opts); return -1; }

	snprintf(path, sizeof(path), "%s/face_recognition_sface_2021dec_int8.onnx", dir);
	st = g_nn.ort->CreateSession(g_nn.env, path, opts, &g_nn.sface);
	if (st) { nn_log_err("load sface", st); g_nn.ort->ReleaseSessionOptions(opts); return -1; }

	snprintf(path, sizeof(path), "%s/ocec_s.onnx", dir);
	st = g_nn.ort->CreateSession(g_nn.env, path, opts, &g_nn.ocec);
	if (st) { nn_log_err("load ocec", st); g_nn.ort->ReleaseSessionOptions(opts); return -1; }

	g_nn.ort->ReleaseSessionOptions(opts);

	g_nn.yunet_in = (float *)malloc(3 * 640 * 640 * sizeof(float));
	g_nn.sface_in = (float *)malloc(3 * 112 * 112 * sizeof(float));
	g_nn.ocec_in  = (float *)malloc(2 * 3 * 24 * 40 * sizeof(float));
	if (!g_nn.yunet_in || !g_nn.sface_in || !g_nn.ocec_in) {
		LOGE("face_nn buffer alloc failed");
		return -1;
	}
	g_nn.ready = true;
	LOGI("face_nn ready (ORT API v%d, YuNet + SFace INT8 + OCEC-S)", ORT_API_VERSION);
	return 0;
}

static inline float nn_clampf(float v, float lo, float hi)
{
	return v < lo ? lo : (v > hi ? hi : v);
}

static inline float nn_sample_bilinear(const uint8_t *img, int w, int h, float fx, float fy)
{
	if (fx < 0.0f) fx = 0.0f;
	if (fy < 0.0f) fy = 0.0f;
	if (fx > (float)(w - 1)) fx = (float)(w - 1);
	if (fy > (float)(h - 1)) fy = (float)(h - 1);
	int x0 = (int)fx, y0 = (int)fy;
	int x1 = x0 + 1 < w ? x0 + 1 : x0;
	int y1 = y0 + 1 < h ? y0 + 1 : y0;
	float dx = fx - (float)x0;
	float dy = fy - (float)y0;
	float p00 = (float)img[y0 * w + x0];
	float p10 = (float)img[y0 * w + x1];
	float p01 = (float)img[y1 * w + x0];
	float p11 = (float)img[y1 * w + x1];
	return (p00 * (1.0f - dx) + p10 * dx) * (1.0f - dy) +
	       (p01 * (1.0f - dx) + p11 * dx) * dy;
}

/* Closed-form 2D similarity alignment mapping YuNet 5 landmarks -> ArcFace/SFace 112x112 template */
static void nn_align_face_112(const uint8_t *gray, int w, int h,
			      const float kps[5][2], float *out_nchw)
{
	static const float dst[5][2] = {
		{ 38.2946f, 51.6963f },
		{ 73.5318f, 51.5014f },
		{ 56.0252f, 71.7366f },
		{ 41.5493f, 92.3655f },
		{ 70.7299f, 92.2041f },
	};
	float msx = 0, msy = 0, mdx = 0, mdy = 0;
	for (int i = 0; i < 5; i++) {
		msx += kps[i][0]; msy += kps[i][1];
		mdx += dst[i][0]; mdy += dst[i][1];
	}
	msx *= 0.2f; msy *= 0.2f; mdx *= 0.2f; mdy *= 0.2f;

	float a = 0, b = 0, denom = 0;
	for (int i = 0; i < 5; i++) {
		float sx = kps[i][0] - msx, sy = kps[i][1] - msy;
		float dx = dst[i][0] - mdx, dy = dst[i][1] - mdy;
		a += sx * dx + sy * dy;
		b += sx * dy - sy * dx;
		denom += sx * sx + sy * sy;
	}
	if (denom < 1e-5f) denom = 1e-5f;
	float c = a / denom, d = b / denom;
	float mag2 = c * c + d * d;
	if (mag2 < 1e-6f) mag2 = 1e-6f;
	/* Inverse map: from dst (ox, oy) back to src (fx, fy) */
	float ic = c / mag2, id = -d / mag2;

	const int plane = 112 * 112;
	for (int oy = 0; oy < 112; oy++) {
		float dy = (float)oy - mdy;
		for (int ox = 0; ox < 112; ox++) {
			float dx = (float)ox - mdx;
			float fx = msx + ic * dx - id * dy;
			float fy = msy + id * dx + ic * dy;
			float val = nn_sample_bilinear(gray, w, h, fx, fy);
			int idx = oy * 112 + ox;
			out_nchw[idx] = val;
			out_nchw[plane + idx] = val;
			out_nchw[2 * plane + idx] = val;
		}
	}
}

/* Crop eye box centered at (cx, cy) oriented along inter-ocular unit vector (ux, uy) */
static void nn_crop_eye_40x24(const uint8_t *gray, int w, int h,
			      float cx, float cy, float ux, float uy, float eye_dist,
			      float *out_nchw)
{
	float vx = -uy, vy = ux;
	if (vy < 0.0f) { vx = -vx; vy = -vy; }
	float bw = 0.40f * eye_dist;
	float bh = 0.24f * eye_dist;
	const int out_w = 40, out_h = 24;
	const int plane = out_w * out_h;
	float patch[24 * 40];
	float pmin = 255.0f, pmax = 0.0f;
	for (int y = 0; y < out_h; y++) {
		float ty = ((float)y + 0.5f) / (float)out_h - 0.5f;
		for (int x = 0; x < out_w; x++) {
			float tx = ((float)x + 0.5f) / (float)out_w - 0.5f;
			float fx = cx + tx * bw * ux + ty * bh * vx;
			float fy = cy + tx * bw * uy + ty * bh * vy;
			float val = nn_sample_bilinear(gray, w, h, fx, fy);
			patch[y * out_w + x] = val;
			if (val < pmin) pmin = val;
			if (val > pmax) pmax = val;
		}
	}
	float span = pmax - pmin;
	bool local_norm = (span > 12.0f);
	float inv = local_norm ? (1.0f / span) : (1.0f / 255.0f);
	for (int idx = 0; idx < plane; idx++) {
		float val = local_norm ? (patch[idx] - pmin) * inv : patch[idx] * inv;
		if (val < 0.0f) val = 0.0f;
		if (val > 1.0f) val = 1.0f;
		out_nchw[idx] = val;
		out_nchw[plane + idx] = val;
		out_nchw[2 * plane + idx] = val;
	}
}

static const uint8_t *nn_rotate_gray(const uint8_t *src, int w, int h, int rot,
				     uint8_t *dst, int *out_w, int *out_h)
{
	if (rot == 0) {
		*out_w = w;
		*out_h = h;
		return src;
	}
	if (rot == 180) {
		*out_w = w;
		*out_h = h;
		int n = w * h;
		for (int i = 0; i < n; i++)
			dst[i] = src[n - 1 - i];
		return dst;
	}
	if (rot == 90) {
		/* 90 deg CW: (x, y) -> (h - 1 - y, x) */
		*out_w = h;
		*out_h = w;
		for (int y = 0; y < h; y++)
			for (int x = 0; x < w; x++)
				dst[x * h + (h - 1 - y)] = src[y * w + x];
		return dst;
	}
	/* 270 deg CW: (x, y) -> (y, w - 1 - x) */
	*out_w = h;
	*out_h = w;
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++)
			dst[(w - 1 - x) * h + y] = src[y * w + x];
	return dst;
}

static int nn_run_yunet(const uint8_t *gray, int w, int h, float extra_scale,
			float *out_score, float out_box[4], float out_kps[5][2])
{
	float base_scale = 640.0f / (float)(w > h ? w : h);
	float scale = base_scale * extra_scale;
	int nw = (int)((float)w * scale);
	int nh = (int)((float)h * scale);
	if (nw > 640) nw = 640;
	if (nh > 640) nh = 640;
	int off_x = (640 - nw) / 2;
	int off_y = (640 - nh) / 2;
	const int yplane = 640 * 640;
	memset(g_nn.yunet_in, 0, (size_t)3 * yplane * sizeof(float));
	for (int y = 0; y < nh; y++) {
		float fy = ((float)y + 0.5f) / scale - 0.5f;
		for (int x = 0; x < nw; x++) {
			float fx = ((float)x + 0.5f) / scale - 0.5f;
			float v = nn_sample_bilinear(gray, w, h, fx, fy);
			int idx = (off_y + y) * 640 + (off_x + x);
			g_nn.yunet_in[idx] = v;
			g_nn.yunet_in[yplane + idx] = v;
			g_nn.yunet_in[2 * yplane + idx] = v;
		}
	}

	const int64_t y_shape[4] = { 1, 3, 640, 640 };
	OrtValue *y_in = NULL;
	OrtStatus *st = g_nn.ort->CreateTensorWithDataAsOrtValue(
		g_nn.mem, g_nn.yunet_in, (size_t)3 * yplane * sizeof(float),
		y_shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &y_in);
	if (st) { nn_log_err("yunet input", st); return FACE_NN_ERROR; }

	static const char *const y_in_names[1] = { "input" };
	static const char *const y_out_names[12] = {
		"cls_8", "cls_16", "cls_32",
		"obj_8", "obj_16", "obj_32",
		"bbox_8", "bbox_16", "bbox_32",
		"kps_8", "kps_16", "kps_32"
	};
	OrtValue *y_outs[12] = {0};
	st = g_nn.ort->Run(g_nn.yunet, NULL, y_in_names, (const OrtValue *const *)&y_in, 1,
			   y_out_names, 12, y_outs);
	g_nn.ort->ReleaseValue(y_in);
	if (st) { nn_log_err("yunet run", st); return FACE_NN_ERROR; }

	float best_score = 0.0f;
	float best_box[4] = {0};
	float best_kps[5][2] = {{0}};
	static const int strides[3] = { 8, 16, 32 };
	for (int s = 0; s < 3; s++) {
		int stride = strides[s];
		int grid = 640 / stride;
		float *cls = NULL, *obj = NULL, *bbox = NULL, *kps = NULL;
		if (g_nn.ort->GetTensorMutableData(y_outs[s], (void **)&cls) ||
		    g_nn.ort->GetTensorMutableData(y_outs[3 + s], (void **)&obj) ||
		    g_nn.ort->GetTensorMutableData(y_outs[6 + s], (void **)&bbox) ||
		    g_nn.ort->GetTensorMutableData(y_outs[9 + s], (void **)&kps))
			continue;
		for (int r = 0; r < grid; r++) {
			for (int c = 0; c < grid; c++) {
				int idx = r * grid + c;
				float cs = nn_clampf(cls[idx], 0.0f, 1.0f);
				float os = nn_clampf(obj[idx], 0.0f, 1.0f);
				float sc = sqrtf(cs * os);
				if (sc > best_score) {
					best_score = sc;
					float cx = (((float)c + bbox[idx * 4 + 0]) * (float)stride - (float)off_x) / scale;
					float cy = (((float)r + bbox[idx * 4 + 1]) * (float)stride - (float)off_y) / scale;
					float bw = expf(bbox[idx * 4 + 2]) * (float)stride / scale;
					float bh = expf(bbox[idx * 4 + 3]) * (float)stride / scale;
					best_box[0] = cx - bw * 0.5f;
					best_box[1] = cy - bh * 0.5f;
					best_box[2] = bw;
					best_box[3] = bh;
					for (int k = 0; k < 5; k++) {
						best_kps[k][0] = (((float)c + kps[idx * 10 + k * 2 + 0]) * (float)stride - (float)off_x) / scale;
						best_kps[k][1] = (((float)r + kps[idx * 10 + k * 2 + 1]) * (float)stride - (float)off_y) / scale;
					}
				}
			}
		}
	}
	for (int i = 0; i < 12; i++)
		if (y_outs[i]) g_nn.ort->ReleaseValue(y_outs[i]);

	*out_score = best_score;
	memcpy(out_box, best_box, sizeof(best_box));
	memcpy(out_kps, best_kps, sizeof(best_kps));
	return 0;
}

static int face_nn_process(const uint8_t *y10_on, uint32_t bpl, uint32_t w, uint32_t h,
			   bool check_eyes, struct face_nn_result *res)
{
	memset(res, 0, sizeof(*res));
	res->eye_l = -1.0f;
	res->eye_r = -1.0f;
	res->rot = 0;
	res->det_scale = 1.0f;
	if (!g_nn.ready) {
		LOGE("face_nn_process called before init");
		return FACE_NN_ERROR;
	}
	int64_t t0 = now_ms();

	/* 1. Convert Y10 unpacked -> 8-bit grayscale */
	size_t n_pix = (size_t)w * (size_t)h;
	if (g_nn.gray_cap < n_pix) {
		free(g_nn.gray);
		free(g_nn.rot_gray);
		g_nn.gray = (uint8_t *)malloc(n_pix);
		g_nn.rot_gray = (uint8_t *)malloc(n_pix);
		if (!g_nn.gray || !g_nn.rot_gray) {
			free(g_nn.gray); free(g_nn.rot_gray);
			g_nn.gray = NULL; g_nn.rot_gray = NULL; g_nn.gray_cap = 0;
			return FACE_NN_ERROR;
		}
		g_nn.gray_cap = n_pix;
	}
	for (uint32_t y = 0; y < h; y++) {
		const uint8_t *row = y10_on + (size_t)y * bpl;
		uint8_t *dst = g_nn.gray + (size_t)y * w;
		for (uint32_t x = 0; x < w; x++) {
			uint16_t v10 = (uint16_t)row[x * 2] | ((uint16_t)(row[x * 2 + 1] & 0x03) << 8);
			dst[x] = (uint8_t)(v10 >> 2);
		}
	}

	/* 1b. Percentile contrast normalization (p2..p98 -> 0..255) for 850nm NIR frames */
	uint32_t hist[256] = {0};
	for (size_t i = 0; i < n_pix; i++)
		hist[g_nn.gray[i]]++;
	int p2 = 0, p50 = 0, p98 = 255;
	uint64_t acc = 0;
	uint64_t t2 = n_pix / 50, t50 = n_pix / 2, t98 = (n_pix * 49) / 50;
	bool got2 = false, got50 = false, got98 = false;
	for (int i = 0; i < 256; i++) {
		acc += hist[i];
		if (!got2 && acc >= t2) { p2 = i; got2 = true; }
		if (!got50 && acc >= t50) { p50 = i; got50 = true; }
		if (!got98 && acc >= t98) { p98 = i; got98 = true; }
	}
	if (p98 > p2 + 8) {
		float inv = 255.0f / (float)(p98 - p2);
		for (size_t i = 0; i < n_pix; i++) {
			float v = ((float)g_nn.gray[i] - (float)p2) * inv;
			if (v < 0.0f) v = 0.0f;
			if (v > 255.0f) v = 255.0f;
			g_nn.gray[i] = (uint8_t)v;
		}
	}

	/* 2. Multi-orientation + half-scale YuNet fallback search */
	static const struct { int rot; float scale; } tries[8] = {
		{   0, 1.0f }, { 180, 1.0f }, {  90, 1.0f }, { 270, 1.0f },
		{   0, 0.5f }, { 180, 0.5f }, {  90, 0.5f }, { 270, 0.5f },
	};
	float best_score = 0.0f;
	float best_box[4] = {0};
	float best_kps[5][2] = {{0}};
	int best_rot = 0, rw = (int)w, rh = (int)h;
	float best_scale = 1.0f;
	const uint8_t *win_img = g_nn.gray;

	for (int t = 0; t < 8; t++) {
		int cw = 0, ch = 0;
		const uint8_t *img = nn_rotate_gray(g_nn.gray, (int)w, (int)h, tries[t].rot,
						    g_nn.rot_gray, &cw, &ch);
		float sc = 0.0f, box[4] = {0}, kps[5][2] = {{0}};
		if (nn_run_yunet(img, cw, ch, tries[t].scale, &sc, box, kps) != 0)
			return FACE_NN_ERROR;
		if (sc > best_score) {
			best_score = sc;
			memcpy(best_box, box, sizeof(box));
			memcpy(best_kps, kps, sizeof(kps));
			best_rot = tries[t].rot;
			best_scale = tries[t].scale;
			rw = cw; rh = ch;
			win_img = img;
		}
		if (best_score >= FACE_YUNET_MIN_SCORE)
			break;
	}

	res->face_score = best_score;
	res->rot = best_rot;
	res->det_scale = best_scale;
	memcpy(res->bbox, best_box, sizeof(best_box));
	if (best_score < FACE_YUNET_MIN_SCORE) {
		res->infer_ms = (int32_t)(now_ms() - t0);
		LOGW("face_nn no face: best score=%.3f rot=%d scale=%.1f bpl=%u %ux%u p2=%d p50=%d p98=%d (%dms)",
		     best_score, best_rot, best_scale, bpl, w, h, p2, p50, p98, res->infer_ms);
		return FACE_NN_NO_FACE;
	}

	/* Re-materialize winning rotation into rot_gray if win_img pointed there, guaranteed intact */
	if (best_rot != 0)
		win_img = nn_rotate_gray(g_nn.gray, (int)w, (int)h, best_rot, g_nn.rot_gray, &rw, &rh);

	/* 3. Run OCEC-S eye-openness classifier on both eyes [2,3,24,40] */
	float ex = best_kps[1][0] - best_kps[0][0];
	float ey = best_kps[1][1] - best_kps[0][1];
	float eye_dist = sqrtf(ex * ex + ey * ey);
	if (eye_dist < 10.0f) {
		res->infer_ms = (int32_t)(now_ms() - t0);
		return FACE_NN_NO_FACE;
	}
	float ux = ex / eye_dist, uy = ey / eye_dist;
	nn_crop_eye_40x24(win_img, rw, rh, best_kps[0][0], best_kps[0][1],
			  ux, uy, eye_dist, g_nn.ocec_in);
	nn_crop_eye_40x24(win_img, rw, rh, best_kps[1][0], best_kps[1][1],
			  ux, uy, eye_dist, g_nn.ocec_in + 3 * 24 * 40);

	const int64_t o_shape[4] = { 2, 3, 24, 40 };
	OrtValue *o_in = NULL, *o_out = NULL;
	OrtStatus *st = g_nn.ort->CreateTensorWithDataAsOrtValue(
		g_nn.mem, g_nn.ocec_in, (size_t)2 * 3 * 24 * 40 * sizeof(float),
		o_shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &o_in);
	if (st) { nn_log_err("ocec input", st); return FACE_NN_ERROR; }

	static const char *const o_in_names[1] = { "images" };
	static const char *const o_out_names[1] = { "prob_open" };
	st = g_nn.ort->Run(g_nn.ocec, NULL, o_in_names, (const OrtValue *const *)&o_in, 1,
			   o_out_names, 1, &o_out);
	g_nn.ort->ReleaseValue(o_in);
	if (st) { nn_log_err("ocec run", st); return FACE_NN_ERROR; }

	float *probs = NULL;
	st = g_nn.ort->GetTensorMutableData(o_out, (void **)&probs);
	if (!st && probs) {
		res->eye_l = nn_clampf(probs[0], 0.0f, 1.0f);
		res->eye_r = nn_clampf(probs[1], 0.0f, 1.0f);
	}
	g_nn.ort->ReleaseValue(o_out);

	if (check_eyes) {
		float min_eye = res->eye_l < res->eye_r ? res->eye_l : res->eye_r;
		float max_eye = res->eye_l > res->eye_r ? res->eye_l : res->eye_r;
		float mean_eye = 0.5f * (res->eye_l + res->eye_r);
		/* Accept both eyes open, or one clearly open eye when the far eye is shadowed by IR angle/glasses. */
		bool both_ok = (min_eye >= FACE_EYE_MIN_SINGLE && mean_eye >= FACE_EYE_MIN_MEAN);
		bool strong_one = (max_eye >= FACE_EYE_MIN_STRONG);
		if (!both_ok && !strong_one) {
			res->infer_ms = (int32_t)(now_ms() - t0);
			return FACE_NN_EYES_CLOSED;
		}
	}

	/* 4. Align face to 112x112 and run SFace INT8 -> 128-D embedding */
	nn_align_face_112(win_img, rw, rh, best_kps, g_nn.sface_in);
	const int64_t s_shape[4] = { 1, 3, 112, 112 };
	OrtValue *s_in = NULL, *s_out = NULL;
	st = g_nn.ort->CreateTensorWithDataAsOrtValue(
		g_nn.mem, g_nn.sface_in, (size_t)3 * 112 * 112 * sizeof(float),
		s_shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &s_in);
	if (st) { nn_log_err("sface input", st); return FACE_NN_ERROR; }

	static const char *const s_in_names[1] = { "data" };
	static const char *const s_out_names[1] = { "fc1" };
	st = g_nn.ort->Run(g_nn.sface, NULL, s_in_names, (const OrtValue *const *)&s_in, 1,
			   s_out_names, 1, &s_out);
	g_nn.ort->ReleaseValue(s_in);
	if (st) { nn_log_err("sface run", st); return FACE_NN_ERROR; }

	float *emb = NULL;
	st = g_nn.ort->GetTensorMutableData(s_out, (void **)&emb);
	if (st || !emb) {
		nn_log_err("sface output", st);
		g_nn.ort->ReleaseValue(s_out);
		return FACE_NN_ERROR;
	}
	memcpy(res->feat, emb, FACE_FEAT_DIM * sizeof(float));
	g_nn.ort->ReleaseValue(s_out);
	face_vec_l2_normalize(res->feat, FACE_FEAT_DIM);

	res->infer_ms = (int32_t)(now_ms() - t0);
	return FACE_NN_OK;
}

#endif /* !GBOS_FACE_FREESTANDING_TEST */
#endif
