"""Minimal OpenAI-compatible server for Intel NPU using openvino-genai.

Exposes /health, /v1/models, and /v1/chat/completions (streaming & non-streaming)
so deskside_ai, Continue, and Copilot can talk to an Intel NPU on Windows.
"""

import argparse
import asyncio
import json
import os
import queue
import threading
import time
import uuid
from pathlib import Path

import openvino_genai as ov_genai
from fastapi import FastAPI, HTTPException
from fastapi.responses import StreamingResponse
from huggingface_hub import snapshot_download
from pydantic import BaseModel
import uvicorn


class ChatRequest(BaseModel):
    model: str | None = None
    messages: list[dict]
    stream: bool = False
    temperature: float | None = None
    max_tokens: int | None = None
    seed: int | None = None


class EmbedRequest(BaseModel):
    model: str | None = None
    input: str | list[str]


def _format_prompt(pipe: ov_genai.LLMPipeline, messages: list[dict]) -> str:
    """Format OpenAI messages using the model's chat template."""
    norm = []
    for m in messages:
        content = m.get("content", "")
        if isinstance(content, list):
            content = "\n".join(
                p.get("text", "") for p in content if isinstance(p, dict) and p.get("type") == "text"
            )
        norm.append({"role": m.get("role", "user"), "content": str(content)})
    tok = pipe.get_tokenizer()
    try:
        return tok.apply_chat_template(norm, add_generation_prompt=True)
    except Exception:
        return "\n".join(f"{m['role']}: {m['content']}" for m in norm) + "\nassistant:"


def _resolve_model(model_id: str, cache_dir: str) -> Path:
    local_dir = Path(model_id)
    if local_dir.exists():
        return local_dir
    print(f"Downloading {model_id} to {cache_dir}...")
    return Path(snapshot_download(model_id, cache_dir=cache_dir))


