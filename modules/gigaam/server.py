import asyncio
import json
import os
import subprocess
import sys
import tempfile
import threading
from typing import Optional

import gigaam
import torch
import uvicorn
from fastapi import (
    FastAPI,
    File,
    Form,
    HTTPException,
    UploadFile,
    WebSocket,
    WebSocketDisconnect,
)
from fastapi.responses import PlainTextResponse
from gigaam import GigaAMStreaming

MODEL_NAME = os.environ.get("GIGAAM_MODEL", "v4_rnnt")
API_MODEL = os.environ.get("GIGAAM_API_MODEL", "gigaam-v4")
DOWNLOAD_ROOT = os.environ.get("GIGAAM_DOWNLOAD_ROOT", "/var/lib/gigaam")
DEFAULT_LANGUAGE = os.environ.get("GIGAAM_LANGUAGE", "ru")
PORT = int(os.environ.get("GIGAAM_PORT", "8098"))
THREADS = int(os.environ.get("GIGAAM_THREADS", "8"))
LONGFORM_SECONDS = 30.0
MAX_UPLOAD_BYTES = 512 * 1024 * 1024

torch.set_num_threads(THREADS)
model = gigaam.load_model(MODEL_NAME, device="cpu", download_root=DOWNLOAD_ROOT)

app = FastAPI()
inference_lock = threading.Lock()


def resolve_stream_context(stream_model, configured: int) -> int:
    supported = stream_model.supported_future_context_ms
    if configured in supported:
        return configured
    fallback = min(supported)
    if configured:
        print(
            f"gigaam streaming: unsupported context {configured}, using {fallback}",
            file=sys.stderr,
        )
    return fallback


stream_model = GigaAMStreaming(model, language=DEFAULT_LANGUAGE)
configured_context = int(os.environ.get("GIGAAM_STREAM_CONTEXT_MS", "0") or "0")
stream_context = resolve_stream_context(stream_model, configured_context)
stream_model.set_future_context_ms(stream_context)
print(
    f"gigaam streaming: contexts={list(stream_model.supported_future_context_ms)} using={stream_context}",
    file=sys.stderr,
)
stream_guard = threading.Lock()


def probe_duration(path: str) -> float:
    result = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "default=noprint_wrappers=1:nokey=1",
            path,
        ],
        capture_output=True,
        text=True,
    )
    try:
        return float(result.stdout.strip())
    except ValueError:
        raise HTTPException(status_code=400, detail="Unsupported or corrupt audio file")


def resolve_language(raw: Optional[str]) -> Optional[str]:
    value = (raw if raw is not None else DEFAULT_LANGUAGE).strip().lower()
    if value in ("", "auto"):
        return None
    return value


def pick_result(result):
    if isinstance(result, dict):
        return result.get("e2e") or result.get("raw") or next(iter(result.values()))
    return result


def pick_stream_text(result) -> str:
    if isinstance(result, dict):
        for head in ("e2e", "raw"):
            if head in result:
                return result[head].text
        return next(iter(result.values())).text
    return result.text


def reset_stream_state():
    with inference_lock:
        stream_model.reset_state()


def stream_infer(payload: bytes) -> str:
    waveform = torch.frombuffer(bytearray(payload), dtype=torch.int16).float() / 32768
    with inference_lock:
        return pick_stream_text(stream_model.transcribe_partial(waveform))


def stream_flush() -> str:
    with inference_lock:
        return pick_stream_text(stream_model.flush())


def transcribe(path: str, language: Optional[str], duration: float):
    with inference_lock:
        if duration > LONGFORM_SECONDS:
            result = model.transcribe_longform(path, language=language)
            head = pick_result(result)
            return head.text, [
                {
                    "id": index,
                    "seek": int(segment.start * 100),
                    "start": segment.start,
                    "end": segment.end,
                    "text": segment.text,
                }
                for index, segment in enumerate(head.segments)
            ]
        result = model.transcribe(path, language=language)
        head = pick_result(result)
        return head.text, [
            {
                "id": 0,
                "seek": 0,
                "start": 0.0,
                "end": duration,
                "text": head.text,
            }
        ]


def verbose_segment(segment):
    return {
        "id": segment["id"],
        "seek": segment["seek"],
        "start": segment["start"],
        "end": segment["end"],
        "text": segment["text"],
        "tokens": [],
        "temperature": 0.0,
        "avg_logprob": 0.0,
        "compression_ratio": 1.0,
        "no_speech_prob": 0.0,
    }


