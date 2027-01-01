/*
 * ipu3-webcam.c — Intel IPU3 CIO2 raw 10-bit Bayer -> v4l2loopback YUYV bridge
 * for Microsoft Surface Pro 4/5/6/7 (OV5693 front, OV8865 rear + DW9719 AF) and
 * other Intel Skylake/Kaby Lake IPU3 tablets.
 *
 * Modes:
 *   ipu3-webcam --diag [/dev/media0]
 *       Print media controller topology, subdevs, formats and controls.
 *   ipu3-webcam --list [/dev/media0]
 *       List discovered CSI2-linked sensors as: <sensor_prefix>\t<entity_name>\t<cio2_video_dev>
 *   ipu3-webcam /dev/media0 <sensor_prefix> /dev/video_out [--rotate-180] [--mirror]
 *       Stream on-demand (sensor powered off & LED off while no V4L2 reader has /dev/video_out open).
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/media-bus-format.h>
#include <linux/media.h>
#include <linux/v4l2-subdev.h>
#include <linux/videodev2.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>

#ifndef V4L2_PIX_FMT_IPU3_SBGGR10
#define V4L2_PIX_FMT_IPU3_SBGGR10 v4l2_fourcc('i', 'p', '3', 'b')
#define V4L2_PIX_FMT_IPU3_SGBRG10 v4l2_fourcc('i', 'p', '3', 'g')
#define V4L2_PIX_FMT_IPU3_SGRBG10 v4l2_fourcc('i', 'p', '3', 'G')
#define V4L2_PIX_FMT_IPU3_SRGGB10 v4l2_fourcc('i', 'p', '3', 'r')
#endif
#ifndef V4L2_CID_CAMERA_SENSOR_ROTATION
#define V4L2_CID_CAMERA_SENSOR_ROTATION 0x009a0923
#endif

#define OUT_WIDTH 1920
#define OUT_HEIGHT 1080
#define NUM_BUFFERS 8
#define BLACK_LEVEL 64
#define MAX_RAW_VAL (1023 - BLACK_LEVEL)
#define DEFAULT_GAMMA 2.2
#define CID_READERS ((V4L2_CID_USER_BASE | 0xf000) + 4)
#define CIO2_LOCK_PATH "/data/local/tmp/ipu3-cio2.lock"

static volatile sig_atomic_t g_running = 1;
static void sig_handler(int sig) {
    (void)sig;
    g_running = 0;
}

static int is_capture_client_active(int out_fd) {
    struct v4l2_control c;
    memset(&c, 0, sizeof(c));
    c.id = CID_READERS;
    if (ioctl(out_fd, VIDIOC_G_CTRL, &c) == 0)
        return c.value;
    return 1;
}

struct media_graph {
    struct media_v2_topology topo;
    struct media_v2_entity *entities;
    struct media_v2_interface *interfaces;
    struct media_v2_pad *pads;
    struct media_v2_link *links;
};

static int load_graph(int mfd, struct media_graph *g) {
    memset(g, 0, sizeof(*g));
    if (ioctl(mfd, MEDIA_IOC_G_TOPOLOGY, &g->topo) < 0)
        return -1;
    g->entities = calloc(g->topo.num_entities ? g->topo.num_entities : 1, sizeof(*g->entities));
    g->interfaces = calloc(g->topo.num_interfaces ? g->topo.num_interfaces : 1, sizeof(*g->interfaces));
    g->pads = calloc(g->topo.num_pads ? g->topo.num_pads : 1, sizeof(*g->pads));
    g->links = calloc(g->topo.num_links ? g->topo.num_links : 1, sizeof(*g->links));
    if (!g->entities || !g->interfaces || !g->pads || !g->links)
        return -1;
    g->topo.ptr_entities = (uintptr_t)g->entities;
    g->topo.ptr_interfaces = (uintptr_t)g->interfaces;
    g->topo.ptr_pads = (uintptr_t)g->pads;
    g->topo.ptr_links = (uintptr_t)g->links;
    return ioctl(mfd, MEDIA_IOC_G_TOPOLOGY, &g->topo);
}

static void free_graph(struct media_graph *g) {
    free(g->entities);
    free(g->interfaces);
    free(g->pads);
    free(g->links);
    memset(g, 0, sizeof(*g));
}

static const struct media_v2_entity *find_entity(const struct media_graph *g, uint32_t id) {
    for (uint32_t i = 0; i < g->topo.num_entities; i++)
        if (g->entities[i].id == id)
            return &g->entities[i];
    return NULL;
}

static const struct media_v2_pad *find_pad(const struct media_graph *g, uint32_t id) {
    for (uint32_t i = 0; i < g->topo.num_pads; i++)
        if (g->pads[i].id == id)
            return &g->pads[i];
    return NULL;
}

static int resolve_entity_devnode(const struct media_graph *g, uint32_t entity_id, char *out, size_t out_sz) {
    for (uint32_t i = 0; i < g->topo.num_links; i++) {
        const struct media_v2_link *l = &g->links[i];
        if ((l->flags & MEDIA_LNK_FL_LINK_TYPE) != MEDIA_LNK_FL_INTERFACE_LINK || l->sink_id != entity_id)
            continue;
        for (uint32_t j = 0; j < g->topo.num_interfaces; j++) {
            const struct media_v2_interface *in = &g->interfaces[j];
            if (in->id != l->source_id)
                continue;
            char sys[96], line[256];
            snprintf(sys, sizeof(sys), "/sys/dev/char/%u:%u/uevent", in->devnode.major, in->devnode.minor);
            FILE *f = fopen(sys, "r");
            if (!f)
                return -1;
            while (fgets(line, sizeof(line), f)) {
                if (strncmp(line, "DEVNAME=", 8) != 0)
                    continue;
                char *nm = line + 8;
                nm[strcspn(nm, "\r\n")] = 0;
                fclose(f);
                if (snprintf(out, out_sz, "/dev/%s", nm) >= (int)out_sz)
                    return -1;
                return 0;
            }
            fclose(f);
            return -1;
        }
    }
    return -1;
}

struct cio2_route {
    char sensor_entity[64];
    char sensor_subdev[64];
    char csi_subdev[64];
    char video_dev[64];
    char vcm_subdev[64];
    uint32_t csi_entity_id;
    uint32_t video_entity_id;
    uint16_t csi_src_pad;
    uint16_t video_sink_pad;
};

static int find_cio2_route(int mfd, const struct media_graph *g, const char *sensor_prefix, struct cio2_route *r) {
    memset(r, 0, sizeof(*r));
    size_t pfx_len = strlen(sensor_prefix);

    /* Optional VCM autofocus lens discovery (dw9719 / dw9714) */
    for (uint32_t i = 0; i < g->topo.num_entities; i++) {
        const struct media_v2_entity *e = &g->entities[i];
        if (strncasecmp(e->name, "dw97", 4) == 0) {
            resolve_entity_devnode(g, e->id, r->vcm_subdev, sizeof(r->vcm_subdev));
        }
    }

    for (uint32_t i = 0; i < g->topo.num_entities; i++) {
        const struct media_v2_entity *se = &g->entities[i];
        if (strncasecmp(se->name, sensor_prefix, pfx_len) != 0 ||
            (se->name[pfx_len] != ' ' && se->name[pfx_len] != '\0'))
            continue;

        /* Follow sensor -> ipu3-csi2 link */
        for (uint32_t li = 0; li < g->topo.num_links; li++) {
            const struct media_v2_link *l = &g->links[li];
            if ((l->flags & MEDIA_LNK_FL_LINK_TYPE) != MEDIA_LNK_FL_DATA_LINK)
                continue;
            const struct media_v2_pad *sp = find_pad(g, l->source_id);
            const struct media_v2_pad *dp = find_pad(g, l->sink_id);
            if (!sp || !dp || sp->entity_id != se->id)
                continue;
            const struct media_v2_entity *csi = find_entity(g, dp->entity_id);
            if (!csi || strncmp(csi->name, "ipu3-csi2 ", 10) != 0)
                continue;

            /* Enable sensor -> ipu3-csi2 if not already immutable/enabled */
            if (!(l->flags & MEDIA_LNK_FL_ENABLED) && !(l->flags & MEDIA_LNK_FL_IMMUTABLE)) {
                struct media_link_desc ld;
                memset(&ld, 0, sizeof(ld));
                ld.source.entity = se->id;
                ld.source.index = sp->index;
                ld.source.flags = MEDIA_PAD_FL_SOURCE;
                ld.sink.entity = csi->id;
                ld.sink.index = dp->index;
                ld.sink.flags = MEDIA_PAD_FL_SINK;
                ld.flags = MEDIA_LNK_FL_ENABLED;
                ioctl(mfd, MEDIA_IOC_SETUP_LINK, &ld);
            }

            /* Follow ipu3-csi2 -> ipu3-cio2 video node */
            for (uint32_t lj = 0; lj < g->topo.num_links; lj++) {
                const struct media_v2_link *l2 = &g->links[lj];
                if ((l2->flags & MEDIA_LNK_FL_LINK_TYPE) != MEDIA_LNK_FL_DATA_LINK)
                    continue;
                const struct media_v2_pad *sp2 = find_pad(g, l2->source_id);
                const struct media_v2_pad *dp2 = find_pad(g, l2->sink_id);
                if (!sp2 || !dp2 || sp2->entity_id != csi->id)
                    continue;
                const struct media_v2_entity *vid = find_entity(g, dp2->entity_id);
                if (!vid || strncmp(vid->name, "ipu3-cio2 ", 10) != 0)
                    continue;

                snprintf(r->sensor_entity, sizeof(r->sensor_entity), "%s", se->name);
                r->csi_entity_id = csi->id;
                r->video_entity_id = vid->id;
                r->csi_src_pad = sp2->index;
                r->video_sink_pad = dp2->index;
                if (resolve_entity_devnode(g, se->id, r->sensor_subdev, sizeof(r->sensor_subdev)) == 0 &&
                    resolve_entity_devnode(g, csi->id, r->csi_subdev, sizeof(r->csi_subdev)) == 0 &&
                    resolve_entity_devnode(g, vid->id, r->video_dev, sizeof(r->video_dev)) == 0) {
                    return 0;
                }
            }
        }
    }
    return -1;
}

