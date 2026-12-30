/* SPDX-License-Identifier: LGPL-2.1-or-later */
/*
 * Blocking /dev/cros_fp backend for ChromeOS SPI/EC Fingerprint MCUs (e.g. dartmonkey,
 * bloonchipper) running RW firmware.
 *
 * Uses the open-source ChromiumOS EC host commands (EC_CMD_FP_INFO, EC_CMD_FP_ENC_STATUS,
 * EC_CMD_FP_SEED, EC_CMD_FP_CONTEXT, EC_CMD_FP_MODE, EC_CMD_FP_FRAME, EC_CMD_FP_TEMPLATE)
 * over /dev/cros_fp (cros_ec_chardev), without requiring a Trusty pVM / StrongBox TA.
 * Encrypted templates and the 32-byte seed are persisted under CROSFP_STORE_DIR.
 * No firmware-update or flash-erase command is implemented.
 */
#ifndef GBOS_CROSFP_H
#define GBOS_CROSFP_H

#if !defined(POLLIN) && !defined(POLLOUT)
#include <poll.h>
#endif
#ifndef POLLIN
#define POLLIN 1
#endif
#ifndef ENOMEM
#define ENOMEM 12
#endif
#ifndef ENOSPC
#define ENOSPC 28
#endif

#ifndef CROSFP_DEV_PATH
#define CROSFP_DEV_PATH "/dev/cros_fp"
#endif
#ifndef CROSFP_STORE_DIR
#define CROSFP_STORE_DIR "/data/vendor/crosfp/gbos_fp"
#endif
#ifndef CROSFP_POLL_MS
#define CROSFP_POLL_MS 100
#endif

/* Linux cros_ec_chardev ioctls (include/linux/platform_data/cros_ec_chardev.h) */
#define CROSFP_IOCXCMD      0xc014ec00U	/* _IOWR(0xEC, 0, struct crosfp_ec_command) */
#define CROSFP_IOCEVENTMASK 0x0000ec02U	/* _IO(0xEC, 2) */

/* EC status codes */
#define CROSFP_EC_RES_SUCCESS          0U
#define CROSFP_EC_RES_INVALID_COMMAND  1U
#define CROSFP_EC_RES_ERROR            2U
#define CROSFP_EC_RES_INVALID_PARAM    3U
#define CROSFP_EC_RES_ACCESS_DENIED    4U
#define CROSFP_EC_RES_INVALID_VERSION  6U
#define CROSFP_EC_RES_IN_PROGRESS      8U
#define CROSFP_EC_RES_UNAVAILABLE      9U
#define CROSFP_EC_RES_BUSY            16U

/* EC commands */
#define CROSFP_CMD_GET_VERSION       0x0002U
#define CROSFP_CMD_GET_CMD_VERSIONS  0x0008U
#define CROSFP_CMD_GET_PROTOCOL_INFO 0x000bU
#define CROSFP_CMD_GET_NEXT_EVENT    0x0067U
#define CROSFP_CMD_FP_MODE           0x0402U
#define CROSFP_CMD_FP_INFO           0x0403U
#define CROSFP_CMD_FP_FRAME          0x0404U
#define CROSFP_CMD_FP_TEMPLATE       0x0405U
#define CROSFP_CMD_FP_CONTEXT        0x0406U
#define CROSFP_CMD_FP_SEED           0x0408U
#define CROSFP_CMD_FP_ENC_STATUS     0x0409U

/* Current firmware image enum */
#define CROSFP_IMAGE_RO 1U
#define CROSFP_IMAGE_RW 2U

/* FP_MODE bits */
#define CROSFP_MODE_NONE           0U
#define CROSFP_MODE_DEEPSLEEP      (1U << 0)
#define CROSFP_MODE_FINGER_DOWN    (1U << 1)
#define CROSFP_MODE_FINGER_UP      (1U << 2)
#define CROSFP_MODE_CAPTURE        (1U << 3)
#define CROSFP_MODE_ENROLL_SESSION (1U << 4)
#define CROSFP_MODE_ENROLL_IMAGE   (1U << 5)
#define CROSFP_MODE_MATCH          (1U << 6)
#define CROSFP_MODE_DONT_CHANGE    (1U << 31)

/* FP_FRAME / FP_TEMPLATE constants */
#define CROSFP_FRAME_INDEX_SHIFT    28U
#define CROSFP_FRAME_INDEX_TEMPLATE 1U
#define CROSFP_FRAME_OFFSET_MASK    0x0fffffffU
#define CROSFP_TEMPLATE_COMMIT      0x80000000U

/* FP_CONTEXT v1 actions */
#define CROSFP_CONTEXT_ASYNC      0U
#define CROSFP_CONTEXT_GET_RESULT 1U

/* FP_ENC_STATUS bits */
#define CROSFP_ENC_STATUS_SEED_SET (1U << 0)

/* MKBP events */
#define CROSFP_MKBP_EVENT_FINGERPRINT 5U
#define CROSFP_MKBP_EVENT_TYPE_MASK   0x7fU
#define CROSFP_MKBP_FP_ERRCODE(e)         ((e) & 0x0000000fU)
#define CROSFP_MKBP_FP_ENROLL_PROGRESS(e) (((e) & 0x00000ff0U) >> 4)
#define CROSFP_MKBP_FP_MATCH_IDX(e)       (((e) & 0x0000f000U) >> 12)
#define CROSFP_MKBP_FP_ENROLL             (1U << 27)
#define CROSFP_MKBP_FP_MATCH              (1U << 28)
#define CROSFP_MKBP_FP_FINGER_DOWN        (1U << 29)
#define CROSFP_MKBP_FP_FINGER_UP          (1U << 30)
#define CROSFP_MKBP_FP_IMAGE_READY        (1U << 31)

#define CROSFP_ERR_ENROLL_OK           0U
#define CROSFP_ERR_ENROLL_LOW_QUALITY  1U
#define CROSFP_ERR_ENROLL_IMMOBILE     2U
#define CROSFP_ERR_ENROLL_LOW_COVERAGE 3U
#define CROSFP_ERR_ENROLL_INTERNAL     5U

#define CROSFP_ERR_MATCH_NO                0U
#define CROSFP_ERR_MATCH_YES               1U
#define CROSFP_ERR_MATCH_NO_LOW_QUALITY    2U
#define CROSFP_ERR_MATCH_YES_UPDATED       3U
#define CROSFP_ERR_MATCH_NO_LOW_COVERAGE   4U
#define CROSFP_ERR_MATCH_YES_UPDATE_FAILED 5U
#define CROSFP_ERR_MATCH_NO_INTERNAL       6U
#define CROSFP_ERR_MATCH_NO_TEMPLATES      7U

#define CROSFP_MAX_XFER_DATA     544U
#define CROSFP_DEFAULT_CHUNK     256U
#define CROSFP_MAX_CHUNK         512U
#define CROSFP_MAX_TEMPLATE_SIZE 65536U
#define CROSFP_INDEX_MAGIC       0x43465031U /* "CFP1" */

