#!/usr/bin/env python3
"""
OpenAI-compatible OpenVINO GenAI inference server for gbOS86 (Intel Core Ultra NPU / iGPU / CPU).
Serves:
  - POST /v1/chat/completions -> OpenVINO/gemma-4-E2B-it-int4-cw-ov (VLMPipeline: text + vision)
  - POST /v1/embeddings       -> OpenVINO/bge-base-en-v1.5-int8-ov (TextEmbeddingPipeline)
  - GET  /v1/models, /health  -> Health & active device metadata

Designed for 0% idle CPU and immediate intel_vpu runtime PM autosuspend between requests.
"""
import base64
import io
import json
import os
import re
import sys
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np
from PIL import Image
import openvino as ov
import openvino_genai as ov_genai

HOST = os.environ.get("OV_HOST", "127.0.0.1")
PORT = int(os.environ.get("OV_PORT", "8089"))
VLM_DIR = os.environ.get("OV_VLM_DIR", "/models/gemma-4-E2B-it-int4-cw-ov")
EMB_DIR = os.environ.get("OV_EMB_DIR", "/models/bge-base-en-v1.5-int8-ov")
CACHE_DIR = os.environ.get("OV_CACHE_DIR", "/models/ov-cache")
TARGET_DEVICE = os.environ.get("OV_DEVICE", "auto")
MAX_PROMPT_LEN = int(os.environ.get("OV_MAX_PROMPT_LEN", "2048"))
EMB_MAX_LEN = int(os.environ.get("OV_EMB_MAX_LEN", "512"))
IMAGE_MAX_SIDE = int(os.environ.get("OV_IMAGE_MAX_SIDE", "768"))

os.makedirs(CACHE_DIR, exist_ok=True)

npu_lock = threading.Lock()
vlm_pipe = None
vlm_tokenizer = None
vlm_device_active = None
emb_pipe = None
emb_device_active = None


def log(msg: str) -> None:
    ts = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{ts}] [ov-npu] {msg}", flush=True)


def strip_thinking(text: str) -> str:
    # Remove Gemma 4 thought channels if ever emitted
    if "<|channel>thought" in text:
        parts = text.split("<channel|>")
        text = parts[-1] if len(parts) > 1 else re.sub(r"<\|channel>thought.*", "", text, flags=re.S)
    text = re.sub(r"<think>.*?</think>", "", text, flags=re.S)
    for tok in ("<turn|>", "<eos>", "<|eot_id|>"):
        if tok in text:
            text = text.split(tok)[0]
    return text.strip()


def decode_data_uri_to_tensor(uri: str) -> ov.Tensor:
    if uri.startswith("data:"):
        _, b64 = uri.split(",", 1)
        raw = base64.b64decode(b64)
    else:
        raw = base64.b64decode(uri)
    img = Image.open(io.BytesIO(raw)).convert("RGB")
    w, h = img.size
    m = max(w, h)
    if m > IMAGE_MAX_SIDE:
        scale = IMAGE_MAX_SIDE / float(m)
        nw, nh = max(1, int(round(w * scale))), max(1, int(round(h * scale)))
        img = img.resize((nw, nh), Image.Resampling.BILINEAR)
    arr = np.ascontiguousarray(np.array(img, dtype=np.uint8))
    return ov.Tensor(arr)


def truncate_text_to_budget(text: str, max_chars: int) -> str:
    if len(text) <= max_chars:
        return text
    keep_head = int(max_chars * 0.75)
    keep_tail = max(0, max_chars - keep_head - 32)
    return text[:keep_head] + "\n...[truncated]...\n" + (text[-keep_tail:] if keep_tail > 0 else "")


def count_text_tokens(text: str) -> int:
    if not text:
        return 0
    if vlm_tokenizer is not None:
        try:
            tok = vlm_tokenizer.encode(text)
            return int(tok.input_ids.shape[-1])
        except Exception:
            pass
    return (len(text) + 1) // 2


