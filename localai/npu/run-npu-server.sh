#!/system/bin/sh
# On-device Intel NPU OpenVINO GenAI server for gbOS86 local AI
# Serves OpenVINO/gemma-4-E2B-it-int4-cw-ov (VLMPipeline: text + vision)
# and OpenVINO/bge-base-en-v1.5-int8-ov (TextEmbeddingPipeline) on Intel NPU (accel0).
ROOT=/data/gbos-localai/ovroot
MODELS=/data/gbos-localai/npu-models
PORT="${1:-8089}"
LOG="/data/local/tmp/ov-npu-server-${PORT}.log"

[ -x "$ROOT/usr/bin/python3" ] && [ -d "$MODELS/gemma-4-E2B-it-int4-cw-ov" ] || exit 0

# Ensure both Android (/dev/accel0) and Linux Level Zero (/dev/accel/accel0) nodes are accessible
prep_accel_nodes() {
  for d in /dev/accel0 /dev/accel/accel0; do
    if [ -c "$d" ]; then
      chmod 0666 "$d" 2>/dev/null
      chown system:system "$d" 2>/dev/null
      chcon u:object_r:npu_device:s0 "$d" 2>/dev/null
    fi
  done
}
prep_accel_nodes

mkdir -p /dev/shm "$ROOT/proc" "$ROOT/sys" "$ROOT/dev" "$ROOT/tmp" "$ROOT/models" "$MODELS/ov-cache"
chmod 1777 /dev/shm "$ROOT/tmp" 2>/dev/null

grep -q " $ROOT/proc " /proc/mounts || mount -t proc proc "$ROOT/proc"
grep -q " $ROOT/sys " /proc/mounts || mount --bind /sys "$ROOT/sys"
grep -q " $ROOT/dev " /proc/mounts || mount --bind /dev "$ROOT/dev"
grep -q " $ROOT/models " /proc/mounts || mount --bind "$MODELS" "$ROOT/models"

: > "$LOG"
# Supervised respawn loop (0% CPU blocked in wait while server is healthy; auto-recovers on crash/LMKD kill)
while :; do
  if [ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 2097152 ]; then
    mv -f "$LOG" "${LOG}.prev" 2>/dev/null || : > "$LOG"
  fi
  prep_accel_nodes
  chroot "$ROOT" /usr/bin/env \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/root \
    TMPDIR=/tmp \
    OMP_NUM_THREADS=4 \
    OV_HOST=127.0.0.1 \
    OV_PORT="$PORT" \
    OV_DEVICE="${OV_DEVICE:-auto}" \
    OV_VLM_DIR=/models/gemma-4-E2B-it-int4-cw-ov \
    OV_EMB_DIR=/models/bge-base-en-v1.5-int8-ov \
    OV_CACHE_DIR=/models/ov-cache \
    /usr/bin/python3 /usr/local/bin/ov_npu_server.py >> "$LOG" 2>&1
  _rc=$?
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ov-npu-supervisor] server exited (rc=$_rc); restarting in 3s..." >> "$LOG"
  echo "gbos-localai: ov_npu_server exited (rc=$_rc); restarting in 3s" > /dev/kmsg 2>/dev/null || true
  sleep 3
done
