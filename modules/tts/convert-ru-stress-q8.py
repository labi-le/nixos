import hashlib
import json
import os
import struct
import sys
import time
import urllib.request
from pathlib import Path

import gguf
import numpy as np
from gguf import GGMLQuantizationType

REPO = "siriusfreak/qwen3-tts-12hz-1.7b-ru-stress-cf"
REVISION = "c16b3af3db3095120efc1ebb73f6522442bcb3b1"
BASE_URL = f"https://huggingface.co/{REPO}/resolve/{REVISION}"
SAFETENSORS_NAME = "model.safetensors"
SAFETENSORS_URL = f"{BASE_URL}/{SAFETENSORS_NAME}"
EXPECTED_SHA256 = "de5ab0b516de7f6f6d04e9375e3a59a7b4e4ff714c5a898f89269588d2223596"
EXPECTED_SIZE = 2079448256
ALIGN = 32

LM_LAYER_SUFFIX = {
    "input_layernorm.weight": "attn_norm.weight",
    "post_attention_layernorm.weight": "ffn_norm.weight",
    "self_attn.q_proj.weight": "attn_q.weight",
    "self_attn.k_proj.weight": "attn_k.weight",
    "self_attn.v_proj.weight": "attn_v.weight",
    "self_attn.o_proj.weight": "attn_output.weight",
    "self_attn.q_norm.weight": "attn_q_norm.weight",
    "self_attn.k_norm.weight": "attn_k_norm.weight",
    "mlp.gate_proj.weight": "ffn_gate.weight",
    "mlp.up_proj.weight": "ffn_up.weight",
    "mlp.down_proj.weight": "ffn_down.weight",
}


class Stream:
    def __init__(self, url, start):
        self.url = url
        self.pos = start

    def _open(self):
        req = urllib.request.Request(
            self.url,
            headers={"Range": f"bytes={self.pos}-", "User-Agent": "curl/8", "Accept-Encoding": "identity"},
        )
        return urllib.request.urlopen(req, timeout=300)

    def open(self):
        self.resp = self._open()

    def read(self, n):
        out = bytearray()
        while len(out) < n:
            try:
                block = self.resp.read(n - len(out))
            except Exception as exc:
                print(f"[Stream] read error at {self.pos}: {exc}; reconnecting", flush=True)
                self.resp.close()
                self.resp = self._open()
                continue
            if not block:
                self.resp.close()
                self.resp = self._open()
                continue
            out += block
        raw = bytes(out)
        self.pos += n
        return raw

    def close(self):
        try:
            self.resp.close()
        except Exception:
            pass


def fetch_bytes(name):
    req = urllib.request.Request(
        f"{BASE_URL}/{name}",
        headers={"User-Agent": "curl/8", "Accept-Encoding": "identity"},
    )
    with urllib.request.urlopen(req, timeout=300) as resp:
        return resp.read()


def fetch_range(url, start, end):
    req = urllib.request.Request(
        url,
        headers={
            "Range": f"bytes={start}-{end}",
            "User-Agent": "curl/8",
            "Accept-Encoding": "identity",
        },
    )
    with urllib.request.urlopen(req, timeout=120) as resp:
        return resp.read()


def xlate_lm_layer(name, prefix, out_prefix):
    rest = name[len(prefix):]
    dot = rest.find(".")
    layer_idx = rest[:dot]
    suffix = rest[dot + 1:]
    new_suffix = LM_LAYER_SUFFIX.get(suffix)
    if new_suffix is None:
        raise ValueError(f"Unhandled LM layer suffix : {suffix} (full name : {name})")
    return f"{out_prefix}.{layer_idx}.{new_suffix}"


def rename_talker_layer(name):
    if not name.startswith("talker.model.layers."):
        raise ValueError(name)
    return xlate_lm_layer(name, "talker.model.layers.", "talker.blk")