static int dump_diag(const char *media_dev) {
    int mfd = open(media_dev, O_RDONLY);
    if (mfd < 0) {
        fprintf(stderr, "open %s: %s\n", media_dev, strerror(errno));
        return 1;
    }
    struct media_device_info info;
    memset(&info, 0, sizeof(info));
    if (ioctl(mfd, MEDIA_IOC_DEVICE_INFO, &info) == 0) {
        printf("media_device=%s driver=%s model=%s bus=%s\n",
               media_dev, info.driver, info.model, info.bus_info);
    }
    struct media_graph g;
    if (load_graph(mfd, &g) == 0) {
        for (uint32_t i = 0; i < g.topo.num_entities; i++) {
            char dev[64] = "-";
            resolve_entity_devnode(&g, g.entities[i].id, dev, sizeof(dev));
            printf("entity id=%u fn=0x%x name='%s' dev=%s\n",
                   g.entities[i].id, g.entities[i].function, g.entities[i].name, dev);
            if (strncmp(dev, "/dev/v4l-subdev", 15) == 0) {
                int sfd = open(dev, O_RDONLY);
                if (sfd >= 0) {
                    struct v4l2_subdev_format sf;
                    memset(&sf, 0, sizeof(sf));
                    sf.which = V4L2_SUBDEV_FORMAT_ACTIVE;
                    sf.pad = 0;
                    if (ioctl(sfd, VIDIOC_SUBDEV_G_FMT, &sf) == 0) {
                        printf("  pad0 active: %ux%u code=0x%x\n",
                               sf.format.width, sf.format.height, sf.format.code);
                    }
                    struct v4l2_queryctrl qc;
                    memset(&qc, 0, sizeof(qc));
                    qc.id = V4L2_CTRL_FLAG_NEXT_CTRL;
                    while (ioctl(sfd, VIDIOC_QUERYCTRL, &qc) == 0) {
                        if (!(qc.flags & V4L2_CTRL_FLAG_DISABLED)) {
                            printf("  ctrl id=0x%08x '%s' min=%d max=%d step=%d def=%d\n",
                                   qc.id, qc.name, qc.minimum, qc.maximum, qc.step, qc.default_value);
                        }
                        qc.id |= V4L2_CTRL_FLAG_NEXT_CTRL;
                    }
                    close(sfd);
                }
            }
        }
        for (uint32_t i = 0; i < g.topo.num_links; i++) {
            const struct media_v2_link *l = &g.links[i];
            if ((l->flags & MEDIA_LNK_FL_LINK_TYPE) != MEDIA_LNK_FL_DATA_LINK)
                continue;
            const struct media_v2_pad *sp = find_pad(&g, l->source_id);
            const struct media_v2_pad *dp = find_pad(&g, l->sink_id);
            const struct media_v2_entity *se = sp ? find_entity(&g, sp->entity_id) : NULL;
            const struct media_v2_entity *de = dp ? find_entity(&g, dp->entity_id) : NULL;
            printf("link '%s':%u -> '%s':%u flags=0x%x\n",
                   se ? se->name : "?", sp ? sp->index : 0,
                   de ? de->name : "?", dp ? dp->index : 0, l->flags);
        }
        free_graph(&g);
    }
    close(mfd);
    return 0;
}

