/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Host unit tests for the ChromeOS FPMCU (/dev/cros_fp) backend. */
#define _DEFAULT_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define CROSFP_DEV_PATH "/tmp/gbos_crosfp_test_dev"
#define CROSFP_STORE_DIR "/tmp/gbos_crosfp_test_store"
#define CROSFP_POLL_MS 1

static int mock_ioctl(int fd, unsigned long req, ...);
static int mock_poll(struct pollfd *fds, nfds_t nfds, int timeout);
static ssize_t mock_read(int fd, void *buf, size_t count);

#define GOODIX_LOGI(...) ((void)0)
#define GOODIX_LOGW(...) ((void)0)
#define GOODIX_LOGE(...) ((void)0)
#define ioctl mock_ioctl
#define poll mock_poll
#define read mock_read
#include "goodix.h"
#undef read
#undef poll
#undef ioctl

/* Simulated dartmonkey FPMCU state */
#define MOCK_TPL_SIZE 1024U
#define MOCK_TPL_VER  4U
#define MOCK_TPL_MAX  5U

static struct {
	int dev_fd;
	uint32_t current_image;
	uint32_t mode;
	bool seed_set;
	uint8_t seed[32];
	uint32_t userid[8];
	uint32_t ctx_busy_polls;
	uint16_t tpl_valid;
	uint8_t tpls[MOCK_TPL_MAX][MOCK_TPL_SIZE];
	uint8_t staging[MOCK_TPL_SIZE];
	unsigned long event_mask;
	uint32_t ev_q[32];
	size_t ev_head, ev_tail;
	bool use_irq;
	uint32_t mode_xfer_calls;
	uint32_t seed_calls;
	uint32_t ctx_v1_calls;
	uint32_t info_ver_mask;
	uint32_t frame_busy_once;
} sim;

static void sim_push_ev(uint32_t fpe)
{
	sim.ev_q[sim.ev_tail++ % 32] = fpe;
}

static bool sim_has_ev(void)
{
	return sim.ev_head < sim.ev_tail;
}

static uint32_t sim_pop_ev(void)
{
	uint32_t fpe = sim.ev_q[sim.ev_head++ % 32];
	if ((fpe & CROSFP_MKBP_FP_ENROLL) &&
	    CROSFP_MKBP_FP_ERRCODE(fpe) == CROSFP_ERR_ENROLL_OK &&
	    CROSFP_MKBP_FP_ENROLL_PROGRESS(fpe) >= 100U) {
		if (sim.tpl_valid < MOCK_TPL_MAX)
			sim.tpl_valid++;
	}
	return fpe;
}

static void sim_reset(void)
{
	memset(&sim, 0, sizeof(sim));
	sim.dev_fd = -1;
	sim.current_image = CROSFP_IMAGE_RW;
	sim.use_irq = true;
	sim.info_ver_mask = (1U << 3); /* dartmonkey_16650.0.0: v3 only */
}

static int mock_poll(struct pollfd *fds, nfds_t nfds, int timeout)
{
	(void)timeout;
	if (nfds == 1 && fds[0].fd >= 0 && fds[0].fd == sim.dev_fd) {
		fds[0].revents = (sim.use_irq && sim.mode != 0 && sim_has_ev()) ? POLLIN : 0;
		return fds[0].revents ? 1 : 0;
	}
	return 0;
}

static ssize_t mock_read(int fd, void *buf, size_t count)
{
	if (fd >= 0 && fd == sim.dev_fd) {
		if (!sim_has_ev() || count < 5)
			return 0;
		uint32_t fpe = sim_pop_ev();
		uint8_t *p = buf;

		p[0] = CROSFP_MKBP_EVENT_FINGERPRINT;
		p[1] = (uint8_t)fpe;
		p[2] = (uint8_t)(fpe >> 8);
		p[3] = (uint8_t)(fpe >> 16);
		p[4] = (uint8_t)(fpe >> 24);
		return 5;
	}
	return read(fd, buf, count);
}

