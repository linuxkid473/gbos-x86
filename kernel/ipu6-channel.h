/*
 * The frame channel between a camera bridge (kernel/ipu6-loopback.c, or tools/ipu6hal/
 * ipu6hal_feeder.cpp for Intel's IPU6 HAL) and the gbOS libcamera plugin
 * (kernel/libcamera-gbos/gbos_ipu6.cpp), used instead of v4l2loopback when the bridge's output
 * argument is "channel:<camera id>".
 *
 * The bridge listens on the abstract unix socket "\0gbos-camera:<id>" (SOCK_SEQPACKET; abstract
 * names have no file, so no file permissions or labels are involved). One client at a time: a
 * new connection replaces the old one. While a client is connected the bridge converts frames,
 * exactly as while v4l2loopback has a reader; when it disconnects the bridge goes idle.
 *
 * Version 1 (ipu6-loopback; every plugin): on connect the bridge sends one ipu6_channel_hello with
 * a memfd (SCM_RIGHTS) holding a header (ipu6_channel_shared) and IPU6_CHANNEL_SLOTS YUYV
 * pictures. For each converted frame it fills the next slot and sends an ipu6_channel_frame. A
 * slot's seq is 0 while it is written and the frame's seq afterwards: a reader copies the slot and
 * checks seq before and after. A frame message the client cannot take at once is dropped (the
 * bridge never waits). Anything the client sends is read and ignored.
 *
 * Version 2 (ipu6hal_feeder; plugins from 2026-11-29), negotiated by the client:
 *  - right after connecting, a v2 client sends one ipu6_channel_request (what its streams need,
 *    or IPU6_CHANNEL_REQ_PROBE for the capabilities only). A v2 bridge answers with an
 *    ipu6_channel_hello2 (version 2) and, unless probing, NV12 or YUYV slots and
 *    ipu6_channel_frame2 messages. A v1 bridge ignores the request and sends its v1 hello: the
 *    client then runs as a v1 client.
 *  - a v2 bridge that gets no request within IPU6_CHANNEL_REQUEST_WAIT_MS of the connection
 *    treats the client as v1 (v1 hello, YUYV, v1 frames).
 *  - a probe gets the hello (no memfd) and the bridge closes that connection at once: it never
 *    starts the camera and never replaces the streaming client.
 *  - while connected, a v2 client sends ipu6_channel_control messages (the app's controls, still
 *    captures). A still is delivered once, in the still area of the memfd, with a frame2 carrying
 *    IPU6_CHANNEL_FRAME_STILL and the request's cookie.
 * The slots' format is the hello's: YUYV (stride width * 2) or NV12 (Y rows of `stride` bytes,
 * then height / 2 interleaved UV rows of `stride` bytes).
 */
#ifndef IPU6_CHANNEL_H
#define IPU6_CHANNEL_H

#include <stdint.h>

#define IPU6_CHANNEL_MAGIC 0x31434247u		/* "GBC1" */
#define IPU6_CHANNEL_VERSION 1			/* what a v1 hello says */
#define IPU6_CHANNEL_VERSION_2 2
#define IPU6_CHANNEL_PREFIX "gbos-camera:"
#define IPU6_CHANNEL_SLOTS 4
#define IPU6_CHANNEL_HEADER_BYTES 4096u
#define IPU6_CHANNEL_REQUEST_WAIT_MS 300

#define IPU6_CHANNEL_FMT_YUYV 0x56595559u	/* V4L2/DRM fourcc 'YUYV' */
#define IPU6_CHANNEL_FMT_NV12 0x3231564eu	/* 'NV12' */

struct ipu6_channel_hello {
	uint32_t magic, version;
	uint32_t width, height;			/* YUYV, stride width * 2 (v1) */
	uint32_t slots, slot_bytes, header_bytes;	/* slot k at header_bytes + k * slot_bytes */
	uint32_t reserved;
	uint64_t map_bytes;			/* memfd size */
};

struct ipu6_channel_shared {
	uint64_t seq[IPU6_CHANNEL_SLOTS];	/* __atomic access; 0 while the slot is written */
	uint64_t still_seq;			/* v2: the still area, same rule */
};

struct ipu6_channel_frame {
	uint32_t magic, slot;
	uint64_t seq;				/* 1, 2, ... per connection */
	int64_t timestamp_ns;			/* CLOCK_MONOTONIC, from the capture buffer */
	int32_t exposure_us, frame_duration_us;
	float analogue_gain, digital_gain;
	float wb_gain_r, wb_gain_b;		/* white balance (relative to green) */
	float lux_level;			/* reserved (0) */
	uint32_t reserved[3];
};

/* --- version 2 --- */

#define IPU6_CHANNEL_REQUEST_MAGIC 0x32524247u	/* "GBR2" */
#define IPU6_CHANNEL_CONTROL_MAGIC 0x324b4247u	/* "GBK2" */

#define IPU6_CHANNEL_REQ_PROBE (1u << 0)	/* capabilities only: no camera, no slots */
#define IPU6_CHANNEL_REQ_NV12 (1u << 1)		/* the client takes NV12 slots */

