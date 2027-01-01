/* SPDX-License-Identifier: LGPL-2.1-or-later */
/*
 * Blocking usbfs backend for Synaptics Prometheus Match-on-Chip sensors (06cb:00c4).
 * Protocol adapted from libfprint's synaptics driver (BMKT over ACE/MIS framing).
 */
#ifndef GBOS_GOODIX_H
#define GBOS_GOODIX_H

#include "goodix_proto.h"

#ifndef GOODIX_ERRNO
#define GOODIX_ERRNO errno
#endif
#ifndef GOODIX_LOGI
#define GOODIX_LOGI(...) ((void)0)
#define GOODIX_LOGW(...) ((void)0)
#define GOODIX_LOGE(...) ((void)0)
#endif

/* Synaptics Prometheus (HP EliteBook Dragonfly G1: 06cb:00c4) */
#define SYNA_VID 0x06cb
#define SYNA_PID 0x00c4
#define SYNA_EP_OUT 0x01
#define SYNA_EP_IN 0x81
#define SYNA_EP_INT 0x83
#define SYNA_INTERFACE 0

#define GOODIX_USB_BULK 0xc0185502
#define GOODIX_USB_CLAIMINTERFACE 0x8004550f
#define GOODIX_USB_RELEASEINTERFACE 0x80045510

/* Firmware & BMKT constants */
#define SYNA_FW_CMD_GET_VERSION 0x01
#define SYNA_FW_CMD_ACE 0xA7
#define SYNA_FW_CMD_ASYNC_READ 0xA8
#define SYNA_ASYNC_PENDING 0x04

#define BMKT_HDR_ID 0xFE
#define BMKT_CMD_FPS_INIT 0x11
#define BMKT_CMD_CANCEL_OP 0x41
#define BMKT_CMD_ENROLL_USER 0x51
#define BMKT_CMD_ID_USER 0x61
#define BMKT_CMD_GET_TEMPLATES 0x71
#define BMKT_CMD_NEXT_QUERY 0x72
#define BMKT_CMD_DEL_USER_FP 0x81

#define BMKT_RSP_FPS_INIT_OK 0x13
#define BMKT_RSP_CANCEL_OK 0x42
#define BMKT_RSP_ENROLL_READY 0x54
#define BMKT_RSP_ENROLL_REPORT 0x55
#define BMKT_RSP_ENROLL_FAIL 0x58
#define BMKT_RSP_ENROLL_OK 0x59
#define BMKT_RSP_CAPTURE_DONE 0x60
#define BMKT_RSP_ID_READY 0x62
#define BMKT_RSP_ID_FAIL 0x63
#define BMKT_RSP_ID_OK 0x64
#define BMKT_RSP_TPL_REPORT 0x75
#define BMKT_RSP_QUERY_DONE 0x76
#define BMKT_RSP_QUERY_FAIL 0x79
#define BMKT_RSP_DEL_FAIL 0x82
#define BMKT_RSP_DEL_OK 0x83
#define BMKT_EVT_FINGER 0x91

#undef GOODIX_ENROLL_STAGES
#define GOODIX_ENROLL_STAGES 8

enum {
	GOODIX_OK = 0,
	GOODIX_NOMATCH,
	GOODIX_RETRY,
	GOODIX_NORECORD,
	GOODIX_FAILED,
	GOODIX_DUPLICATE,
};

enum {
	GOODIX_EV_CAPTURE,
	GOODIX_EV_RETRY,
	GOODIX_EV_PROGRESS,
};

struct goodix_ev {
	void (*fn)(void *ctx, int kind, int value);
	void *ctx;
};

struct goodix {
	int fd;
	char path[32];
	uint16_t pid;
	bool need_reset;
	bool cancel;
	uint8_t sequence;
	uint8_t cmd_seq;
	char fw_version[9];
	bool delete_blocked;
	int64_t slept_ref;
};

struct goodix_usb_bulk {
	unsigned int ep, len, timeout;
	void *data;
};

static inline void goodix_init(struct goodix *s)
{
	memset(s, 0, sizeof(*s));
	s->fd = -1;
}

static inline void goodix_request_cancel(struct goodix *s)
{
	__atomic_store_n(&s->cancel, true, __ATOMIC_RELEASE);
}

static inline void goodix_clear_cancel(struct goodix *s)
{
	__atomic_store_n(&s->cancel, false, __ATOMIC_RELEASE);
}

static inline bool goodix_cancel_requested(struct goodix *s)
{
	return __atomic_load_n(&s->cancel, __ATOMIC_ACQUIRE);
}

