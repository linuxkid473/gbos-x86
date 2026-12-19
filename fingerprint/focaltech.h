/* SPDX-License-Identifier: LGPL-2.1-or-later */
/*
 * Blocking usbfs backend for FocalTech Match-on-Chip (2808:a99a, 2808:6553) sensors.
 * Protocol and command sequences are adapted from libfprint's focaltech_moc driver.
 * No mass-erase (0xac) command is implemented, and non-GBOS templates are never deleted.
 */
#ifndef GBOS_FOCALTECH_H
#define GBOS_FOCALTECH_H

#define FT_VID 0x2808
#define FT_PID 0xa99a
#define FT_PID_6553 0x6553

static inline bool ft_pid_supported(uint16_t pid)
{
	return pid == FT_PID || pid == FT_PID_6553;
}
#define FT_MAX_FINGERS 10
#define FT_UID_PREFIX_LEN 8
#define FT_USER_ID_LEN 64
#define FT_TID_LEN 32
#define FT_MAX_CMD_DATA 1024
#define FT_RX_BUF_SIZE 1024
#ifndef FT_TID_MAP_PATH
#define FT_TID_MAP_PATH "/data/vendor/crosfp/gbos_fp/ft_tids.bin"
#endif

#define FT_CODE_OK 0x04
#define FT_CODE_DATA_FULL 0x05
#define FT_CODE_EMPTY 0x09

struct ft_local_entry {
	uint8_t used;
	uint8_t tid[FT_TID_LEN];
	char uid[FT_USER_ID_LEN + 1];
};

struct ft_enrolled_item {
	uint8_t uid_prefix[FT_UID_PREFIX_LEN];
	uint8_t user_id[FT_USER_ID_LEN];
};

struct ft_enrolled_set {
	uint8_t mode;
	struct ft_enrolled_item items[FT_MAX_FINGERS];
};

struct ft_uid_list {
	uint8_t actived[FT_MAX_FINGERS];
	uint8_t uid[FT_MAX_FINGERS][FT_TID_LEN];
};

static inline uint8_t ft_bcc(const uint8_t *data, size_t len)
{
	uint8_t bcc = 0;

	for (size_t i = 0; i < len; i++)
		bcc ^= data[i];
	return bcc;
}

static inline int ft_build_cmd(uint8_t *out, size_t out_size, size_t *written,
			       uint8_t cmd, const uint8_t *data, size_t data_len)
{
	size_t header_len = data_len + 1;
	size_t total = 4 + header_len;

	if (!out || !written || (data_len && !data) || data_len > FT_MAX_CMD_DATA || total > out_size)
		return -EINVAL;
	out[0] = 0x02;
	out[1] = (uint8_t)(header_len >> 8);
	out[2] = (uint8_t)(header_len & 0xff);
	out[3] = cmd;
	if (data_len)
		memcpy(out + 4, data, data_len);
	out[4 + data_len] = ft_bcc(out + 1, 3 + data_len);
	*written = total;
	return 0;
}

static inline int ft_parse_resp(const uint8_t *buf, size_t len, uint8_t *code,
				const uint8_t **payload, size_t *payload_len)
{
	size_t rlen;

	if (!buf || len < 5 || buf[0] != 0x02)
		return -EPROTO;
	rlen = ((size_t)buf[1] << 8) | (size_t)buf[2];
	if (rlen < 1 || 4 + rlen > len)
		return -EPROTO;
	if (ft_bcc(buf + 1, 2 + rlen) != buf[3 + rlen])
		return -EPROTO;
	*code = buf[3];
	*payload = buf + 4;
	*payload_len = rlen - 1;
	return 0;
}