static int list_sensors(const char *media_dev) {
    int mfd = open(media_dev, O_RDONLY);
    if (mfd < 0)
        return 1;
    struct media_graph g;
    if (load_graph(mfd, &g) < 0) {
        close(mfd);
        return 1;
    }
    for (uint32_t i = 0; i < g.topo.num_entities; i++) {
        const struct media_v2_entity *se = &g.entities[i];
        if (strncmp(se->name, "ipu3-", 5) == 0 || strncasecmp(se->name, "dw97", 4) == 0)
            continue;
        char prefix[64];
        snprintf(prefix, sizeof(prefix), "%s", se->name);
        char *sp = strchr(prefix, ' ');
        if (sp)
            *sp = '\0';
        struct cio2_route r;
        if (find_cio2_route(mfd, &g, prefix, &r) == 0) {
            printf("%s\t%s\t%s\n", prefix, r.sensor_entity, r.video_dev);
        }
    }
    free_graph(&g);
    close(mfd);
    return 0;
}

static uint32_t mbus_to_ipu3_fourcc(uint32_t code, int *bayer_order) {
    /*
     * bayer_order encodes the 2x2 tile channels (0=R, 1=G, 2=B):
     *   0: BGGR  (row0: B G, row1: G R)
     *   1: GBRG  (row0: G B, row1: R G)
     *   2: GRBG  (row0: G R, row1: B G)
     *   3: RGGB  (row0: R G, row1: G B)
     */
    switch (code) {
    case MEDIA_BUS_FMT_SBGGR10_1X10:
        *bayer_order = 0;
        return V4L2_PIX_FMT_IPU3_SBGGR10;
    case MEDIA_BUS_FMT_SGBRG10_1X10:
        *bayer_order = 1;
        return V4L2_PIX_FMT_IPU3_SGBRG10;
    case MEDIA_BUS_FMT_SGRBG10_1X10:
        *bayer_order = 2;
        return V4L2_PIX_FMT_IPU3_SGRBG10;
    case MEDIA_BUS_FMT_SRGGB10_1X10:
        *bayer_order = 3;
        return V4L2_PIX_FMT_IPU3_SRGGB10;
    default:
        *bayer_order = 0;
        return 0;
    }
}

/* Unpack one IPU3 CIO2 row: 25 10-bit pixels packed into each 32-byte block (250 bits + 6 unused MSB bits). */
static void unpack_ipu3_row(const uint8_t *src_row, uint16_t *dst_row, int width) {
    int x = 0;
    const uint8_t *blk = src_row;
    while (x + 25 <= width) {
        uint64_t w0, w1, w2, w3;
        memcpy(&w0, blk + 0, 8);
        memcpy(&w1, blk + 8, 8);
        memcpy(&w2, blk + 16, 8);
        memcpy(&w3, blk + 24, 8);
        uint16_t *d = dst_row + x;
        d[0]  = (uint16_t)((w0 >>  0) & 0x3ffu);
        d[1]  = (uint16_t)((w0 >> 10) & 0x3ffu);
        d[2]  = (uint16_t)((w0 >> 20) & 0x3ffu);
        d[3]  = (uint16_t)((w0 >> 30) & 0x3ffu);
        d[4]  = (uint16_t)((w0 >> 40) & 0x3ffu);
        d[5]  = (uint16_t)((w0 >> 50) & 0x3ffu);
        d[6]  = (uint16_t)(((w0 >> 60) | (w1 << 4)) & 0x3ffu);
        d[7]  = (uint16_t)((w1 >>  6) & 0x3ffu);
        d[8]  = (uint16_t)((w1 >> 16) & 0x3ffu);
        d[9]  = (uint16_t)((w1 >> 26) & 0x3ffu);
        d[10] = (uint16_t)((w1 >> 36) & 0x3ffu);
        d[11] = (uint16_t)((w1 >> 46) & 0x3ffu);
        d[12] = (uint16_t)(((w1 >> 56) | (w2 << 8)) & 0x3ffu);
        d[13] = (uint16_t)((w2 >>  2) & 0x3ffu);
        d[14] = (uint16_t)((w2 >> 12) & 0x3ffu);
        d[15] = (uint16_t)((w2 >> 22) & 0x3ffu);
        d[16] = (uint16_t)((w2 >> 32) & 0x3ffu);
        d[17] = (uint16_t)((w2 >> 42) & 0x3ffu);
        d[18] = (uint16_t)((w2 >> 52) & 0x3ffu);
        d[19] = (uint16_t)(((w2 >> 62) | (w3 << 2)) & 0x3ffu);
        d[20] = (uint16_t)((w3 >>  8) & 0x3ffu);
        d[21] = (uint16_t)((w3 >> 18) & 0x3ffu);
        d[22] = (uint16_t)((w3 >> 28) & 0x3ffu);
        d[23] = (uint16_t)((w3 >> 38) & 0x3ffu);
        d[24] = (uint16_t)((w3 >> 48) & 0x3ffu);
        x += 25;
        blk += 32;
    }
    for (int k = 0; x + k < width; k++) {
        int bit = k * 10;
        int bi = bit >> 3;
        int sh = bit & 7;
        uint32_t w = (uint32_t)blk[bi] | ((uint32_t)blk[bi + 1] << 8);
        dst_row[x + k] = (uint16_t)((w >> sh) & 0x3ffu);
    }
}

static uint8_t lut_r[1024], lut_g[1024], lut_b[1024];
static double g_wb_r = 1.95, g_wb_g = 1.0, g_wb_b = 1.85;
static double g_dig_gain = 1.25;

static void rebuild_lut(void) {
    for (int i = 0; i < 1024; i++) {
        int val = (i > BLACK_LEVEL) ? (i - BLACK_LEVEL) : 0;
        double norm = (double)val / (double)MAX_RAW_VAL;
        double r = norm * g_dig_gain * g_wb_r;
        double g = norm * g_dig_gain * g_wb_g;
        double b = norm * g_dig_gain * g_wb_b;
        if (r > 1.0) r = 1.0;
        if (g > 1.0) g = 1.0;
        if (b > 1.0) b = 1.0;
        lut_r[i] = (uint8_t)(pow(r, 1.0 / DEFAULT_GAMMA) * 255.0 + 0.5);
        lut_g[i] = (uint8_t)(pow(g, 1.0 / DEFAULT_GAMMA) * 255.0 + 0.5);
        lut_b[i] = (uint8_t)(pow(b, 1.0 / DEFAULT_GAMMA) * 255.0 + 0.5);
    }
}

struct ctrl_range {
    int ok;
    uint32_t id;
    int min, max, step, cur;
};

