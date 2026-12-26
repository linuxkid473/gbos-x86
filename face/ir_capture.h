// SPDX-License-Identifier: Apache-2.0
/*
 * On-demand V4L2 + Media Controller IR frame pair capture for ST VD55G0 (SMO55F0)
 * on Intel IPU6 ISYS (644x604 Y10 unpacked, strobe on + off for liveness delta).
 */
#ifndef GBOS_IR_CAPTURE_H
#define GBOS_IR_CAPTURE_H

#include <linux/media.h>
#include <linux/v4l2-controls.h>
#include <linux/v4l2-mediabus.h>
#include <linux/v4l2-subdev.h>
#include <linux/videodev2.h>
#include <stdbool.h>
#include <stdint.h>
#include "gbos_face_policy.h"
#include "face_nn.h"

#define IR_WIDTH 644
#define IR_HEIGHT 604
#define IR_DEFAULT_MEDIA "/dev/media0"

struct ir_capture_result {
	float mean_on;
	float mean_off;
	bool liveness_ok;
	int expo;
	int roi_p95;
	int nn_rc;
	struct face_nn_result nn;
};

#ifndef GBOS_FACE_FREESTANDING_TEST
static int ir_xioctl(int fd, unsigned long req, void *arg)
{
	int r;
	do {
		r = ioctl(fd, req, arg);
	} while (r == -1 && errno == EINTR);
	return r;
}

static int ir_open_majmin(uint32_t maj, uint32_t min, char *buf, size_t len)
{
	char path[128], data[512];
	snprintf(path, sizeof(path), "/sys/dev/char/%u:%u/uevent", maj, min);
	int fd = open(path, O_RDONLY);
	if (fd < 0)
		return -1;
	long n = read(fd, data, sizeof(data) - 1);
	close(fd);
	if (n <= 0)
		return -1;
	data[n] = 0;
	char *p = strstr(data, "DEVNAME=");
	if (!p)
		return -1;
	p += 8;
	char *nl = strchr(p, '\n');
	if (nl) *nl = 0;
	snprintf(buf, len, "/dev/%s", p);
	return open(buf, O_RDWR);
}

static int ir_find_ent(int mfd, const char *substr, uint32_t match_id,
		       struct media_entity_desc *out)
{
	memset(out, 0, sizeof(*out));
	out->id = MEDIA_ENT_ID_FLAG_NEXT;
	while (ir_xioctl(mfd, MEDIA_IOC_ENUM_ENTITIES, out) == 0) {
		if (substr && strstr(out->name, substr))
			return 0;
		if (!substr && out->id == match_id)
			return 0;
		out->id |= MEDIA_ENT_ID_FLAG_NEXT;
	}
	return -1;
}

static int ir_set_link(int mfd, uint32_t se, uint16_t sp, uint32_t ke, uint16_t kp, uint32_t fl)
{
	struct media_link_desc l;
	memset(&l, 0, sizeof(l));
	l.source.entity = se; l.source.index = sp; l.source.flags = MEDIA_PAD_FL_SOURCE;
	l.sink.entity = ke; l.sink.index = kp; l.sink.flags = MEDIA_PAD_FL_SINK;
	l.flags = fl;
	return ir_xioctl(mfd, MEDIA_IOC_SETUP_LINK, &l);
}

static int ir_set_sd_fmt(int fd, uint32_t pad)
{
	struct v4l2_subdev_format f;
	memset(&f, 0, sizeof(f));
	f.which = V4L2_SUBDEV_FORMAT_ACTIVE;
	f.pad = pad;
	f.format.code = MEDIA_BUS_FMT_Y10_1X10;
	f.format.width = IR_WIDTH;
	f.format.height = IR_HEIGHT;
	f.format.field = V4L2_FIELD_NONE;
	return ir_xioctl(fd, VIDIOC_SUBDEV_S_FMT, &f);
}

static void ir_set_privacy_led(bool on)
{
	int fd = open("/sys/class/leds/SMO55F0_00::privacy_led/brightness", O_WRONLY);
	if (fd < 0)
		return;
	(void)write(fd, on ? "1" : "0", 1);
	close(fd);
}