def rename_code_predictor_layer(name):
    if not name.startswith("talker.code_predictor.model.layers."):
        raise ValueError(name)
    return xlate_lm_layer(name, "talker.code_predictor.model.layers.", "code_pred.blk")


def load_bpe_vocab(vocab, tok_cfg, merges_text):
    added = tok_cfg.get("added_tokens_decoder", {})
    max_id = max(vocab.values())
    for sid in added.keys():
        max_id = max(max_id, int(sid))

    tokens = [None] * (max_id + 1)
    token_types = [1] * (max_id + 1)

    for tok, tid in vocab.items():
        tokens[tid] = tok

    for sid_str, info in added.items():
        sid = int(sid_str)
        tokens[sid] = info["content"]
        token_types[sid] = 4

    for i, tok in enumerate(tokens):
        if tok is None:
            tokens[i] = f"<|unused-{i}|>"
            token_types[i] = 5

    merges_lines = merges_text.splitlines()
    merges = [ln for ln in merges_lines if ln and not ln.startswith(chr(35))]

    return tokens, token_types, merges


def should_quantize(name, ndim, arch):
    if ndim < 2:
        return False
    if "vae" in arch:
        return False
    if "text-enc" in arch and "embed_tokens" in name:
        return False
    if "silence_latent" in name or "scale_shift_table" in name or "null_condition_emb" in name:
        return False
    for suf in (".snake.alpha", ".snake.beta", ".act1.alpha", ".act1.beta",
                ".act2.alpha", ".act2.beta", ".snake1.alpha", ".snake2.alpha"):
        if suf in name:
            return False
    if "tok_enc.vq_" in name or "tok_dec.vq_" in name:
        return False
    if "spk_enc.fc.weight" in name:
        return False
    return True


def out_dtype(name, shape, arch):
    if not should_quantize(name, len(shape), arch):
        return "F32"
    if shape[-1] % ALIGN != 0:
        return "F16"
    return "Q8_0"


