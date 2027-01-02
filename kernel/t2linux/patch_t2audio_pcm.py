#!/usr/bin/env python3
"""Patch drivers/staging/t2bce/t2bce_audio to support standard integer PCM formats (S32_LE, S16_LE)
and arbitrary ALSA period/buffer sizes via an in-kernel software ring + sample converter, while
keeping native exact-size mmap passthrough untouched where unambiguous.

Needed for Android's dras audio HAL (tinyalsa):
1. dras opens Apple T2 Audio with 480-frame periods (instead of BridgeOS's fixed ~16640-frame DMA ring).
2. BridgeOS on T2 Macs (e.g. MacBookAir8,1) uses native right-justified 24-in-32 S24_LE (flags=0x4,
   bpc=24, bpf=ch*4, bits 0..23, 2^23 scale), whereas dras maps ALSA SNDRV_PCM_FORMAT_S24_LE to
   FIXED_Q_8_24 packed left-justified in bits 8..31 (2^31 scale), causing a +48.16 dB boost and
   24-bit wraparound clipping. Deliberately omitting SNDRV_PCM_FMTBIT_S24_LE and exposing
   S32_LE | S16_LE (matching standard Linux HDA codecs) makes dras select unambiguous S16_LE,
   which the adapter shifts cleanly into BridgeOS's native S24_LE / S32_LE / FLOAT_LE ring.
Idempotent.
"""
import os
import sys

SRC = sys.argv[1] if len(sys.argv) > 1 else "/build/src"
BASE = os.path.join(SRC, "drivers/staging/t2bce/t2bce_audio")
AUDIO_H = os.path.join(BASE, "audio.h")
AUDIO_C = os.path.join(BASE, "audio.c")
PCM_C = os.path.join(BASE, "pcm.c")


def patch_file(path, marker, replacements, older=None):
    s = open(path).read()
    if marker in s:
        print(f"t2audio-pcm: already patched {os.path.basename(path)}")
        return
    if older and older in s:
        sys.exit(f"t2audio-pcm: {path} was patched by an older version of this script and would keep its code. "
                 "Put back the pcm.c of patch 1001 in this build's docker volume (GBOS_KERNEL_VOLUME, default gbos-ksrc), or build in a new one.")
    for name, old, new in replacements:
        assert old in s, f"t2audio-pcm: anchor '{name}' not found in {path}"
        s = s.replace(old, new, 1)
    open(path, "w").write(s)
    print(f"t2audio-pcm: patched {os.path.basename(path)}")


# --- 1. audio.h ---
patch_file(AUDIO_H, "sw_bridge_pos", [
    ("include hrtimer",
     "#include <linux/workqueue.h>\n",
     "#include <linux/workqueue.h>\n#include <linux/hrtimer.h>\n"),
    ("stream sw fields",
     "    int remote_io_state;\n};",
     """    int remote_io_state;

    u64 hw_formats;
    snd_pcm_uframes_t hw_frames;
    bool sw_mode;
    void *sw_buf;
    size_t sw_buf_size;
    u64 sw_bridge_pos;
    u64 sw_zero_end;
    u64 sw_last_period;
    struct hrtimer sw_timer;
    struct work_struct sw_work;
};"""),
    ("device sw_wq",
     "    struct workqueue_struct *msg_wq;\n",
     "    struct workqueue_struct *msg_wq;\n    struct workqueue_struct *sw_wq;\n"),
])


# --- 2. audio.c ---
patch_file(AUDIO_C, "t2bce_audio_sw", [
    ("alloc sw_wq",
     """    t2audio->msg_wq = alloc_workqueue("t2bce_audio_msg", WQ_PERCPU, 0);
    if (!t2audio->msg_wq) {
        status = -ENOMEM;
        goto fail;
    }""",
     """    t2audio->msg_wq = alloc_workqueue("t2bce_audio_msg", WQ_PERCPU, 0);
    if (!t2audio->msg_wq) {
        status = -ENOMEM;
        goto fail;
    }
    t2audio->sw_wq = alloc_workqueue("t2bce_audio_sw",
                                     WQ_HIGHPRI | WQ_MEM_RECLAIM, 1);
    if (!t2audio->sw_wq) {
        status = -ENOMEM;
        goto fail;
    }"""),
    ("destroy sw_wq fail",
     """        if (t2audio->pcm_io_wq)
            destroy_workqueue(t2audio->pcm_io_wq);""",
     """        if (t2audio->sw_wq)
            destroy_workqueue(t2audio->sw_wq);
        if (t2audio->pcm_io_wq)
            destroy_workqueue(t2audio->pcm_io_wq);"""),
    ("destroy sw_wq remove",
     """    destroy_workqueue(t2audio->pcm_io_wq);
    t2audio_bce_exit(t2audio);""",
     """    if (t2audio->sw_wq)
        destroy_workqueue(t2audio->sw_wq);
    destroy_workqueue(t2audio->pcm_io_wq);
    t2audio_bce_exit(t2audio);"""),
])