static inline bool ft_probe_descriptors(const uint8_t *buf, size_t n, uint16_t *pid,
					uint8_t *ep_in, uint8_t *ep_out)
{
	size_t off;
	uint8_t in_ep = 0, out_ep = 0;

	uint16_t dev_pid;

	if (n < 18 || buf[0] < 18 || buf[1] != 1)
		return false;
	if ((uint16_t)(buf[8] | ((uint16_t)buf[9] << 8)) != FT_VID)
		return false;
	dev_pid = (uint16_t)(buf[10] | ((uint16_t)buf[11] << 8));
	if (!ft_pid_supported(dev_pid))
		return false;

	off = buf[0];
	while (off + 2 <= n) {
		uint8_t dlen = buf[off];
		uint8_t dtype = buf[off + 1];

		if (dlen < 2 || off + dlen > n)
			break;
		if (dtype == 5 && dlen >= 7 && (buf[off + 3] & 0x03) == 2) {
			uint8_t addr = buf[off + 2];

			if ((addr & 0x80) && !in_ep)
				in_ep = addr;
			else if (!(addr & 0x80) && !out_ep)
				out_ep = addr;
		}
		off += dlen;
	}
	*pid = dev_pid;
	*ep_in = in_ep ? in_ep : 0x81;
	*ep_out = out_ep ? out_ep : 0x01;
	return true;
}

static inline bool ft_probe_node(const char *path, uint16_t *pid, uint8_t *ep_in, uint8_t *ep_out)
{
	uint8_t desc[512];
	int fd, n;

	fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return false;
	n = (int)read(fd, desc, sizeof(desc));
	close(fd);
	if (n < 18)
		return false;
	return ft_probe_descriptors(desc, (size_t)n, pid, ep_in, ep_out);
}

static inline int ft_find(struct goodix *s)
{
	if (s->path[0] && ft_probe_node(s->path, &s->pid, &s->ft_ep_in, &s->ft_ep_out)) {
		s->is_focaltech = true;
		return 0;
	}
	for (int bus = 1; bus <= 32; bus++) {
		for (int dev = 1; dev <= 127; dev++) {
			snprintf(s->path, sizeof(s->path), "/dev/bus/usb/%03d/%03d", bus, dev);
			if (ft_probe_node(s->path, &s->pid, &s->ft_ep_in, &s->ft_ep_out)) {
				s->is_focaltech = true;
				return 0;
			}
		}
	}
	s->path[0] = 0;
	return -ENODEV;
}

static inline int ft_cmd(struct goodix *s, uint8_t cmd, const uint8_t *data, size_t data_len,
			 bool cancellable, uint8_t *resp_code, uint8_t *rx_buf,
			 size_t rx_buf_size, size_t *resp_len)
{
	uint8_t tx[5 + FT_MAX_CMD_DATA];
	size_t tx_len = 0;
	int n;

	if (cancellable && goodix_cancel_requested(s))
		return -ECANCELED;
	if ((n = ft_build_cmd(tx, sizeof(tx), &tx_len, cmd, data, data_len)) < 0)
		return n;

	n = goodix_bulk(s, s->ft_ep_out, tx, (unsigned int)tx_len, 1000);
	if (n < 0) {
		GOODIX_LOGE("FocalTech USB OUT cmd 0x%02x failed: %d", cmd, n);
		return n;
	}
	if ((size_t)n != tx_len) {
		s->need_reset = true;
		return -EIO;
	}

	for (int zlp = 0; zlp < 8; zlp++) {
		const uint8_t *pl = NULL;
		size_t pl_len = 0;
		unsigned int timeout = cancellable ? 250 : 1000;

		if (cancellable && goodix_cancel_requested(s))
			return -ECANCELED;
		n = goodix_bulk(s, s->ft_ep_in, rx_buf, (unsigned int)rx_buf_size, timeout);
		if (n == -ETIMEDOUT && cancellable) {
			zlp = 0;
			continue;
		}
		if (n < 0)
			return n;
		if (n == 0)
			continue;
		if (ft_parse_resp(rx_buf, (size_t)n, resp_code, &pl, &pl_len) < 0) {
			s->need_reset = true;
			GOODIX_LOGE("invalid FocalTech packet (%d bytes, cmd=0x%02x)", n, cmd);
			return -EPROTO;
		}
		if (pl_len && pl != rx_buf) {
			for (size_t i = 0; i < pl_len; i++)
				rx_buf[i] = pl[i];
		}
		*resp_len = pl_len;
		return 0;
	}
	return -EPROTO;
}

static inline int ft_release_finger(struct goodix *s)
{
	static const uint8_t d1 = 0x78;
	uint8_t rx[64], code = 0;
	size_t rlen = 0;
	int r = ft_cmd(s, 0x82, &d1, 1, false, &code, rx, sizeof(rx), &rlen);

	if (r < 0)
		return r;
	return code == FT_CODE_OK ? 0 : -EPROTO;
}