static int ir_set_ctrl(int sfd, uint32_t id, int32_t val)
{
	struct v4l2_control c;
	c.id = id;
	c.value = val;
	return ir_xioctl(sfd, VIDIOC_S_CTRL, &c);
}

static int ir_roi_p95(const uint8_t *buf, uint32_t bpl, uint32_t w, uint32_t h)
{
	uint32_t hist[256] = {0};
	uint64_t cnt = 0;
	uint32_t x0 = w / 5, x1 = (w * 4) / 5;
	uint32_t y0 = h / 5, y1 = (h * 4) / 5;
	for (uint32_t y = y0; y < y1; y += 2) {
		const uint8_t *row = buf + (size_t)y * bpl;
		for (uint32_t x = x0; x < x1; x += 2) {
			uint16_t v10 = (uint16_t)row[x * 2] | ((uint16_t)(row[x * 2 + 1] & 0x03) << 8);
			hist[v10 >> 2]++;
			cnt++;
		}
	}
	if (!cnt)
		return 0;
	uint64_t target = (cnt * 95) / 100, acc = 0;
	for (int i = 0; i < 256; i++) {
		acc += hist[i];
		if (acc >= target)
			return i;
	}
	return 255;
}

static int ir_set_led(int sfd, bool on)
{
	struct v4l2_control c;
	c.id = V4L2_CID_FLASH_LED_MODE;
	c.value = on ? V4L2_FLASH_LED_MODE_FLASH : V4L2_FLASH_LED_MODE_NONE;
	return ir_xioctl(sfd, VIDIOC_S_CTRL, &c);
}

static float ir_frame_mean_8bit(const uint8_t *buf, uint32_t bpl, uint32_t w, uint32_t h)
{
	uint64_t sum = 0;
	uint64_t cnt = 0;
	/* Central region avoids corner vignetting */
	uint32_t x0 = w / 5, x1 = (w * 4) / 5;
	uint32_t y0 = h / 5, y1 = (h * 4) / 5;
	for (uint32_t y = y0; y < y1; y += 2) {
		const uint8_t *row = buf + (size_t)y * bpl;
		for (uint32_t x = x0; x < x1; x += 2) {
			uint16_t v10 = (uint16_t)row[x * 2] | ((uint16_t)(row[x * 2 + 1] & 0x03) << 8);
			sum += (uint64_t)(v10 >> 2);
			cnt++;
		}
	}
	return cnt ? (float)sum / (float)cnt : 0.0f;
}

static bool ir_probe_sensor(void)
{
	int mfd = open(IR_DEFAULT_MEDIA, O_RDWR);
	if (mfd < 0)
		return false;
	struct media_entity_desc ent;
	bool found = (ir_find_ent(mfd, "vd55g", 0, &ent) == 0);
	close(mfd);
	return found;
}