def create_app(model_id: str | None, embed_model_id: str | None, device: str, max_prompt_len: int, max_new_tokens: int) -> FastAPI:
    cache_dir = os.environ.get("HF_HOME") or str(Path.home() / ".cache" / "huggingface")
    pipe = None
    tok = None
    if model_id:
        local_dir = _resolve_model(model_id, cache_dir)
        print(f"Compiling {model_id} for {device} (this may take a minute on first run)...")
        ov_config = {}
        if device.upper() == "NPU":
            ov_config["MAX_PROMPT_LEN"] = max_prompt_len
            ov_config["MIN_RESPONSE_LEN"] = min(max_new_tokens, 512)
        pipe = ov_genai.LLMPipeline(str(local_dir), device, **ov_config)
        tok = pipe.get_tokenizer()

    embed_pipe = None
    if embed_model_id:
        embed_dir = _resolve_model(embed_model_id, cache_dir)
        print(f"Compiling embedding model {embed_model_id} for {device}...")
        ecfg = ov_genai.TextEmbeddingPipeline.Config()
        ecfg.normalize = True
        embed_pipe = ov_genai.TextEmbeddingPipeline(str(embed_dir), device, ecfg)

    gen_lock = asyncio.Lock()

    app = FastAPI(title="OpenVINO GenAI NPU Server")

    @app.get("/health")
    def health():
        return {"status": "ok", "model": model_id, "embed_model": embed_model_id, "device": device}

    @app.get("/v1/models")
    def list_models():
        data = []
        if model_id:
            data.append({
                "id": model_id,
                "object": "model",
                "owned_by": f"openvino-{device.lower()}",
                "max_model_len": max_prompt_len + max_new_tokens,
            })
        if embed_model_id:
            data.append({
                "id": embed_model_id,
                "object": "model",
                "owned_by": f"openvino-{device.lower()}",
            })
        return {"object": "list", "data": data}

    def _build_config(req: ChatRequest) -> ov_genai.GenerationConfig:
        cfg = ov_genai.GenerationConfig()
        cfg.max_new_tokens = min(req.max_tokens or max_new_tokens, max_new_tokens)
        if req.temperature is not None and req.temperature > 0:
            cfg.do_sample = True
            cfg.temperature = float(req.temperature)
        else:
            cfg.do_sample = False
        if req.seed is not None:
            cfg.rng_seed = int(req.seed)
        return cfg

    @app.post("/v1/embeddings")
    async def embeddings(req: EmbedRequest):
        if embed_pipe is None:
            raise HTTPException(404, "No embedding model loaded (start with --embed-model)")
        texts = [req.input] if isinstance(req.input, str) else req.input
        async with gen_lock:
            vecs = await asyncio.to_thread(embed_pipe.embed_documents, texts)
        prompt_tokens = sum(max(1, len(t) // 4) for t in texts)
        return {
            "object": "list",
            "data": [
                {"object": "embedding", "index": i, "embedding": list(map(float, v))}
                for i, v in enumerate(vecs)
            ],
            "model": embed_model_id,
            "usage": {"prompt_tokens": prompt_tokens, "total_tokens": prompt_tokens},
        }

    @app.post("/v1/chat/completions")
    async def chat_completions(req: ChatRequest):
        if pipe is None:
            raise HTTPException(404, "No chat model loaded (start with --model)")
        if not req.messages:
            raise HTTPException(400, "messages cannot be empty")
        prompt = _format_prompt(pipe, req.messages)
        cfg = _build_config(req)
        chat_id = f"chatcmpl-{uuid.uuid4().hex[:12]}"
        created = int(time.time())

        try:
            prompt_tokens = len(tok.encode(prompt).input_ids.data[0])
        except Exception:
            prompt_tokens = max(1, len(prompt) // 4)

        if not req.stream:
            async with gen_lock:
                text = await asyncio.to_thread(pipe.generate, prompt, cfg)
            try:
                comp_tokens = len(tok.encode(text).input_ids.data[0])
            except Exception:
                comp_tokens = max(1, len(text) // 4)
            return {
                "id": chat_id,
                "object": "chat.completion",
                "created": created,
                "model": model_id,
                "choices": [{
                    "index": 0,
                    "message": {"role": "assistant", "content": text},
                    "finish_reason": "stop",
                }],
                "usage": {
                    "prompt_tokens": prompt_tokens,
                    "completion_tokens": comp_tokens,
                    "total_tokens": prompt_tokens + comp_tokens,
                },
            }

        async def event_stream():
            q: queue.Queue[str | Exception | None] = queue.Queue()
            out_chunks: list[str] = []

            def streamer(subword: str) -> bool:
                out_chunks.append(subword)
                q.put(subword)
                return False

            def worker():
                try:
                    pipe.generate(prompt, cfg, streamer=streamer)
                except Exception as exc:
                    q.put(exc)
                finally:
                    q.put(None)

            async with gen_lock:
                t = threading.Thread(target=worker, daemon=True)
                t.start()
                while True:
                    item = await asyncio.to_thread(q.get)
                    if item is None:
                        break
                    if isinstance(item, Exception):
                        yield f"data: {json.dumps({'error': {'message': str(item)}})}\n\n"
                        yield "data: [DONE]\n\n"
                        return
                    chunk = {
                        "id": chat_id,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": model_id,
                        "choices": [{"index": 0, "delta": {"content": item}, "finish_reason": None}],
                    }
                    yield f"data: {json.dumps(chunk)}\n\n"

                comp_tokens = len(out_chunks)
                done_chunk = {
                    "id": chat_id,
                    "object": "chat.completion.chunk",
                    "created": created,
                    "model": model_id,
                    "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                    "usage": {
                        "prompt_tokens": prompt_tokens,
                        "completion_tokens": comp_tokens,
                        "total_tokens": prompt_tokens + comp_tokens,
                    },
                }
                yield f"data: {json.dumps(done_chunk)}\n\n"
                yield "data: [DONE]\n\n"

        return StreamingResponse(event_stream(), media_type="text/event-stream")

    return app


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--model", default=None)
    p.add_argument("--embed-model", default=None)
    p.add_argument("--device", default="NPU")
    p.add_argument("--host", default="0.0.0.0")
    p.add_argument("--port", type=int, default=8000)
    p.add_argument("--max-prompt-len", type=int, default=4096)
    p.add_argument("--max-new-tokens", type=int, default=1024)
    args = p.parse_args()
    if not args.model and not args.embed_model:
        p.error("Provide --model and/or --embed-model")

    app = create_app(args.model, args.embed_model, args.device, args.max_prompt_len, args.max_new_tokens)
    uvicorn.run(app, host=args.host, port=args.port)


if __name__ == "__main__":
    main()