def timestamp(seconds: float, separator: str) -> str:
    milliseconds = int(round(max(0.0, seconds) * 1000))
    hours, milliseconds = divmod(milliseconds, 3600000)
    minutes, milliseconds = divmod(milliseconds, 60000)
    secs, milliseconds = divmod(milliseconds, 1000)
    return f"{hours:02d}:{minutes:02d}:{secs:02d}{separator}{milliseconds:03d}"


def subtitle(segments, separator: str) -> str:
    blocks = []
    for index, segment in enumerate(segments, start=1):
        start = timestamp(segment["start"], separator)
        end = timestamp(segment["end"], separator)
        blocks.append(f"{index}\n{start} --> {end}\n{segment['text'].strip()}\n")
    return "\n".join(blocks)


def render(text: str, segments, duration: float, language: str, response_format: str):
    usage = {"type": "duration", "seconds": duration}
    if response_format == "text":
        return PlainTextResponse(text)
    if response_format == "srt":
        return PlainTextResponse(subtitle(segments, ","))
    if response_format == "vtt":
        return PlainTextResponse("WEBVTT\n\n" + subtitle(segments, "."))
    if response_format == "verbose_json":
        return {
            "task": "transcribe",
            "language": language,
            "duration": duration,
            "text": text,
            "segments": [verbose_segment(segment) for segment in segments],
            "usage": usage,
        }
    return {"text": text, "usage": usage}


@app.get("/v1/models")
def models():
    return {
        "object": "list",
        "data": [
            {
                "id": API_MODEL,
                "object": "model",
                "owned_by": "salute-developers",
            }
        ],
    }


@app.get("/health")
def health():
    return {"status": "ok", "model": MODEL_NAME}


@app.websocket("/v1/audio/stream")
async def audio_stream(websocket: WebSocket):
    if not stream_guard.acquire(blocking=False):
        await websocket.accept()
        await websocket.send_json({"error": "busy"})
        await websocket.close(code=1013)
        return
    try:
        await websocket.accept()
        await asyncio.to_thread(reset_stream_state)
        while True:
            message = await websocket.receive()
            if message.get("type") == "websocket.disconnect":
                break
            payload = message.get("bytes")
            if payload is not None:
                delta = await asyncio.to_thread(stream_infer, payload)
                if delta:
                    await websocket.send_json({"text": delta, "final": False})
                continue
            raw = message.get("text")
            if not raw:
                continue
            try:
                command = json.loads(raw)
            except json.JSONDecodeError:
                continue
            if command.get("type") == "flush":
                delta = await asyncio.to_thread(stream_flush)
                await websocket.send_json({"text": delta, "final": True})
                break
    except WebSocketDisconnect:
        pass
    except Exception as error:
        try:
            await websocket.send_json({"error": str(error)})
        except Exception:
            pass
        try:
            await websocket.close()
        except Exception:
            pass
    finally:
        try:
            await asyncio.to_thread(reset_stream_state)
        except Exception:
            pass
        stream_guard.release()


@app.post("/v1/audio/transcriptions")
def transcriptions(
    file: UploadFile = File(...),
    model: str = Form(None),
    language: str = Form(None),
    response_format: str = Form("json"),
    prompt: str = Form(None),
    temperature: float = Form(None),
):
    suffix = os.path.splitext(file.filename or "")[1] or ".audio"
    with tempfile.NamedTemporaryFile(suffix=suffix, delete=False) as uploaded:
        path = uploaded.name
        size = 0
        while True:
            chunk = file.file.read(1024 * 1024)
            if not chunk:
                break
            size += len(chunk)
            if size > MAX_UPLOAD_BYTES:
                break
            uploaded.write(chunk)
        if size > MAX_UPLOAD_BYTES:
            os.unlink(path)
            raise HTTPException(status_code=413, detail="Audio file is too large")
    try:
        duration = probe_duration(path)
        resolved_language = resolve_language(language)
        try:
            text, segments = transcribe(path, resolved_language, duration)
        except KeyError:
            raise HTTPException(status_code=400, detail=f"Unsupported language: {language}")
        except RuntimeError as error:
            raise HTTPException(status_code=400, detail=str(error))
        return render(
            text,
            segments,
            duration,
            resolved_language or "auto",
            response_format,
        )
    finally:
        os.unlink(path)


if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=PORT, log_level="info")