def fit_messages_to_token_budget(msgs: list, avail_tokens: int) -> list:
    """Ensure rendered multi-turn prompt strictly fits within NPU static MAX_PROMPT_LEN."""
    def total_tokens(mlist: list) -> int:
        # ~10 chat-template framing tokens per turn + 24 BOS/generation-prompt tokens
        return 24 + sum(count_text_tokens(m["content"]) + 10 for m in mlist)

    # 1. Drop oldest middle turns first if multi-turn conversation exceeds budget
    while len(msgs) > 2 and total_tokens(msgs) > avail_tokens:
        drop_idx = 1 if msgs[0]["role"] == "system" else 0
        msgs.pop(drop_idx)
        # Re-merge adjacent identical roles after dropping a turn so ChatHistory stays strictly alternating
        merged = []
        for m in msgs:
            if merged and merged[-1]["role"] == m["role"]:
                merged[-1]["content"] += "\n" + m["content"]
            else:
                merged.append(m)
        msgs = merged

    # 2. Shrink longest message until exact tokenizer count fits avail_tokens
    for _ in range(8):
        cur = total_tokens(msgs)
        if cur <= avail_tokens:
            break
        longest_idx = max(range(len(msgs)), key=lambda i: len(msgs[i]["content"]))
        cur_len = len(msgs[longest_idx]["content"])
        if cur_len <= 160:
            break
        ratio = max(0.25, min(0.82, (avail_tokens / float(max(cur, 1))) * 0.90))
        new_budget = max(160, int(cur_len * ratio))
        msgs[longest_idx]["content"] = truncate_text_to_budget(msgs[longest_idx]["content"], new_budget)
    return msgs


def generate_vlm_cpu_fallback(hist, ov_images: list, gen_cfg):
    """On-demand CPU fallback if an edge-case multimodal request ever overflows NPU static graph."""
    log("WARNING: NPU generate raised exception; running single-request CPU VLMPipeline fallback...")
    cpu_pipe = ov_genai.VLMPipeline(VLM_DIR, "CPU", CACHE_DIR=CACHE_DIR)
    if ov_images:
        return cpu_pipe.generate(hist, images=ov_images, generation_config=gen_cfg)
    return cpu_pipe.generate(hist, generation_config=gen_cfg)