static void query_ctrl_range(int sfd, uint32_t id, struct ctrl_range *cr) {
    memset(cr, 0, sizeof(*cr));
    struct v4l2_queryctrl qc;
    memset(&qc, 0, sizeof(qc));
    qc.id = id;
    if (ioctl(sfd, VIDIOC_QUERYCTRL, &qc) == 0 && !(qc.flags & V4L2_CTRL_FLAG_DISABLED)) {
        cr->ok = 1;
        cr->id = id;
        cr->min = qc.minimum;
        cr->max = qc.maximum;
        cr->step = qc.step > 0 ? qc.step : 1;
        cr->cur = qc.default_value;
        struct v4l2_control c = { .id = id };
        if (ioctl(sfd, VIDIOC_G_CTRL, &c) == 0)
            cr->cur = c.value;
    }
}

static int quantize_ctrl_value(const struct ctrl_range *cr, int val) {
    if (val < cr->min) val = cr->min;
    if (val > cr->max) val = cr->max;
    if (cr->step > 1) {
        val = cr->min + ((val - cr->min + cr->step / 2) / cr->step) * cr->step;
        if (val > cr->max) val -= cr->step;
        if (val < cr->min) val = cr->min;
    }
    return val;
}

static void set_ctrl_clamped(int sfd, struct ctrl_range *cr, int val) {
    if (!cr->ok || !cr->id)
        return;
    val = quantize_ctrl_value(cr, val);
    struct v4l2_control c = { .id = cr->id, .value = val };
    if (ioctl(sfd, VIDIOC_S_CTRL, &c) == 0)
        cr->cur = val;
}

static inline void decode_2x2(int bayer_order, uint16_t p00, uint16_t p01, uint16_t p10, uint16_t p11,
                              uint16_t *r, uint16_t *g0, uint16_t *g1, uint16_t *b) {
    switch (bayer_order) {
    case 0: /* BGGR */
        *b = p00; *g0 = p01; *g1 = p10; *r = p11;
        break;
    case 1: /* GBRG */
        *g0 = p00; *b = p01; *r = p10; *g1 = p11;
        break;
    case 2: /* GRBG */
        *g0 = p00; *r = p01; *b = p10; *g1 = p11;
        break;
    default: /* RGGB */
        *r = p00; *g0 = p01; *g1 = p10; *b = p11;
        break;
    }
}

static void update_ae_awb(const uint8_t *packed, int raw_w, int raw_h, int bpl, int bayer_order,
                          int sfd, struct ctrl_range *exp_r, struct ctrl_range *gain_r,
                          uint16_t *tmp_r0, uint16_t *tmp_r1) {
    uint64_t sum_r = 0, sum_g = 0, sum_b = 0, cnt = 0;
    int y0 = raw_h / 6, y1 = (raw_h * 5) / 6;
    int x0 = (raw_w / 6) & ~1, x1 = ((raw_w * 5) / 6) & ~1;

    for (int y = y0 & ~1; y + 1 < y1; y += 16) {
        unpack_ipu3_row(packed + (size_t)y * bpl, tmp_r0, raw_w);
        unpack_ipu3_row(packed + (size_t)(y + 1) * bpl, tmp_r1, raw_w);
        for (int x = x0; x + 1 < x1; x += 16) {
            uint16_t r, g0, g1, b;
            decode_2x2(bayer_order, tmp_r0[x], tmp_r0[x + 1], tmp_r1[x], tmp_r1[x + 1], &r, &g0, &g1, &b);
            int vr = (r > BLACK_LEVEL) ? (r - BLACK_LEVEL) : 0;
            int vg = (((int)g0 + (int)g1) / 2 > BLACK_LEVEL) ? (((int)g0 + (int)g1) / 2 - BLACK_LEVEL) : 0;
            int vb = (b > BLACK_LEVEL) ? (b - BLACK_LEVEL) : 0;
            sum_r += (uint64_t)vr;
            sum_g += (uint64_t)vg;
            sum_b += (uint64_t)vb;
            cnt++;
        }
    }
    if (!cnt)
        return;

    double avg_g = (double)sum_g / (double)cnt;
    double target_g = 0.20 * MAX_RAW_VAL; /* ~190 raw counts above black */
    if (avg_g < 1.0) avg_g = 1.0;
    double ratio = target_g / avg_g;
    if (ratio < 0.85 || ratio > 1.18) {
        double step = ratio;
        if (step > 1.5) step = 1.5;
        if (step < 0.65) step = 0.65;
        if (exp_r->ok && sfd >= 0) {
            int new_exp = (int)(exp_r->cur * step + 0.5);
            if (new_exp == exp_r->cur && step > 1.0) new_exp += exp_r->step;
            if (new_exp == exp_r->cur && step < 1.0) new_exp -= exp_r->step;
            if (new_exp > exp_r->max && gain_r->ok) {
                set_ctrl_clamped(sfd, exp_r, exp_r->max);
                int new_gain = (int)(gain_r->cur * step + 0.5);
                if (new_gain - gain_r->cur < gain_r->step && step > 1.0)
                    new_gain = gain_r->cur + gain_r->step;
                set_ctrl_clamped(sfd, gain_r, new_gain);
            } else if (new_exp < exp_r->max / 2 && gain_r->ok && gain_r->cur > gain_r->min) {
                int new_gain = (int)(gain_r->cur * step + 0.5);
                if (gain_r->cur - new_gain < gain_r->step && step < 1.0)
                    new_gain = gain_r->cur - gain_r->step;
                set_ctrl_clamped(sfd, gain_r, new_gain);
            } else {
                set_ctrl_clamped(sfd, exp_r, new_exp);
            }
        }
        /* Residual digital trim when sensor controls hit bounds */
        if (avg_g * g_dig_gain < target_g * 0.7) {
            g_dig_gain *= 1.15;
            if (g_dig_gain > 4.0) g_dig_gain = 4.0;
        } else if (avg_g * g_dig_gain > target_g * 1.35) {
            g_dig_gain *= 0.88;
            if (g_dig_gain < 0.8) g_dig_gain = 0.8;
        }
    }

    if (sum_r > cnt * 8 && sum_b > cnt * 8 && sum_g > cnt * 12) {
        double wr = (double)sum_g / (double)sum_r;
        double wb = (double)sum_g / (double)sum_b;
        if (wr < 0.8) wr = 0.8; else if (wr > 3.2) wr = 3.2;
        if (wb < 0.8) wb = 0.8; else if (wb > 3.2) wb = 3.2;
        g_wb_r = 0.85 * g_wb_r + 0.15 * wr;
        g_wb_b = 0.85 * g_wb_b + 0.15 * wb;
    }
    rebuild_lut();
}

