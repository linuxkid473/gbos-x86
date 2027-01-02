#define CAMERA_BRIDGE_TEST
#include "../kernel/ipu3-webcam.c"

/* Reference bit-by-bit packer for Intel IPU3 CIO2 10-bit format: 25 pixels per 32-byte block. */
static void pack_ipu3_row_ref(const uint16_t *pixels, int width, uint8_t *dst, int bpl) {
    memset(dst, 0, (size_t)bpl);
    int x = 0;
    uint8_t *blk = dst;
    while (x < width) {
        int n = (width - x >= 25) ? 25 : (width - x);
        for (int k = 0; k < n; k++) {
            uint32_t v = pixels[x + k] & 0x3ffu;
            int bit = k * 10;
            int bi = bit >> 3;
            int sh = bit & 7;
            blk[bi] |= (uint8_t)((v << sh) & 0xffu);
            blk[bi + 1] |= (uint8_t)((v >> (8 - sh)) & 0xffu);
            if (sh > 6)
                blk[bi + 2] |= (uint8_t)((v >> (16 - sh)) & 0xffu);
        }
        x += 25;
        blk += 32;
    }
}

static int test_unpack_row_width(int width) {
    int blocks = (width + 24) / 25;
    int bpl = blocks * 32;
    uint16_t *expected = calloc((size_t)width, sizeof(uint16_t));
    uint16_t *actual = calloc((size_t)width, sizeof(uint16_t));
    uint8_t *packed = calloc((size_t)bpl, 1);
    if (!expected || !actual || !packed)
        return 1;

    for (int i = 0; i < width; i++)
        expected[i] = (uint16_t)((i * 313 + 79) & 0x3ff);

    pack_ipu3_row_ref(expected, width, packed, bpl);
    unpack_ipu3_row(packed, actual, width);

    int rc = 0;
    for (int i = 0; i < width; i++) {
        if (actual[i] != expected[i]) {
            fprintf(stderr, "unpack mismatch at width=%d x=%d: got %u expected %u\n",
                    width, i, actual[i], expected[i]);
            rc = 2;
            break;
        }
    }
    free(expected);
    free(actual);
    free(packed);
    return rc;
}

static int test_quantize_ctrl(void) {
    /* OV8865 Analogue Gain on Surface Pro 6: min=128, max=2048, step=128 */
    struct ctrl_range ov8865_gain = { .ok = 1, .id = V4L2_CID_ANALOGUE_GAIN, .min = 128, .max = 2048, .step = 128, .cur = 128 };
    if (quantize_ctrl_value(&ov8865_gain, 50) != 128) return 1;
    if (quantize_ctrl_value(&ov8865_gain, 576) != 640) return 2;
    if (quantize_ctrl_value(&ov8865_gain, 575) != 512) return 3;
    if (quantize_ctrl_value(&ov8865_gain, 3000) != 2048) return 4;

    /* OV5693 Exposure: step=1 */
    struct ctrl_range ov5693_exp = { .ok = 1, .id = V4L2_CID_EXPOSURE, .min = 4, .max = 1980, .step = 1, .cur = 1000 };
    if (quantize_ctrl_value(&ov5693_exp, 1) != 4) return 5;
    if (quantize_ctrl_value(&ov5693_exp, 1234) != 1234) return 6;
    if (quantize_ctrl_value(&ov5693_exp, 5000) != 1980) return 7;
    return 0;
}

