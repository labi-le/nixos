import hmac
import io
import json
import math
import os
import threading
import time
import traceback
import types
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")
os.environ.setdefault("HSA_TOOLS_DISABLE_REGISTER", "1")
os.environ.setdefault("TORCH_DISABLE_NATIVE_JIT", "1")

import numpy as np
import soundfile as sf
import torch
import torch.nn as nn
import torch.nn.functional as F
from qwen_tts import Qwen3TTSModel
from qwen_tts.core.models import modeling_qwen3_tts as qwen3_tts_modeling

torch.backends.cudnn.enabled = False

MODEL_DIR = os.environ.get("TTS_MODEL_DIR", "/var/lib/tts/model")
BIND_ADDR = os.environ.get("TTS_BIND_ADDR", "0.0.0.0:8099")
API_KEY = os.environ.get("TTS_API_KEY")
DEFAULT_VOICE = "vivian"

if not API_KEY:
    raise SystemExit("TTS_API_KEY is not set")

if not torch.cuda.is_available():
    print(
        f"tts: cuda unavailable hip={getattr(torch.version, 'hip', None)} "
        f"uid={os.getuid()} groups={os.getgroups()} home={os.environ.get('HOME')!r}",
        flush=True,
    )
    for path in ("/dev/kfd", "/dev/dri/card1", "/dev/dri/renderD128"):
        try:
            fd = os.open(path, os.O_RDWR)
            os.close(fd)
            print(f"tts: open {path} ok", flush=True)
        except OSError as error:
            print(f"tts: open {path} failed: {error}", flush=True)
    raise SystemExit("PyTorch reports no ROCm GPU; refusing to run on CPU")

device_name = torch.cuda.get_device_name(0)
hip_version = getattr(torch.version, "hip", None)
dtype = torch.float16
model = Qwen3TTSModel.from_pretrained(
    MODEL_DIR,
    device_map="cuda:0",
    dtype=dtype,
    local_files_only=True,
)


def sample_codec_token(logits, do_sample, top_k, top_p, temperature):
    logits = logits.float()
    if not do_sample:
        return torch.argmax(logits, dim=-1)
    if temperature != 1.0:
        logits = logits / temperature
    if top_k and top_k > 0:
        top_k = min(top_k, logits.shape[-1])
        indices_to_remove = logits < torch.topk(logits, top_k, dim=-1)[0][..., -1, None]
        logits = logits.masked_fill(indices_to_remove, -float("inf"))
    if top_p is not None and top_p < 1.0:
        sorted_logits, sorted_indices = torch.sort(logits, descending=False, dim=-1)
        cumulative = torch.cumsum(torch.softmax(sorted_logits, dim=-1), dim=-1)
        sorted_indices_to_remove = cumulative <= (1 - top_p)
        sorted_indices_to_remove[..., -1:] = False
        indices_to_remove = sorted_indices_to_remove.scatter(
            1, sorted_indices, sorted_indices_to_remove
        )
        logits = logits.masked_fill(indices_to_remove, -float("inf"))
    probs = torch.softmax(logits, dim=-1)
    return torch.multinomial(probs, num_samples=1).squeeze(-1)


class TransposedLinear(nn.Module):
    def __init__(self, linear):
        super().__init__()
        self.in_features = linear.in_features
        self.out_features = linear.out_features
        self.weight = nn.Parameter(linear.weight.detach().t().contiguous())
        self.bias = linear.bias

    def forward(self, x):
        y = x @ self.weight
        if self.bias is not None:
            y = y + self.bias
        return y