#define GOODIX_SLEPT (-116)
#ifndef GOODIX_SLEPT_MIN_NS
#define GOODIX_SLEPT_MIN_NS 1000000000LL
#endif
#ifndef GOODIX_SLEPT_NS
static inline int64_t goodix_slept_ns_now(void)
{
	struct timespec b, m;

	if (clock_gettime(CLOCK_BOOTTIME, &b) < 0 || clock_gettime(CLOCK_MONOTONIC, &m) < 0)
		return 0;
	return ((int64_t)b.tv_sec - m.tv_sec) * 1000000000LL + (b.tv_nsec - m.tv_nsec);
}
#define GOODIX_SLEPT_NS() goodix_slept_ns_now()
#endif

static inline bool goodix_slept_since_open(struct goodix *s)
{
	return GOODIX_SLEPT_NS() - s->slept_ref >= GOODIX_SLEPT_MIN_NS;
}

static inline int syna_xfer(struct goodix *s, unsigned int ep, void *data,
			    unsigned int len, unsigned int timeout_ms)
{
	struct goodix_usb_bulk bulk = { ep, len, timeout_ms, data };
	int n = ioctl(s->fd, (int)GOODIX_USB_BULK, &bulk);

	if (n >= 0)
		return n;
	if (GOODIX_ERRNO != ETIMEDOUT)
		s->need_reset = true;
	return -GOODIX_ERRNO;
}

static inline bool goodix_probe_node(const char *path, uint16_t *pid)
{
	uint8_t desc[18];
	int fd, n;

	fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return false;
	n = (int)read(fd, desc, sizeof(desc));
	close(fd);
	if (n < (int)sizeof(desc) || desc[1] != 1 ||
	    (desc[8] | (uint16_t)desc[9] << 8) != SYNA_VID ||
	    (desc[10] | (uint16_t)desc[11] << 8) != SYNA_PID)
		return false;
	*pid = SYNA_PID;
	return true;
}

static inline int goodix_find(struct goodix *s)
{
	if (s->path[0] && goodix_probe_node(s->path, &s->pid))
		return 0;
	for (int bus = 1; bus <= 32; bus++)
		for (int dev = 1; dev <= 127; dev++) {
			snprintf(s->path, sizeof(s->path), "/dev/bus/usb/%03d/%03d", bus, dev);
			if (goodix_probe_node(s->path, &s->pid))
				return 0;
		}
	s->path[0] = 0;
	return -ENODEV;
}

static inline void goodix_emit(const struct goodix_ev *ev, int kind, int value)
{
	if (ev && ev->fn)
		ev->fn(ev->ctx, kind, value);
}

/* Send an ACE-wrapped BMKT command over EP_OUT (0x01) and read the immediate FW reply on EP_IN (0x81) */
static inline int syna_send_bmkt(struct goodix *s, bool new_cmd, uint8_t msg_id,
				 const uint8_t *payload, uint8_t payload_len,
				 uint8_t *out_msg_id, uint8_t *out_payload, size_t *out_len)
{
	uint8_t tx[270];
	uint8_t rx[270];
	int n;

	s->sequence = (uint8_t)((s->sequence + 1) & 0xff);
	if (s->sequence == 0)
		s->sequence = 1;
	if (new_cmd)
		s->cmd_seq = s->sequence;

	tx[0] = SYNA_FW_CMD_ACE;
	tx[1] = BMKT_HDR_ID;
	tx[2] = s->sequence;
	tx[3] = msg_id;
	tx[4] = payload_len;
	if (payload_len && payload)
		memcpy(tx + 5, payload, payload_len);

	n = syna_xfer(s, SYNA_EP_OUT, tx, (unsigned int)(5 + payload_len), 1000);
	if (n < 0)
		return n;

	n = syna_xfer(s, SYNA_EP_IN, rx, sizeof(rx), 5000);
	if (n < 0)
		return n;
	if (n < 6 || rx[2] != BMKT_HDR_ID)
		return -EPROTO;

	*out_msg_id = rx[4];
	*out_len = rx[5];
	if (*out_len > (size_t)(n - 6))
		*out_len = (size_t)(n - 6);
	if (*out_len && out_payload)
		memcpy(out_payload, rx + 6, *out_len);
	return 0;
}

