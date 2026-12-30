#!/system/bin/sh
# Installed at /data/gbos-localai/models/run-llama.sh:
# Delegates gbOS86 local AI (127.0.0.1:8089) to Intel NPU OpenVINO GenAI server,
# with automatic fallback to CPU llama-server if NPU runtime is absent.
if [ -x /data/gbos-localai/run-npu-server.sh ] && [ -c /dev/accel0 ]; then
  exec /data/gbos-localai/run-npu-server.sh 8089
fi
exec /system/bin/sh /data/gbos-localai/models/run-llama.cpu.bak
