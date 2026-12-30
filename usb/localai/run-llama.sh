#!/system/bin/sh
# On-device local AI inference launcher for gbOS86 (LOCAL_AI=1):
#   1. Custom user override script at /data/gbos-localai/models/run-llama.sh, if present.
#   2. Intel Core Ultra NPU / iGPU / CPU OpenVINO GenAI server (/data/gbos-localai/ovroot + npu-models), if staged.
#   3. Local llama-server GGUF (/data/gbos-localai/models/llama-server + gemma-4-E2B.gguf), if staged.
#   4. Otherwise exits 0 cleanly (e.g. when /data/gbos-localai/api.conf points to an external OpenAI-compatible endpoint).
if [ -x /data/gbos-localai/models/run-llama.sh ]; then
  exec /system/bin/sh /data/gbos-localai/models/run-llama.sh
fi
if [ -x /data/gbos-localai/run-npu-server.sh ] && [ -x /data/gbos-localai/ovroot/usr/bin/python3 ]; then
  exec /system/bin/sh /data/gbos-localai/run-npu-server.sh 8089
fi
BIN=/data/gbos-localai/models/llama-server
MODEL=/data/gbos-localai/models/gemma-4-E2B.gguf
MMPROJ=/data/gbos-localai/models/mmproj.gguf
LOG=/data/local/tmp/llama-server.log
[ -x "$BIN" ] && [ -f "$MODEL" ] || exit 0
MM_ARGS=""
[ -f "$MMPROJ" ] && MM_ARGS="--mmproj $MMPROJ --image-max-tokens 70"
exec "$BIN" \
  --model "$MODEL" \
  $MM_ARGS \
  --alias gemma-4-e2b \
  --host 127.0.0.1 \
  --port 8089 \
  --ctx-size 4096 \
  --threads 4 \
  --threads-batch 8 \
  --parallel 1 \
  --embeddings \
  --pooling mean \
  --no-webui \
  > "$LOG" 2>&1