static int mock_ioctl(int fd, unsigned long req, ...)
{
	va_list ap;
	uint32_t cmd32 = (uint32_t)req;

	va_start(ap, req);
	if (cmd32 == CROSFP_IOCEVENTMASK) {
		sim.event_mask = va_arg(ap, unsigned long);
		sim.dev_fd = fd;
		va_end(ap);
		return 0;
	}
	if (cmd32 != CROSFP_IOCXCMD) {
		va_end(ap);
		errno = ENOTTY;
		return -1;
	}
	struct crosfp_ec_buf *b = va_arg(ap, struct crosfp_ec_buf *);
	va_end(ap);
	sim.dev_fd = fd;
	b->hdr.result = CROSFP_EC_RES_SUCCESS;

	switch (b->hdr.command) {
	case CROSFP_CMD_GET_VERSION: {
		struct crosfp_resp_get_version v;

		memset(&v, 0, sizeof(v));
		snprintf(v.version_string_ro, sizeof(v.version_string_ro), "dartmonkey_ro");
		snprintf(v.version_string_rw, sizeof(v.version_string_rw), "dartmonkey_v2.0.29923");
		v.current_image = sim.current_image;
		memcpy(b->data, &v, sizeof(v));
		return (int)sizeof(v);
	}
	case CROSFP_CMD_GET_PROTOCOL_INFO: {
		struct crosfp_resp_proto_info pi = {
			.protocol_versions = (1U << 3),
			.max_request_packet_size = 544,
			.max_response_packet_size = 544,
			.flags = 1,
		};
		memcpy(b->data, &pi, sizeof(pi));
		return (int)sizeof(pi);
	}
	case CROSFP_CMD_GET_CMD_VERSIONS: {
		struct crosfp_params_get_cmd_versions_v1 p;
		struct crosfp_resp_get_cmd_versions r = { .version_mask = 1U };

		memcpy(&p, b->data, sizeof(p));
		if (p.cmd == CROSFP_CMD_FP_CONTEXT)
			r.version_mask = (1U << 1);
		else if (p.cmd == CROSFP_CMD_FP_INFO)
			r.version_mask = sim.info_ver_mask;
		memcpy(b->data, &r, sizeof(r));
		return (int)sizeof(r);
	}
	case CROSFP_CMD_FP_INFO: {
		if (!(sim.info_ver_mask & (1U << b->hdr.version))) {
			b->hdr.result = CROSFP_EC_RES_INVALID_VERSION;
			return 0;
		}
		if (b->hdr.version == 3) {
			struct crosfp_resp_fp_info_v3 v3;

			memset(&v3, 0, sizeof(v3));
			v3.sensor_info.vendor_id = 0x46504300U;
			v3.sensor_info.product_id = 0x1145U;
			v3.sensor_info.num_capture_types = 1;
			v3.template_info.template_size = MOCK_TPL_SIZE;
			v3.template_info.template_max = MOCK_TPL_MAX;
			v3.template_info.template_valid = sim.tpl_valid;
			v3.template_info.template_version = MOCK_TPL_VER;
			v3.frames[0].width = 160;
			v3.frames[0].height = 160;
			v3.frames[0].bpp = 8;
			memcpy(b->data, &v3, sizeof(v3));
			return (int)sizeof(v3);
		}
		struct crosfp_resp_fp_info info;

		memset(&info, 0, sizeof(info));
		info.vendor_id = 0x46504300U;
		info.product_id = 0x1145U;
		info.width = 160;
		info.height = 160;
		info.bpp = 8;
		info.template_size = MOCK_TPL_SIZE;
		info.template_max = MOCK_TPL_MAX;
		info.template_valid = sim.tpl_valid;
		info.template_version = MOCK_TPL_VER;
		memcpy(b->data, &info, sizeof(info));
		return (int)sizeof(info);
	}
	case CROSFP_CMD_FP_ENC_STATUS: {
		struct crosfp_resp_fp_enc_status st = {
			.valid_flags = CROSFP_ENC_STATUS_SEED_SET,
			.status = sim.seed_set ? CROSFP_ENC_STATUS_SEED_SET : 0U,
		};
		memcpy(b->data, &st, sizeof(st));
		return (int)sizeof(st);
	}
	case CROSFP_CMD_FP_SEED: {
		struct crosfp_params_fp_seed p;

		memcpy(&p, b->data, sizeof(p));
		assert(p.struct_version == MOCK_TPL_VER);
		if (sim.seed_set) {
			b->hdr.result = CROSFP_EC_RES_ACCESS_DENIED;
			return 0;
		}
		memcpy(sim.seed, p.seed, 32);
		sim.seed_set = true;
		sim.seed_calls++;
		return 0;
	}
	case CROSFP_CMD_FP_CONTEXT: {
		assert(b->hdr.version == 1);
		struct crosfp_params_fp_context_v1 p;

		memcpy(&p, b->data, sizeof(p));
		sim.ctx_v1_calls++;
		if (p.action == CROSFP_CONTEXT_ASYNC) {
			memcpy(sim.userid, p.userid, sizeof(sim.userid));
			sim.tpl_valid = 0;
			sim.ctx_busy_polls = 1;
			return 0;
		}
		if (p.action == CROSFP_CONTEXT_GET_RESULT) {
			if (sim.ctx_busy_polls > 0) {
				sim.ctx_busy_polls--;
				b->hdr.result = CROSFP_EC_RES_BUSY;
			}
			return 0;
		}
		b->hdr.result = CROSFP_EC_RES_INVALID_PARAM;
		return 0;
	}
	case CROSFP_CMD_FP_MODE: {
		struct crosfp_params_fp_mode p;
		struct crosfp_resp_fp_mode r;

		memcpy(&p, b->data, sizeof(p));
		sim.mode_xfer_calls++;
		if (!(p.mode & CROSFP_MODE_DONT_CHANGE)) {
			sim.mode = p.mode;
			/* In no-IRQ test, simulate MCU clearing active mode bit once event is queued */
			if (!sim.use_irq && sim_has_ev())
				sim.mode &= ~(CROSFP_MODE_MATCH | CROSFP_MODE_ENROLL_IMAGE | CROSFP_MODE_FINGER_UP);
		}
		r.mode = sim.mode;
		memcpy(b->data, &r, sizeof(r));
		return (int)sizeof(r);
	}
	case CROSFP_CMD_FP_FRAME: {
		struct crosfp_params_fp_frame p;
		uint32_t idx, off;

		memcpy(&p, b->data, sizeof(p));
		idx = (p.offset >> CROSFP_FRAME_INDEX_SHIFT) - CROSFP_FRAME_INDEX_TEMPLATE;
		off = p.offset & CROSFP_FRAME_OFFSET_MASK;
		if (off == 0 && sim.frame_busy_once > 0) {
			sim.frame_busy_once--;
			b->hdr.result = CROSFP_EC_RES_BUSY;
			return 0;
		}
		assert(idx < sim.tpl_valid);
		assert(off + p.size <= MOCK_TPL_SIZE);
		memcpy(b->data, sim.tpls[idx] + off, p.size);
		return (int)p.size;
	}
	case CROSFP_CMD_FP_TEMPLATE: {
		struct crosfp_params_fp_template_hdr hdr;
		uint32_t len;
		bool commit;

		memcpy(&hdr, b->data, sizeof(hdr));
		commit = (hdr.size & CROSFP_TEMPLATE_COMMIT) != 0;
		len = hdr.size & ~CROSFP_TEMPLATE_COMMIT;
		assert(hdr.offset + len <= MOCK_TPL_SIZE);
		memcpy(sim.staging + hdr.offset, b->data + sizeof(hdr), len);
		if (commit) {
			assert(sim.tpl_valid < MOCK_TPL_MAX);
			memcpy(sim.tpls[sim.tpl_valid++], sim.staging, MOCK_TPL_SIZE);
		}
		return 0;
	}
	case CROSFP_CMD_GET_NEXT_EVENT: {
		if (!sim_has_ev()) {
			b->hdr.result = CROSFP_EC_RES_UNAVAILABLE;
			return 0;
		}
		uint32_t fpe = sim_pop_ev();

		b->data[0] = CROSFP_MKBP_EVENT_FINGERPRINT;
		b->data[1] = (uint8_t)fpe;
		b->data[2] = (uint8_t)(fpe >> 8);
		b->data[3] = (uint8_t)(fpe >> 16);
		b->data[4] = (uint8_t)(fpe >> 24);
		return 5;
	}
	default:
		b->hdr.result = CROSFP_EC_RES_INVALID_COMMAND;
		return 0;
	}
}