# --- 3. pcm.c ---
SW_HELPERS = r"""
static inline u32 t2audio_s32_to_f32_bits(s32 v, int frac_bits)
{
    u32 sign = 0, mag, exp, mant;
    int msb;

    if (v == 0)
        return 0;
    if (v < 0) {
        sign = 0x80000000U;
        mag = (u32)(-(s64)v);
    } else {
        mag = (u32)v;
    }
    msb = fls(mag) - 1;
    exp = (u32)(127 + msb - frac_bits);
    if (msb > 23)
        mant = (mag >> (msb - 23)) & 0x7fffffU;
    else
        mant = (mag << (23 - msb)) & 0x7fffffU;
    return sign | (exp << 23) | mant;
}

static inline s32 t2audio_f32_bits_to_s32(u32 bits, int frac_bits)
{
    u32 sign = bits & 0x80000000U;
    s32 exp = (s32)((bits >> 23) & 0xffU) - 127;
    u32 mant = (bits & 0x7fffffU) | 0x800000U;
    u32 abs_min = 1U << frac_bits;
    u32 max_pos = abs_min - 1U;
    s32 min_neg = (frac_bits == 31) ? INT_MIN : -(s32)abs_min;
    int shift;
    u32 mag;

    if ((bits & 0x7fffffffU) == 0 || exp < -frac_bits)
        return 0;
    if ((bits & 0x7f800000U) == 0x7f800000U)
        return (bits & 0x7fffffU) ? 0 : (sign ? min_neg : (s32)max_pos);
    if (exp >= 0)
        return sign ? min_neg : (s32)max_pos;

    shift = exp + frac_bits - 23;
    if (shift >= 0)
        mag = (shift >= 32) ? max_pos : (mant << shift);
    else
        mag = (-shift >= 32) ? 0 : (mant >> (-shift));

    if (sign)
        return (mag >= abs_min) ? min_neg : -(s32)mag;
    return (mag > max_pos) ? (s32)max_pos : (s32)mag;
}

static void t2audio_sw_zero_hw(struct t2audio_dma_buf *hw_buf, u64 start_frame,
        u64 count, snd_pcm_uframes_t hw_frames, size_t hw_bpf)
{
    if (!hw_buf || !hw_frames || !hw_bpf || !count)
        return;
    if (count >= hw_frames) {
        t2audio_dma_memset(hw_buf, 0, 0, hw_buf->size);
        return;
    }
    while (count) {
        u64 pos = start_frame % hw_frames;
        u64 chunk = min_t(u64, count, hw_frames - pos);
        t2audio_dma_memset(hw_buf, (size_t)(pos * hw_bpf), 0, (size_t)(chunk * hw_bpf));
        start_frame += chunk;
        count -= chunk;
    }
}

static void t2audio_sw_copy_playback(struct snd_pcm_runtime *runtime,
        struct t2audio_stream *stream, struct t2audio_dma_buf *hw_buf,
        u64 start_frame, u64 count)
{
    u32 tmp[128];
    unsigned int ch = runtime->channels;
    size_t hw_bpf = stream->desc.bytes_per_frame;
    size_t sw_bpf = frames_to_bytes(runtime, 1);
    snd_pcm_uframes_t hw_frames = stream->hw_frames;
    snd_pcm_uframes_t sw_frames = runtime->buffer_size;
    bool same_fmt = (pcm_format_to_bits(runtime->format) == stream->hw_formats);
    u64 max_batch;

    if (!ch || ch > 16 || !hw_bpf || !sw_bpf || !hw_frames || !sw_frames || !stream->sw_buf)
        return;
    if (!same_fmt && hw_bpf != ch * sizeof(u32))
        return;
    max_batch = same_fmt ? (sizeof(tmp) / hw_bpf) : (ARRAY_SIZE(tmp) / ch);
    if (!max_batch)
        return;

    while (count) {
        u64 sw_pos = start_frame % sw_frames;
        u64 hw_pos = start_frame % hw_frames;
        u64 chunk = min_t(u64, count, max_batch);
        size_t hw_off, out_bytes;
        const u8 *src;

        chunk = min_t(u64, chunk, sw_frames - sw_pos);
        chunk = min_t(u64, chunk, hw_frames - hw_pos);
        src = (const u8 *)stream->sw_buf + sw_pos * sw_bpf;
        hw_off = (size_t)(hw_pos * hw_bpf);
        out_bytes = (size_t)(chunk * hw_bpf);

        if (same_fmt) {
            memcpy(tmp, src, out_bytes);
        } else {
            size_t n = (size_t)(chunk * ch), i;
            if (stream->hw_formats == SNDRV_PCM_FMTBIT_S24_LE) {
                switch (runtime->format) {
                    case SNDRV_PCM_FORMAT_S32_LE: {
                        const s32 *s = (const s32 *)src;
                        for (i = 0; i < n; i++)
                            tmp[i] = (u32)(s[i] >> 8);
                        break;
                    }
                    case SNDRV_PCM_FORMAT_S16_LE: {
                        const s16 *s = (const s16 *)src;
                        for (i = 0; i < n; i++)
                            tmp[i] = ((u32)(s32)s[i]) << 8;
                        break;
                    }
                    default:
                        memset(tmp, 0, out_bytes);
                        break;
                }
            } else if (stream->hw_formats == SNDRV_PCM_FMTBIT_S32_LE) {
                switch (runtime->format) {
                    case SNDRV_PCM_FORMAT_S16_LE: {
                        const s16 *s = (const s16 *)src;
                        for (i = 0; i < n; i++)
                            tmp[i] = ((u32)(s32)s[i]) << 16;
                        break;
                    }
                    default:
                        memset(tmp, 0, out_bytes);
                        break;
                }
            } else if (stream->hw_formats == SNDRV_PCM_FMTBIT_FLOAT_LE) {
                switch (runtime->format) {
                    case SNDRV_PCM_FORMAT_S32_LE: {
                        const s32 *s = (const s32 *)src;
                        for (i = 0; i < n; i++)
                            tmp[i] = t2audio_s32_to_f32_bits(s[i], 31);
                        break;
                    }
                    case SNDRV_PCM_FORMAT_S16_LE: {
                        const s16 *s = (const s16 *)src;
                        for (i = 0; i < n; i++)
                            tmp[i] = t2audio_s32_to_f32_bits(s[i], 15);
                        break;
                    }
                    default:
                        memset(tmp, 0, out_bytes);
                        break;
                }
            } else {
                memset(tmp, 0, out_bytes);
            }
        }

        if (hw_buf->type == T2AUDIO_DMA_BUF_IOMEM)
            memcpy_toio((u8 __iomem *)hw_buf->ptr + hw_off, tmp, out_bytes);
        else
            memcpy((u8 *)hw_buf->ptr + hw_off, tmp, out_bytes);

        start_frame += chunk;
        count -= chunk;
    }
}

static void t2audio_sw_copy_capture(struct snd_pcm_runtime *runtime,
        struct t2audio_stream *stream, struct t2audio_dma_buf *hw_buf,
        u64 start_frame, u64 count)
{
    u32 tmp[128];
    unsigned int ch = runtime->channels;
    size_t hw_bpf = stream->desc.bytes_per_frame;
    size_t sw_bpf = frames_to_bytes(runtime, 1);
    snd_pcm_uframes_t hw_frames = stream->hw_frames;
    snd_pcm_uframes_t sw_frames = runtime->buffer_size;
    bool same_fmt = (pcm_format_to_bits(runtime->format) == stream->hw_formats);
    u64 max_batch;

    if (!ch || ch > 16 || !hw_bpf || !sw_bpf || !hw_frames || !sw_frames || !stream->sw_buf)
        return;
    if (!same_fmt && hw_bpf != ch * sizeof(u32))
        return;
    max_batch = same_fmt ? (sizeof(tmp) / hw_bpf) : (ARRAY_SIZE(tmp) / ch);
    if (!max_batch)
        return;

    while (count) {
        u64 sw_pos = start_frame % sw_frames;
        u64 hw_pos = start_frame % hw_frames;
        u64 chunk = min_t(u64, count, max_batch);
        size_t hw_off, in_bytes;
        u8 *dst;

        chunk = min_t(u64, chunk, sw_frames - sw_pos);
        chunk = min_t(u64, chunk, hw_frames - hw_pos);
        dst = (u8 *)stream->sw_buf + sw_pos * sw_bpf;
        hw_off = (size_t)(hw_pos * hw_bpf);
        in_bytes = (size_t)(chunk * hw_bpf);

        if (hw_buf->type == T2AUDIO_DMA_BUF_IOMEM)
            memcpy_fromio(tmp, (const u8 __iomem *)hw_buf->ptr + hw_off, in_bytes);
        else
            memcpy(tmp, (const u8 *)hw_buf->ptr + hw_off, in_bytes);

        if (same_fmt) {
            memcpy(dst, tmp, in_bytes);
        } else {
            size_t n = (size_t)(chunk * ch), i;
            if (stream->hw_formats == SNDRV_PCM_FMTBIT_S24_LE) {
                switch (runtime->format) {
                    case SNDRV_PCM_FORMAT_S32_LE: {
                        s32 *d = (s32 *)dst;
                        for (i = 0; i < n; i++)
                            d[i] = (s32)(((u32)sign_extend32(tmp[i], 23)) << 8);
                        break;
                    }
                    case SNDRV_PCM_FORMAT_S16_LE: {
                        s16 *d = (s16 *)dst;
                        for (i = 0; i < n; i++)
                            d[i] = (s16)(sign_extend32(tmp[i], 23) >> 8);
                        break;
                    }
                    default:
                        memset(dst, 0, (size_t)(chunk * sw_bpf));
                        break;
                }
            } else if (stream->hw_formats == SNDRV_PCM_FMTBIT_S32_LE) {
                switch (runtime->format) {
                    case SNDRV_PCM_FORMAT_S16_LE: {
                        s16 *d = (s16 *)dst;
                        for (i = 0; i < n; i++)
                            d[i] = (s16)((s32)tmp[i] >> 16);
                        break;
                    }
                    default:
                        memset(dst, 0, (size_t)(chunk * sw_bpf));
                        break;
                }
            } else if (stream->hw_formats == SNDRV_PCM_FMTBIT_FLOAT_LE) {
                switch (runtime->format) {
                    case SNDRV_PCM_FORMAT_S32_LE: {
                        s32 *d = (s32 *)dst;
                        for (i = 0; i < n; i++)
                            d[i] = t2audio_f32_bits_to_s32(tmp[i], 31);
                        break;
                    }
                    case SNDRV_PCM_FORMAT_S16_LE: {
                        s16 *d = (s16 *)dst;
                        for (i = 0; i < n; i++)
                            d[i] = (s16)t2audio_f32_bits_to_s32(tmp[i], 15);
                        break;
                    }
                    default:
                        memset(dst, 0, (size_t)(chunk * sw_bpf));
                        break;
                }
            } else {
                memset(dst, 0, (size_t)(chunk * sw_bpf));
            }
        }

        start_frame += chunk;
        count -= chunk;
    }
}

static u64 t2audio_advance_hw_frames(struct snd_pcm_substream *substream,
        struct t2audio_stream *stream)
{
    u64 latency = substream->stream == SNDRV_PCM_STREAM_CAPTURE ?
            stream->latency : 0;
    u64 hw_ring = stream->hw_frames ? stream->hw_frames :
            substream->runtime->buffer_size;
    u64 elapsed_frames, period;
    s64 elapsed_ns;

    elapsed_ns = (s64)(ktime_get_raw_ns() - stream->anchor_ns);
    elapsed_frames = elapsed_ns > 0 ? mul_u64_u32_div(elapsed_ns,
            substream->runtime->rate, NSEC_PER_SEC) : 0;
    period = stream->sample_period ? stream->sample_period : hw_ring;
    elapsed_frames = min(elapsed_frames, period - 1);
    stream->reported_frames = max(stream->reported_frames,
            t2audio_position_frames(stream->sample_frames -
                                    stream->sample_base + elapsed_frames,
                                    latency));
    return stream->reported_frames;
}

static void t2audio_sw_pump_locked(struct snd_pcm_substream *substream,
        struct t2audio_stream *stream, bool prefill)
{
    struct snd_pcm_runtime *runtime = substream->runtime;
    struct t2audio_dma_buf *hw_buf = t2audio_pcm_dma_buf(stream);
    snd_pcm_uframes_t hw_frames = stream->hw_frames;
    u64 hw_pos;

    if (!runtime || !hw_buf || !hw_frames || !stream->sw_mode || !stream->sw_buf)
        return;

    if (prefill) {
        hw_pos = 0;
    } else {
        if (!smp_load_acquire(&stream->started) || stream->timeline_fault)
            return;
        if (stream->waiting_for_first_ts &&
                substream->stream == SNDRV_PCM_STREAM_CAPTURE)
            return;
        hw_pos = t2audio_advance_hw_frames(substream, stream);
    }

    if (substream->stream == SNDRV_PCM_STREAM_PLAYBACK) {
        u64 boundary = runtime->boundary;
        u64 appl_mod = (u64)READ_ONCE(runtime->control->appl_ptr);
        u64 hw_mod = boundary ? (hw_pos % boundary) : hw_pos;
        s64 diff = (s64)appl_mod - (s64)hw_mod;
        u64 max_lead, min_zero_lead, valid_end, copy_end, pos;

        if (boundary) {
            if (diff < -(s64)(boundary / 2))
                diff += (s64)boundary;
            else if (diff > (s64)(boundary / 2))
                diff -= (s64)boundary;
        }

        max_lead = hw_frames > 64 ? (hw_frames * 3) / 4 : hw_frames / 2;
        if (!max_lead)
            max_lead = 1;
        min_zero_lead = min_t(u64, max_lead,
                max_t(u64, runtime->rate / 50, 256));

        valid_end = (diff > 0 && diff <= (s64)runtime->buffer_size) ?
                (hw_pos + (u64)diff) : hw_pos;
        copy_end = min_t(u64, valid_end, hw_pos + max_lead);

        pos = stream->sw_bridge_pos;
        if (pos < hw_pos)
            pos = hw_pos;
        if (copy_end > pos) {
            t2audio_sw_copy_playback(runtime, stream, hw_buf, pos, copy_end - pos);
            stream->sw_bridge_pos = copy_end;
            if (stream->sw_zero_end < copy_end)
                stream->sw_zero_end = copy_end;
        } else if (!prefill) {
            u64 zero_target = min_t(u64, hw_pos + min_zero_lead, hw_pos + max_lead);
            u64 zero_start = max_t(u64, hw_pos, max_t(u64, stream->sw_bridge_pos, stream->sw_zero_end));
            if (zero_target > zero_start) {
                t2audio_sw_zero_hw(hw_buf, zero_start, zero_target - zero_start,
                        hw_frames, stream->desc.bytes_per_frame);
                stream->sw_zero_end = zero_target;
            }
        }
    } else if (!prefill) {
        u64 pos = stream->sw_bridge_pos;
        if (hw_pos > pos + hw_frames)
            pos = hw_pos - hw_frames;
        if (hw_pos > pos) {
            t2audio_sw_copy_capture(runtime, stream, hw_buf, pos, hw_pos - pos);
            stream->sw_bridge_pos = hw_pos;
        }
    }
}

static enum hrtimer_restart t2audio_sw_timer_fn(struct hrtimer *timer)
{
    struct t2audio_stream *stream = container_of(timer, struct t2audio_stream, sw_timer);

    if (!smp_load_acquire(&stream->started) || !READ_ONCE(stream->sw_mode))
        return HRTIMER_NORESTART;
    if (stream->sdev && stream->sdev->a && stream->sdev->a->sw_wq)
        queue_work(stream->sdev->a->sw_wq, &stream->sw_work);
    hrtimer_forward_now(timer, ms_to_ktime(2));
    return HRTIMER_RESTART;
}

static void t2audio_sw_work(struct work_struct *work)
{
    struct t2audio_stream *stream = container_of(work, struct t2audio_stream, sw_work);
    struct snd_pcm_substream *substream = stream->substream;
    unsigned long flags;
    u64 cur_period;

    if (!substream)
        return;

    snd_pcm_stream_lock_irqsave(substream, flags);
    if (!stream->sw_mode || !smp_load_acquire(&stream->started) || !substream->runtime) {
        snd_pcm_stream_unlock_irqrestore(substream, flags);
        return;
    }

    t2audio_sw_pump_locked(substream, stream, false);

    if (stream->timeline_fault) {
        snd_pcm_period_elapsed_under_stream_lock(substream);
    } else if (substream->runtime->period_size) {
        cur_period = stream->reported_frames / substream->runtime->period_size;
        if (cur_period != stream->sw_last_period) {
            stream->sw_last_period = cur_period;
            if (!substream->runtime->no_period_wakeup)
                snd_pcm_period_elapsed_under_stream_lock(substream);
        }
    }
    snd_pcm_stream_unlock_irqrestore(substream, flags);
}
"""