static inline int ft_open(struct goodix *s)
{
	unsigned int interface = GOODIX_INTERFACE;
	uint8_t rx[64], code = 0;
	size_t rlen = 0;
	int r;

	s->fd = open(s->path, O_RDWR | O_CLOEXEC);
	if (s->fd < 0)
		return -GOODIX_ERRNO;
	if (ioctl(s->fd, (int)GOODIX_USB_CLAIMINTERFACE, &interface) < 0) {
		r = -GOODIX_ERRNO;
		goto fail;
	}
	s->need_reset = false;

	if ((r = ft_cmd(s, 0xa5, NULL, 0, false, &code, rx, sizeof(rx), &rlen)) < 0)
		goto fail;
	if (code != FT_CODE_OK || rlen < 1) {
		r = -EPROTO;
		goto fail;
	}
	s->ft_enroll_stages = (uint8_t)(rx[0] + 1);
	if (s->ft_enroll_stages < 1 || s->ft_enroll_stages > 20)
		s->ft_enroll_stages = 10;

	if ((r = ft_release_finger(s)) < 0)
		goto fail;

	GOODIX_LOGI("FocalTech 2808:%04x ready (ep_in=0x%02x ep_out=0x%02x stages=%u)",
		    s->pid, s->ft_ep_in, s->ft_ep_out, (unsigned int)s->ft_enroll_stages);
	return 0;
fail:
	goodix_close(s);
	return r;
}

static inline int ft_settle(struct goodix *s)
{
	int r;

	if (s->fd < 0)
		return -ENODEV;
	goodix_clear_cancel(s);
	r = ft_release_finger(s);
	if (r == 0)
		s->need_reset = false;
	return r;
}

static inline int ft_wait_finger(struct goodix *s, bool want_down, int max_ms)
{
	static const uint8_t d = 0x02;
	int max_iters = want_down ? 100000 : (max_ms / 50);

	if (max_iters < 1)
		max_iters = 1;
	for (int i = 0; i < max_iters; i++) {
		uint8_t rx[64], code = 0;
		size_t rlen = 0;
		int r;

		if (goodix_cancel_requested(s))
			return -ECANCELED;
		r = ft_cmd(s, 0x80, &d, 1, want_down, &code, rx, sizeof(rx), &rlen);
		if (r < 0)
			return r;
		if (code == FT_CODE_OK && rlen >= 1) {
			bool down = (rx[0] == 0x01);
			if (down == want_down)
				return 0;
		}
		usleep(50 * 1000);
	}
	return want_down ? -ETIMEDOUT : 0;
}

static inline int ft_read_raw_tables(struct goodix *s, struct ft_enrolled_item *items,
				       struct ft_uid_list *uids, int *fail)
{
	static const uint8_t zero = 0x00;
	uint8_t rx[FT_RX_BUF_SIZE];
	uint8_t code = 0;
	size_t rlen = 0;
	int r;

	memset(items, 0, sizeof(*items) * FT_MAX_FINGERS);
	memset(uids, 0, sizeof(*uids));

	if ((r = ft_cmd(s, 0xaf, &zero, 1, false, &code, rx, sizeof(rx), &rlen)) < 0)
		return r;
	if (code != FT_CODE_OK && code != FT_CODE_EMPTY) {
		*fail = code;
		return GOODIX_FAILED;
	}
	if (code == FT_CODE_OK && rlen >= sizeof(*items) * FT_MAX_FINGERS)
		memcpy(items, rx, sizeof(*items) * FT_MAX_FINGERS);

	if ((r = ft_cmd(s, 0xab, NULL, 0, false, &code, rx, sizeof(rx), &rlen)) < 0)
		return r;
	if (code != FT_CODE_OK && code != FT_CODE_EMPTY) {
		*fail = code;
		return GOODIX_FAILED;
	}
	if (code == FT_CODE_OK && rlen >= sizeof(*uids))
		memcpy(uids, rx, sizeof(*uids));

	return GOODIX_OK;
}

static inline void ft_map_tables(const struct ft_enrolled_item *items, const struct ft_uid_list *uids,
				 struct goodix_template *templates, size_t *count)
{
	size_t n = 0;