def install_code_predictor_fast_path(code_predictor):
    def generate(
        self,
        inputs_embeds=None,
        max_new_tokens=None,
        do_sample=True,
        top_k=50,
        top_p=1.0,
        temperature=0.9,
        return_dict_in_generate=True,
        **kwargs,
    ):
        if inputs_embeds is None or max_new_tokens is None:
            raise RuntimeError("code predictor fast path requires inputs_embeds and max_new_tokens")
        if do_sample is None:
            do_sample = True
        if top_k is None:
            top_k = 50
        if top_p is None:
            top_p = 1.0
        if temperature is None:
            temperature = 0.9
        output = self(
            inputs_embeds=inputs_embeds,
            use_cache=True,
            output_hidden_states=False,
            return_dict=True,
        )
        token = sample_codec_token(output.logits[:, -1, :], do_sample, top_k, top_p, temperature)
        tokens = [token[:, None]]
        for step in range(1, max_new_tokens):
            output = self(
                input_ids=token[:, None],
                past_key_values=output.past_key_values,
                use_cache=True,
                generation_steps=step,
                output_hidden_states=False,
                return_dict=True,
            )
            token = sample_codec_token(output.logits[:, -1, :], do_sample, top_k, top_p, temperature)
            tokens.append(token[:, None])
        sequences = torch.cat(tokens, dim=-1)
        if return_dict_in_generate:
            return types.SimpleNamespace(sequences=sequences, hidden_states=None)
        return sequences

    code_predictor.generate = types.MethodType(generate, code_predictor)


def fuse_projections(module):
    for child in module.modules():
        if isinstance(child, qwen3_tts_modeling.Qwen3TTSTalkerTextMLP):
            w_gate = child.gate_proj.weight.detach()
            w_up = child.up_proj.weight.detach()
            child.gate_up_weight = nn.Parameter(
                torch.cat((w_gate, w_up), dim=0).t().contiguous(),
                requires_grad=False,
            )
            child.gate_up_split = child.intermediate_size
            del child.gate_proj
            del child.up_proj

            def mlp_forward(self, x):
                gate, up = (x @ self.gate_up_weight).split(self.gate_up_split, dim=-1)
                return self.down_proj(F.silu(gate) * up)

            child.forward = types.MethodType(mlp_forward, child)
        elif isinstance(
            child,
            (qwen3_tts_modeling.Qwen3TTSTalkerAttention, qwen3_tts_modeling.Qwen3TTSAttention),
        ):
            if (
                child.q_proj.bias is not None
                or child.k_proj.bias is not None
                or child.v_proj.bias is not None
            ):
                continue
            w_q = child.q_proj.weight.detach()
            w_k = child.k_proj.weight.detach()
            w_v = child.v_proj.weight.detach()
            child.qkv_weight = nn.Parameter(
                torch.cat((w_q, w_k, w_v), dim=0).t().contiguous(),
                requires_grad=False,
            )
            child.qkv_splits = (w_q.shape[0], w_k.shape[0], w_v.shape[0])
            del child.q_proj
            del child.k_proj
            del child.v_proj
            is_talker = isinstance(child, qwen3_tts_modeling.Qwen3TTSTalkerAttention)

            def attn_forward(
                self,
                hidden_states,
                position_embeddings,
                attention_mask,
                past_key_values=None,
                cache_position=None,
                _is_talker=is_talker,
                **kwargs,
            ):
                input_shape = hidden_states.shape[:-1]
                hidden_shape = (*input_shape, -1, self.head_dim)
                q, k, v = (hidden_states @ self.qkv_weight).split(self.qkv_splits, dim=-1)
                query_states = self.q_norm(q.view(hidden_shape)).transpose(1, 2)
                key_states = self.k_norm(k.view(hidden_shape)).transpose(1, 2)
                value_states = v.view(hidden_shape).transpose(1, 2)
                cos, sin = position_embeddings
                if _is_talker:
                    query_states, key_states = qwen3_tts_modeling.apply_multimodal_rotary_pos_emb(
                        query_states,
                        key_states,
                        cos,
                        sin,
                        self.rope_scaling["mrope_section"],
                        self.rope_scaling["interleaved"],
                    )
                else:
                    query_states, key_states = qwen3_tts_modeling.apply_rotary_pos_emb(
                        query_states, key_states, cos, sin
                    )
                if past_key_values is not None:
                    cache_kwargs = {"sin": sin, "cos": cos, "cache_position": cache_position}
                    key_states, value_states = past_key_values.update(
                        key_states, value_states, self.layer_idx, cache_kwargs
                    )
                attention_interface = qwen3_tts_modeling.eager_attention_forward
                if self.config._attn_implementation != "eager":
                    attention_interface = qwen3_tts_modeling.ALL_ATTENTION_FUNCTIONS[
                        self.config._attn_implementation
                    ]
                attn_output, attn_weights = attention_interface(
                    self,
                    query_states,
                    key_states,
                    value_states,
                    attention_mask,
                    dropout=0.0 if not self.training else self.attention_dropout,
                    scaling=self.scaling,
                    sliding_window=self.sliding_window,
                    **kwargs,
                )
                attn_output = attn_output.reshape(*input_shape, -1).contiguous()
                attn_output = self.o_proj(attn_output)
                return attn_output, attn_weights

            child.forward = types.MethodType(attn_forward, child)