def plan_talker(header, cfg, gen_cfg, tokens, token_types, merges):
    talker_top = {
        "talker.model.codec_embedding.weight": "talker.codec_embd.weight",
        "talker.model.text_embedding.weight": "talker.text_embd.weight",
        "talker.model.norm.weight": "talker.output_norm.weight",
        "talker.codec_head.weight": "talker.codec_head.weight",
        "talker.text_projection.linear_fc1.weight": "talker.text_proj.fc1.weight",
        "talker.text_projection.linear_fc1.bias": "talker.text_proj.fc1.bias",
        "talker.text_projection.linear_fc2.weight": "talker.text_proj.fc2.weight",
        "talker.text_projection.linear_fc2.bias": "talker.text_proj.fc2.bias",
    }
    cp_top = {
        "talker.code_predictor.model.norm.weight": "code_pred.output_norm.weight",
        "talker.code_predictor.small_to_mtp_projection.weight": "code_pred.mtp_proj.weight",
        "talker.code_predictor.small_to_mtp_projection.bias": "code_pred.mtp_proj.bias",
    }
    spk_top = {
        "speaker_encoder.blocks.0.conv.weight": "spk_enc.conv0.weight",
        "speaker_encoder.blocks.0.conv.bias": "spk_enc.conv0.bias",
        "speaker_encoder.asp.conv.weight": "spk_enc.asp.conv.weight",
        "speaker_encoder.asp.conv.bias": "spk_enc.asp.conv.bias",
        "speaker_encoder.asp.tdnn.conv.weight": "spk_enc.asp.tdnn.weight",
        "speaker_encoder.asp.tdnn.conv.bias": "spk_enc.asp.tdnn.bias",
        "speaker_encoder.mfa.conv.weight": "spk_enc.mfa.weight",
        "speaker_encoder.mfa.conv.bias": "spk_enc.mfa.bias",
        "speaker_encoder.fc.weight": "spk_enc.fc.weight",
        "speaker_encoder.fc.bias": "spk_enc.fc.bias",
    }

    def rename_spk_block(k):
        parts = k.split(".")
        idx = parts[2]
        if parts[3] == "res2net_block":
            return f"spk_enc.blk.{idx}.res2net.{parts[5]}.{parts[-1]}"
        if parts[3] == "se_block":
            return f"spk_enc.blk.{idx}.se.{parts[4]}.{parts[-1]}"
        if parts[3] in ("tdnn1", "tdnn2"):
            return f"spk_enc.blk.{idx}.{parts[3]}.{parts[-1]}"
        raise ValueError(f"Unhandled speaker encoder block tensor : {k}")

    items = []
    unhandled = []
    for k in sorted(header.keys()):
        info = header[k]
        if k.startswith("talker.model.layers."):
            out = rename_talker_layer(k)
        elif k in talker_top:
            out = talker_top[k]
        elif k.startswith("talker.code_predictor.model.layers."):
            out = rename_code_predictor_layer(k)
        elif k.startswith("talker.code_predictor.model.codec_embedding."):
            out = f"code_pred.codec_embd.{k.split('.')[4]}.weight"
        elif k.startswith("talker.code_predictor.lm_head."):
            out = f"code_pred.lm_head.{k.split('.')[3]}.weight"
        elif k in cp_top:
            out = cp_top[k]
        elif k in spk_top:
            out = spk_top[k]
        elif k.startswith("speaker_encoder.blocks.") and not k.startswith("speaker_encoder.blocks.0."):
            out = rename_spk_block(k)
        else:
            unhandled.append(k)
            continue
        shape = tuple(info["shape"])
        items.append((out, shape, out_dtype(out, shape, "qwen3-tts"), [k]))
    if unhandled:
        print(f"[Convert] WARNING: {len(unhandled)} unhandled tensors: {unhandled[:10]}", flush=True)

    talker_cfg = cfg["talker_config"]
    cp_cfg = talker_cfg["code_predictor_config"]
    spk_cfg = cfg.get("speaker_encoder_config")

    writer = gguf.GGUFWriter(None, "qwen3-tts")
    writer.add_string("general.name", f"Qwen3-TTS-12Hz-1.7B-{cfg['tts_model_type']}")
    writer.add_string("qwen3-tts.tokenizer_type", cfg["tokenizer_type"])
    writer.add_string("qwen3-tts.model_size", cfg["tts_model_size"])
    writer.add_string("qwen3-tts.model_type", cfg["tts_model_type"])
    writer.add_uint32("qwen3-tts.num_code_groups", talker_cfg["num_code_groups"])
    writer.add_uint32("qwen3-tts.talker.embedding_length", talker_cfg["hidden_size"])
    writer.add_uint32("qwen3-tts.talker.feed_forward_length", talker_cfg["intermediate_size"])
    writer.add_uint32("qwen3-tts.talker.block_count", talker_cfg["num_hidden_layers"])
    writer.add_uint32("qwen3-tts.talker.attention.head_count", talker_cfg["num_attention_heads"])
    writer.add_uint32("qwen3-tts.talker.attention.head_count_kv", talker_cfg["num_key_value_heads"])
    writer.add_uint32("qwen3-tts.talker.attention.key_length", talker_cfg["head_dim"])
    writer.add_uint32("qwen3-tts.talker.vocab_size", talker_cfg["vocab_size"])
    writer.add_uint32("qwen3-tts.talker.text_vocab_size", talker_cfg["text_vocab_size"])
    writer.add_uint32("qwen3-tts.talker.text_hidden_size", talker_cfg["text_hidden_size"])
    writer.add_uint32("qwen3-tts.talker.context_length", talker_cfg["max_position_embeddings"])
    writer.add_float32("qwen3-tts.talker.rope.freq_base", float(talker_cfg["rope_theta"]))
    writer.add_float32("qwen3-tts.talker.attention.layer_norm_rms_epsilon", float(talker_cfg["rms_norm_eps"]))
    writer.add_uint32("qwen3-tts.talker.position_id_per_seconds", talker_cfg["position_id_per_seconds"])
    rope_scaling = talker_cfg.get("rope_scaling") or {}
    if "mrope_section" in rope_scaling:
        writer.add_array("qwen3-tts.talker.rope.mrope_section", rope_scaling["mrope_section"])
        writer.add_bool("qwen3-tts.talker.mrope_interleaved", bool(rope_scaling.get("interleaved", False)))
    writer.add_uint32("qwen3-tts.code_pred.embedding_length", cp_cfg["hidden_size"])
    writer.add_uint32("qwen3-tts.code_pred.feed_forward_length", cp_cfg["intermediate_size"])
    writer.add_uint32("qwen3-tts.code_pred.block_count", cp_cfg["num_hidden_layers"])
    writer.add_uint32("qwen3-tts.code_pred.attention.head_count", cp_cfg["num_attention_heads"])
    writer.add_uint32("qwen3-tts.code_pred.attention.head_count_kv", cp_cfg["num_key_value_heads"])
    writer.add_uint32("qwen3-tts.code_pred.attention.key_length", cp_cfg["head_dim"])
    writer.add_uint32("qwen3-tts.code_pred.vocab_size", cp_cfg["vocab_size"])
    writer.add_uint32("qwen3-tts.code_pred.context_length", cp_cfg["max_position_embeddings"])
    writer.add_float32("qwen3-tts.code_pred.rope.freq_base", float(cp_cfg["rope_theta"]))
    writer.add_float32("qwen3-tts.code_pred.attention.layer_norm_rms_epsilon", float(cp_cfg["rms_norm_eps"]))
    if spk_cfg is not None:
        writer.add_uint32("qwen3-tts.spk_enc.embedding_length", spk_cfg["enc_dim"])
        writer.add_uint32("qwen3-tts.spk_enc.sample_rate", spk_cfg["sample_rate"])
    writer.add_uint32("qwen3-tts.codec.pad_id", talker_cfg["codec_pad_id"])
    writer.add_uint32("qwen3-tts.codec.bos_id", talker_cfg["codec_bos_id"])
    writer.add_uint32("qwen3-tts.codec.eos_id", talker_cfg["codec_eos_token_id"])
    writer.add_uint32("qwen3-tts.codec.think_id", talker_cfg["codec_think_id"])
    writer.add_uint32("qwen3-tts.codec.nothink_id", talker_cfg["codec_nothink_id"])
    writer.add_uint32("qwen3-tts.codec.think_bos_id", talker_cfg["codec_think_bos_id"])
    writer.add_uint32("qwen3-tts.codec.think_eos_id", talker_cfg["codec_think_eos_id"])
    lang_map = talker_cfg.get("codec_language_id") or {}
    writer.add_array("qwen3-tts.codec.language_names", list(lang_map.keys()))
    writer.add_array("qwen3-tts.codec.language_ids", [int(v) for v in lang_map.values()])
    spk_map = talker_cfg.get("spk_id") or {}
    if spk_map:
        dialect_map = talker_cfg.get("spk_is_dialect") or {}
        spk_names = list(spk_map.keys())
        spk_ids = [int(spk_map[k]) for k in spk_names]
        spk_dialects = [dialect_map.get(k) or "" for k in spk_names]
        spk_dialects = [d if isinstance(d, str) else "" for d in spk_dialects]
        writer.add_array("qwen3-tts.codec.speaker_names", spk_names)
        writer.add_array("qwen3-tts.codec.speaker_ids", spk_ids)
        writer.add_array("qwen3-tts.codec.speaker_dialects", spk_dialects)
    writer.add_uint32("qwen3-tts.text.im_start_id", cfg["im_start_token_id"])
    writer.add_uint32("qwen3-tts.text.im_end_id", cfg["im_end_token_id"])
    writer.add_uint32("qwen3-tts.text.tts_pad_id", cfg["tts_pad_token_id"])
    writer.add_uint32("qwen3-tts.text.tts_bos_id", cfg["tts_bos_token_id"])
    writer.add_uint32("qwen3-tts.text.tts_eos_id", cfg["tts_eos_token_id"])
    if gen_cfg:
        for key, kind in (("do_sample", "bool"), ("top_k", "u32"), ("top_p", "f32"),
                          ("temperature", "f32"), ("repetition_penalty", "f32"),
                          ("subtalker_dosample", "bool"), ("subtalker_top_k", "u32"),
                          ("subtalker_top_p", "f32"), ("subtalker_temperature", "f32"),
                          ("max_new_tokens", "u32")):
            if key not in gen_cfg:
                continue
            name = "generation.subtalker_do_sample" if key == "subtalker_dosample" else f"generation.{key}"
            if kind == "bool":
                writer.add_bool(name, bool(gen_cfg[key]))
            elif kind == "u32":
                writer.add_uint32(name, int(gen_cfg[key]))
            else:
                writer.add_float32(name, float(gen_cfg[key]))
    writer.add_string("tokenizer.ggml.model", "gpt2")
    writer.add_array("tokenizer.ggml.tokens", tokens)
    writer.add_array("tokenizer.ggml.token_type", token_types)
    writer.add_array("tokenizer.ggml.merges", merges)
    writer.add_uint32("tokenizer.ggml.eos_token_id", 151643)
    writer.add_uint32("general.quantization_version", 2)
    writer.add_string("general.file_type", "Q8_0")
    return writer, items