	for (size_t i = 0; i < FT_MAX_FINGERS && n < GOODIX_MAX_TEMPLATES; i++) {
		struct goodix_template *t;
		size_t ulen = 0;

		if (uids->actived[i] == 0)
			continue;
		t = &templates[n++];
		memset(t, 0, sizeof(*t));
		memcpy(t->tid, uids->uid[i], FT_TID_LEN);

		for (size_t j = 0; j < FT_MAX_FINGERS; j++) {
			if (memcmp(items[j].uid_prefix, uids->uid[i], FT_UID_PREFIX_LEN) == 0) {
				while (ulen < GOODIX_MAX_UID && ulen < FT_USER_ID_LEN &&
				       items[j].user_id[ulen] != 0) {
					t->uid[ulen] = (char)items[j].user_id[ulen];
					ulen++;
				}
				t->uid[ulen] = 0;
				t->uid_len = ulen;
				break;
			}
		}
	}
	*count = n;
}

static inline void ft_local_load(struct ft_local_entry *entries)
{
	int fd;
	size_t total = sizeof(*entries) * FT_MAX_FINGERS;
	long n;
	int flags = O_RDONLY | O_CLOEXEC;

#ifdef O_NOFOLLOW
	flags |= O_NOFOLLOW;
#endif
	memset(entries, 0, total);
	fd = open(FT_TID_MAP_PATH, flags);
	if (fd < 0)
		return;
	n = read(fd, entries, total);
	close(fd);
	if (n != (long)total)
		memset(entries, 0, total);
}

static inline void ft_local_save(const struct ft_local_entry *entries)
{
	char tmp[256];
	size_t total = sizeof(*entries) * FT_MAX_FINGERS;
	int flags = O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC;
	int fd;
	bool ok;

	if (snprintf(tmp, sizeof(tmp), "%s.tmp", FT_TID_MAP_PATH) >= (int)sizeof(tmp))
		return;
#ifdef O_NOFOLLOW
	flags |= O_NOFOLLOW;
#endif
	fd = open(tmp, flags, 0600);
	if (fd < 0)
		return;
	ok = write(fd, entries, total) == (long)total && fsync(fd) == 0;
	close(fd);
	if (ok)
		(void)rename(tmp, FT_TID_MAP_PATH);
}

static inline void ft_local_set(const uint8_t *tid, const char *uid)
{
	struct ft_local_entry entries[FT_MAX_FINGERS];
	int free_idx = -1;
	size_t ulen = strlen(uid);

	if (ulen == 0 || ulen > FT_USER_ID_LEN)
		return;
	ft_local_load(entries);
	for (int i = 0; i < FT_MAX_FINGERS; i++) {
		if (entries[i].used && memcmp(entries[i].tid, tid, FT_TID_LEN) == 0) {
			free_idx = i;
			break;
		}
		if (!entries[i].used && free_idx < 0)
			free_idx = i;
	}
	if (free_idx < 0)
		return;
	memset(&entries[free_idx], 0, sizeof(entries[free_idx]));
	entries[free_idx].used = 1;
	memcpy(entries[free_idx].tid, tid, FT_TID_LEN);
	memcpy(entries[free_idx].uid, uid, ulen);
	ft_local_save(entries);
}

static inline void ft_local_del(const uint8_t *tid)
{
	struct ft_local_entry entries[FT_MAX_FINGERS];
	bool changed = false;

	ft_local_load(entries);
	for (int i = 0; i < FT_MAX_FINGERS; i++) {
		if (entries[i].used && memcmp(entries[i].tid, tid, FT_TID_LEN) == 0) {
			memset(&entries[i], 0, sizeof(entries[i]));
			changed = true;
		}
	}
	if (changed)
		ft_local_save(entries);
}

static inline void ft_apply_local_map(struct goodix_template *templates, size_t count)
{
	struct ft_local_entry entries[FT_MAX_FINGERS];
	bool loaded = false;

	for (size_t i = 0; i < count; i++) {
		if (templates[i].uid_len > 0)
			continue;
		if (!loaded) {
			ft_local_load(entries);
			loaded = true;
		}
		for (int j = 0; j < FT_MAX_FINGERS; j++) {
			if (!entries[j].used)
				continue;
			if (memcmp(entries[j].tid, templates[i].tid, FT_TID_LEN) == 0) {
				size_t ulen = strlen(entries[j].uid);
				if (ulen > 0 && ulen <= GOODIX_MAX_UID) {
					memcpy(templates[i].uid, entries[j].uid, ulen);
					templates[i].uid[ulen] = 0;
					templates[i].uid_len = ulen;
				}
				break;
			}
		}
	}
}