struct ev_log { int captures, retries, progress_calls, last_stage; };
static void on_ev(void *ctx, int kind, int value)
{
	struct ev_log *l = ctx;

	if (kind == GOODIX_EV_CAPTURE)
		l->captures++;
	else if (kind == GOODIX_EV_RETRY)
		l->retries++;
	else if (kind == GOODIX_EV_PROGRESS) {
		l->progress_calls++;
		assert(value > l->last_stage && value < GOODIX_ENROLL_STAGES);
		l->last_stage = value;
	}
}

int main(void)
{
	/* 1. Verify Linux ioctl numbers match kernel macros exactly */
	assert(sizeof(struct crosfp_ec_command) == 20);
	assert(sizeof(struct crosfp_sensor_info) == 20);
	assert(sizeof(struct crosfp_template_info) == 16);
	assert(sizeof(struct crosfp_resp_fp_info_v2) == 196);
	assert(sizeof(struct crosfp_resp_fp_info_v3) == 236);
	assert(CROSFP_IOCXCMD == (uint32_t)_IOWR(0xEC, 0, struct crosfp_ec_command));
	assert(CROSFP_IOCEVENTMASK == (uint32_t)_IO(0xEC, 2));

	/* 2. Verify userid derivation isolates users while grouping templates of the same user */
	uint32_t u1a[8], u1b[8], u2[8];
	crosfp_derive_userid("GBOS-a1b2c3d4-u10-111", u1a);
	crosfp_derive_userid("GBOS-a1b2c3d4-u10-222", u1b);
	crosfp_derive_userid("GBOS-a1b2c3d4-u11-111", u2);
	assert(memcmp(u1a, u1b, sizeof(u1a)) == 0);
	assert(memcmp(u1a, u2, sizeof(u1a)) != 0);

	/* Prepare dummy device & fresh temp store */
	int fd = open(CROSFP_DEV_PATH, O_RDWR | O_CREAT | O_TRUNC, 0600);
	assert(fd >= 0);
	close(fd);
	(void)system("rm -rf " CROSFP_STORE_DIR);
	assert(mkdir(CROSFP_STORE_DIR, 0700) == 0);

	/* 3. RO image must be rejected */
	struct goodix dev;
	goodix_init(&dev);
	sim_reset();
	sim.current_image = CROSFP_IMAGE_RO;
	assert(crosfp_open(&dev) == -ENODEV);

	/* 4. RW open sets seed once, discovers chunk sizes, subscribes MKBP */
	sim_reset();
	assert(crosfp_open(&dev) == 0);
	assert(dev.is_crosfp);
	assert(sim.seed_set && sim.seed_calls == 1);
	assert(sim.event_mask == (1UL << CROSFP_MKBP_EVENT_FINGERPRINT));
	assert(dev.crosfp_template_size == MOCK_TPL_SIZE);
	assert(dev.crosfp_max_in_chunk == 512 && dev.crosfp_max_out_chunk == 512);

	/* Second open does not re-send FP_SEED while SEED_SET is 1 */
	crosfp_close(&dev);
	assert(crosfp_open(&dev) == 0);
	assert(sim.seed_calls == 1);

	/* 5. Enroll: 25% -> low quality retry -> 75% -> 100%, downloads & persists template */
	memset(sim.tpls[0], 0x5a, MOCK_TPL_SIZE);
	sim.tpls[0][0] = 0xde;
	sim.tpls[0][MOCK_TPL_SIZE - 1] = 0xad;
	sim_push_ev(CROSFP_MKBP_FP_ENROLL | (25U << 4) | CROSFP_ERR_ENROLL_OK);
	sim_push_ev(CROSFP_MKBP_FP_FINGER_UP);
	sim_push_ev(CROSFP_MKBP_FP_ENROLL | (25U << 4) | CROSFP_ERR_ENROLL_LOW_QUALITY);
	sim_push_ev(CROSFP_MKBP_FP_FINGER_UP);
	sim_push_ev(CROSFP_MKBP_FP_ENROLL | (75U << 4) | CROSFP_ERR_ENROLL_OK);
	sim_push_ev(CROSFP_MKBP_FP_FINGER_UP);
	sim_push_ev(CROSFP_MKBP_FP_ENROLL | (100U << 4) | CROSFP_ERR_ENROLL_OK);

	struct ev_log elog = { 0 };
	struct goodix_ev gev = { on_ev, &elog };
	struct goodix_template dup;
	int fail = 0;

	sim.frame_busy_once = 1;
	assert(crosfp_enroll(&dev, "GBOS-12345678-u10-1", &gev, &fail, &dup) == GOODIX_OK);
	assert(sim.frame_busy_once == 0);
	assert(elog.captures == 3 && elog.retries == 1 && elog.progress_calls == 2);
	assert(sim.ctx_v1_calls >= 2);

	/* 6. List templates sees the enrolled template */
	struct goodix_template listed[GOODIX_MAX_TEMPLATES];
	size_t nlisted = 0;
	assert(crosfp_list_templates(&dev, listed, &nlisted, &fail) == GOODIX_OK);
	assert(nlisted == 1 && strcmp(listed[0].uid, "GBOS-12345678-u10-1") == 0);

	/* 7. Identify: retry -> nomatch -> match_yes_updated (persists updated template!) */
	const char *uids[] = { "GBOS-12345678-u10-1" };
	char matched[GOODIX_MAX_UID + 1] = { 0 };
	memset(sim.tpls[0], 0, MOCK_TPL_SIZE); /* cleared until uploaded */

	/* 7a. Low quality -> GOODIX_RETRY */
	sim_push_ev(CROSFP_MKBP_FP_MATCH | CROSFP_ERR_MATCH_NO_LOW_QUALITY);
	sim_push_ev(CROSFP_MKBP_FP_FINGER_UP);
	assert(crosfp_identify(&dev, uids, 1, &gev, matched, &fail) == GOODIX_RETRY);
	assert(sim.tpl_valid == 1);
	assert(sim.tpls[0][0] == 0xde && sim.tpls[0][MOCK_TPL_SIZE - 1] == 0xad);

	/* 7b. Wrong finger -> GOODIX_NOMATCH */
	sim_push_ev(CROSFP_MKBP_FP_MATCH | CROSFP_ERR_MATCH_NO);
	sim_push_ev(CROSFP_MKBP_FP_FINGER_UP);
	assert(crosfp_identify(&dev, uids, 1, &gev, matched, &fail) == GOODIX_NOMATCH);

	/* 7c. Match with updated template -> GOODIX_OK + updated blob saved */
	sim.tpls[0][0] = 0xbe;
	sim.tpls[0][MOCK_TPL_SIZE - 1] = 0xef;
	sim_push_ev(CROSFP_MKBP_FP_MATCH | (0U << 12) | CROSFP_ERR_MATCH_YES_UPDATED);
	assert(crosfp_identify(&dev, uids, 1, &gev, matched, &fail) == GOODIX_OK);
	assert(strcmp(matched, "GBOS-12345678-u10-1") == 0);
	uint8_t verify_blob[MOCK_TPL_SIZE];
	uint32_t vsize = 0, vver = 0;
	assert(crosfp_store_load("GBOS-12345678-u10-1", verify_blob, sizeof(verify_blob), &vsize, &vver) == 0);
	assert(vsize == MOCK_TPL_SIZE && vver == MOCK_TPL_VER);
	assert(verify_blob[0] == 0xbe && verify_blob[MOCK_TPL_SIZE - 1] == 0xef);

	/* 8. No-IRQ fallback via EC_CMD_GET_NEXT_EVENT */
	dev.crosfp_irq_seen = false;
	sim.use_irq = false;
	sim_push_ev(CROSFP_MKBP_FP_MATCH | (0U << 12) | CROSFP_ERR_MATCH_YES);
	matched[0] = 0;
	assert(crosfp_identify(&dev, uids, 1, &gev, matched, &fail) == GOODIX_OK);
	assert(strcmp(matched, "GBOS-12345678-u10-1") == 0);

	/* 9. Cancel during identify */
	sim.use_irq = true;
	goodix_request_cancel(&dev);
	assert(crosfp_identify(&dev, uids, 1, &gev, matched, &fail) == -ECANCELED);
	assert(crosfp_settle(&dev) == 0);

	/* 10. Delete template and confirm empty list */
	assert(crosfp_delete(&dev, "GBOS-12345678-u10-1", &fail) == GOODIX_OK);
	assert(crosfp_delete(&dev, "GBOS-12345678-u10-1", &fail) == GOODIX_NORECORD);
	assert(crosfp_list_templates(&dev, listed, &nlisted, &fail) == GOODIX_OK);
	assert(nlisted == 0);

	crosfp_close(&dev);
	unlink(CROSFP_DEV_PATH);
	(void)system("rm -rf " CROSFP_STORE_DIR);
	printf("CROSFP_UNIT_TEST_PASS\n");
	return 0;
}
