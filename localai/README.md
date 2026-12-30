# On-Device & Custom-API Local AI Replacement for AICore (`localai/`)

Google's stock **AICore** (`com.google.android.aicore`) refuses to provision Gemini Nano weights on non-Google laptops because x86 PCs lack Google hardware key attestation (`HANDOFF.md`, 2026-10-16).

This opt-in replacement (`LOCAL_AI=1` in `gbos.cfg`, **off by default**) implements the Android 17 `com.google.android.aicore` Binder interfaces (`IAICoreService`, `ILLMService` including `getTokenInfo` and Loam semantic search prompt tags, `ITextEmbeddingService`, and `IMagicRewriteService`) and answers requests through any OpenAI-compatible `/v1/chat/completions` + `/v1/embeddings` endpoint — including **100% offline on-device inference on Intel Core Ultra NPUs (`intel_vpu` 37xx/40xx/50xx), Intel Xe/Arc iGPUs, or x86-64 CPUs**.

## Supported Android Desktop Features

* **Magic Pointer (`gPointer`)**: Multimodal text + screenshot/image action chips (`ILLMService`, Feature `713`, with `patch_gpointer.py` bypassing the secondary `RobinKit` capability gate).
* **Loam On-Device File & Photo Semantic Search**: Document/image indexing, query parsing, `getTokenInfo` token counting, and `ITextEmbeddingService` (`bge-base-en-v1.5` 768-D normalized embeddings).
* **Gboard / System Magic Rewrite**: Tone & proofreading rewrites via `IMagicRewriteService`.

## Backends (`127.0.0.1:8089` or Custom Endpoint)

When `LOCAL_AI=1` is set in `gbos.cfg`, `usb/localai/run-llama.sh` starts automatically at `boot_completed` in priority order:

1. **Intel Core Ultra NPU / iGPU / CPU via OpenVINO GenAI (`localai/npu/`)**:
   * Runs inside a lightweight Debian Trixie chroot (`/data/gbos-localai/ovroot`, built by `localai/npu/build_ovroot.sh`) using Intel Level Zero + `intel-npu-driver` against `/dev/accel0` (`/dev/accel/accel0`).
   * `ov_npu_server.py` (`OV_DEVICE=auto`) automatically selects `"NPU"` when an Intel Core Ultra NPU (Meteor Lake, Lunar Lake, Arrow Lake, Panther Lake) is available, falling back to `"GPU"` or `"CPU"` otherwise.
   * Serves `OpenVINO/gemma-4-E2B-it-int4-cw-ov` (`VLMPipeline`, text + vision) and `OpenVINO/bge-base-en-v1.5-int8-ov` (`TextEmbeddingPipeline`) on `http://127.0.0.1:8089/v1` with 0% idle CPU and automatic `intel_vpu` D0i3 runtime PM autosuspend between requests.
2. **Local CPU `llama.cpp` (`localai/build_llama.sh`)**:
   * Runs `/data/gbos-localai/models/llama-server` with a quantized GGUF VLM + `mmproj.gguf` on `127.0.0.1:8089` on AMD Ryzen or older Intel CPUs without an NPU.
3. **External OpenAI-Compatible API (`/data/gbos-localai/api.conf`)**:
   * Point `BASE_URL`, `MODEL`, and `API_KEY` in `/data/gbos-localai/api.conf` (mode `0600`, root-only) at a LAN server or cloud OpenAI-compatible API (such as Gemini's OpenAI endpoint, OpenRouter, or OpenAI).

Example `/data/gbos-localai/api.conf` for on-device NPU / `llama-server`:

```ini
BASE_URL=http://127.0.0.1:8089/v1
MODEL=gemma-4-e2b
API_KEY=local
MAX_PER_HOUR=600
```

## Building & Testing

```sh
localai/fetch_toolchain.sh       # Android build-tools + platform jar into localai/.toolchain
localai/build_apk.sh             # -> usb/localai/localai.apk
localai/build_gpointer.sh        # -> usb/localai/gpointer.apk (gitignored; requires local product_a.img)
localai/npu/build_ovroot.sh      # -> ovroot.tar.gz (gitignored; OpenVINO GenAI + Level Zero NPU runtime)
localai/build_llama.sh           # -> static CPU llama-server fallback
localai/test.sh                  # Dockerized Java unit tests (ChipsTest, WireTest, ApiTest)
```