/* Client -> bridge, once, right after connect. Sizes 0 = no preference / none. */
struct ipu6_channel_request {
	uint32_t magic, version;		/* IPU6_CHANNEL_REQUEST_MAGIC, 2 */
	uint32_t flags;				/* IPU6_CHANNEL_REQ_* */
	uint32_t width, height;			/* largest non-still stream (its aspect picks the output) */
	uint32_t still_width, still_height;	/* largest stream above the preview maximum */
	uint32_t reserved[9];
};

#define IPU6_CHANNEL_CAP_AF (1u << 0)		/* a focus motor: AF modes, trigger, regions */
#define IPU6_CHANNEL_CAP_CONTROLS (1u << 1)	/* takes ipu6_channel_control */
#define IPU6_CHANNEL_CAP_STILL (1u << 2)	/* this session has a still area */

/* Bridge -> client: the v1 fields (version 2), then these. */
struct ipu6_channel_hello2 {
	struct ipu6_channel_hello base;
	uint32_t format;			/* IPU6_CHANNEL_FMT_* of the slots */
	uint32_t stride;			/* bytes per (luma) row in a slot */
	uint32_t caps;				/* IPU6_CHANNEL_CAP_* */
	uint32_t still_width, still_height, still_stride;	/* NV12; 0 without a still area */
	uint64_t still_offset;			/* in the memfd */
	uint32_t still_bytes;
	/* What the camera can do (the same in every hello of a process; a probe gets these). */
	uint32_t max_width, max_height;		/* largest preview output */
	uint32_t max_still_width, max_still_height;	/* 0: no still pipe */
	uint32_t rotation;			/* degrees the bridge rotates the picture by */
	float min_focus_dioptres;		/* 0: fixed focus */
	int32_t exposure_min_us, exposure_max_us;
	float iso_min, iso_max;
	uint32_t reserved[8];
};

#define IPU6_CHANNEL_FRAME_STILL (1u << 0)	/* the still area holds this frame */
#define IPU6_CHANNEL_FRAME_AE_CONVERGED (1u << 1)
#define IPU6_CHANNEL_FRAME_AWB_CONVERGED (1u << 2)
#define IPU6_CHANNEL_FRAME_LENS_MOVING (1u << 3)
#define IPU6_CHANNEL_FRAME_STILL_FAILED (1u << 4)	/* a still was asked for and cannot come */

/* Bridge -> client per frame (v2). States use Android's camera metadata values. */
struct ipu6_channel_frame2 {
	struct ipu6_channel_frame base;		/* analogue_gain = ISO / 100 */
	uint32_t flags;				/* IPU6_CHANNEL_FRAME_* */
	uint32_t cookie;			/* with FRAME_STILL / STILL_FAILED: the control's cookie */
	int32_t iso;
	uint8_t ae_state, af_state, awb_state, af_mode;	/* ANDROID_CONTROL_*_STATE, _AF_MODE */
	float focus_distance;			/* dioptres */
	uint32_t af_trigger_id;			/* the last control's af_trigger_id the bridge applied */
	uint32_t reserved[5];
};

#define IPU6_CHANNEL_CTL_AE (1u << 0)		/* ae_mode, exposure_us, iso */
#define IPU6_CHANNEL_CTL_AE_LOCK (1u << 1)
#define IPU6_CHANNEL_CTL_AWB (1u << 2)		/* awb_mode */
#define IPU6_CHANNEL_CTL_AWB_LOCK (1u << 3)
#define IPU6_CHANNEL_CTL_AF_MODE (1u << 4)	/* af_mode, focus_distance */
#define IPU6_CHANNEL_CTL_AF_TRIGGER (1u << 5)	/* af_trigger with af_trigger_id */
#define IPU6_CHANNEL_CTL_AF_REGION (1u << 6)
#define IPU6_CHANNEL_CTL_EV (1u << 7)		/* ev */
#define IPU6_CHANNEL_CTL_STILL (1u << 8)	/* capture one still, answered with cookie */
#define IPU6_CHANNEL_CTL_FPS (1u << 9)		/* frame_duration_min/max_us */

/* Client -> bridge (v2): only the fields named in `set` count. */
struct ipu6_channel_control {
	uint32_t magic, set;			/* IPU6_CHANNEL_CONTROL_MAGIC, IPU6_CHANNEL_CTL_* */
	uint8_t ae_mode;			/* ANDROID_CONTROL_AE_MODE: 0 off (manual), 1 on */
	uint8_t ae_lock, awb_lock, awb_mode;	/* awb_mode: ANDROID_CONTROL_AWB_MODE */
	uint8_t af_mode, af_trigger;		/* ANDROID_CONTROL_AF_MODE, _AF_TRIGGER (0 idle, 1 start, 2 cancel) */
	uint8_t pad[2];
	int32_t exposure_us, iso;		/* manual exposure (ae_mode 0) */
	float focus_distance;			/* dioptres, af_mode 0 */
	uint16_t region[4];			/* AF region x0, y0, x1, y1 in 1/65535 of the active area; all 0 = none */
	int32_t ev;				/* exposure compensation, 1/3 EV steps */
	uint32_t cookie;			/* with CTL_STILL */
	uint32_t af_trigger_id;
	int32_t frame_duration_min_us, frame_duration_max_us;
	uint32_t reserved[6];
};

#endif