static inline int ft_list_templates(struct goodix *s, struct goodix_template *templates,
				    size_t *count, int *fail)
{
	struct ft_enrolled_item items[FT_MAX_FINGERS];
	struct ft_uid_list uids;
	int r = ft_read_raw_tables(s, items, &uids, fail);

	if (r != GOODIX_OK)
		return r;
	ft_map_tables(items, &uids, templates, count);
	ft_apply_local_map(templates, *count);
	return GOODIX_OK;
}

static inline int ft_identify(struct goodix *s, const char *const *uids, int count,
			      const struct goodix_ev *ev, char *matched, int *fail)
{
	uint8_t rx[FT_RX_BUF_SIZE], code = 0;
	size_t rlen = 0;
	struct goodix_template templates[GOODIX_MAX_TEMPLATES];
	size_t tcount = 0;
	int r, result = GOODIX_FAILED;
	bool touched = false;

	if ((r = ft_release_finger(s)) < 0)
		return r;
	if ((r = ft_wait_finger(s, true, 0)) < 0)
		return r;
	touched = true;
	goodix_emit(ev, GOODIX_EV_CAPTURE, 0);

	if ((r = ft_cmd(s, 0xa6, NULL, 0, true, &code, rx, sizeof(rx), &rlen)) < 0)
		goto done;
	if (code != FT_CODE_OK || rlen < 2) {
		GOODIX_LOGW("FocalTech identify capture failed: code=0x%02x rlen=%u", code, (unsigned int)rlen);
		*fail = code;
		goto done;
	}
	GOODIX_LOGI("FocalTech identify capture: err=%u remain=%u", (unsigned int)rx[0], (unsigned int)rx[1]);
	if (rx[0] != 0) {
		goodix_emit(ev, GOODIX_EV_RETRY, 0);
		result = GOODIX_RETRY;
		goto done;
	}

	if ((r = ft_cmd(s, 0xaa, NULL, 0, true, &code, rx, sizeof(rx), &rlen)) < 0)
		goto done;
	if (code != FT_CODE_OK || rlen < FT_TID_LEN) {
		GOODIX_LOGI("FocalTech identify match: no match (code=0x%02x rlen=%u)", code, (unsigned int)rlen);
		result = GOODIX_NOMATCH;
		goto done;
	}

	if ((r = ft_list_templates(s, templates, &tcount, fail)) != GOODIX_OK) {
		result = r;
		goto done;
	}

	{
		const char *matched_name = "(not listed)";
		(void)matched_name;
		for (size_t i = 0; i < tcount; i++) {
			if (memcmp(templates[i].tid, rx, FT_TID_LEN) == 0) {
				matched_name = templates[i].uid_len ? templates[i].uid : "(unnamed / Windows Hello)";
				if (templates[i].uid_len > 0) {
					for (int k = 0; k < count; k++) {
						if (templates[i].uid_len == strlen(uids[k]) &&
						    memcmp(templates[i].uid, uids[k], templates[i].uid_len) == 0) {
							GOODIX_LOGI("FocalTech identify matched %s (tid=%02x%02x%02x%02x)",
								    matched_name, rx[0], rx[1], rx[2], rx[3]);
							memcpy(matched, templates[i].uid, templates[i].uid_len + 1);
							result = GOODIX_OK;
							goto done;
						}
					}
				}
				break;
			}
		}
		GOODIX_LOGI("FocalTech identify tid=%02x%02x%02x%02x -> %s (rejected: not one of user's offered prints)",
			    rx[0], rx[1], rx[2], rx[3], matched_name);
	}
	result = GOODIX_NOMATCH;
done:
	if (touched && (result == GOODIX_NOMATCH || result == GOODIX_RETRY)) {
		int up = ft_wait_finger(s, false, 1500);
		if (up < 0)
			result = up;
	}
	return result;
}