/* Wait for an async BMKT message via interrupt endpoint 0x83, then fetch it via FW cmd 0xA8 */
static inline int syna_wait_async(struct goodix *s, bool cancellable, unsigned int timeout_ms,
				  uint8_t *out_msg_id, uint8_t *out_payload, size_t *out_len)
{
	uint8_t intr[8], cmd = SYNA_FW_CMD_ASYNC_READ, rx[270];
	unsigned int elapsed = 0;
	int n;

	for (;;) {
		unsigned int step = cancellable ? 250 : (timeout_ms < 250 ? timeout_ms : 250);

		if (cancellable && goodix_cancel_requested(s))
			return -ECANCELED;
		n = syna_xfer(s, SYNA_EP_INT, intr, 7, step);
		if (cancellable && n < 0 && goodix_slept_since_open(s)) {
			s->need_reset = true;
			return GOODIX_SLEPT;
		}
		if (n == -ETIMEDOUT) {
			if (!cancellable) {
				elapsed += step;
				if (elapsed >= timeout_ms)
					return -ETIMEDOUT;
			}
			continue;
		}
		if (n < 0)
			return n;
		if (n >= 1 && (intr[0] & SYNA_ASYNC_PENDING))
			break;
	}

	n = syna_xfer(s, SYNA_EP_OUT, &cmd, 1, 1000);
	if (n < 0)
		return n;
	n = syna_xfer(s, SYNA_EP_IN, rx, sizeof(rx), 5000);
	if (n < 6 || rx[2] != BMKT_HDR_ID)
		return n < 0 ? n : -EPROTO;

	*out_msg_id = rx[4];
	*out_len = rx[5];
	if (*out_len > (size_t)(n - 6))
		*out_len = (size_t)(n - 6);
	if (*out_len && out_payload)
		memcpy(out_payload, rx + 6, *out_len);
	return 0;
}

static inline void goodix_close(struct goodix *s)
{
	unsigned int iface = SYNA_INTERFACE;

	if (s->fd < 0)
		return;
	(void)ioctl(s->fd, (int)GOODIX_USB_RELEASEINTERFACE, &iface);
	close(s->fd);
	s->fd = -1;
	goodix_clear_cancel(s);
}

static inline int goodix_open(struct goodix *s)
{
	unsigned int iface = SYNA_INTERFACE;
	uint8_t ver_cmd = SYNA_FW_CMD_GET_VERSION, ver_rx[48];
	uint8_t rsp_id, payload[260];
	size_t plen = 0;
	int r;

	if (s->fd >= 0)
		return 0;
	if ((r = goodix_find(s)) < 0)
		return r;
	s->fd = open(s->path, O_RDWR | O_CLOEXEC);
	if (s->fd < 0)
		return -GOODIX_ERRNO;
	if (ioctl(s->fd, (int)GOODIX_USB_CLAIMINTERFACE, &iface) < 0) {
		r = -GOODIX_ERRNO;
		goto fail;
	}
	s->need_reset = false;
	memcpy(s->fw_version, "PROM00C4", 9);

	if ((r = syna_xfer(s, SYNA_EP_OUT, &ver_cmd, 1, 1000)) < 0)
		goto fail;
	if ((r = syna_xfer(s, SYNA_EP_IN, ver_rx, 40, 1000)) < 2 || (ver_rx[0] | (ver_rx[1] << 8)) != 0) {
		r = r < 0 ? r : -EPROTO;
		goto fail;
	}

	if ((r = syna_send_bmkt(s, true, BMKT_CMD_FPS_INIT, NULL, 0, &rsp_id, payload, &plen)) < 0)
		goto fail;
	if (rsp_id != BMKT_RSP_FPS_INIT_OK && rsp_id != 0x12 && rsp_id != 0x12 && !(plen >= 2 && ((payload[0] << 8) | payload[1]) == 0x0502)) {
		GOODIX_LOGE("Synaptics FPS_INIT failed: rsp=0x%02x", rsp_id);
		r = -EPROTO;
		goto fail;
	}
	GOODIX_LOGI("Synaptics Prometheus 06cb:00c4 ready");
	s->slept_ref = GOODIX_SLEPT_NS();
	return 0;
fail:
	goodix_close(s);
	return r;
}

static inline int goodix_reopen_after_sleep(struct goodix *s)
{
	goodix_close(s);
	return goodix_open(s);
}

static inline int goodix_settle(struct goodix *s)
{
	uint8_t rsp_id, payload[64];
	size_t plen = 0;

	if (s->fd < 0)
		return -ENODEV;
	goodix_clear_cancel(s);
	(void)syna_send_bmkt(s, false, BMKT_CMD_CANCEL_OP, NULL, 0, &rsp_id, payload, &plen);
	s->need_reset = false;
	memcpy(s->fw_version, "PROM00C4", 9);
	return 0;
}

