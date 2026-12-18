/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Host unit tests for the FocalTech MoC (2808:a99a) protocol and template mapping. */
#define _DEFAULT_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#define FT_TID_MAP_PATH "/tmp/gbos_ft_test_tids.bin"
#include "goodix.h"

int main(void)
{
	uint8_t cmd[64];
	size_t written = 0;
	const uint8_t d = 0x78;

	assert(ft_build_cmd(cmd, sizeof(cmd), &written, 0x82, &d, 1) == 0);
	assert(written == 6);
	assert(cmd[0] == 0x02 && cmd[1] == 0x00 && cmd[2] == 0x02 && cmd[3] == 0x82 && cmd[4] == 0x78);
	assert(cmd[5] == (0x00 ^ 0x02 ^ 0x82 ^ 0x78));

	uint8_t code = 0;
	const uint8_t *pl = NULL;
	size_t plen = 0;
	uint8_t resp[] = { 0x02, 0x00, 0x02, 0x04, 0x09, (uint8_t)(0x00 ^ 0x02 ^ 0x04 ^ 0x09) };

	assert(ft_parse_resp(resp, sizeof(resp), &code, &pl, &plen) == 0);
	assert(code == 0x04 && plen == 1 && pl[0] == 0x09);
	resp[5] ^= 0xff;
	assert(ft_parse_resp(resp, sizeof(resp), &code, &pl, &plen) == -EPROTO);

	uint8_t desc[18 + 9 + 7 + 7] = { 0 };
	uint16_t pid = 0;
	uint8_t ep_in = 0, ep_out = 0;

	desc[0] = 18;
	desc[1] = 1;
	desc[8] = 0x08;
	desc[9] = 0x28;
	desc[10] = 0x9a;
	desc[11] = 0xa9;
	desc[18] = 9;
	desc[19] = 2;
	desc[27] = 7;
	desc[28] = 5;
	desc[29] = 0x81;
	desc[30] = 2;
	desc[34] = 7;
	desc[35] = 5;
	desc[36] = 0x02;
	desc[37] = 2;
	assert(ft_probe_descriptors(desc, sizeof(desc), &pid, &ep_in, &ep_out));
	assert(pid == 0xa99a && ep_in == 0x81 && ep_out == 0x02);

	desc[10] = 0x53;
	desc[11] = 0x65;
	assert(ft_probe_descriptors(desc, sizeof(desc), &pid, &ep_in, &ep_out));
	assert(pid == 0x6553 && ep_in == 0x81 && ep_out == 0x02);

	desc[10] = 0x99;
	desc[11] = 0xa9;
	assert(!ft_probe_descriptors(desc, sizeof(desc), &pid, &ep_in, &ep_out));

	struct ft_enrolled_item items[FT_MAX_FINGERS];
	struct ft_uid_list uids;

	memset(items, 0, sizeof(items));
	memset(&uids, 0, sizeof(uids));
	uids.actived[0] = 1;
	memset(uids.uid[0], 0xaa, 32);
	memcpy(items[0].uid_prefix, uids.uid[0], 8);
	memcpy(items[0].user_id, "WINHELLO-USER", 13);
	uids.actived[1] = 1;
	memset(uids.uid[1], 0xbb, 32);
	memcpy(items[1].uid_prefix, uids.uid[1], 8);
	memcpy(items[1].user_id, "GBOS-1234-u10-99", 16);

	struct goodix_template tmpls[GOODIX_MAX_TEMPLATES];
	size_t count = 0;

	ft_map_tables(items, &uids, tmpls, &count);
	assert(count == 2);
	assert(strcmp(tmpls[0].uid, "WINHELLO-USER") == 0);
	assert(strcmp(tmpls[1].uid, "GBOS-1234-u10-99") == 0);

	/* When 0xaf returns empty (e.g. 2808:6553), local tid map restores GBOS- names while keeping unnamed prints unnamed */
	unlink(FT_TID_MAP_PATH);
	unlink(FT_TID_MAP_PATH ".tmp");
	memset(items, 0, sizeof(items));
	ft_map_tables(items, &uids, tmpls, &count);
	assert(count == 2);
	assert(tmpls[0].uid_len == 0 && tmpls[1].uid_len == 0);
	ft_local_set(uids.uid[1], "GBOS-1234-u10-99");
	ft_apply_local_map(tmpls, count);
	assert(tmpls[0].uid_len == 0);
	assert(strcmp(tmpls[1].uid, "GBOS-1234-u10-99") == 0);
	ft_local_del(uids.uid[1]);
	ft_map_tables(items, &uids, tmpls, &count);
	ft_apply_local_map(tmpls, count);
	assert(tmpls[1].uid_len == 0);
	unlink(FT_TID_MAP_PATH);

	printf("FOCALTECH_UNIT_TEST_PASS\n");
	return 0;
}