static void render_yuyv(const uint8_t *packed, int raw_w, int raw_h, int bpl, int bayer_order,
                        uint8_t *out_yuyv, int out_w, int out_h, bool rot180, bool mirror,
                        uint16_t *row_a, uint16_t *row_b) {
    /* Center-crop raw sensor to match target aspect ratio (16:9 or 4:3) */
    double out_aspect = (double)out_w / (double)out_h;
    double raw_aspect = (double)raw_w / (double)raw_h;
    int crop_w = raw_w, crop_h = raw_h;
    if (out_aspect > raw_aspect) {
        crop_h = (int)(raw_w / out_aspect) & ~1;
    } else {
        crop_w = (int)(raw_h * out_aspect) & ~1;
    }
    if (crop_w < 2) crop_w = raw_w & ~1;
    if (crop_h < 2) crop_h = raw_h & ~1;
    int x_off = ((raw_w - crop_w) / 2) & ~1;
    int y_off = ((raw_h - crop_h) / 2) & ~1;

    int rx_map[OUT_WIDTH];
    bool flip_x = rot180 ^ mirror;
    for (int x = 0; x < out_w; x += 2) {
        int sx = flip_x ? (out_w - 2 - x) : x;
        int rx = (x_off + (sx * crop_w) / out_w) & ~1;
        if (rx + 1 >= raw_w) rx = (raw_w - 2) & ~1;
        rx_map[x] = rx;
    }

    int cached_ry = -1;
    for (int y = 0; y < out_h; y++) {
        int sy = rot180 ? (out_h - 1 - y) : y;
        int ry = (y_off + (sy * crop_h) / out_h) & ~1;
        if (ry + 1 >= raw_h) ry = (raw_h - 2) & ~1;
        if (ry != cached_ry) {
            unpack_ipu3_row(packed + (size_t)ry * bpl, row_a, raw_w);
            unpack_ipu3_row(packed + (size_t)(ry + 1) * bpl, row_b, raw_w);
            cached_ry = ry;
        }
        uint8_t *dst = out_yuyv + (size_t)y * out_w * 2;
        for (int x = 0; x < out_w; x += 2) {
            int rx = rx_map[x];

            uint16_t r16, g0_16, g1_16, b16;
            decode_2x2(bayer_order, row_a[rx], row_a[rx + 1], row_b[rx], row_b[rx + 1],
                       &r16, &g0_16, &g1_16, &b16);

            uint8_t r0 = lut_r[r16 & 1023];
            uint8_t g0 = lut_g[g0_16 & 1023];
            uint8_t g1 = lut_g[g1_16 & 1023];
            uint8_t b0 = lut_b[b16 & 1023];
            int g_avg = (g0 + g1) >> 1;

            int y0 = (77 * r0 + 150 * g0 + 29 * b0 + 128) >> 8;
            int y1 = (77 * r0 + 150 * g1 + 29 * b0 + 128) >> 8;
            if (y0 < 0) y0 = 0; else if (y0 > 255) y0 = 255;
            if (y1 < 0) y1 = 0; else if (y1 > 255) y1 = 255;

            int u = 128 + ((-43 * r0 - 85 * g_avg + 128 * b0) >> 8);
            int v = 128 + ((128 * r0 - 107 * g_avg - 21 * b0) >> 8);
            if (u < 0) u = 0; else if (u > 255) u = 255;
            if (v < 0) v = 0; else if (v > 255) v = 255;

            dst[x * 2 + 0] = (uint8_t)(flip_x ? y1 : y0);
            dst[x * 2 + 1] = (uint8_t)u;
            dst[x * 2 + 2] = (uint8_t)(flip_x ? y0 : y1);
            dst[x * 2 + 3] = (uint8_t)v;
        }
    }
}

struct mmap_buf {
    void *start;
    size_t length;
};

static int configure_cio2_pipeline(const char *media_dev, const struct cio2_route *r,
                                   uint32_t *out_w, uint32_t *out_h, uint32_t *out_fourcc, int *bayer_order,
                                   struct ctrl_range *exp_r, struct ctrl_range *gain_r, int *sensor_rot) {
    int mfd = open(media_dev, O_RDWR);
    if (mfd >= 0) {
        struct media_link_desc ld;
        memset(&ld, 0, sizeof(ld));
        ld.source.entity = r->csi_entity_id;
        ld.source.index = r->csi_src_pad;
        ld.source.flags = MEDIA_PAD_FL_SOURCE;
        ld.sink.entity = r->video_entity_id;
        ld.sink.index = r->video_sink_pad;
        ld.sink.flags = MEDIA_PAD_FL_SINK;
        ld.flags = MEDIA_LNK_FL_ENABLED;
        ioctl(mfd, MEDIA_IOC_SETUP_LINK, &ld);
        close(mfd);
    }

    int sfd = open(r->sensor_subdev, O_RDWR);
    if (sfd < 0) {
        fprintf(stderr, "open sensor subdev %s: %s\n", r->sensor_subdev, strerror(errno));
        return -1;
    }

    struct v4l2_subdev_format sfmt;
    memset(&sfmt, 0, sizeof(sfmt));
    sfmt.which = V4L2_SUBDEV_FORMAT_ACTIVE;
    sfmt.pad = 0;
    if (ioctl(sfd, VIDIOC_SUBDEV_G_FMT, &sfmt) < 0) {
        close(sfd);
        return -1;
    }

    /* Pick smallest native sensor mode >= 1920x1080 if multiple sizes exist, else largest */
    uint32_t best_w = sfmt.format.width, best_h = sfmt.format.height, code = sfmt.format.code;
    struct v4l2_subdev_frame_size_enum fse;
    memset(&fse, 0, sizeof(fse));
    fse.which = V4L2_SUBDEV_FORMAT_ACTIVE;
    fse.code = code;
    uint32_t cand_w = 0, cand_h = 0;
    for (uint32_t idx = 0; idx < 16; idx++) {
        fse.index = idx;
        if (ioctl(sfd, VIDIOC_SUBDEV_ENUM_FRAME_SIZE, &fse) < 0)
            break;
        uint32_t w = fse.max_width, h = fse.max_height;
        if (w >= 1920 && h >= 1080) {
            if (!cand_w || (uint64_t)w * h < (uint64_t)cand_w * cand_h) {
                cand_w = w;
                cand_h = h;
            }
        }
    }
    if (cand_w && cand_h) {
        best_w = cand_w;
        best_h = cand_h;
    }

    memset(&sfmt, 0, sizeof(sfmt));
    sfmt.which = V4L2_SUBDEV_FORMAT_ACTIVE;
    sfmt.pad = 0;
    sfmt.format.width = best_w;
    sfmt.format.height = best_h;
    sfmt.format.code = code;
    sfmt.format.field = V4L2_FIELD_NONE;
    ioctl(sfd, VIDIOC_SUBDEV_S_FMT, &sfmt);
    best_w = sfmt.format.width;
    best_h = sfmt.format.height;
    code = sfmt.format.code;

    query_ctrl_range(sfd, V4L2_CID_EXPOSURE, exp_r);
    query_ctrl_range(sfd, V4L2_CID_ANALOGUE_GAIN, gain_r);
    if (!gain_r->ok)
        query_ctrl_range(sfd, V4L2_CID_GAIN, gain_r);
    if (sensor_rot) {
        struct v4l2_control rc = { .id = V4L2_CID_CAMERA_SENSOR_ROTATION };
        if (ioctl(sfd, VIDIOC_G_CTRL, &rc) == 0)
            *sensor_rot = rc.value;
    }
    /* Start near ~60% of max exposure and ~25% of max gain for indoor responsiveness */
    if (exp_r->ok)
        set_ctrl_clamped(sfd, exp_r, exp_r->min + (exp_r->max - exp_r->min) * 3 / 5);
    if (gain_r->ok)
        set_ctrl_clamped(sfd, gain_r, gain_r->min + (gain_r->max - gain_r->min) / 4);
    /* Disable test pattern if present */
    struct v4l2_control tp = { .id = 0x009f0903, .value = 0 };
    ioctl(sfd, VIDIOC_S_CTRL, &tp);
    close(sfd);

    /* Configure VCM focus motor (dw9719 on rear OV8865) to ~70 cm hyperfocal position */
    if (r->vcm_subdev[0] && strncasecmp(r->sensor_entity, "ov8865", 6) == 0) {
        int vfd = open(r->vcm_subdev, O_RDWR);
        if (vfd >= 0) {
            struct ctrl_range fcr;
            query_ctrl_range(vfd, V4L2_CID_FOCUS_ABSOLUTE, &fcr);
            if (fcr.ok)
                set_ctrl_clamped(vfd, &fcr, fcr.min + (fcr.max - fcr.min) / 3);
            close(vfd);
        }
    }

    /* Propagate format onto ipu3-csi2 sink & source pads */
    int cfd = open(r->csi_subdev, O_RDWR);
    if (cfd >= 0) {
        for (int pad = 0; pad <= 1; pad++) {
            struct v4l2_subdev_format cf;
            memset(&cf, 0, sizeof(cf));
            cf.which = V4L2_SUBDEV_FORMAT_ACTIVE;
            cf.pad = pad;
            cf.format.width = best_w;
            cf.format.height = best_h;
            cf.format.code = code;
            cf.format.field = V4L2_FIELD_NONE;
            ioctl(cfd, VIDIOC_SUBDEV_S_FMT, &cf);
        }
        close(cfd);
    }

    uint32_t fourcc = mbus_to_ipu3_fourcc(code, bayer_order);
    if (!fourcc) {
        fprintf(stderr, "unsupported media bus code 0x%x on %s\n", code, r->sensor_entity);
        return -1;
    }
    *out_w = best_w;
    *out_h = best_h;
    *out_fourcc = fourcc;
    return 0;
}