struct crosfp_ec_command {
	uint32_t version;
	uint32_t command;
	uint32_t outsize;
	uint32_t insize;
	uint32_t result;
};

struct crosfp_ec_buf {
	struct crosfp_ec_command hdr;
	uint8_t data[CROSFP_MAX_XFER_DATA];
};

struct crosfp_resp_get_version {
	char version_string_ro[32];
	char version_string_rw[32];
	char reserved[32];
	uint32_t current_image;
};

struct crosfp_params_get_cmd_versions_v1 {
	uint16_t cmd;
};

struct crosfp_resp_get_cmd_versions {
	uint32_t version_mask;
};

struct crosfp_resp_proto_info {
	uint32_t protocol_versions;
	uint16_t max_request_packet_size;
	uint16_t max_response_packet_size;
	uint32_t flags;
};

struct crosfp_params_fp_mode {
	uint32_t mode;
};

struct crosfp_resp_fp_mode {
	uint32_t mode;
};

struct crosfp_resp_fp_info {
	uint32_t vendor_id;
	uint32_t product_id;
	uint32_t model_id;
	uint32_t version;
	uint32_t frame_size;
	uint32_t pixel_format;
	uint16_t width;
	uint16_t height;
	uint16_t bpp;
	uint16_t errors;
	uint32_t template_size;
	uint16_t template_max;
	uint16_t template_valid;
	uint32_t template_dirty;
	uint32_t template_version;
};

#define CROSFP_MAX_CAPTURE_TYPES 10U

struct crosfp_sensor_info {
	uint32_t vendor_id;
	uint32_t product_id;
	uint32_t model_id;
	uint32_t version;
	uint16_t num_capture_types;
	uint16_t errors;
};

struct crosfp_template_info {
	uint32_t template_size;
	uint16_t template_max;
	uint16_t template_valid;
	uint32_t template_dirty;
	uint32_t template_version;
};

struct crosfp_image_frame_params_v2 {
	uint32_t frame_size;
	uint32_t pixel_format;
	uint16_t width;
	uint16_t height;
	uint16_t bpp;
	uint8_t fp_capture_type;
	uint8_t reserved;
};

struct crosfp_image_frame_params_v3 {
	uint32_t frame_size;
	uint32_t image_data_offset_bytes;
	uint32_t pixel_format;
	uint16_t width;
	uint16_t height;
	uint16_t bpp;
	uint8_t fp_capture_type;
	uint8_t reserved;
};

struct crosfp_resp_fp_info_v2 {
	struct crosfp_sensor_info sensor_info;
	struct crosfp_template_info template_info;
	struct crosfp_image_frame_params_v2 frames[CROSFP_MAX_CAPTURE_TYPES];
};

struct crosfp_resp_fp_info_v3 {
	struct crosfp_sensor_info sensor_info;
	struct crosfp_template_info template_info;
	struct crosfp_image_frame_params_v3 frames[CROSFP_MAX_CAPTURE_TYPES];
};

struct crosfp_params_fp_frame {
	uint32_t offset;
	uint32_t size;
};

struct crosfp_params_fp_template_hdr {
	uint32_t offset;
	uint32_t size;
};

struct crosfp_params_fp_context_v0 {
	uint32_t userid[8];
};

struct crosfp_params_fp_context_v1 {
	uint8_t action;
	uint8_t reserved;
	uint16_t reserved1;
	uint32_t userid[8];
};

struct crosfp_params_fp_seed {
	uint16_t struct_version;
	uint16_t reserved;
	uint8_t seed[32];
};

struct crosfp_resp_fp_enc_status {
	uint32_t valid_flags;
	uint32_t status;
};

struct crosfp_index_entry {
	uint8_t used;
	uint8_t reserved[3];
	uint32_t template_version;
	uint32_t template_size;
	char uid[GOODIX_MAX_UID + 1];
	uint8_t pad[3];
};

struct crosfp_index {
	uint32_t magic;
	uint32_t reserved;
	struct crosfp_index_entry entries[GOODIX_MAX_TEMPLATES];
};