static inline int ft_enroll(struct goodix *s, const char *uid, const struct goodix_ev *ev,
			    int *fail, struct goodix_template *duplicate)
{
	struct ft_enrolled_item items[FT_MAX_FINGERS];
	struct ft_uid_list uids;
	struct ft_enrolled_set set_req;
	uint8_t rx[FT_RX_BUF_SIZE], new_uid[FT_TID_LEN], code = 0;
	size_t rlen = 0, ulen = strlen(uid);
	int r, free_slot = -1, stages = s->ft_enroll_stages ? s->ft_enroll_stages : 10;

	if (duplicate)
		memset(duplicate, 0, sizeof(*duplicate));
	if (ulen > FT_USER_ID_LEN)
		return -EINVAL;

	if ((r = ft_read_raw_tables(s, items, &uids, fail)) != GOODIX_OK)
		return r;

	/* Clean any inactive metadata slot so free_slot search matches active sensor slots */
	for (int i = 0; i < FT_MAX_FINGERS; i++) {
		bool active = false;

		for (int j = 0; j < FT_MAX_FINGERS; j++) {
			if (uids.actived[j] &&
			    memcmp(items[i].uid_prefix, uids.uid[j], FT_UID_PREFIX_LEN) == 0) {
				active = true;
				break;
			}
		}
		if (!active)
			memset(&items[i], 0, sizeof(items[i]));
		if (!active && free_slot < 0)
			free_slot = i;
	}
	if (free_slot < 0) {
		*fail = GOODIX_NO_SPACE;
		return GOODIX_FAILED;
	}

	if ((r = ft_release_finger(s)) < 0)
		return r;
	if ((r = ft_cmd(s, 0xa9, NULL, 0, false, &code, rx, sizeof(rx), &rlen)) < 0)
		return r;
	if (code == FT_CODE_DATA_FULL) {
		*fail = GOODIX_NO_SPACE;
		return GOODIX_FAILED;
	}
	if (code != FT_CODE_OK || rlen < FT_TID_LEN) {
		*fail = code;
		return GOODIX_FAILED;
	}
	memcpy(new_uid, rx, FT_TID_LEN);
	GOODIX_LOGI("FocalTech enroll 0xa9: slot=%d tid=%02x%02x%02x%02x stages=%d",
		    free_slot, new_uid[0], new_uid[1], new_uid[2], new_uid[3], stages);
	memcpy(items[free_slot].uid_prefix, new_uid, FT_UID_PREFIX_LEN);
	memcpy(items[free_slot].user_id, uid, ulen);

	for (int stage = 0; stage < stages;) {
		if ((r = ft_wait_finger(s, true, 0)) < 0)
			return r;
		goodix_emit(ev, GOODIX_EV_CAPTURE, stage);
		if ((r = ft_cmd(s, 0xa6, NULL, 0, true, &code, rx, sizeof(rx), &rlen)) < 0)
			return r;
		if (code != FT_CODE_OK || rlen < 2) {
			GOODIX_LOGW("FocalTech enroll 0xa6 failed: code=0x%02x rlen=%u", code, (unsigned int)rlen);
			*fail = code;
			return GOODIX_FAILED;
		}
		GOODIX_LOGI("FocalTech enroll capture: stage=%d/%d err=%u remain=%u",
			    stage + 1, stages, (unsigned int)rx[0], (unsigned int)rx[1]);
		if (rx[0] == 0) {
			stage++;
			if (stage < stages) {
				int val = (stage * (GOODIX_ENROLL_STAGES - 1)) / stages;
				if (val < 1)
					val = 1;
				goodix_emit(ev, GOODIX_EV_PROGRESS, val);
			}
		} else {
			goodix_emit(ev, GOODIX_EV_RETRY, stage);
		}
		if (stage < stages && (r = ft_wait_finger(s, false, 600)) < 0)
			return r;
	}

	set_req.mode = 0x01;
	memcpy(set_req.items, items, sizeof(items));
	if ((r = ft_cmd(s, 0xaf, (const uint8_t *)&set_req, sizeof(set_req), false,
			&code, rx, sizeof(rx), &rlen)) < 0)
		return r;
	GOODIX_LOGI("FocalTech enroll 0xaf set: code=0x%02x", code);
	if (code != FT_CODE_OK && code != FT_CODE_EMPTY) {
		*fail = code;
		return GOODIX_FAILED;
	}
	if ((r = ft_cmd(s, 0xa3, new_uid, sizeof(new_uid), false, &code, rx, sizeof(rx), &rlen)) < 0)
		return r;
	GOODIX_LOGI("FocalTech enroll 0xa3 commit: code=0x%02x", code);
	if (code != FT_CODE_OK && code != FT_CODE_EMPTY) {
		*fail = code;
		return GOODIX_FAILED;
	}
	ft_local_set(new_uid, uid);
	return GOODIX_OK;
}