static int ir_capture_pair(struct ir_capture_result *res, volatile bool *cancel, bool check_eyes)
{
	int mfd = -1, sfd = -1, cfd = -1, vfd = -1;
	void *bufs[4] = {0};
	size_t lens[4] = {0};
	uint8_t *on_copy = NULL, *off_copy = NULL;
	int ret = -1;

	memset(res, 0, sizeof(*res));
	mfd = open(IR_DEFAULT_MEDIA, O_RDWR);
	if (mfd < 0)
		return -errno;

	struct media_entity_desc ent_s, ent_c, ent_v;
	if (ir_find_ent(mfd, "vd55g", 0, &ent_s) != 0)
		goto out;

	struct media_pad_desc pads_s[4];
	struct media_link_desc links_s[8];
	memset(pads_s, 0, sizeof(pads_s));
	memset(links_s, 0, sizeof(links_s));
	struct media_links_enum le = { .entity = ent_s.id, .pads = pads_s, .links = links_s };
	if (ir_xioctl(mfd, MEDIA_IOC_ENUM_LINKS, &le) != 0 || ent_s.links == 0)
		goto out;
	uint32_t csi_id = links_s[0].sink.entity;
	if (ir_find_ent(mfd, NULL, csi_id, &ent_c) != 0)
		goto out;

	struct media_pad_desc pads_c[12];
	struct media_link_desc links_c[16];
	memset(pads_c, 0, sizeof(pads_c));
	memset(links_c, 0, sizeof(links_c));
	le.entity = ent_c.id; le.pads = pads_c; le.links = links_c;
	if (ir_xioctl(mfd, MEDIA_IOC_ENUM_LINKS, &le) != 0)
		goto out;
	uint32_t vid_id = 0; uint16_t csi_src = 0, v_sink = 0;
	for (unsigned i = 0; i < ent_c.links && i < 16; i++) {
		if (links_c[i].source.entity == ent_c.id && links_c[i].source.index == 1) {
			vid_id = links_c[i].sink.entity;
			csi_src = links_c[i].source.index;
			v_sink = links_c[i].sink.index;
			break;
		}
	}
	if (!vid_id || ir_find_ent(mfd, NULL, vid_id, &ent_v) != 0)
		goto out;

	ir_set_link(mfd, ent_c.id, csi_src, ent_v.id, v_sink, MEDIA_LNK_FL_ENABLED);
	close(mfd);
	mfd = -1;

	char dev[64];
	sfd = ir_open_majmin(ent_s.v4l.major, ent_s.v4l.minor, dev, sizeof(dev));
	cfd = ir_open_majmin(ent_c.v4l.major, ent_c.v4l.minor, dev, sizeof(dev));
	vfd = ir_open_majmin(ent_v.v4l.major, ent_v.v4l.minor, dev, sizeof(dev));
	if (sfd < 0 || cfd < 0 || vfd < 0)
		goto out;

	if (ir_set_sd_fmt(sfd, 0) != 0 || ir_set_sd_fmt(cfd, 0) != 0 || ir_set_sd_fmt(cfd, 1) != 0)
		goto out;

	struct v4l2_format vf;
	memset(&vf, 0, sizeof(vf));
	vf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
	vf.fmt.pix.width = IR_WIDTH;
	vf.fmt.pix.height = IR_HEIGHT;
	vf.fmt.pix.pixelformat = V4L2_PIX_FMT_Y10;
	vf.fmt.pix.field = V4L2_FIELD_NONE;
	if (ir_xioctl(vfd, VIDIOC_S_FMT, &vf) != 0)
		goto out;

	uint32_t bpl = vf.fmt.pix.bytesperline;
	size_t fsize = (size_t)bpl * vf.fmt.pix.height;
	on_copy = (uint8_t *)malloc(fsize);
	off_copy = (uint8_t *)malloc(fsize);
	if (!on_copy || !off_copy)
		goto out;

	struct v4l2_requestbuffers req;
	memset(&req, 0, sizeof(req));
	req.count = 4;
	req.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
	req.memory = V4L2_MEMORY_MMAP;
	if (ir_xioctl(vfd, VIDIOC_REQBUFS, &req) != 0)
		goto out;
	for (unsigned i = 0; i < req.count && i < 4; i++) {
		struct v4l2_buffer b;
		memset(&b, 0, sizeof(b));
		b.type = req.type; b.memory = req.memory; b.index = i;
		if (ir_xioctl(vfd, VIDIOC_QUERYBUF, &b) != 0)
			goto out;
		lens[i] = b.length;
		bufs[i] = mmap(NULL, b.length, PROT_READ | PROT_WRITE, MAP_SHARED, vfd, b.m.offset);
		if (bufs[i] == MAP_FAILED) { bufs[i] = NULL; goto out; }
		if (ir_xioctl(vfd, VIDIOC_QBUF, &b) != 0)
			goto out;
	}

	int expo = 350;
	int rc_ae = ir_set_ctrl(sfd, V4L2_CID_EXPOSURE_AUTO, V4L2_EXPOSURE_MANUAL);
	int rc_ag = ir_set_ctrl(sfd, V4L2_CID_ANALOGUE_GAIN, 0);
	int rc_dg = ir_set_ctrl(sfd, V4L2_CID_DIGITAL_GAIN, 256);
	int rc_ex = ir_set_ctrl(sfd, V4L2_CID_EXPOSURE, expo);
	if (rc_ae || rc_ag || rc_dg || rc_ex)
		LOGW("ir manual expo init: ae=%d ag=%d dg=%d ex=%d errno=%d", rc_ae, rc_ag, rc_dg, rc_ex, errno);

	ir_set_privacy_led(true);
	ir_set_led(sfd, true);
	enum v4l2_buf_type bt = V4L2_BUF_TYPE_VIDEO_CAPTURE;
	if (ir_xioctl(vfd, VIDIOC_STREAMON, &bt) != 0)
		goto out;

	bool got_on = false, got_off = false;
	int roi_p95 = 0;
	for (int round = 0; round < 3; round++) {
		int settle = (round == 0) ? 5 : 3;
		bool got_round = false;
		for (int i = 0; i < settle; i++) {
			if (cancel && *cancel) { ret = -ECANCELED; break; }
			struct v4l2_buffer b;
			memset(&b, 0, sizeof(b));
			b.type = bt; b.memory = V4L2_MEMORY_MMAP;
			if (ir_xioctl(vfd, VIDIOC_DQBUF, &b) != 0) break;
			if (i == settle - 1 && b.bytesused >= fsize) {
				memcpy(on_copy, bufs[b.index], fsize);
				got_round = true;
			}
			ir_xioctl(vfd, VIDIOC_QBUF, &b);
		}
		if (!got_round || (cancel && *cancel))
			break;
		got_on = true;
		roi_p95 = ir_roi_p95(on_copy, bpl, vf.fmt.pix.width, vf.fmt.pix.height);
		if (roi_p95 >= 120 && roi_p95 <= 225)
			break;
		if (round < 2) {
			int next_expo = (roi_p95 >= 250)
				? (expo / 3)
				: ((expo * 175) / (roi_p95 > 10 ? roi_p95 : 10));
			if (next_expo < 8) next_expo = 8;
			if (next_expo > 500) next_expo = 500;
			if (next_expo == expo)
				break;
			expo = next_expo;
			(void)ir_set_ctrl(sfd, V4L2_CID_EXPOSURE, expo);
		}
	}
	res->expo = expo;
	res->roi_p95 = roi_p95;
	ir_set_led(sfd, false);
	if (got_on && !(cancel && *cancel)) {
		for (int i = 0; i < 5; i++) {
			if (cancel && *cancel) { ret = -ECANCELED; break; }
			struct v4l2_buffer b;
			memset(&b, 0, sizeof(b));
			b.type = bt; b.memory = V4L2_MEMORY_MMAP;
			if (ir_xioctl(vfd, VIDIOC_DQBUF, &b) != 0) break;
			if (i == 4 && b.bytesused >= fsize) {
				memcpy(off_copy, bufs[b.index], fsize);
				got_off = true;
			}
			ir_xioctl(vfd, VIDIOC_QBUF, &b);
		}
	}
	ir_xioctl(vfd, VIDIOC_STREAMOFF, &bt);
	ir_set_led(sfd, false);

	if (got_on && got_off) {
		res->mean_on = ir_frame_mean_8bit(on_copy, bpl, vf.fmt.pix.width, vf.fmt.pix.height);
		res->mean_off = ir_frame_mean_8bit(off_copy, bpl, vf.fmt.pix.width, vf.fmt.pix.height);
		res->liveness_ok = face_ir_liveness_ok(res->mean_on, res->mean_off);
		if (res->liveness_ok) {
			res->nn_rc = face_nn_process(on_copy, bpl, vf.fmt.pix.width, vf.fmt.pix.height,
						     check_eyes, &res->nn);
		} else {
			res->nn_rc = FACE_NN_NO_FACE;
		}
		ret = 0;
	}

out:
	if (sfd >= 0) ir_set_led(sfd, false);
	ir_set_privacy_led(false);
	for (int i = 0; i < 4; i++)
		if (bufs[i]) munmap(bufs[i], lens[i]);
	free(on_copy);
	free(off_copy);
	if (vfd >= 0) close(vfd);
	if (cfd >= 0) close(cfd);
	if (sfd >= 0) close(sfd);
	if (mfd >= 0) close(mfd);
	return ret;
}
#endif /* !GBOS_FACE_FREESTANDING_TEST */

#endif