static inline uint32_t crosfp_le32(const uint8_t *p)
{
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
	       ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

/*
 * Derive a deterministic 32-byte FPMCU user context from the per-(install, user) prefix of a
 * gbos_fp template name (everything before the final '-'). All templates of the same user share
 * this prefix ("GBOS-<inst>-u<user>" or "GBOS-L-<inst>-u<user>", <= 27 bytes).
 */
static inline void crosfp_derive_userid(const char *uid, uint32_t out_userid[8])
{
	uint8_t raw[32];
	size_t len = strlen(uid), prefix = len;

	memset(raw, 0, sizeof(raw));
	for (size_t i = len; i > 0; i--) {
		if (uid[i - 1] == '-') {
			prefix = i - 1;
			break;
		}
	}
	if (prefix == 0)
		prefix = len;
	if (prefix > sizeof(raw))
		prefix = sizeof(raw);
	memcpy(raw, uid, prefix);
	for (size_t i = 0; i < 8; i++)
		out_userid[i] = crosfp_le32(raw + i * 4);
}

static inline int crosfp_ec_xfer(struct goodix *s, uint32_t cmd, uint32_t version,
				 const void *out, uint32_t outsize,
				 void *in, uint32_t insize, uint32_t *ec_result)
{
	struct crosfp_ec_buf buf;
	int r;

	if (s->fd < 0)
		return -ENODEV;
	if (outsize > sizeof(buf.data) || insize > sizeof(buf.data))
		return -EINVAL;
	memset(&buf.hdr, 0, sizeof(buf.hdr));
	buf.hdr.version = version;
	buf.hdr.command = cmd;
	buf.hdr.outsize = outsize;
	buf.hdr.insize = insize;
	buf.hdr.result = 0xffU;
	if (outsize && out)
		memcpy(buf.data, out, outsize);

	for (;;) {
		r = ioctl(s->fd, (int)CROSFP_IOCXCMD, &buf);
		if (r < 0 && GOODIX_ERRNO == EINTR)
			continue;
		break;
	}
	if (r < 0)
		return -GOODIX_ERRNO;
	if (ec_result)
		*ec_result = buf.hdr.result;
	if (buf.hdr.result != CROSFP_EC_RES_SUCCESS)
		return -EIO;
	if (insize && in) {
		uint32_t avail = (uint32_t)r < insize ? (uint32_t)r : insize;

		memset(in, 0, insize);
		if (avail)
			memcpy(in, buf.data, avail);
	}
	return r;
}

static inline int crosfp_get_cmd_versions(struct goodix *s, uint16_t cmd, uint32_t *mask)
{
	struct crosfp_params_get_cmd_versions_v1 p;
	struct crosfp_resp_get_cmd_versions resp = { 0 };
	uint32_t res = 0;
	int r;

	p.cmd = cmd;
	r = crosfp_ec_xfer(s, CROSFP_CMD_GET_CMD_VERSIONS, 1, &p, sizeof(p), &resp, sizeof(resp), &res);
	if (r < 0)
		return r;
	*mask = resp.version_mask;
	return 0;
}

static inline int crosfp_fp_mode(struct goodix *s, uint32_t req_mode, uint32_t *cur_mode)
{
	struct crosfp_params_fp_mode p;
	struct crosfp_resp_fp_mode resp = { 0 };
	uint32_t res = 0;
	int r;

	p.mode = req_mode;
	r = crosfp_ec_xfer(s, CROSFP_CMD_FP_MODE, 0, &p, sizeof(p), &resp, sizeof(resp), &res);
	if (r < 0) {
		GOODIX_LOGW("crosfp: FP_MODE(0x%08x) failed: %d (ec_res=%u)", req_mode, r, res);
		return r;
	}
	if (cur_mode)
		*cur_mode = resp.mode;
	return 0;
}

static inline void crosfp_info_from_v23_hdr(struct crosfp_resp_fp_info *dst,
					    const struct crosfp_sensor_info *si,
					    const struct crosfp_template_info *ti)
{
	memset(dst, 0, sizeof(*dst));
	dst->vendor_id = si->vendor_id;
	dst->product_id = si->product_id;
	dst->model_id = si->model_id;
	dst->version = si->version;
	dst->errors = si->errors;
	dst->template_size = ti->template_size;
	dst->template_max = ti->template_max;
	dst->template_valid = ti->template_valid;
	dst->template_dirty = ti->template_dirty;
	dst->template_version = ti->template_version;
}

static inline int crosfp_fp_info(struct goodix *s, struct crosfp_resp_fp_info *info)
{
	uint32_t mask = s->crosfp_info_ver_mask;
	uint32_t res = 0;
	int r;

	if (mask == 0 || (mask & (1U << 3))) {
		struct crosfp_resp_fp_info_v3 v3 = { 0 };

		r = crosfp_ec_xfer(s, CROSFP_CMD_FP_INFO, 3, NULL, 0, &v3, sizeof(v3), &res);
		if (r >= 0) {
			if ((size_t)r < sizeof(v3.sensor_info) + sizeof(v3.template_info)) {
				GOODIX_LOGE("crosfp: FP_INFO(v3) short response: %d", r);
				return -EPROTO;
			}
			crosfp_info_from_v23_hdr(info, &v3.sensor_info, &v3.template_info);
			if (v3.sensor_info.num_capture_types > 0) {
				info->frame_size = v3.frames[0].frame_size;
				info->pixel_format = v3.frames[0].pixel_format;
				info->width = v3.frames[0].width;
				info->height = v3.frames[0].height;
				info->bpp = v3.frames[0].bpp;
			}
			return 0;
		}
		if (mask & (1U << 3)) {
			GOODIX_LOGE("crosfp: FP_INFO(v3) failed: %d (ec_res=%u)", r, res);
			return r;
		}
	}

	if (mask == 0 || (mask & (1U << 2))) {
		struct crosfp_resp_fp_info_v2 v2 = { 0 };

		r = crosfp_ec_xfer(s, CROSFP_CMD_FP_INFO, 2, NULL, 0, &v2, sizeof(v2), &res);
		if (r >= 0) {
			if ((size_t)r < sizeof(v2.sensor_info) + sizeof(v2.template_info)) {
				GOODIX_LOGE("crosfp: FP_INFO(v2) short response: %d", r);
				return -EPROTO;
			}
			crosfp_info_from_v23_hdr(info, &v2.sensor_info, &v2.template_info);
			if (v2.sensor_info.num_capture_types > 0) {
				info->frame_size = v2.frames[0].frame_size;
				info->pixel_format = v2.frames[0].pixel_format;
				info->width = v2.frames[0].width;
				info->height = v2.frames[0].height;
				info->bpp = v2.frames[0].bpp;
			}
			return 0;
		}
		if (mask & (1U << 2)) {
			GOODIX_LOGE("crosfp: FP_INFO(v2) failed: %d (ec_res=%u)", r, res);
			return r;
		}
	}

	r = crosfp_ec_xfer(s, CROSFP_CMD_FP_INFO, 1, NULL, 0, info, sizeof(*info), &res);
	if (r < 0) {
		GOODIX_LOGE("crosfp: FP_INFO(v1) failed: %d (ec_res=%u, mask=0x%x)", r, res, mask);
		return r;
	}
	if ((size_t)r < sizeof(*info)) {
		GOODIX_LOGE("crosfp: FP_INFO(v1) short response: %d < %u", r, (unsigned int)sizeof(*info));
		return -EPROTO;
	}
	return 0;
}

/* ---- atomic file helpers under CROSFP_STORE_DIR ---- */

static inline int crosfp_read_exact(const char *path, void *buf, size_t len)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
	size_t off = 0;

	if (fd < 0)
		return -GOODIX_ERRNO;
	while (off < len) {
		long n = read(fd, (uint8_t *)buf + off, len - off);

		if (n < 0 && GOODIX_ERRNO == EINTR)
			continue;
		if (n <= 0) {
			int err = n < 0 ? -GOODIX_ERRNO : -EPROTO;

			close(fd);
			return err;
		}
		off += (size_t)n;
	}
	close(fd);
	return 0;
}

static inline int crosfp_write_atomic(const char *path, const void *buf, size_t len)
{
	char tmp[160];
	size_t off = 0;
	int fd, r;

	snprintf(tmp, sizeof(tmp), "%s.tmp", path);
	fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
	if (fd < 0)
		return -GOODIX_ERRNO;
	while (off < len) {
		long n = write(fd, (const uint8_t *)buf + off, len - off);

		if (n < 0 && GOODIX_ERRNO == EINTR)
			continue;
		if (n <= 0) {
			r = n < 0 ? -GOODIX_ERRNO : -EIO;
			close(fd);
			return r;
		}
		off += (size_t)n;
	}
	if (fsync(fd) != 0) {
		r = -GOODIX_ERRNO;
		close(fd);
		return r;
	}
	close(fd);
	if (rename(tmp, path) != 0)
		return -GOODIX_ERRNO;
	return 0;
}

static inline int crosfp_random_bytes(uint8_t *out, size_t len)
{
	return crosfp_read_exact("/dev/urandom", out, len);
}

static inline void crosfp_seed_path(char out[128])
{
	snprintf(out, 128, "%s/crosfp_seed.bin", CROSFP_STORE_DIR);
}

static inline void crosfp_index_path(char out[128])
{
	snprintf(out, 128, "%s/crosfp_index.bin", CROSFP_STORE_DIR);
}

static inline void crosfp_tpl_path(char out[128], size_t slot)
{
	snprintf(out, 128, "%s/crosfp_t%02u.bin", CROSFP_STORE_DIR, (unsigned int)slot);
}