struct cio2_session {
    int cap_fd;
    int sfd_ctrl;
    int lock_fd;
    uint32_t buf_count;
    uint32_t raw_w, raw_h, fourcc;
    int bpl;
    int bayer_order;
    struct ctrl_range exp_r, gain_r;
    struct mmap_buf bufs[NUM_BUFFERS];
};

static void close_cio2_session(struct cio2_session *s) {
    enum v4l2_buf_type mplane_type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    if (s->cap_fd >= 0) {
        ioctl(s->cap_fd, VIDIOC_STREAMOFF, &mplane_type);
        for (uint32_t i = 0; i < s->buf_count && i < NUM_BUFFERS; i++) {
            if (s->bufs[i].start && s->bufs[i].start != MAP_FAILED) {
                munmap(s->bufs[i].start, s->bufs[i].length);
                s->bufs[i].start = NULL;
            }
        }
        struct v4l2_requestbuffers req;
        memset(&req, 0, sizeof(req));
        req.count = 0;
        req.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        req.memory = V4L2_MEMORY_MMAP;
        ioctl(s->cap_fd, VIDIOC_REQBUFS, &req);
        close(s->cap_fd);
        s->cap_fd = -1;
    }
    if (s->sfd_ctrl >= 0) {
        close(s->sfd_ctrl);
        s->sfd_ctrl = -1;
    }
    if (s->lock_fd >= 0) {
        flock(s->lock_fd, LOCK_UN);
        close(s->lock_fd);
        s->lock_fd = -1;
    }
    s->buf_count = 0;
}