patch_file(PCM_C, "only one with a PCM device has a timer", [
    ("includes",
     "#include <linux/mm.h>\n",
     "#include <linux/mm.h>\n#include <linux/bitops.h>\n#include <linux/limits.h>\n#include <linux/vmalloc.h>\n#include <sound/pcm_params.h>\n"),
    ("create_hw_info",
     """    alsa_hw->formats = t2audio_get_alsa_fmtbit(desc);
    if (!alsa_hw->formats)
        return -EINVAL;
    rate = (uint) t2audio_double_to_u64(desc->sample_rate_double);
    alsa_hw->rates = snd_pcm_rate_to_rate_bit(rate);
    alsa_hw->rate_min = rate;
    alsa_hw->rate_max = rate;
    alsa_hw->channels_min = desc->channels_per_frame;
    alsa_hw->channels_max = desc->channels_per_frame;
    alsa_hw->buffer_bytes_max = buf_size;
    alsa_hw->period_bytes_min = desc->bytes_per_packet;
    alsa_hw->period_bytes_max = desc->bytes_per_packet;
    alsa_hw->periods_min = (uint) (buf_size / desc->bytes_per_packet);
    alsa_hw->periods_max = (uint) (buf_size / desc->bytes_per_packet);
    pr_debug("t2audio_create_hw_info: format = %llu, rate = %u/%u. channels = %u, periods = %u, period size = %lu\\n",
            alsa_hw->formats, alsa_hw->rate_min, alsa_hw->rates, alsa_hw->channels_min, alsa_hw->periods_min,
            alsa_hw->period_bytes_min);""",
     """    {
        u64 native_fmt = t2audio_get_alsa_fmtbit(desc);
        size_t pkt = desc->bytes_per_packet ? desc->bytes_per_packet : 64;
        unsigned int native_periods = desc->bytes_per_packet ?
                (unsigned int)(buf_size / desc->bytes_per_packet) : 64;

        if (!native_fmt)
            return -EINVAL;
        if (native_fmt == SNDRV_PCM_FMTBIT_S24_LE &&
                !(desc->format_flags & T2AUDIO_FORMAT_FLAG_NON_INTERLEAVED)) {
            alsa_hw->formats = SNDRV_PCM_FMTBIT_S32_LE |
                               SNDRV_PCM_FMTBIT_S16_LE;
        } else if (native_fmt == SNDRV_PCM_FMTBIT_S32_LE &&
                !(desc->format_flags & T2AUDIO_FORMAT_FLAG_NON_INTERLEAVED)) {
            alsa_hw->formats = SNDRV_PCM_FMTBIT_S32_LE |
                               SNDRV_PCM_FMTBIT_S16_LE;
        } else if (native_fmt == SNDRV_PCM_FMTBIT_FLOAT_LE &&
                !(desc->format_flags & T2AUDIO_FORMAT_FLAG_NON_INTERLEAVED)) {
            alsa_hw->formats = SNDRV_PCM_FMTBIT_FLOAT_LE |
                               SNDRV_PCM_FMTBIT_S32_LE |
                               SNDRV_PCM_FMTBIT_S16_LE;
        } else {
            alsa_hw->formats = native_fmt;
        }
        rate = (uint) t2audio_double_to_u64(desc->sample_rate_double);
        alsa_hw->rates = snd_pcm_rate_to_rate_bit(rate);
        alsa_hw->rate_min = rate;
        alsa_hw->rate_max = rate;
        alsa_hw->channels_min = desc->channels_per_frame;
        alsa_hw->channels_max = desc->channels_per_frame;
        alsa_hw->buffer_bytes_max = max_t(size_t, buf_size, 256 * 1024);
        alsa_hw->period_bytes_min = min_t(size_t, pkt, 64);
        alsa_hw->period_bytes_max = max_t(size_t, pkt, 65536);
        alsa_hw->periods_min = 2;
        alsa_hw->periods_max = max_t(unsigned int, native_periods, 1024);
        pr_info("t2bce_audio: hw_info: native_fmt=0x%llx exposed=0x%llx flags=0x%x bpc=%u rate=%u ch=%u pkt=%u bpf=%u buf=%zu\\n",
                native_fmt, alsa_hw->formats, desc->format_flags, desc->bits_per_channel,
                rate, desc->channels_per_frame, desc->bytes_per_packet, desc->bytes_per_frame, buf_size);
    }"""),
    ("quiesce_stream",
     """void t2audio_pcm_quiesce_stream(struct t2audio_stream *stream)
{
    smp_store_release(&stream->started, 0);
}""",
     SW_HELPERS + """
void t2audio_pcm_quiesce_stream(struct t2audio_stream *stream)
{
    smp_store_release(&stream->started, 0);
    /* Every wake comes here for every stream; only one with a PCM device has a timer. */
    if (stream->substream)
        hrtimer_try_to_cancel(&stream->sw_timer);
}"""),
    ("pcm_close",
     """    flush_work(&stream->io_work);
    return 0;
}

static int t2audio_pcm_prepare""",
     """    t2audio_pcm_quiesce_stream(stream);
    flush_work(&stream->io_work);
    hrtimer_cancel(&stream->sw_timer);
    cancel_work_sync(&stream->sw_work);
    return 0;
}

static int t2audio_pcm_prepare"""),
    ("pcm_prepare",
     """    /* A previous asynchronous STOP must finish before the ring is cleared. */
    flush_work(&stream->io_work);
    t2audio_pcm_reset_timing(stream);

    /* Neither direction may expose samples left over from the previous run. */
    {
        struct t2audio_dma_buf *bridge = t2audio_pcm_dma_buf(stream);

        if (bridge)
            t2audio_dma_memset(bridge, 0, 0, bridge->size);
    }""",
     """    /* A previous asynchronous STOP must finish before the ring is cleared. */
    t2audio_pcm_quiesce_stream(stream);
    flush_work(&stream->io_work);
    hrtimer_cancel(&stream->sw_timer);
    cancel_work_sync(&stream->sw_work);
    t2audio_pcm_reset_timing(stream);
    stream->sw_bridge_pos = 0;
    stream->sw_zero_end = 0;
    stream->sw_last_period = 0;

    /* Neither direction may expose samples left over from the previous run. */
    {
        struct t2audio_dma_buf *bridge = t2audio_pcm_dma_buf(stream);

        if (bridge)
            t2audio_dma_memset(bridge, 0, 0, bridge->size);
        if (stream->sw_mode && stream->sw_buf && stream->sw_buf_size)
            memset(stream->sw_buf, 0, stream->sw_buf_size);
    }"""),
    ("pcm_hw_params",
     """    if (!astream->buffer_cnt || !astream->buffers)
        return -EINVAL;

    if (params_buffer_bytes(hw_params) != astream->buffers[0].size)
        return -EINVAL;

    /* Match BridgeAudioController: expose the bridgeOS ring itself. */
    substream->runtime->dma_area = astream->buffers[0].ptr;
    substream->runtime->dma_addr = astream->buffers[0].dma_addr;
    substream->runtime->dma_bytes = astream->buffers[0].size;
    return 0;""",
     """    {
        size_t buf_bytes = params_buffer_bytes(hw_params);
        snd_pcm_format_t fmt = params_format(hw_params);
        u64 fmt_bit = pcm_format_to_bits(fmt);
        bool same_fmt;

        if (!astream->buffer_cnt || !astream->buffers || !astream->desc.bytes_per_frame)
            return -EINVAL;

        astream->hw_formats = t2audio_get_alsa_fmtbit(&astream->desc);
        astream->hw_frames = astream->buffers[0].size / astream->desc.bytes_per_frame;
        if (!astream->hw_formats || !astream->hw_frames)
            return -EINVAL;

        t2audio_pcm_quiesce_stream(astream);
        flush_work(&astream->io_work);
        hrtimer_cancel(&astream->sw_timer);
        cancel_work_sync(&astream->sw_work);
        if (astream->sw_buf) {
            vfree(astream->sw_buf);
            astream->sw_buf = NULL;
            astream->sw_buf_size = 0;
        }
        WRITE_ONCE(astream->sw_mode, false);

        same_fmt = (fmt_bit == astream->hw_formats);
        if (same_fmt && buf_bytes == astream->buffers[0].size) {
            /* Match BridgeAudioController: expose the bridgeOS ring itself. */
            substream->runtime->dma_area = astream->buffers[0].ptr;
            substream->runtime->dma_addr = astream->buffers[0].dma_addr;
            substream->runtime->dma_bytes = astream->buffers[0].size;
            return 0;
        }

        if (!same_fmt && !((astream->hw_formats == SNDRV_PCM_FMTBIT_S24_LE ||
                            astream->hw_formats == SNDRV_PCM_FMTBIT_FLOAT_LE) &&
                           (fmt == SNDRV_PCM_FORMAT_S32_LE ||
                            fmt == SNDRV_PCM_FORMAT_S16_LE)) &&
                         !(astream->hw_formats == SNDRV_PCM_FMTBIT_S32_LE &&
                           fmt == SNDRV_PCM_FORMAT_S16_LE))
            return -EINVAL;

        astream->sw_buf = vmalloc_user(buf_bytes);
        if (!astream->sw_buf)
            return -ENOMEM;
        astream->sw_buf_size = buf_bytes;
        WRITE_ONCE(astream->sw_mode, true);
        substream->runtime->dma_area = astream->sw_buf;
        substream->runtime->dma_addr = 0;
        substream->runtime->dma_bytes = buf_bytes;
        pr_info("t2bce_audio: sw adapter dev=%s dir=%s fmt=%d ch=%u rate=%u period=%u periods=%u hw_frames=%lu\\n",
                sdev->uid,
                substream->stream == SNDRV_PCM_STREAM_PLAYBACK ? "playback" : "capture",
                (int)fmt, params_channels(hw_params), params_rate(hw_params),
                params_period_size(hw_params), params_periods(hw_params),
                (unsigned long)astream->hw_frames);
        return 0;
    }"""),
    ("pcm_hw_free",
     """    flush_work(&stream->io_work);
    return 0;
}

static int t2audio_pcm_start_sync""",
     """    t2audio_pcm_quiesce_stream(stream);
    flush_work(&stream->io_work);
    hrtimer_cancel(&stream->sw_timer);
    cancel_work_sync(&stream->sw_work);
    if (stream->sw_buf) {
        vfree(stream->sw_buf);
        stream->sw_buf = NULL;
        stream->sw_buf_size = 0;
    }
    WRITE_ONCE(stream->sw_mode, false);
    return 0;
}

static int t2audio_pcm_start_sync"""),
    ("pcm_start_sync",
     """    /* Publish userspace's prefill before starting the remote consumer. */
    wmb();

    /*
     * START_IO can emit the reset timestamp before its response.  Publish the
     * stream first so deferred command handling cannot discard that anchor.
     */
    smp_store_release(&stream->started, 1);
    status = t2audio_cmd_start_io(sdev->a, sdev->dev_id);
    if (status) {
        smp_store_release(&stream->started, 0);
        return status;
    }""",
     """    if (READ_ONCE(stream->sw_mode)) {
        unsigned long flags;

        snd_pcm_stream_lock_irqsave(substream, flags);
        stream->sw_bridge_pos = 0;
        stream->sw_zero_end = 0;
        stream->sw_last_period = 0;
        if (substream->stream == SNDRV_PCM_STREAM_PLAYBACK)
            t2audio_sw_pump_locked(substream, stream, true);
        snd_pcm_stream_unlock_irqrestore(substream, flags);
    }

    /* Publish userspace's prefill before starting the remote consumer. */
    wmb();

    /*
     * START_IO can emit the reset timestamp before its response.  Publish the
     * stream first so deferred command handling cannot discard that anchor.
     */
    smp_store_release(&stream->started, 1);
    status = t2audio_cmd_start_io(sdev->a, sdev->dev_id);
    if (status) {
        smp_store_release(&stream->started, 0);
        return status;
    }
    if (READ_ONCE(stream->sw_mode) && smp_load_acquire(&stream->started))
        hrtimer_start(&stream->sw_timer, ms_to_ktime(2), HRTIMER_MODE_REL);"""),
    ("pcm_stop_sync",
     """    t2audio_pcm_quiesce_stream(stream);
    status = t2audio_cmd_stop_io(sdev->a, sdev->dev_id);""",
     """    t2audio_pcm_quiesce_stream(stream);
    hrtimer_cancel(&stream->sw_timer);
    cancel_work_sync(&stream->sw_work);
    status = t2audio_cmd_stop_io(sdev->a, sdev->dev_id);"""),
    ("init_stream_work",
     """    INIT_WORK(&stream->io_work, t2audio_pcm_io_work);
    stream->remote_io_state = T2AUDIO_REMOTE_IO_STOPPED;""",
     """    INIT_WORK(&stream->io_work, t2audio_pcm_io_work);
    INIT_WORK(&stream->sw_work, t2audio_sw_work);
    hrtimer_setup(&stream->sw_timer, t2audio_sw_timer_fn,
                  CLOCK_MONOTONIC, HRTIMER_MODE_REL);
    stream->remote_io_state = T2AUDIO_REMOTE_IO_STOPPED;"""),
    ("pcm_pointer",
     """static snd_pcm_uframes_t t2audio_pcm_pointer(struct snd_pcm_substream *substream)
{
    struct t2audio_stream *stream = t2audio_pcm_stream(substream);
    u64 latency = substream->stream == SNDRV_PCM_STREAM_CAPTURE ?
            stream->latency : 0;
    u64 elapsed_frames, period;
    s64 elapsed_ns;

    if (!smp_load_acquire(&stream->started))
        return 0;

    if (stream->timeline_fault)
        return SNDRV_PCM_POS_XRUN;
    if (stream->waiting_for_first_ts &&
            substream->stream == SNDRV_PCM_STREAM_CAPTURE)
        return 0;

    /*
     * BASPDevice's GetZeroTimestampBlock returns the last received
     * (sampleTime, hostTime) unchanged and the HAL models the clock between
     * those zero timestamps. bridgeaudiod sends one per ring pass, so the
     * driver takes the HAL's part: start at sampleTime and advance at the
     * stream rate from hostTime, but stay below the next zero timestamp.
     */
    elapsed_ns = (s64) (ktime_get_raw_ns() - stream->anchor_ns);
    elapsed_frames = elapsed_ns > 0 ? mul_u64_u32_div(elapsed_ns,
            substream->runtime->rate, NSEC_PER_SEC) : 0;
    period = stream->sample_period ? stream->sample_period :
            substream->runtime->buffer_size;
    elapsed_frames = min(elapsed_frames, period - 1);
    stream->reported_frames = max(stream->reported_frames,
            t2audio_position_frames(stream->sample_frames -
                                    stream->sample_base + elapsed_frames,
                                    latency));

    substream->runtime->delay = substream->stream == SNDRV_PCM_STREAM_PLAYBACK ?
            stream->latency : 0;
    return stream->reported_frames % substream->runtime->buffer_size;
}""",
     """static snd_pcm_uframes_t t2audio_pcm_pointer(struct snd_pcm_substream *substream)
{
    struct t2audio_stream *stream = t2audio_pcm_stream(substream);

    if (!smp_load_acquire(&stream->started))
        return 0;

    if (stream->timeline_fault)
        return SNDRV_PCM_POS_XRUN;
    if (stream->waiting_for_first_ts &&
            substream->stream == SNDRV_PCM_STREAM_CAPTURE)
        return 0;

    t2audio_advance_hw_frames(substream, stream);

    substream->runtime->delay = substream->stream == SNDRV_PCM_STREAM_PLAYBACK ?
            stream->latency : 0;
    return stream->reported_frames % substream->runtime->buffer_size;
}"""),
    ("pcm_mmap",
     """    if (!stream->buffer_cnt || !stream->buffers)
        return -EINVAL;

    buf = &stream->buffers[0];""",
     """    if (READ_ONCE(stream->sw_mode)) {
        if (!stream->sw_buf)
            return -EINVAL;
        return remap_vmalloc_range(area, stream->sw_buf, 0);
    }

    if (!stream->buffer_cnt || !stream->buffers)
        return -EINVAL;

    buf = &stream->buffers[0];"""),
    ("cleanup_subdevice",
     """void t2audio_pcm_cleanup_subdevice(struct t2audio_subdevice *sdev)
{
    if (sdev->out_stream_cnt && sdev->out_streams[0].substream)
        cancel_work_sync(&sdev->out_streams[0].io_work);
    if (sdev->in_stream_cnt && sdev->in_streams[0].substream)
        cancel_work_sync(&sdev->in_streams[0].io_work);
}""",
     """void t2audio_pcm_cleanup_subdevice(struct t2audio_subdevice *sdev)
{
    if (sdev->out_stream_cnt && sdev->out_streams[0].substream) {
        struct t2audio_stream *st = &sdev->out_streams[0];
        t2audio_pcm_quiesce_stream(st);
        cancel_work_sync(&st->io_work);
        hrtimer_cancel(&st->sw_timer);
        cancel_work_sync(&st->sw_work);
        vfree(st->sw_buf);
        st->sw_buf = NULL;
    }
    if (sdev->in_stream_cnt && sdev->in_streams[0].substream) {
        struct t2audio_stream *st = &sdev->in_streams[0];
        t2audio_pcm_quiesce_stream(st);
        cancel_work_sync(&st->io_work);
        hrtimer_cancel(&st->sw_timer);
        cancel_work_sync(&st->sw_work);
        vfree(st->sw_buf);
        st->sw_buf = NULL;
    }
}"""),
    ("handle_stream_timestamp",
     """    window_ns = mul_u64_u32_div(substream->runtime->buffer_size, NSEC_PER_SEC,
            substream->runtime->rate);""",
     """    {
        u64 hw_ring = stream->hw_frames ? stream->hw_frames :
                substream->runtime->buffer_size;
        window_ns = mul_u64_u32_div(hw_ring, NSEC_PER_SEC,
                substream->runtime->rate);
    }"""),
    ("sample_base",
     """    if (stream->waiting_for_first_ts)
        stream->sample_base = sample_frames -
                sample_frames % substream->runtime->buffer_size;""",
     """    if (stream->waiting_for_first_ts) {
        u64 hw_ring = stream->hw_frames ? stream->hw_frames :
                substream->runtime->buffer_size;
        stream->sample_base = sample_frames -
                sample_frames % hw_ring;
    }"""),
    ("timestamp_pump",
     """    if (substream->stream == SNDRV_PCM_STREAM_PLAYBACK)
        t2audio_pcm_check_stalled_writer(substream, stream);

    if (!substream->runtime->no_period_wakeup)
        snd_pcm_period_elapsed_under_stream_lock(substream);""",
     """    if (stream->sw_mode) {
        t2audio_sw_pump_locked(substream, stream, false);
        if (substream->runtime->period_size) {
            u64 cur_period = stream->reported_frames / substream->runtime->period_size;
            if (cur_period != stream->sw_last_period) {
                stream->sw_last_period = cur_period;
                if (!substream->runtime->no_period_wakeup)
                    snd_pcm_period_elapsed_under_stream_lock(substream);
            }
        }
    } else {
        if (substream->stream == SNDRV_PCM_STREAM_PLAYBACK)
            t2audio_pcm_check_stalled_writer(substream, stream);

        if (!substream->runtime->no_period_wakeup)
            snd_pcm_period_elapsed_under_stream_lock(substream);
    }"""),
], older="t2audio_sw_pump_locked")