static inline int crosfp_index_load(struct crosfp_index *idx)
{
	char path[128];
	int r;

	memset(idx, 0, sizeof(*idx));
	crosfp_index_path(path);
	r = crosfp_read_exact(path, idx, sizeof(*idx));
	if (r == -ENOENT) {
		idx->magic = CROSFP_INDEX_MAGIC;
		return 0;
	}
	if (r < 0 || idx->magic != CROSFP_INDEX_MAGIC) {
		GOODIX_LOGW("crosfp: template index missing or invalid (%d); starting empty", r);
		memset(idx, 0, sizeof(*idx));
		idx->magic = CROSFP_INDEX_MAGIC;
		return 0;
	}
	for (size_t i = 0; i < GOODIX_MAX_TEMPLATES; i++)
		idx->entries[i].uid[GOODIX_MAX_UID] = 0;
	return 0;
}

static inline int crosfp_index_save(const struct crosfp_index *idx)
{
	char path[128];

	crosfp_index_path(path);
	return crosfp_write_atomic(path, idx, sizeof(*idx));
}

static inline int crosfp_store_save(const char *uid, uint32_t ver, const uint8_t *blob, uint32_t size)
{
	struct crosfp_index idx;
	char tpath[128];
	size_t slot = GOODIX_MAX_TEMPLATES;
	int r;

	if (!uid || !uid[0] || strlen(uid) > GOODIX_MAX_UID || !blob || size == 0 || size > CROSFP_MAX_TEMPLATE_SIZE)
		return -EINVAL;
	crosfp_index_load(&idx);
	for (size_t i = 0; i < GOODIX_MAX_TEMPLATES; i++) {
		if (idx.entries[i].used && strcmp(idx.entries[i].uid, uid) == 0) {
			slot = i;
			break;
		}
		if (!idx.entries[i].used && slot == GOODIX_MAX_TEMPLATES)
			slot = i;
	}
	if (slot >= GOODIX_MAX_TEMPLATES)
		return -ENOSPC;
	crosfp_tpl_path(tpath, slot);
	if ((r = crosfp_write_atomic(tpath, blob, size)) < 0)
		return r;
	memset(&idx.entries[slot], 0, sizeof(idx.entries[slot]));
	idx.entries[slot].used = 1;
	idx.entries[slot].template_version = ver;
	idx.entries[slot].template_size = size;
	memcpy(idx.entries[slot].uid, uid, strlen(uid) + 1);
	return crosfp_index_save(&idx);
}

static inline int crosfp_store_load(const char *uid, uint8_t *blob, uint32_t max_size,
				    uint32_t *out_size, uint32_t *out_ver)
{
	struct crosfp_index idx;
	char tpath[128];
	int r;

	crosfp_index_load(&idx);
	for (size_t i = 0; i < GOODIX_MAX_TEMPLATES; i++) {
		if (!idx.entries[i].used || strcmp(idx.entries[i].uid, uid) != 0)
			continue;
		if (idx.entries[i].template_size == 0 || idx.entries[i].template_size > max_size)
			return -EPROTO;
		crosfp_tpl_path(tpath, i);
		r = crosfp_read_exact(tpath, blob, idx.entries[i].template_size);
		if (r < 0)
			return r;
		*out_size = idx.entries[i].template_size;
		*out_ver = idx.entries[i].template_version;
		return 0;
	}
	return -ENOENT;
}

static inline int crosfp_store_delete(const char *uid, bool *deleted)
{
	struct crosfp_index idx;
	char tpath[128];
	bool found = false;

	*deleted = false;
	crosfp_index_load(&idx);
	for (size_t i = 0; i < GOODIX_MAX_TEMPLATES; i++) {
		if (idx.entries[i].used && strcmp(idx.entries[i].uid, uid) == 0) {
			int fd;

			idx.entries[i].used = 0;
			memset(idx.entries[i].uid, 0, sizeof(idx.entries[i].uid));
			idx.entries[i].template_size = 0;
			idx.entries[i].template_version = 0;
			crosfp_tpl_path(tpath, i);
			fd = open(tpath, O_WRONLY | O_TRUNC | O_CLOEXEC | O_NOFOLLOW);
			if (fd >= 0)
				close(fd);
			found = true;
		}
	}
	if (!found)
		return 0;
	*deleted = true;
	return crosfp_index_save(&idx);
}

/* ---- FPMCU seed, context, template transfer, and MKBP events ---- */

static inline int crosfp_ensure_seed(struct goodix *s)
{
	struct crosfp_resp_fp_enc_status st = { 0 };
	struct crosfp_params_fp_seed p;
	char spath[128];
	uint32_t res = 0;
	int r;

	if (!s->crosfp_seed_ready) {
		crosfp_seed_path(spath);
		r = crosfp_read_exact(spath, s->crosfp_seed, sizeof(s->crosfp_seed));
		if (r < 0) {
			if ((r = crosfp_random_bytes(s->crosfp_seed, sizeof(s->crosfp_seed))) < 0) {
				GOODIX_LOGE("crosfp: failed to generate seed: %d", r);
				return r;
			}
			if ((r = crosfp_write_atomic(spath, s->crosfp_seed, sizeof(s->crosfp_seed))) < 0)
				GOODIX_LOGW("crosfp: failed to persist seed (%d); continuing in memory", r);
			else
				GOODIX_LOGI("crosfp: created persistent 32-byte FPMCU seed");
		}
		s->crosfp_seed_ready = true;
	}

	r = crosfp_ec_xfer(s, CROSFP_CMD_FP_ENC_STATUS, 0, NULL, 0, &st, sizeof(st), &res);
	if (r < 0) {
		GOODIX_LOGE("crosfp: FP_ENC_STATUS failed: %d (ec_res=%u)", r, res);
		return r;
	}
	if (st.status & CROSFP_ENC_STATUS_SEED_SET)
		return 0;

	memset(&p, 0, sizeof(p));
	p.struct_version = (uint16_t)s->crosfp_template_version;
	memcpy(p.seed, s->crosfp_seed, sizeof(p.seed));
	r = crosfp_ec_xfer(s, CROSFP_CMD_FP_SEED, 0, &p, sizeof(p), NULL, 0, &res);
	if (r < 0) {
		GOODIX_LOGE("crosfp: FP_SEED(ver=%u) failed: %d (ec_res=%u)",
			    (unsigned int)p.struct_version, r, res);
		return r;
	}
	GOODIX_LOGI("crosfp: FPMCU seed set (template_version=%u)", (unsigned int)p.struct_version);
	return 0;
}