static inline int ft_delete_template(struct goodix *s, const struct goodix_template *t, int *fail)
{
	struct ft_enrolled_item items[FT_MAX_FINGERS];
	struct ft_uid_list uids;
	struct ft_enrolled_set set_req;
	struct goodix_template before[GOODIX_MAX_TEMPLATES], after[GOODIX_MAX_TEMPLATES];
	size_t nbefore = 0, nafter = 0;
	uint8_t rx[FT_RX_BUF_SIZE], code = 0;
	size_t rlen = 0;
	int r, slot = -1;

	/* Safety: never delete unnamed or non-GBOS templates (e.g. Windows Hello) */
	if (t->uid_len < 5 || memcmp(t->uid, "GBOS-", 5) != 0) {
		*fail = GOODIX_FAILED;
		return GOODIX_FAILED;
	}
	if (s->delete_blocked) {
		*fail = GOODIX_FAILED;
		return GOODIX_FAILED;
	}
	if ((r = ft_read_raw_tables(s, items, &uids, fail)) != GOODIX_OK)
		return r;
	ft_map_tables(items, &uids, before, &nbefore);

	for (int i = 0; i < FT_MAX_FINGERS; i++) {
		if (uids.actived[i] && memcmp(uids.uid[i], t->tid, FT_TID_LEN) == 0) {
			slot = i;
			break;
		}
	}
	if (slot < 0)
		return GOODIX_OK;

	/* Zero only the matching GBOS- metadata item before sending 0xa8 */
	for (int j = 0; j < FT_MAX_FINGERS; j++) {
		if (memcmp(items[j].uid_prefix, t->tid, FT_UID_PREFIX_LEN) == 0) {
			memset(&items[j], 0, sizeof(items[j]));
			break;
		}
	}
	set_req.mode = 0x01;
	memcpy(set_req.items, items, sizeof(items));
	if ((r = ft_cmd(s, 0xaf, (const uint8_t *)&set_req, sizeof(set_req), false,
			&code, rx, sizeof(rx), &rlen)) < 0)
		return r;

	if ((r = ft_cmd(s, 0xa8, t->tid, FT_TID_LEN, false, &code, rx, sizeof(rx), &rlen)) < 0)
		return r;
	if (code != FT_CODE_OK && code != FT_CODE_EMPTY) {
		*fail = code;
		return GOODIX_FAILED;
	}
	ft_local_del(t->tid);

	if ((r = ft_list_templates(s, after, &nafter, fail)) != GOODIX_OK)
		return r;
	for (size_t i = 0; i < nbefore; i++) {
		bool kept = false;
		if (memcmp(before[i].tid, t->tid, FT_TID_LEN) == 0)
			continue;
		for (size_t j = 0; j < nafter && !kept; j++)
			kept = memcmp(after[j].tid, before[i].tid, FT_TID_LEN) == 0;
		if (!kept) {
			s->delete_blocked = true;
			*fail = GOODIX_FAILED;
			return GOODIX_FAILED;
		}
	}
	return GOODIX_OK;
}

static inline int ft_delete(struct goodix *s, const char *uid, int *fail)
{
	struct goodix_template templates[GOODIX_MAX_TEMPLATES];
	size_t count = 0;
	int r;

	if ((r = ft_list_templates(s, templates, &count, fail)) != GOODIX_OK)
		return r;
	for (size_t i = 0; i < count; i++) {
		if (templates[i].uid_len == strlen(uid) &&
		    memcmp(uid, templates[i].uid, templates[i].uid_len) == 0)
			return ft_delete_template(s, &templates[i], fail);
	}
	return GOODIX_NORECORD;
}

#endif