def nbytes_for(shape, dt):
    n = int(np.prod(shape))
    if dt == "F32":
        return n * 4
    if dt == "F16":
        return n * 2
    if dt == "Q8_0":
        return (n // ALIGN) * (ALIGN + 2)
    raise ValueError(dt)


def convert_chunk(raw, shape, dtype, dt):
    if dtype == "BF16":
        arr = (np.frombuffer(raw, dtype="<u2").astype(np.uint32) << 16).view(np.float32)
    elif dtype == "F16":
        arr = np.frombuffer(raw, dtype="<f2").astype(np.float32)
    else:
        arr = np.frombuffer(raw, dtype="<f4")
    arr = arr.reshape(shape)
    if dt == "Q8_0":
        return gguf.quants.quantize(arr, GGMLQuantizationType.Q8_0).tobytes()
    if dt == "F16":
        return arr.astype("<f2").tobytes()
    return arr.astype("<f4", copy=False).tobytes()


def convert(out_path):
    cfg = json.loads(fetch_bytes("config.json"))
    gen_cfg = json.loads(fetch_bytes("generation_config.json"))
    vocab = json.loads(fetch_bytes("vocab.json"))
    tok_cfg = json.loads(fetch_bytes("tokenizer_config.json"))
    merges_text = fetch_bytes("merges.txt").decode("utf-8")
    tokens, token_types, merges = load_bpe_vocab(vocab, tok_cfg, merges_text)

    hdr_len = struct.unpack("<Q", fetch_range(SAFETENSORS_URL, 0, 7))[0]
    header = json.loads(fetch_range(SAFETENSORS_URL, 8, 8 + hdr_len - 1))
    header.pop("__metadata__", None)

    writer, items = plan_talker(header, cfg, gen_cfg, tokens, token_types, merges)
    print(f"[Convert] planned {len(items)} tensors", flush=True)

    for out, shape, dt, keys in items:
        assert len(keys) == 1, out
    items.sort(key=lambda it: header[it[3][0]]["data_offsets"][0])

    expected = []
    for out, shape, dt, keys in items:
        nb = nbytes_for(shape, dt)
        expected.append(nb)
        if dt == "Q8_0":
            byteshape = (*shape[:-1], shape[-1] // ALIGN * 34)
            assert int(np.prod(byteshape)) == nb
            writer.add_tensor_info(out, byteshape, np.uint8, nb, raw_dtype=GGMLQuantizationType.Q8_0)
        elif dt == "F16":
            writer.add_tensor_info(out, shape, np.float16, nb, raw_dtype=GGMLQuantizationType.F16)
        else:
            writer.add_tensor_info(out, shape, np.float32, nb, raw_dtype=GGMLQuantizationType.F32)

    out_path = Path(out_path)
    if out_path.exists():
        out_path.unlink()
    writer.path = out_path
    writer.write_header_to_file()
    writer.write_kv_data_to_file()
    writer.write_ti_data_to_file()
    fout = writer.fout[0]
    alignment = writer.data_alignment

    def pad_align():
        pad = (alignment - (fout.tell() % alignment)) % alignment
        if pad:
            fout.write(b"\0" * pad)

    data_start = pad_align()
    src_base = 8 + hdr_len
    src = Stream(SAFETENSORS_URL, src_base)
    src.open()
    t0 = time.time()
    stats = {"Q8_0": 0, "F16": 0, "F32": 0}
    total_out = 0
    for idx, (item, nb) in enumerate(zip(items, expected)):
        out, shape, dt, keys = item
        info = header[keys[0]]
        src_start, src_end = info["data_offsets"]
        if src.pos - src_base != src_start:
            raise RuntimeError(f"stream offset mismatch {out}: {src.pos - src_base} != {src_start}")
        if info["dtype"] == "BF16" and dt == "Q8_0":
            written = 0
            if len(shape) == 1:
                raw = src.read(src_end - src_start)
                fout.write(convert_chunk(raw, shape, info["dtype"], dt))
                written = nb
            else:
                rows = int(np.prod(shape[:-1]))
                col = shape[-1]
                chunk = min(rows, max(1, (8 * 1024 * 1024) // (col * 2)))
                for r0 in range(0, rows, chunk):
                    r1 = min(rows, r0 + chunk)
                    raw = src.read((r1 - r0) * col * 2)
                    blob = convert_chunk(raw, (r1 - r0, col), info["dtype"], dt)
                    fout.write(blob)
                    written += len(blob)
            assert written == nb, (out, written, nb)
        else:
            raw = src.read(src_end - src_start)
            blob = convert_chunk(raw, shape, info["dtype"], dt)
            assert len(blob) == nb, (out, len(blob), nb)
            fout.write(blob)
        pad_align()
        stats[dt] += 1
        total_out += nb
        if (idx + 1) % 40 == 0 or idx + 1 == len(items):
            el = time.time() - t0
            print(f"[Convert] {idx + 1}/{len(items)} {out} out={total_out / 1e6:.1f} MB "
                  f"src={src.pos - src_base:.1f}/{src_end} B elapsed={el:.1f}s stats={stats}", flush=True)
        del raw
    src.close()
    fout.flush()
    os.fsync(fout.fileno())
    writer.close()
    print(f"[Convert] wrote {out_path} size={os.path.getsize(out_path)}", flush=True)


def verify_and_publish(tmp_path):
    size = os.path.getsize(tmp_path)
    if size != EXPECTED_SIZE:
        raise RuntimeError(f"size mismatch: {size} != {EXPECTED_SIZE}")
    digest = hashlib.sha256()
    with open(tmp_path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
    got = digest.hexdigest()
    if got != EXPECTED_SHA256:
        raise RuntimeError(f"sha256 mismatch: {got} != {EXPECTED_SHA256}")


def main(out_arg):
    out_path = Path(out_arg)
    tmp_path = Path(str(out_path) + ".tmp")
    if tmp_path.exists():
        tmp_path.unlink()
    try:
        convert(tmp_path)
        verify_and_publish(tmp_path)
        os.replace(tmp_path, out_path)
        print(f"[Convert] published {out_path} size={os.path.getsize(out_path)}", flush=True)
    except BaseException:
        if tmp_path.exists():
            tmp_path.unlink()
        raise


if __name__ == "__main__":
    main(sys.argv[1])