static int open_cio2_session(const char *media_dev, const struct cio2_route *route,
                             int out_fd, const uint8_t *blank_yuyv, size_t blank_bytes,
                             struct cio2_session *s) {
    memset(s, 0, sizeof(*s));
    s->cap_fd = -1;
    s->sfd_ctrl = -1;
    s->lock_fd = open(CIO2_LOCK_PATH, O_CREAT | O_RDWR, 0666);
    if (s->lock_fd >= 0) {
        int waited_ms = 0;
        while (flock(s->lock_fd, LOCK_EX | LOCK_NB) < 0) {
            if (!g_running || !is_capture_client_active(out_fd)) {
                close(s->lock_fd);
                s->lock_fd = -1;
                return -1;
            }
            if ((waited_ms % 120) == 0) {
                ssize_t wr = write(out_fd, blank_yuyv, blank_bytes);
                (void)wr;
            }
            usleep(30000);
            waited_ms += 30;
        }
    }

    if (configure_cio2_pipeline(media_dev, route, &s->raw_w, &s->raw_h, &s->fourcc,
                                &s->bayer_order, &s->exp_r, &s->gain_r, NULL) < 0) {
        close_cio2_session(s);
        return -1;
    }

    s->cap_fd = open(route->video_dev, O_RDWR | O_NONBLOCK);
    if (s->cap_fd < 0) {
        fprintf(stderr, "open capture %s: %s\n", route->video_dev, strerror(errno));
        close_cio2_session(s);
        return -1;
    }

    struct v4l2_format cfmt;
    memset(&cfmt, 0, sizeof(cfmt));
    cfmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    cfmt.fmt.pix_mp.width = s->raw_w;
    cfmt.fmt.pix_mp.height = s->raw_h;
    cfmt.fmt.pix_mp.pixelformat = s->fourcc;
    cfmt.fmt.pix_mp.field = V4L2_FIELD_NONE;
    cfmt.fmt.pix_mp.num_planes = 1;
    if (ioctl(s->cap_fd, VIDIOC_S_FMT, &cfmt) < 0) {
        fprintf(stderr, "VIDIOC_S_FMT MPLANE %ux%u on %s failed: %s\n",
                s->raw_w, s->raw_h, route->video_dev, strerror(errno));
        close_cio2_session(s);
        return -1;
    }
    s->raw_w = cfmt.fmt.pix_mp.width;
    s->raw_h = cfmt.fmt.pix_mp.height;
    s->bpl = (int)cfmt.fmt.pix_mp.plane_fmt[0].bytesperline;

    struct v4l2_requestbuffers req;
    memset(&req, 0, sizeof(req));
    req.count = NUM_BUFFERS;
    req.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    req.memory = V4L2_MEMORY_MMAP;
    if (ioctl(s->cap_fd, VIDIOC_REQBUFS, &req) < 0 || req.count < 2) {
        fprintf(stderr, "VIDIOC_REQBUFS failed: %s\n", strerror(errno));
        close_cio2_session(s);
        return -1;
    }
    s->buf_count = req.count > NUM_BUFFERS ? NUM_BUFFERS : req.count;

    for (uint32_t i = 0; i < s->buf_count; i++) {
        struct v4l2_plane planes[1];
        struct v4l2_buffer b;
        memset(planes, 0, sizeof(planes));
        memset(&b, 0, sizeof(b));
        b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        b.memory = V4L2_MEMORY_MMAP;
        b.index = i;
        b.m.planes = planes;
        b.length = 1;
        if (ioctl(s->cap_fd, VIDIOC_QUERYBUF, &b) < 0) {
            fprintf(stderr, "VIDIOC_QUERYBUF %u failed: %s\n", i, strerror(errno));
            close_cio2_session(s);
            return -1;
        }
        s->bufs[i].length = planes[0].length;
        s->bufs[i].start = mmap(NULL, planes[0].length, PROT_READ | PROT_WRITE,
                                MAP_SHARED, s->cap_fd, planes[0].m.mem_offset);
        if (s->bufs[i].start == MAP_FAILED) {
            s->bufs[i].start = NULL;
            fprintf(stderr, "mmap %u failed: %s\n", i, strerror(errno));
            close_cio2_session(s);
            return -1;
        }
        if (ioctl(s->cap_fd, VIDIOC_QBUF, &b) < 0) {
            fprintf(stderr, "VIDIOC_QBUF %u failed: %s\n", i, strerror(errno));
            close_cio2_session(s);
            return -1;
        }
    }

    enum v4l2_buf_type mplane_type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    if (ioctl(s->cap_fd, VIDIOC_STREAMON, &mplane_type) < 0) {
        fprintf(stderr, "VIDIOC_STREAMON on %s failed: %s\n", route->video_dev, strerror(errno));
        close_cio2_session(s);
        return -1;
    }
    s->sfd_ctrl = open(route->sensor_subdev, O_RDWR);
    return 0;
}