def init_pipelines() -> None:
    global vlm_pipe, vlm_tokenizer, vlm_device_active, emb_pipe, emb_device_active

    core = ov.Core()
    avail = core.available_devices
    log(f"OpenVINO {ov.__version__} available_devices={avail}")
    for d in avail:
        try:
            log(f"  {d}: {core.get_property(d, 'FULL_DEVICE_NAME')}")
        except Exception:
            pass

    if TARGET_DEVICE.lower() == "auto":
        dev = next((c for c in ("NPU", "GPU", "CPU") if c in avail), "CPU")
        log(f"Auto-selected OpenVINO device: {dev}")
    elif TARGET_DEVICE in avail:
        dev = TARGET_DEVICE
    else:
        dev = next((c for c in ("GPU", "CPU") if c in avail), "CPU")
        log(f"WARNING: requested device {TARGET_DEVICE} not in {avail}; falling back to {dev}")

    # 1. TextEmbeddingPipeline on NPU
    if os.path.isdir(EMB_DIR):
        t0 = time.time()
        emb_cfg = ov_genai.TextEmbeddingPipeline.Config()
        emb_cfg.max_length = EMB_MAX_LEN
        emb_cfg.pad_to_max_length = True
        emb_cfg.batch_size = 1
        emb_cfg.normalize = True
        try:
            log(f"Loading TextEmbeddingPipeline from {EMB_DIR} on {dev} (max_length={EMB_MAX_LEN}, pad=True, cache={CACHE_DIR})...")
            emb_pipe = ov_genai.TextEmbeddingPipeline(EMB_DIR, dev, emb_cfg, CACHE_DIR=CACHE_DIR)
            emb_device_active = dev
            # Warmup single pass
            _ = emb_pipe.embed_documents(["warmup"])
            log(f"TextEmbeddingPipeline READY on {emb_device_active} in {time.time() - t0:.2f}s")
        except Exception as e:
            log(f"TextEmbeddingPipeline failed on {dev}: {e}; retrying on CPU...")
            emb_pipe = ov_genai.TextEmbeddingPipeline(EMB_DIR, "CPU", emb_cfg)
            emb_device_active = "CPU"
            log(f"TextEmbeddingPipeline READY on CPU in {time.time() - t0:.2f}s")

    # 2. VLMPipeline (Gemma 4 E2B multimodal LLM + Vision) on NPU
    if os.path.isdir(VLM_DIR):
        t0 = time.time()
        vlm_tokenizer = ov_genai.Tokenizer(VLM_DIR)
        try:
            log(f"Loading VLMPipeline from {VLM_DIR} on {dev} (MAX_PROMPT_LEN={MAX_PROMPT_LEN}, cache={CACHE_DIR})...")
            vlm_pipe = ov_genai.VLMPipeline(
                VLM_DIR,
                dev,
                CACHE_DIR=CACHE_DIR,
                MAX_PROMPT_LEN=MAX_PROMPT_LEN,
            )
            vlm_device_active = dev
            log(f"VLMPipeline READY on {vlm_device_active} in {time.time() - t0:.2f}s")
        except Exception as e1:
            log(f"VLMPipeline with MAX_PROMPT_LEN={MAX_PROMPT_LEN} on {dev} raised: {e1}")
            try:
                log(f"Retrying VLMPipeline on {dev} with default NPU properties...")
                vlm_pipe = ov_genai.VLMPipeline(VLM_DIR, dev, CACHE_DIR=CACHE_DIR)
                vlm_device_active = dev
                log(f"VLMPipeline READY on {vlm_device_active} in {time.time() - t0:.2f}s")
            except Exception as e2:
                log(f"VLMPipeline on {dev} failed ({e2}); falling back to CPU...")
                vlm_pipe = ov_genai.VLMPipeline(VLM_DIR, "CPU", CACHE_DIR=CACHE_DIR)
                vlm_device_active = "CPU"
                log(f"VLMPipeline READY on CPU in {time.time() - t0:.2f}s")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send_json(self, status: int, obj: dict) -> None:
        raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path.startswith("/health") or self.path.startswith("/v1/models"):
            self._send_json(200, {
                "status": "ok",
                "object": "list",
                "vlm_device": vlm_device_active,
                "embedding_device": emb_device_active,
                "data": [
                    {"id": "gemma-4-e2b", "object": "model", "device": vlm_device_active},
                    {"id": "bge-base-en-v1.5", "object": "model", "device": emb_device_active},
                ],
            })
        else:
            self._send_json(404, {"error": {"message": f"Not found: {self.path}"}})

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length) if length > 0 else b"{}"
            req = json.loads(body.decode("utf-8"))
        except Exception as e:
            self._send_json(400, {"error": {"message": f"Invalid JSON: {e}"}})
            return

        if self.path.startswith("/v1/embeddings") or self.path.startswith("/embeddings"):
            self._handle_embeddings(req)
        elif self.path.startswith("/v1/chat/completions") or self.path.startswith("/chat/completions"):
            self._handle_chat(req)
        else:
            self._send_json(404, {"error": {"message": f"Unsupported endpoint: {self.path}"}})

    def _handle_embeddings(self, req: dict) -> None:
        if emb_pipe is None:
            self._send_json(503, {"error": {"message": "Embedding pipeline not loaded"}})
            return
        inp = req.get("input", [])
        if isinstance(inp, str):
            texts = [inp]
        elif isinstance(inp, list):
            texts = [x if isinstance(x, str) and x.strip() else " " for x in inp]
        else:
            self._send_json(400, {"error": {"message": "input must be string or list of strings"}})
            return

        t0 = time.time()
        try:
            with npu_lock:
                vecs = [emb_pipe.embed_documents([t])[0] for t in texts]
            dt_ms = (time.time() - t0) * 1000.0
            log(f"embeddings[{emb_device_active}]: {len(vecs)} chunk(s) x {len(vecs[0]) if vecs else 0}d in {dt_ms:.1f} ms")
            data = [
                {"object": "embedding", "index": i, "embedding": [float(v) for v in vec]}
                for i, vec in enumerate(vecs)
            ]
            self._send_json(200, {
                "object": "list",
                "data": data,
                "model": "bge-base-en-v1.5-int8-ov",
                "usage": {"prompt_tokens": 0, "total_tokens": 0},
            })
        except Exception as e:
            traceback.print_exc()
            self._send_json(500, {"error": {"message": f"Embedding error: {e}"}})

    def _handle_chat(self, req: dict) -> None:
        if vlm_pipe is None:
            self._send_json(503, {"error": {"message": "VLM pipeline not loaded"}})
            return

        raw_msgs = req.get("messages", [])
        if not raw_msgs:
            self._send_json(400, {"error": {"message": "messages is empty"}})
            return

        ov_images = []
        norm_msgs = []
        # Reserve ~320 tokens per image + 96 tokens overhead within MAX_PROMPT_LEN (~3.4 chars/token)
        for m in raw_msgs:
            role = m.get("role", "user")
            if role not in ("system", "user", "assistant"):
                role = "user"
            content = m.get("content", "")
            text_parts = []
            if isinstance(content, str):
                if content:
                    text_parts.append(content)
            elif isinstance(content, list):
                for part in content:
                    if not isinstance(part, dict):
                        continue
                    ptype = part.get("type")
                    if ptype == "text" and part.get("text"):
                        text_parts.append(str(part["text"]))
                    elif ptype == "image_url":
                        iu = part.get("image_url") or {}
                        url = iu.get("url") if isinstance(iu, dict) else None
                        if url:
                            img_idx = len(ov_images)
                            ov_images.append(decode_data_uri_to_tensor(url))
                            text_parts.insert(0, f"<ov_genai_image_{img_idx}>")
            joined = "\n".join(text_parts).strip()
            if not joined:
                continue
            if norm_msgs and norm_msgs[-1]["role"] == role:
                norm_msgs[-1]["content"] += "\n" + joined
            else:
                norm_msgs.append({"role": role, "content": joined})

        if not norm_msgs:
            norm_msgs = [{"role": "user", "content": "Hello"}]

        # Guard prompt length for static NPU MAX_PROMPT_LEN budget using real tokenizer counts
        img_token_reserve = len(ov_images) * 340 + 96
        avail_tokens = max(256, MAX_PROMPT_LEN - img_token_reserve)
        norm_msgs = fit_messages_to_token_budget(norm_msgs, avail_tokens)

        max_tokens = int(req.get("max_tokens") or 512)
        max_tokens = max(1, min(max_tokens, 1024))
        temp = req.get("temperature")
        top_p = req.get("top_p")
        stops = req.get("stop") or []
        if isinstance(stops, str):
            stops = [stops]

        gen_cfg = ov_genai.GenerationConfig()
        gen_cfg.max_new_tokens = max_tokens
        if temp is not None and float(temp) > 0.01:
            gen_cfg.do_sample = True
            gen_cfg.temperature = float(temp)
            if top_p is not None and 0.0 < float(top_p) <= 1.0:
                gen_cfg.top_p = float(top_p)
        else:
            gen_cfg.do_sample = False
        if stops:
            try:
                gen_cfg.stop_strings = set(str(s) for s in stops[:4] if s)
            except Exception:
                pass

        t0 = time.time()
        used_dev = vlm_device_active
        try:
            hist = ov_genai.ChatHistory(norm_msgs)
            with npu_lock:
                try:
                    if ov_images:
                        res = vlm_pipe.generate(hist, images=ov_images, generation_config=gen_cfg)
                    else:
                        res = vlm_pipe.generate(hist, generation_config=gen_cfg)
                except Exception as npu_err:
                    if vlm_device_active == "CPU":
                        raise
                    log(f"NPU generate error ({npu_err}); falling back to CPU for this request")
                    res = generate_vlm_cpu_fallback(hist, ov_images, gen_cfg)
                    used_dev = "CPU-fallback"
            raw_out = res.texts[0] if hasattr(res, "texts") and res.texts else str(res)
            out = strip_thinking(raw_out)
            for s in stops:
                if s and s in out:
                    out = out.split(s)[0].strip()
            if not out:
                out = raw_out.strip() or "OK"
            dt_ms = (time.time() - t0) * 1000.0
            log(f"chat[{used_dev}]: msgs={len(norm_msgs)} imgs={len(ov_images)} max_tok={max_tokens} -> {len(out)} chars in {dt_ms:.0f} ms")

            if req.get("stream"):
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()
                chunk = {
                    "id": "chatcmpl-npu",
                    "object": "chat.completion.chunk",
                    "choices": [{"index": 0, "delta": {"role": "assistant", "content": out}, "finish_reason": "stop"}],
                }
                self.wfile.write(f"data: {json.dumps(chunk, ensure_ascii=False)}\n\ndata: [DONE]\n\n".encode("utf-8"))
                return

            self._send_json(200, {
                "id": "chatcmpl-npu",
                "object": "chat.completion",
                "created": int(time.time()),
                "model": req.get("model", "gemma-4-e2b"),
                "choices": [
                    {
                        "index": 0,
                        "message": {"role": "assistant", "content": out},
                        "finish_reason": "stop",
                    }
                ],
                "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
            })
        except Exception as e:
            traceback.print_exc()
            self._send_json(500, {"error": {"message": f"NPU VLM inference error: {e}"}})


def main() -> None:
    init_pipelines()
    srv = ThreadingHTTPServer((HOST, PORT), Handler)
    srv.daemon_threads = True
    log(f"Listening on http://{HOST}:{PORT} (VLM={vlm_device_active}, EMB={emb_device_active})")
    srv.serve_forever()


if __name__ == "__main__":
    main()