static inline int crosfp_set_context(struct goodix *s, const uint32_t userid[8])
{
	uint32_t res = 0;
	int r;

	(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
	s->crosfp_loaded_count = 0;

	if (s->crosfp_ctx_ver_mask & (1U << 1)) {
		struct crosfp_params_fp_context_v1 p;

		memset(&p, 0, sizeof(p));
		p.action = CROSFP_CONTEXT_ASYNC;
		memcpy(p.userid, userid, sizeof(p.userid));
		for (int attempt = 0; attempt < 5; attempt++) {
			r = crosfp_ec_xfer(s, CROSFP_CMD_FP_CONTEXT, 1, &p, sizeof(p), NULL, 0, &res);
			if (r >= 0)
				break;
			if (res != CROSFP_EC_RES_BUSY)
				break;
			usleep(50 * 1000);
		}
		if (r < 0) {
			GOODIX_LOGE("crosfp: FP_CONTEXT(v1 ASYNC) failed: %d (ec_res=%u)", r, res);
			return r;
		}
		p.action = CROSFP_CONTEXT_GET_RESULT;
		for (int poll_i = 0; poll_i < 60; poll_i++) {
			r = crosfp_ec_xfer(s, CROSFP_CMD_FP_CONTEXT, 1, &p, sizeof(p), NULL, 0, &res);
			if (r >= 0)
				return 0;
			if (res != CROSFP_EC_RES_BUSY) {
				GOODIX_LOGE("crosfp: FP_CONTEXT(v1 GET_RESULT) failed: %d (ec_res=%u)", r, res);
				return r;
			}
			usleep(50 * 1000);
		}
		GOODIX_LOGE("crosfp: FP_CONTEXT(v1) timed out waiting for MCU");
		return -ETIMEDOUT;
	}

	{
		struct crosfp_params_fp_context_v0 p0;

		memcpy(p0.userid, userid, sizeof(p0.userid));
		r = crosfp_ec_xfer(s, CROSFP_CMD_FP_CONTEXT, 0, &p0, sizeof(p0), NULL, 0, &res);
		if (r < 0) {
			GOODIX_LOGE("crosfp: FP_CONTEXT(v0) failed: %d (ec_res=%u)", r, res);
			return r;
		}
	}
	return 0;
}

static inline int crosfp_download_template(struct goodix *s, uint32_t slot, uint8_t *out, uint32_t size)
{
	uint32_t off = 0;
	uint32_t max_chunk = s->crosfp_max_in_chunk ? s->crosfp_max_in_chunk : CROSFP_DEFAULT_CHUNK;

	while (off < size) {
		struct crosfp_params_fp_frame p;
		uint32_t chunk = size - off;
		uint32_t res = 0;
		int r;

		if (chunk > max_chunk)
			chunk = max_chunk;
		p.offset = ((CROSFP_FRAME_INDEX_TEMPLATE + slot) << CROSFP_FRAME_INDEX_SHIFT) |
			   (off & CROSFP_FRAME_OFFSET_MASK);
		p.size = chunk;
		for (int attempt = 0; attempt < 6; attempt++) {
			r = crosfp_ec_xfer(s, CROSFP_CMD_FP_FRAME, 0, &p, sizeof(p), out + off, chunk, &res);
			if (r >= 0 || res != CROSFP_EC_RES_BUSY || off != 0)
				break;
			usleep(250 * 1000);
		}
		if (r < 0 || (uint32_t)r < chunk) {
			GOODIX_LOGE("crosfp: FP_FRAME(slot=%u off=%u len=%u) failed: %d (ec_res=%u)",
				    slot, off, chunk, r, res);
			return r < 0 ? r : -EPROTO;
		}
		off += chunk;
	}
	return 0;
}

static inline int crosfp_upload_template(struct goodix *s, const uint8_t *blob, uint32_t size)
{
	uint32_t off = 0;
	uint32_t max_chunk = s->crosfp_max_out_chunk ? s->crosfp_max_out_chunk : CROSFP_DEFAULT_CHUNK;
	uint8_t pkt[sizeof(struct crosfp_params_fp_template_hdr) + CROSFP_MAX_CHUNK];

	if (max_chunk > CROSFP_MAX_CHUNK)
		max_chunk = CROSFP_MAX_CHUNK;
	while (off < size) {
		struct crosfp_params_fp_template_hdr hdr;
		uint32_t chunk = size - off;
		uint32_t res = 0;
		int r;

		if (chunk > max_chunk)
			chunk = max_chunk;
		hdr.offset = off;
		hdr.size = chunk;
		if (off + chunk == size)
			hdr.size |= CROSFP_TEMPLATE_COMMIT;
		memcpy(pkt, &hdr, sizeof(hdr));
		memcpy(pkt + sizeof(hdr), blob + off, chunk);
		r = crosfp_ec_xfer(s, CROSFP_CMD_FP_TEMPLATE, 0, pkt,
				   (uint32_t)(sizeof(hdr) + chunk), NULL, 0, &res);
		if (r < 0) {
			GOODIX_LOGE("crosfp: FP_TEMPLATE(off=%u len=%u commit=%d) failed: %d (ec_res=%u)",
				    off, chunk, (off + chunk == size) ? 1 : 0, r, res);
			return r;
		}
		off += chunk;
	}
	return 0;
}

static inline void crosfp_drain_events(struct goodix *s)
{
	struct pollfd pfd = { .fd = s->fd, .events = POLLIN };
	uint8_t buf[64];

	if (s->fd < 0)
		return;
	for (int i = 0; i < 32; i++) {
		int pr = poll(&pfd, 1, 0);

		if (pr <= 0 || !(pfd.revents & POLLIN))
			break;
		if (read(s->fd, buf, sizeof(buf)) <= 0)
			break;
	}
}

/*
 * Wait for the next EC_MKBP_EVENT_FINGERPRINT event matching `want_mask`.
 * Uses poll()+read() on /dev/cros_fp (IRQ-driven). If the kernel IRQ did not deliver an event
 * after the FPMCU already cleared `expected_mode_bit`, falls back safely to EC_CMD_GET_NEXT_EVENT
 * so boards without a wired SPI IRQ still function without racing an active IRQ handler.
 */
static inline int crosfp_wait_event(struct goodix *s, uint32_t want_mask, uint32_t expected_mode_bit,
				    int timeout_ms, bool check_sleep, uint32_t *out_ev)
{
	int elapsed = 0;

	for (;;) {
		struct pollfd pfd = { .fd = s->fd, .events = POLLIN };
		int step = CROSFP_POLL_MS;
		int pr;

		if (goodix_cancel_requested(s))
			return -ECANCELED;
		if (check_sleep && goodix_slept_since_open(s))
			return GOODIX_SLEPT;
		if (timeout_ms >= 0) {
			if (elapsed >= timeout_ms)
				return -ETIMEDOUT;
			if (timeout_ms - elapsed < step)
				step = timeout_ms - elapsed;
		}

		pr = poll(&pfd, 1, step);
		if (pr < 0) {
			if (GOODIX_ERRNO == EINTR)
				continue;
			return -GOODIX_ERRNO;
		}
		if (pr > 0 && (pfd.revents & POLLIN)) {
			uint8_t evbuf[64];
			long n = read(s->fd, evbuf, sizeof(evbuf));

			if (n < 0 && GOODIX_ERRNO == EINTR)
				continue;
			if (n < 0)
				return -GOODIX_ERRNO;
			s->crosfp_irq_seen = true;
			if (n >= 5 && (evbuf[0] & CROSFP_MKBP_EVENT_TYPE_MASK) == CROSFP_MKBP_EVENT_FINGERPRINT) {
				uint32_t fpe = crosfp_le32(evbuf + 1);

				if (fpe & want_mask) {
					*out_ev = fpe;
					return 0;
				}
			}
			continue;
		}

		elapsed += step;

		/* Safe no-IRQ fallback: only query GET_NEXT_EVENT if MCU cleared the active mode bit
		 * AND poll() still sees nothing after a brief grace wait. */
		if (!s->crosfp_irq_seen && expected_mode_bit != 0) {
			uint32_t cur = 0;

			if (crosfp_fp_mode(s, CROSFP_MODE_DONT_CHANGE, &cur) == 0 &&
			    !(cur & expected_mode_bit)) {
				pr = poll(&pfd, 1, 20);
				if (pr > 0 && (pfd.revents & POLLIN))
					continue;
				for (int tries = 0; tries < 8; tries++) {
					uint8_t nextbuf[32];
					uint32_t res = 0;
					int nr = crosfp_ec_xfer(s, CROSFP_CMD_GET_NEXT_EVENT, 1,
								NULL, 0, nextbuf, sizeof(nextbuf), &res);

					if (nr < 0)
						break;
					if (nr >= 5 &&
					    (nextbuf[0] & CROSFP_MKBP_EVENT_TYPE_MASK) == CROSFP_MKBP_EVENT_FINGERPRINT) {
						uint32_t fpe = crosfp_le32(nextbuf + 1);

						if (fpe & want_mask) {
							*out_ev = fpe;
							return 0;
						}
					}
					if (!(nextbuf[0] & 0x80U))
						break;
				}
			}
		}
	}
}

static inline int crosfp_wait_finger_up(struct goodix *s, uint32_t extra_mode, int timeout_ms)
{
	uint32_t fpe = 0;
	int r;

	if ((r = crosfp_fp_mode(s, extra_mode | CROSFP_MODE_FINGER_UP, NULL)) < 0)
		return r;
	return crosfp_wait_event(s, CROSFP_MKBP_FP_FINGER_UP, CROSFP_MODE_FINGER_UP,
				 timeout_ms, false, &fpe);
}

/* ---- goodix.h backend entry points ---- */

static inline int crosfp_find(struct goodix *s)
{
	int fd = open(CROSFP_DEV_PATH, O_RDWR | O_CLOEXEC);

	if (fd < 0)
		return -GOODIX_ERRNO;
	close(fd);
	snprintf(s->path, sizeof(s->path), "%s", CROSFP_DEV_PATH);
	return 0;
}

static inline void crosfp_close(struct goodix *s)
{
	if (s->fd < 0)
		return;
	(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
	close(s->fd);
	s->fd = -1;
	goodix_clear_cancel(s);
}

static inline int crosfp_open(struct goodix *s)
{
	struct crosfp_resp_get_version ver = { 0 };
	struct crosfp_resp_proto_info pinfo = { 0 };
	struct crosfp_resp_fp_info info = { 0 };
	uint32_t res = 0, mask = 0;
	int r;

	s->is_focaltech = false;
	s->is_crosfp = true;
	s->fd = open(CROSFP_DEV_PATH, O_RDWR | O_CLOEXEC);
	if (s->fd < 0)
		return -GOODIX_ERRNO;

	r = crosfp_ec_xfer(s, CROSFP_CMD_GET_VERSION, 0, NULL, 0, &ver, sizeof(ver), &res);
	if (r < 0) {
		GOODIX_LOGE("crosfp: GET_VERSION failed: %d (ec_res=%u)", r, res);
		goto fail;
	}
	ver.version_string_ro[31] = 0;
	ver.version_string_rw[31] = 0;
	if (ver.current_image != CROSFP_IMAGE_RW) {
		GOODIX_LOGE("crosfp: FPMCU not in RW (current_image=%u ro=%s rw=%s)",
			    ver.current_image, ver.version_string_ro, ver.version_string_rw);
		r = -ENODEV;
		goto fail;
	}

	/* Discover safe SPI chunk sizes from EC_CMD_GET_PROTOCOL_INFO */
	s->crosfp_max_in_chunk = CROSFP_DEFAULT_CHUNK;
	s->crosfp_max_out_chunk = CROSFP_DEFAULT_CHUNK;
	if (crosfp_ec_xfer(s, CROSFP_CMD_GET_PROTOCOL_INFO, 0, NULL, 0, &pinfo, sizeof(pinfo), &res) >= 0) {
		if (pinfo.max_response_packet_size > 24) {
			uint16_t m = (uint16_t)((pinfo.max_response_packet_size - 16U) & ~3U);

			if (m > CROSFP_MAX_CHUNK)
				m = CROSFP_MAX_CHUNK;
			if (m >= 32)
				s->crosfp_max_in_chunk = m;
		}
		if (pinfo.max_request_packet_size > 32) {
			uint16_t m = (uint16_t)((pinfo.max_request_packet_size - 24U) & ~3U);

			if (m > CROSFP_MAX_CHUNK)
				m = CROSFP_MAX_CHUNK;
			if (m >= 32)
				s->crosfp_max_out_chunk = m;
		}
	}

	/* Query supported versions for FP_CONTEXT and FP_INFO */
	s->crosfp_ctx_ver_mask = 1U;
	if (crosfp_get_cmd_versions(s, CROSFP_CMD_FP_CONTEXT, &mask) == 0 && mask != 0)
		s->crosfp_ctx_ver_mask = mask;
	s->crosfp_info_ver_mask = 0U;
	if (crosfp_get_cmd_versions(s, CROSFP_CMD_FP_INFO, &mask) == 0 && mask != 0)
		s->crosfp_info_ver_mask = mask;
	GOODIX_LOGI("crosfp: %s RW cmd masks info=0x%x ctx=0x%x chunk=%u/%u",
		    ver.version_string_rw, s->crosfp_info_ver_mask, s->crosfp_ctx_ver_mask,
		    (unsigned int)s->crosfp_max_out_chunk, (unsigned int)s->crosfp_max_in_chunk);

	if ((r = crosfp_fp_info(s, &info)) < 0)
		goto fail;
	if (info.template_size == 0 || info.template_size > CROSFP_MAX_TEMPLATE_SIZE ||
	    info.template_max == 0) {
		GOODIX_LOGE("crosfp: invalid FP_INFO template_size=%u template_max=%u",
			    info.template_size, (unsigned int)info.template_max);
		r = -EPROTO;
		goto fail;
	}

	s->crosfp_vendor_id = info.vendor_id;
	s->crosfp_product_id = info.product_id;
	s->crosfp_template_size = info.template_size;
	s->crosfp_template_version = info.template_version;
	s->crosfp_template_max = info.template_max;
	s->pid = (uint16_t)info.product_id;
	snprintf(s->fw_version, sizeof(s->fw_version), "%.8s", ver.version_string_rw);

	if ((r = crosfp_ensure_seed(s)) < 0)
		goto fail;

	/* Subscribe to EC_MKBP_EVENT_FINGERPRINT on this fd */
	if (ioctl(s->fd, (int)CROSFP_IOCEVENTMASK, (unsigned long)(1UL << CROSFP_MKBP_EVENT_FINGERPRINT)) < 0) {
		GOODIX_LOGW("crosfp: IOCEVENTMASK failed (errno=%d); will rely on mode/event polling",
			    GOODIX_ERRNO);
	}
	crosfp_drain_events(s);
	s->slept_ref = GOODIX_SLEPT_NS();
	GOODIX_LOGI("crosfp: %s RW ready (vid=0x%08x pid=0x%04x %ux%u tpl=%uB max=%u ver=%u valid=%u err=0x%x chunk=%u/%u ctx_mask=0x%x)",
		    ver.version_string_rw, info.vendor_id, (unsigned int)info.product_id,
		    (unsigned int)info.width, (unsigned int)info.height,
		    info.template_size, (unsigned int)info.template_max, info.template_version,
		    (unsigned int)info.template_valid, (unsigned int)info.errors,
		    (unsigned int)s->crosfp_max_out_chunk, (unsigned int)s->crosfp_max_in_chunk,
		    s->crosfp_ctx_ver_mask);
	return 0;

fail:
	crosfp_close(s);
	return r;
}

static inline int crosfp_settle(struct goodix *s)
{
	int r;

	if (s->fd < 0)
		return -ENODEV;
	goodix_clear_cancel(s);
	r = crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
	crosfp_drain_events(s);
	return r;
}

static inline int crosfp_list_templates(struct goodix *s, struct goodix_template *templates,
					size_t *count, int *fail)
{
	struct crosfp_index idx;
	size_t n = 0;

	(void)s;
	*fail = 0;
	crosfp_index_load(&idx);
	for (size_t i = 0; i < GOODIX_MAX_TEMPLATES && n < GOODIX_MAX_TEMPLATES; i++) {
		if (!idx.entries[i].used || !idx.entries[i].uid[0])
			continue;
		memset(&templates[n], 0, sizeof(templates[n]));
		templates[n].tid[0] = (uint8_t)i;
		snprintf(templates[n].uid, sizeof(templates[n].uid), "%s", idx.entries[i].uid);
		templates[n].uid_len = strlen(templates[n].uid);
		n++;
	}
	*count = n;
	return GOODIX_OK;
}

static inline int crosfp_enroll(struct goodix *s, const char *uid, const struct goodix_ev *ev,
				int *fail, struct goodix_template *duplicate)
{
	uint32_t userid[8];
	uint32_t fpe = 0;
	struct crosfp_resp_fp_info info = { 0 };
	uint8_t *blob = NULL;
	int r, last_stage = 0;

	(void)duplicate;
	*fail = 0;
	crosfp_derive_userid(uid, userid);
	if ((r = crosfp_ensure_seed(s)) < 0)
		return r;
	if ((r = crosfp_set_context(s, userid)) < 0)
		return r;
	crosfp_drain_events(s);

	if ((r = crosfp_fp_mode(s, CROSFP_MODE_ENROLL_SESSION | CROSFP_MODE_ENROLL_IMAGE, NULL)) < 0)
		return r;

	for (;;) {
		uint32_t err, pct;

		r = crosfp_wait_event(s, CROSFP_MKBP_FP_ENROLL, CROSFP_MODE_ENROLL_IMAGE, -1, false, &fpe);
		if (r < 0) {
			(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
			return r;
		}
		err = CROSFP_MKBP_FP_ERRCODE(fpe);
		pct = CROSFP_MKBP_FP_ENROLL_PROGRESS(fpe);
		GOODIX_LOGI("crosfp: enroll event 0x%08x err=%u progress=%u%%", fpe, err, pct);

		if (err == CROSFP_ERR_ENROLL_INTERNAL) {
			(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
			*fail = (int)err;
			return GOODIX_FAILED;
		}
		if (err != CROSFP_ERR_ENROLL_OK) {
			goodix_emit(ev, GOODIX_EV_RETRY, 0);
		} else {
			goodix_emit(ev, GOODIX_EV_CAPTURE, 0);
			if (pct >= 100U)
				break;
			int stage = (int)((pct * GOODIX_ENROLL_STAGES + 50U) / 100U);

			if (stage <= last_stage)
				stage = last_stage + 1;
			if (stage >= GOODIX_ENROLL_STAGES)
				stage = GOODIX_ENROLL_STAGES - 1;
			last_stage = stage;
			goodix_emit(ev, GOODIX_EV_PROGRESS, stage);
		}

		r = crosfp_wait_finger_up(s, CROSFP_MODE_ENROLL_SESSION, -1);
		if (r < 0) {
			(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
			return r;
		}
		if ((r = crosfp_fp_mode(s, CROSFP_MODE_ENROLL_SESSION | CROSFP_MODE_ENROLL_IMAGE, NULL)) < 0) {
			(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
			return r;
		}
	}

	/* Enrollment reached 100%: read encrypted template from MCU and persist it. */
	if ((r = crosfp_fp_info(s, &info)) < 0) {
		(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
		return r;
	}
	if (info.template_valid == 0 || info.template_size == 0 ||
	    info.template_size > CROSFP_MAX_TEMPLATE_SIZE) {
		GOODIX_LOGE("crosfp: enroll finished but FP_INFO invalid (valid=%u size=%u)",
			    (unsigned int)info.template_valid, info.template_size);
		(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
		*fail = GOODIX_FAILED;
		return GOODIX_FAILED;
	}
	blob = malloc(info.template_size);
	if (!blob) {
		(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
		return -ENOMEM;
	}
	r = crosfp_download_template(s, (uint32_t)(info.template_valid - 1U), blob, info.template_size);
	if (r < 0) {
		free(blob);
		(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
		return r;
	}
	r = crosfp_store_save(uid, info.template_version, blob, info.template_size);
	free(blob);
	(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
	s->crosfp_loaded_count = 0;
	if (r < 0) {
		GOODIX_LOGE("crosfp: failed to save template %s: %d", uid, r);
		*fail = (r == -ENOSPC) ? GOODIX_NO_SPACE : GOODIX_FAILED;
		return GOODIX_FAILED;
	}
	GOODIX_LOGI("crosfp: enrolled and stored %s (%u bytes, ver=%u)",
		    uid, info.template_size, info.template_version);
	return GOODIX_OK;
}

static inline int crosfp_sync_templates(struct goodix *s, const uint32_t userid[8],
					const char *const *uids, int count)
{
	struct crosfp_resp_fp_info info = { 0 };
	bool match_cache = false;
	uint8_t *blob = NULL;
	int r;

	if ((r = crosfp_ensure_seed(s)) < 0)
		return r;
	if ((r = crosfp_fp_info(s, &info)) < 0)
		return r;

	if (s->crosfp_loaded_count > 0 &&
	    info.template_valid == s->crosfp_loaded_count &&
	    memcmp(s->crosfp_loaded_userid, userid, sizeof(s->crosfp_loaded_userid)) == 0 &&
	    (size_t)count == s->crosfp_loaded_count) {
		match_cache = true;
		for (int i = 0; i < count; i++) {
			if (strcmp(s->crosfp_loaded_uids[i], uids[i]) != 0) {
				match_cache = false;
				break;
			}
		}
	}
	if (match_cache)
		return (int)s->crosfp_loaded_count;

	if ((r = crosfp_set_context(s, userid)) < 0)
		return r;
	blob = malloc(info.template_size);
	if (!blob)
		return -ENOMEM;

	s->crosfp_loaded_count = 0;
	memcpy(s->crosfp_loaded_userid, userid, sizeof(s->crosfp_loaded_userid));
	for (int i = 0; i < count && s->crosfp_loaded_count < info.template_max &&
			s->crosfp_loaded_count < GOODIX_MAX_TEMPLATES; i++) {
		uint32_t tsize = 0, tver = 0;

		r = crosfp_store_load(uids[i], blob, info.template_size, &tsize, &tver);
		if (r < 0) {
			GOODIX_LOGW("crosfp: template %s not found/unreadable (%d); skipping", uids[i], r);
			continue;
		}
		if (tsize != info.template_size || tver != info.template_version) {
			GOODIX_LOGW("crosfp: template %s mismatch (size %u vs %u, ver %u vs %u); skipping",
				    uids[i], tsize, info.template_size, tver, info.template_version);
			continue;
		}
		if ((r = crosfp_upload_template(s, blob, tsize)) < 0) {
			GOODIX_LOGW("crosfp: failed uploading %s (%d); skipping", uids[i], r);
			continue;
		}
		snprintf(s->crosfp_loaded_uids[s->crosfp_loaded_count],
			 sizeof(s->crosfp_loaded_uids[0]), "%s", uids[i]);
		s->crosfp_loaded_count++;
	}
	free(blob);
	GOODIX_LOGI("crosfp: loaded %u/%d templates into FPMCU RAM",
		    (unsigned int)s->crosfp_loaded_count, count);
	return (int)s->crosfp_loaded_count;
}

static inline int crosfp_identify(struct goodix *s, const char *const *uids, int count,
				  const struct goodix_ev *ev, char matched[GOODIX_MAX_UID + 1],
				  int *fail)
{
	uint32_t userid[8];
	uint32_t fpe = 0, err, idx;
	int loaded, r;

	*fail = 0;
	matched[0] = 0;
	if (count <= 0)
		return -EINVAL;
	crosfp_derive_userid(uids[0], userid);
	loaded = crosfp_sync_templates(s, userid, uids, count);
	if (loaded < 0)
		return loaded;
	if (loaded == 0)
		return GOODIX_NORECORD;

	crosfp_drain_events(s);
	if ((r = crosfp_fp_mode(s, CROSFP_MODE_MATCH, NULL)) < 0)
		return r;

	r = crosfp_wait_event(s, CROSFP_MKBP_FP_MATCH, CROSFP_MODE_MATCH, -1, true, &fpe);
	if (r < 0) {
		(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
		if (r == GOODIX_SLEPT)
			s->crosfp_loaded_count = 0;
		return r;
	}

	err = CROSFP_MKBP_FP_ERRCODE(fpe);
	idx = CROSFP_MKBP_FP_MATCH_IDX(fpe);
	GOODIX_LOGI("crosfp: match event 0x%08x err=%u idx=%u", fpe, err, idx);

	if (err == CROSFP_ERR_MATCH_YES || err == CROSFP_ERR_MATCH_YES_UPDATED ||
	    err == CROSFP_ERR_MATCH_YES_UPDATE_FAILED) {
		goodix_emit(ev, GOODIX_EV_CAPTURE, 0);
		if (idx >= s->crosfp_loaded_count) {
			GOODIX_LOGE("crosfp: matched out-of-range slot %u (loaded %u)",
				    idx, (unsigned int)s->crosfp_loaded_count);
			(void)crosfp_wait_finger_up(s, 0, 2000);
			(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
			return GOODIX_NOMATCH;
		}
		if (err == CROSFP_ERR_MATCH_YES_UPDATED && s->crosfp_template_size > 0 &&
		    s->crosfp_template_size <= CROSFP_MAX_TEMPLATE_SIZE) {
			uint8_t *blob = malloc(s->crosfp_template_size);

			if (blob) {
				if (crosfp_download_template(s, idx, blob, s->crosfp_template_size) == 0) {
					if (crosfp_store_save(s->crosfp_loaded_uids[idx],
							      s->crosfp_template_version,
							      blob, s->crosfp_template_size) == 0)
						GOODIX_LOGI("crosfp: saved updated template %s",
							    s->crosfp_loaded_uids[idx]);
				}
				free(blob);
			}
		}
		snprintf(matched, GOODIX_MAX_UID + 1, "%s", s->crosfp_loaded_uids[idx]);
		(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
		return GOODIX_OK;
	}

	if (err == CROSFP_ERR_MATCH_NO_LOW_QUALITY || err == CROSFP_ERR_MATCH_NO_LOW_COVERAGE) {
		goodix_emit(ev, GOODIX_EV_RETRY, 0);
		r = crosfp_wait_finger_up(s, 0, 3000);
		(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
		return r == -ECANCELED ? -ECANCELED : GOODIX_RETRY;
	}

	if (err == CROSFP_ERR_MATCH_NO) {
		goodix_emit(ev, GOODIX_EV_CAPTURE, 0);
		/* Wait for finger lift so a resting non-matching finger does not loop into lockout. */
		r = crosfp_wait_finger_up(s, 0, 5000);
		(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
		return r == -ECANCELED ? -ECANCELED : GOODIX_NOMATCH;
	}

	s->crosfp_loaded_count = 0;
	(void)crosfp_fp_mode(s, CROSFP_MODE_NONE, NULL);
	*fail = (int)err;
	return GOODIX_FAILED;
}

static inline int crosfp_delete(struct goodix *s, const char *uid, int *fail)
{
	bool deleted = false;
	int r;

	*fail = 0;
	r = crosfp_store_delete(uid, &deleted);
	if (r < 0) {
		*fail = -r;
		return GOODIX_FAILED;
	}
	s->crosfp_loaded_count = 0;
	if (!deleted)
		return GOODIX_NORECORD;
	GOODIX_LOGI("crosfp: deleted template %s", uid);
	return GOODIX_OK;
}

static inline int crosfp_delete_template(struct goodix *s, const struct goodix_template *t, int *fail)
{
	return crosfp_delete(s, t->uid, fail);
}

#endif /* GBOS_CROSFP_H */