static inline int goodix_list_templates(struct goodix *s, struct goodix_template *templates,
					size_t *count, int *fail)
{
	uint8_t rsp_id, payload[260];
	size_t plen = 0, out_idx = 0;
	int r;

	*count = 0;
	r = syna_send_bmkt(s, true, BMKT_CMD_GET_TEMPLATES, NULL, 0, &rsp_id, payload, &plen);
	if (r < 0)
		return r;

	for (;;) {
		if (rsp_id == BMKT_RSP_QUERY_DONE)
			break;
		if (rsp_id == BMKT_RSP_QUERY_FAIL) {
			/* Empty database returns no records */
			if (plen >= 2 && ((payload[0] << 8) | payload[1]) == 0x0402)
				break;
			*fail = GOODIX_FAILED;
			return GOODIX_FAILED;
		}
		if (rsp_id == BMKT_RSP_TPL_REPORT && plen >= 2) {
			size_t off = 2;
			while (off + 3 <= plen && out_idx < GOODIX_MAX_TEMPLATES) {
				uint8_t rec_len = payload[off++];
				if (rec_len < 2 || off + rec_len > plen)
					break;
				uint8_t uid_len = (uint8_t)(rec_len - 2);
				off++; /* template_status */
				uint8_t fid = payload[off++];
				struct goodix_template *t = &templates[out_idx++];
				memset(t, 0, sizeof(*t));
				t->tid[0] = fid;
				if (uid_len > GOODIX_MAX_UID)
					uid_len = GOODIX_MAX_UID;
				memcpy(t->uid, payload + off, uid_len);
								t->uid[uid_len] = 0;
				t->uid_len = uid_len;
				off += (rec_len - 2);
			}
			r = syna_send_bmkt(s, false, BMKT_CMD_NEXT_QUERY, NULL, 0, &rsp_id, payload, &plen);
			if (r < 0)
				return r;
			continue;
		}
		r = syna_wait_async(s, false, 3000, &rsp_id, payload, &plen);
		if (r < 0)
			return r;
	}
	*count = out_idx;
	return GOODIX_OK;
}

static inline int goodix_enroll(struct goodix *s, const char *uid,
				const struct goodix_ev *ev, int *fail, struct goodix_template *dup)
{
	uint8_t cmd_payload[GOODIX_MAX_UID + 2], rsp_id, payload[260];
	size_t uid_len = strlen(uid), plen = 0;
	int r, stage = 0;

	memset(dup, 0, sizeof(*dup));
	if (uid_len == 0 || uid_len > GOODIX_MAX_UID)
		return -EINVAL;

	cmd_payload[0] = 0;
	cmd_payload[1] = 1;
	memcpy(cmd_payload + 2, uid, uid_len);

	r = syna_send_bmkt(s, true, BMKT_CMD_ENROLL_USER, cmd_payload, (uint8_t)(uid_len + 2),
			   &rsp_id, payload, &plen);
	if (r < 0)
		return r;

	for (;;) {
		if (rsp_id == BMKT_RSP_ENROLL_READY) {
			goodix_emit(ev, GOODIX_EV_CAPTURE, 0);
		} else if (rsp_id == BMKT_EVT_FINGER && plen >= 1) {
			if (payload[0] == 0x01)
				goodix_emit(ev, GOODIX_EV_CAPTURE, 0);
		} else if (rsp_id == BMKT_RSP_ENROLL_REPORT && plen >= 1) {
			int pct = payload[0];
			int done = (pct * GOODIX_ENROLL_STAGES + 99) / 100;
			if (pct < 100 && done >= GOODIX_ENROLL_STAGES)
				done = GOODIX_ENROLL_STAGES - 1;
			if (done <= stage) {
				goodix_emit(ev, GOODIX_EV_RETRY, stage);
			} else {
				stage = done;
				goodix_emit(ev, GOODIX_EV_PROGRESS, stage);
			}
		} else if (rsp_id == BMKT_RSP_ENROLL_OK) {
			return GOODIX_OK;
		} else if (rsp_id == BMKT_RSP_ENROLL_FAIL) {
			uint16_t err = plen >= 2 ? (uint16_t)((payload[0] << 8) | payload[1]) : 0;
			*fail = err;
			if (err == 0x0407)
				return GOODIX_DUPLICATE;
			return GOODIX_FAILED;
		}

		r = syna_wait_async(s, true, 0, &rsp_id, payload, &plen);
		if (r == -ECANCELED) {
			uint8_t crsp, cpay[64];
			size_t clen = 0;
			(void)syna_send_bmkt(s, false, BMKT_CMD_CANCEL_OP, NULL, 0, &crsp, cpay, &clen);
			return -ECANCELED;
		}
		if (r < 0)
			return r;
	}
}