def transpose_linears(module):
    for name, child in list(module.named_children()):
        if isinstance(child, nn.Linear):
            if (child.in_features, child.out_features) == (6144, 2048):
                continue
            replacement = TransposedLinear(child)
            if isinstance(module, (nn.ModuleList, nn.Sequential)):
                module[int(name)] = replacement
            else:
                setattr(module, name, replacement)
        else:
            transpose_linears(child)


def install_fast_path(inner):
    qwen3_tts_modeling.Qwen3TTSRMSNorm.forward = lambda self, x: F.rms_norm(
        x, (x.shape[-1],), self.weight, self.variance_epsilon
    )
    fuse_projections(inner.talker)
    transpose_linears(inner.talker)
    install_code_predictor_fast_path(inner.talker.code_predictor)


install_fast_path(model.model)
SUPPORTED_VOICES = sorted(model.get_supported_speakers() or [DEFAULT_VOICE])
SUPPORTED_LANGUAGES = sorted(model.get_supported_languages() or ["auto"])
GENERATE_LOCK = threading.Lock()

print(
    f"tts: loaded {MODEL_DIR} on {device_name} hip={hip_version} dtype={dtype} "
    f"voices={SUPPORTED_VOICES} languages={SUPPORTED_LANGUAGES}",
    flush=True,
)
warmup_started = time.monotonic()
model.generate_custom_voice(
    text="ok",
    language="auto",
    speaker=SUPPORTED_VOICES[0],
    max_new_tokens=16,
)
print(f"tts: warmed up in {time.monotonic() - warmup_started:.2f}s", flush=True)


class ClientError(ValueError):
    pass