#ifndef CAMERA_BRIDGE_TEST
int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    setvbuf(stderr, NULL, _IOLBF, 0);
    signal(SIGINT, sig_handler);
    signal(SIGTERM, sig_handler);
    signal(SIGPIPE, SIG_IGN);

    if (argc >= 2 && strcmp(argv[1], "--diag") == 0) {
        return dump_diag(argc >= 3 ? argv[2] : "/dev/media0");
    }
    if (argc >= 2 && strcmp(argv[1], "--list") == 0) {
        return list_sensors(argc >= 3 ? argv[2] : "/dev/media0");
    }
    if (argc < 4) {
        fprintf(stderr, "usage: %s /dev/media0 <sensor_prefix> /dev/video_out [--rotate-180] [--mirror]\n", argv[0]);
        return 2;
    }

    const char *media_dev = argv[1];
    const char *sensor_prefix = argv[2];
    const char *out_dev = argv[3];
    int rot_override = -1;
    bool mirror = false;
    for (int i = 4; i < argc; i++) {
        if (strcmp(argv[i], "--rotate-180") == 0) rot_override = 180;
        if (strcmp(argv[i], "--rotate-0") == 0) rot_override = 0;
        if (strcmp(argv[i], "--mirror") == 0) mirror = true;
    }

    int mfd = open(media_dev, O_RDWR);
    if (mfd < 0) {
        fprintf(stderr, "open %s: %s\n", media_dev, strerror(errno));
        return 1;
    }
    struct media_graph g;
    if (load_graph(mfd, &g) < 0) {
        fprintf(stderr, "MEDIA_IOC_G_TOPOLOGY failed on %s\n", media_dev);
        close(mfd);
        return 1;
    }
    struct cio2_route route;
    if (find_cio2_route(mfd, &g, sensor_prefix, &route) < 0) {
        fprintf(stderr, "sensor '%s' not found on %s\n", sensor_prefix, media_dev);
        free_graph(&g);
        close(mfd);
        return 1;
    }
    free_graph(&g);
    close(mfd);

    printf("IPU3 route: '%s' (%s) -> %s -> %s -> %s (vcm=%s)\n",
           route.sensor_entity, route.sensor_subdev, route.csi_subdev,
           route.video_dev, out_dev, route.vcm_subdev[0] ? route.vcm_subdev : "none");

    uint32_t raw_w = 0, raw_h = 0, fourcc = 0;
    int bayer_order = 0, sensor_rot = 0;
    struct ctrl_range exp_r = {0}, gain_r = {0};
    if (configure_cio2_pipeline(media_dev, &route, &raw_w, &raw_h, &fourcc, &bayer_order, &exp_r, &gain_r, &sensor_rot) < 0)
        return 1;
    bool rot180 = (rot_override >= 0) ? (rot_override == 180) : (sensor_rot == 180);

    int out_fd = open(out_dev, O_RDWR);
    if (out_fd < 0) {
        fprintf(stderr, "open output %s: %s\n", out_dev, strerror(errno));
        return 1;
    }
    struct v4l2_format ofmt;
    memset(&ofmt, 0, sizeof(ofmt));
    ofmt.type = V4L2_BUF_TYPE_VIDEO_OUTPUT;
    ofmt.fmt.pix.width = OUT_WIDTH;
    ofmt.fmt.pix.height = OUT_HEIGHT;
    ofmt.fmt.pix.pixelformat = V4L2_PIX_FMT_YUYV;
    ofmt.fmt.pix.field = V4L2_FIELD_NONE;
    ofmt.fmt.pix.bytesperline = OUT_WIDTH * 2;
    ofmt.fmt.pix.sizeimage = OUT_WIDTH * OUT_HEIGHT * 2;
    ofmt.fmt.pix.colorspace = V4L2_COLORSPACE_SRGB;
    ioctl(out_fd, VIDIOC_S_FMT, &ofmt);

    int probe_fd = open(route.video_dev, O_RDWR | O_NONBLOCK);
    if (probe_fd < 0) {
        fprintf(stderr, "open capture %s: %s\n", route.video_dev, strerror(errno));
        close(out_fd);
        return 1;
    }
    struct v4l2_format cfmt;
    memset(&cfmt, 0, sizeof(cfmt));
    cfmt.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
    cfmt.fmt.pix_mp.width = raw_w;
    cfmt.fmt.pix_mp.height = raw_h;
    cfmt.fmt.pix_mp.pixelformat = fourcc;
    cfmt.fmt.pix_mp.field = V4L2_FIELD_NONE;
    cfmt.fmt.pix_mp.num_planes = 1;
    if (ioctl(probe_fd, VIDIOC_S_FMT, &cfmt) < 0) {
        fprintf(stderr, "VIDIOC_S_FMT MPLANE %ux%u on %s failed: %s\n",
                raw_w, raw_h, route.video_dev, strerror(errno));
        close(probe_fd);
        close(out_fd);
        return 1;
    }
    raw_w = cfmt.fmt.pix_mp.width;
    raw_h = cfmt.fmt.pix_mp.height;
    int init_bpl = (int)cfmt.fmt.pix_mp.plane_fmt[0].bytesperline;
    close(probe_fd);

    printf("CIO2 %s configured: %ux%u bpl=%d size=%u order=%d sensor_rot=%d rot180=%d mirror=%d\n",
           route.video_dev, raw_w, raw_h, init_bpl, cfmt.fmt.pix_mp.plane_fmt[0].sizeimage,
           bayer_order, sensor_rot, (int)rot180, (int)mirror);

    rebuild_lut();
    size_t out_bytes = (size_t)OUT_WIDTH * OUT_HEIGHT * 2;
    uint8_t *yuyv = malloc(out_bytes);
    uint8_t *blank_yuyv = malloc(out_bytes);
    uint16_t *row_a = malloc(4224 * sizeof(uint16_t));
    uint16_t *row_b = malloc(4224 * sizeof(uint16_t));
    if (!yuyv || !blank_yuyv || !row_a || !row_b)
        return 1;

    /* Prime loopback writer token and keep a clean dark keepalive frame for fast sensor wakeups */
    for (size_t i = 0; i < out_bytes; i += 2) {
        blank_yuyv[i] = 16;
        blank_yuyv[i + 1] = 128;
    }
    memcpy(yuyv, blank_yuyv, out_bytes);
    ssize_t wr = write(out_fd, blank_yuyv, out_bytes);
    (void)wr;

    struct cio2_session sess;
    memset(&sess, 0, sizeof(sess));
    sess.cap_fd = -1;
    sess.sfd_ctrl = -1;
    sess.lock_fd = -1;
    int streaming = 0;
    uint32_t frame_no = 0;
    int stall_polls = 0;

    while (g_running) {
        if (!is_capture_client_active(out_fd)) {
            if (streaming) {
                close_cio2_session(&sess);
                streaming = 0;
                printf("[%s] reader closed -> sensor stopped (LED off)\n", sensor_prefix);
            }
            usleep(20000);
            continue;
        }

        if (!streaming) {
            /* Deliver an immediate valid frame so Android hal_usb never hits its 1.0 s dequeue timeout */
            wr = write(out_fd, yuyv, out_bytes);
            (void)wr;
            if (open_cio2_session(media_dev, &route, out_fd, yuyv, out_bytes, &sess) < 0) {
                usleep(100000);
                continue;
            }
            streaming = 1;
            frame_no = 0;
            stall_polls = 0;
            printf("[%s] reader active -> sensor streaming (%u bufs)\n", sensor_prefix, sess.buf_count);
        }

        struct pollfd pfd = { .fd = sess.cap_fd, .events = POLLIN };
        int pr = poll(&pfd, 1, 120);
        if (pr <= 0) {
            if (pr == 0) {
                stall_polls++;
                /* Keep v4l2loopback fed while MIPI sensor ramps up or recovers */
                wr = write(out_fd, yuyv, out_bytes);
                (void)wr;
                if (stall_polls >= 12) {
                    fprintf(stderr, "[%s] CIO2 poll timeout (%d ms); resetting session\n",
                            sensor_prefix, stall_polls * 120);
                    close_cio2_session(&sess);
                    streaming = 0;
                }
            }
            continue;
        }
        stall_polls = 0;

        struct v4l2_plane planes[1];
        struct v4l2_buffer b;
        memset(planes, 0, sizeof(planes));
        memset(&b, 0, sizeof(b));
        b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        b.memory = V4L2_MEMORY_MMAP;
        b.m.planes = planes;
        b.length = 1;
        if (ioctl(sess.cap_fd, VIDIOC_DQBUF, &b) < 0) {
            if (errno == EAGAIN || errno == EINTR)
                continue;
            fprintf(stderr, "[%s] VIDIOC_DQBUF failed: %s\n", sensor_prefix, strerror(errno));
            close_cio2_session(&sess);
            streaming = 0;
            continue;
        }

        /* Drain any older queued buffers so CIO2 DMA always keeps maximum free buffers & minimum latency */
        for (;;) {
            struct v4l2_plane np[1];
            struct v4l2_buffer nb;
            memset(np, 0, sizeof(np));
            memset(&nb, 0, sizeof(nb));
            nb.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            nb.memory = V4L2_MEMORY_MMAP;
            nb.m.planes = np;
            nb.length = 1;
            if (ioctl(sess.cap_fd, VIDIOC_DQBUF, &nb) < 0)
                break;
            ioctl(sess.cap_fd, VIDIOC_QBUF, &b);
            b = nb;
        }

        const uint8_t *raw_bytes = (const uint8_t *)sess.bufs[b.index].start;
        if (frame_no < 10 || (frame_no % 6) == 0) {
            update_ae_awb(raw_bytes, (int)sess.raw_w, (int)sess.raw_h, sess.bpl, sess.bayer_order,
                          sess.sfd_ctrl, &sess.exp_r, &sess.gain_r, row_a, row_b);
        }

        render_yuyv(raw_bytes, (int)sess.raw_w, (int)sess.raw_h, sess.bpl, sess.bayer_order,
                    yuyv, OUT_WIDTH, OUT_HEIGHT, rot180, mirror, row_a, row_b);

        /* Re-queue CIO2 DMA buffer immediately before copying 4 MB out to v4l2loopback */
        ioctl(sess.cap_fd, VIDIOC_QBUF, &b);

        wr = write(out_fd, yuyv, out_bytes);
        (void)wr;
        frame_no++;
    }

    if (streaming)
        close_cio2_session(&sess);
    close(out_fd);
    free(yuyv);
    free(blank_yuyv);
    free(row_a);
    free(row_b);
    return 0;
}
#else
static inline void ipu3_test_unused_refs_(void) {
    (void)sig_handler;
    (void)dump_diag;
    (void)list_sensors;
    (void)open_cio2_session;
    (void)close_cio2_session;
}
#endif