static inline int goodix_identify(struct goodix *s, const char *const *uids, int count,
				  const struct goodix_ev *ev, char matched[GOODIX_MAX_UID + 1], int *fail)
{
	uint8_t rsp_id, payload[260];
	size_t plen = 0;
	int r;

	if (count <= 0 || count > 255)
		return -EINVAL;

	r = syna_send_bmkt(s, true, BMKT_CMD_ID_USER, NULL, 0, &rsp_id, payload, &plen);
	if (r < 0)
		return r;

	for (;;) {
		if (rsp_id == BMKT_RSP_ID_READY) {
			goodix_emit(ev, GOODIX_EV_CAPTURE, 0);
		} else if (rsp_id == BMKT_EVT_FINGER && plen >= 1) {
			if (payload[0] == 0x01)
				goodix_emit(ev, GOODIX_EV_CAPTURE, 0);
		} else if (rsp_id == BMKT_RSP_ID_OK && plen >= 3) {
			size_t ulen = plen - 3;
			if (ulen > GOODIX_MAX_UID)
				ulen = GOODIX_MAX_UID;
			memcpy(matched, payload + 3, ulen);
			matched[ulen] = 0;
			for (int i = 0; i < count; i++) {
				if (strlen(uids[i]) == ulen && memcmp(matched, uids[i], ulen) == 0)
					return GOODIX_OK;
			}
			return GOODIX_NOMATCH;
		} else if (rsp_id == BMKT_RSP_ID_FAIL) {
			uint16_t err = plen >= 2 ? (uint16_t)((payload[0] << 8) | payload[1]) : 0;
			*fail = err;
			if (err == 0x0402)
				return GOODIX_NORECORD;
			return GOODIX_NOMATCH;
		}

		r = syna_wait_async(s, true, 0, &rsp_id, payload, &plen);
		if (r == -ECANCELED) {
			uint8_t crsp, cpay[64];
			size_t clen = 0;
			(void)syna_send_bmkt(s, false, BMKT_CMD_CANCEL_OP, NULL, 0, &crsp, cpay, &clen);
			return -ECANCELED;
		}
		if (r < 0)
			return r;
	}
}

static inline int goodix_delete_template(struct goodix *s, const struct goodix_template *t, int *fail)
{
	uint8_t cmd_payload[GOODIX_MAX_UID + 1], rsp_id, payload[260];
	size_t plen = 0;
	int r;

	if (!t->uid_len || t->uid_len > GOODIX_MAX_UID)
		return -EINVAL;
	cmd_payload[0] = t->tid[0] ? t->tid[0] : 1;
	memcpy(cmd_payload + 1, t->uid, t->uid_len);

	r = syna_send_bmkt(s, true, BMKT_CMD_DEL_USER_FP, cmd_payload, (uint8_t)(t->uid_len + 1),
			   &rsp_id, payload, &plen);
	if (r < 0)
		return r;

	while (rsp_id != BMKT_RSP_DEL_OK && rsp_id != BMKT_RSP_DEL_FAIL) {
		r = syna_wait_async(s, false, 3000, &rsp_id, payload, &plen);
		if (r < 0)
			return r;
	}
	if (rsp_id == BMKT_RSP_DEL_OK)
		return GOODIX_OK;
	*fail = GOODIX_FAILED;
	return GOODIX_FAILED;
}

static inline int goodix_delete(struct goodix *s, const char *uid, int *fail)
{
	struct goodix_template templates[GOODIX_MAX_TEMPLATES];
	size_t count = 0;
	int r;

	if ((r = goodix_list_templates(s, templates, &count, fail)) != GOODIX_OK)
		return r;
	for (size_t i = 0; i < count; i++) {
		if (templates[i].uid_len == strlen(uid) &&
		    memcmp(uid, templates[i].uid, templates[i].uid_len) == 0)
			return goodix_delete_template(s, &templates[i], fail);
	}
	return GOODIX_NORECORD;
}

static inline int goodix_template_listed(struct goodix *s, const char *uid, int *fail)
{
	struct goodix_template templates[GOODIX_MAX_TEMPLATES];
	size_t count = 0;
	int r;

	if ((r = goodix_list_templates(s, templates, &count, fail)) != GOODIX_OK)
		return r < 0 ? r : -EPROTO;
	for (size_t i = 0; i < count; i++)
		if (templates[i].uid_len == strlen(uid) && memcmp(uid, templates[i].uid, templates[i].uid_len) == 0)
			return 1;
	return 0;
}

#endif
				
                                