static int test_mbus_and_render_rot180(void) {
    int order = -1;
    if (mbus_to_ipu3_fourcc(MEDIA_BUS_FMT_SBGGR10_1X10, &order) != V4L2_PIX_FMT_IPU3_SBGGR10 || order != 0)
        return 1;
    if (mbus_to_ipu3_fourcc(MEDIA_BUS_FMT_SGBRG10_1X10, &order) != V4L2_PIX_FMT_IPU3_SGBRG10 || order != 1)
        return 2;
    if (mbus_to_ipu3_fourcc(MEDIA_BUS_FMT_SGRBG10_1X10, &order) != V4L2_PIX_FMT_IPU3_SGRBG10 || order != 2)
        return 3;
    if (mbus_to_ipu3_fourcc(MEDIA_BUS_FMT_SRGGB10_1X10, &order) != V4L2_PIX_FMT_IPU3_SRGGB10 || order != 3)
        return 4;

    /* Render synthetic 320x180 BGGR10 frame with bright top-left and dark bottom-right, then check rot180 flips them */
    int raw_w = 320, raw_h = 180;
    int bpl = ((raw_w + 24) / 25) * 32;
    uint8_t *packed = calloc((size_t)raw_h * (size_t)bpl, 1);
    uint16_t *row_pix = calloc((size_t)raw_w, sizeof(uint16_t));
    uint16_t *row_a = calloc(512, sizeof(uint16_t));
    uint16_t *row_b = calloc(512, sizeof(uint16_t));
    uint8_t *yuyv0 = calloc((size_t)OUT_WIDTH * OUT_HEIGHT * 2, 1);
    uint8_t *yuyv180 = calloc((size_t)OUT_WIDTH * OUT_HEIGHT * 2, 1);
    if (!packed || !row_pix || !row_a || !row_b || !yuyv0 || !yuyv180)
        return 5;

    for (int y = 0; y < raw_h; y++) {
        for (int x = 0; x < raw_w; x++)
            row_pix[x] = (y < raw_h / 2 && x < raw_w / 2) ? 900 : 80;
        pack_ipu3_row_ref(row_pix, raw_w, packed + (size_t)y * bpl, bpl);
    }

    rebuild_lut();
    /* Exercise AE/AWB loop with sfd=-1 on dark/tinted frame */
    struct ctrl_range exp_r = {0}, gain_r = {0};
    double prev_gain = g_dig_gain;
    update_ae_awb(packed, raw_w, raw_h, bpl, 0, -1, &exp_r, &gain_r, row_a, row_b);
    if (g_dig_gain < 0.8 || g_dig_gain > 4.0)
        return 7;
    g_dig_gain = prev_gain;
    rebuild_lut();
    render_yuyv(packed, raw_w, raw_h, bpl, 0, yuyv0, OUT_WIDTH, OUT_HEIGHT, false, false, row_a, row_b);
    render_yuyv(packed, raw_w, raw_h, bpl, 0, yuyv180, OUT_WIDTH, OUT_HEIGHT, true, false, row_a, row_b);

    uint8_t tl_0 = yuyv0[20 * OUT_WIDTH * 2 + 40];
    uint8_t br_0 = yuyv0[(OUT_HEIGHT - 20) * OUT_WIDTH * 2 + (OUT_WIDTH - 40) * 2];
    uint8_t tl_180 = yuyv180[20 * OUT_WIDTH * 2 + 40];
    uint8_t br_180 = yuyv180[(OUT_HEIGHT - 20) * OUT_WIDTH * 2 + (OUT_WIDTH - 40) * 2];

    int rc = 0;
    if (!(tl_0 > 200 && br_0 < 60 && tl_180 < 60 && br_180 > 200)) {
        fprintf(stderr, "rot180 check failed: tl0=%u br0=%u tl180=%u br180=%u\n", tl_0, br_0, tl_180, br_180);
        rc = 6;
    }

    free(packed);
    free(row_pix);
    free(row_a);
    free(row_b);
    free(yuyv0);
    free(yuyv180);
    return rc;
}

int main(void) {
    ipu3_test_unused_refs_();
    /* Test exact widths (multiples of 25) and Surface OV5693 (2592) & OV8865 (3264) partial-tail widths */
    const int widths[] = { 25, 50, 640, 1920, 2592, 3264 };
    for (size_t i = 0; i < sizeof(widths) / sizeof(widths[0]); i++) {
        int rc = test_unpack_row_width(widths[i]);
        if (rc != 0)
            return rc;
    }
    if (test_quantize_ctrl() != 0) {
        fprintf(stderr, "test_quantize_ctrl failed\n");
        return 10;
    }
    if (test_mbus_and_render_rot180() != 0) {
        fprintf(stderr, "test_mbus_and_render_rot180 failed\n");
        return 11;
    }
    printf("IPU3_WEBCAM_C_UNIT_TEST_PASS\n");
    return 0;
}