def synthesize(body):
    text = body.get("input")
    if not isinstance(text, str) or not text.strip():
        raise ClientError("input must be a non-empty string")

    voice = body.get("voice") or DEFAULT_VOICE
    if not isinstance(voice, str):
        raise ClientError("voice must be a string")
    voice = voice.lower()
    if voice not in SUPPORTED_VOICES:
        raise ClientError(f"unsupported voice: {voice}; supported: {', '.join(SUPPORTED_VOICES)}")

    language = body.get("language") or "auto"
    if not isinstance(language, str):
        raise ClientError("language must be a string")
    language = language.lower()
    if language not in SUPPORTED_LANGUAGES:
        raise ClientError(
            f"unsupported language: {language}; supported: {', '.join(SUPPORTED_LANGUAGES)}"
        )

    instructions = body.get("instructions")
    if instructions is not None and not isinstance(instructions, str):
        raise ClientError("instructions must be a string")

    temperature = body.get("temperature")
    if temperature is not None:
        if (
            isinstance(temperature, bool)
            or not isinstance(temperature, (int, float))
            or not math.isfinite(temperature)
            or not 0 <= temperature <= 2
        ):
            raise ClientError("temperature must be a number between 0 and 2")
        temperature = float(temperature)

    top_p = body.get("top_p")
    if top_p is not None:
        if (
            isinstance(top_p, bool)
            or not isinstance(top_p, (int, float))
            or not math.isfinite(top_p)
            or not 0 < top_p <= 1
        ):
            raise ClientError("top_p must be a number greater than 0 and at most 1")
        top_p = float(top_p)

    seed = body.get("seed")
    if seed is not None:
        if isinstance(seed, bool) or not isinstance(seed, int):
            raise ClientError("seed must be an integer")

    response_format = body.get("response_format") or "wav"
    if response_format not in ("wav", "pcm"):
        raise ClientError("unsupported response_format; supported: wav, pcm")

    generate_kwargs = {
        "max_new_tokens": min(
            4096,
            max(256, 3 * len(text) + len(instructions or "") // 2 + 128),
        )
    }
    if temperature is not None:
        if temperature == 0:
            generate_kwargs["do_sample"] = False
            generate_kwargs["subtalker_dosample"] = False
        else:
            generate_kwargs["temperature"] = temperature
    if top_p is not None and temperature != 0:
        generate_kwargs["top_p"] = top_p

    with GENERATE_LOCK:
        if seed is not None:
            seed_value = seed & 0xFFFFFFFFFFFFFFFF
            torch.manual_seed(seed_value)
            torch.cuda.manual_seed_all(seed_value)
        wavs, sample_rate = model.generate_custom_voice(
            text=text,
            language=language,
            speaker=voice,
            instruct=instructions or None,
            **generate_kwargs,
        )

    wav = np.asarray(wavs[0], dtype=np.float32)
    if not np.isfinite(wav).all():
        raise RuntimeError("synthesized audio contains NaN or infinity")

    if response_format == "pcm":
        pcm = (np.clip(wav, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()
        return pcm, "audio/pcm"

    buf = io.BytesIO()
    sf.write(buf, wav, sample_rate, format="WAV", subtype="PCM_16")
    return buf.getvalue(), "audio/wav"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        print(f"tts: {self.address_string()} {fmt % args}", flush=True)

    def send_json(self, status, payload):
        data = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def send_error_json(self, status, message, error_type="invalid_request_error", code=None):
        self.send_json(
            status,
            {
                "error": {
                    "message": message,
                    "type": error_type,
                    "param": None,
                    "code": code,
                }
            },
        )

    def authorized(self):
        auth = self.headers.get("Authorization", "")
        return hmac.compare_digest(auth, f"Bearer {API_KEY}")

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/health":
            self.send_json(
                200,
                {
                    "status": "ok",
                    "device": device_name,
                    "hip": hip_version,
                    "dtype": str(dtype),
                    "voices": SUPPORTED_VOICES,
                    "languages": SUPPORTED_LANGUAGES,
                },
            )
            return
        if path in ("/v1/models", "/models"):
            self.send_json(
                200,
                {
                    "object": "list",
                    "data": [
                        {
                            "id": "tts",
                            "object": "model",
                            "created": 0,
                            "owned_by": "tts",
                        }
                    ],
                },
            )
            return
        self.send_error_json(404, "not found")

    def do_POST(self):
        path = self.path.split("?", 1)[0]
        if path != "/v1/audio/speech":
            self.send_error_json(404, "not found")
            return
        if not self.authorized():
            self.send_error_json(401, "Invalid API key", code="invalid_api_key")
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self.send_error_json(400, "invalid Content-Length")
            return
        if length <= 0 or length > 1_048_576:
            self.send_error_json(400, "request body must be between 1 byte and 1 MiB")
            return

        try:
            body = json.loads(self.rfile.read(length))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self.send_error_json(400, "request body must be valid JSON")
            return
        if not isinstance(body, dict):
            self.send_error_json(400, "request body must be a JSON object")
            return

        started = time.monotonic()
        try:
            audio, content_type = synthesize(body)
        except ClientError as error:
            self.send_error_json(400, str(error))
            return
        except Exception as error:
            traceback.print_exc()
            self.send_error_json(500, f"synthesis failed: {error}", error_type="server_error")
            return

        elapsed = time.monotonic() - started
        print(
            f"tts: synthesized voice={body.get('voice') or DEFAULT_VOICE} "
            f"format={body.get('response_format') or 'wav'} bytes={len(audio)} in {elapsed:.2f}s",
            flush=True,
        )
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(audio)))
        self.end_headers()
        self.wfile.write(audio)


host, _, port = BIND_ADDR.rpartition(":")
server = ThreadingHTTPServer((host or "0.0.0.0", int(port)), Handler)
print(f"tts: listening on {BIND_ADDR}", flush=True)
server.serve_forever()
