#!/usr/bin/env python3

import argparse
import hashlib
import json
import os
import sys
import tempfile

import yaml

POOL_API_BASE = "https://opencode.ai/zen/go/v1"
POOL_SESSION_HEADER = "x-opencode-session"
POOL_KEY_PREFIX = "LITELLM_OPENCODE_GO_KEY_"

PRICE_FIELDS = (
    ("input", "input_cost_per_token"),
    ("output", "output_cost_per_token"),
    ("cacheRead", "cache_read_input_token_cost"),
)


def pool_key_indices():
    indices = set()
    for name in os.environ:
        if not name.startswith(POOL_KEY_PREFIX):
            continue
        suffix = name[len(POOL_KEY_PREFIX) :]
        if suffix.isdigit():
            indices.add(int(suffix))
    return sorted(indices)


def session_id(index):
    digest = hashlib.sha256(f"opencode-go session {index}".encode()).hexdigest()
    return (
        f"{digest[:8]}-{digest[8:12]}-{digest[12:16]}-"
        f"{digest[16:20]}-{digest[20:32]}"
    )


def read_json(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as failure:
        print(f"runtime config: ignoring {path}: {failure}", file=sys.stderr)
        return None


def is_pool_deployment(params):
    headers = (params or {}).get("extra_headers") or {}
    return (
        POOL_SESSION_HEADER in headers
        and (params or {}).get("api_base") == POOL_API_BASE
    )


def apply_prices(config, prices):
    models = (prices or {}).get("models")
    if not isinstance(models, dict):
        return 0
    applied = 0
    for deployment in config.get("model_list") or []:
        params = deployment.get("litellm_params") or {}
        if not is_pool_deployment(params):
            continue
        entry = models.get(deployment.get("model_name"))
        if not isinstance(entry, dict):
            continue
        for price_key, param_key in PRICE_FIELDS:
            if price_key in entry:
                params[param_key] = entry[price_key]
        off_peak = entry.get("offPeak")
        if isinstance(off_peak, dict):
            info = deployment.setdefault("model_info", {})
            pricing = info.setdefault("off_peak_pricing", {})
            for price_key, param_key in PRICE_FIELDS:
                if price_key in off_peak:
                    pricing[param_key] = off_peak[price_key]
        applied += 1
    return applied


def model_info_of(entry):
    return {
        "max_input_tokens": int(entry["max_input_tokens"]),
        "max_output_tokens": int(entry["max_output_tokens"]),
        "supports_reasoning": bool(entry.get("supports_reasoning")),
        "reasoning_effort_levels": list(entry.get("reasoning_effort_levels") or []),
        "supports_vision": bool(entry.get("supports_vision")),
        "supports_function_calling": bool(entry.get("supports_function_calling")),
        "cooldown_time": 0,
        "opencode_usage_metered": False,
        "access_groups": ["opencode-go"],
    }


def free_deployment(entry, index, info):
    return {
        "model_name": entry["id"],
        "model_info": dict(info),
        "litellm_params": {
            "model": entry["upstream"],
            "api_base": POOL_API_BASE,
            "api_key": f"os.environ/{POOL_KEY_PREFIX}{index}",
            "extra_headers": {POOL_SESSION_HEADER: session_id(index)},
            "timeout": 900,
            "stream_timeout": 120,
            "max_retries": 0,
            "num_retries": 0,
            "input_cost_per_token": 0,
            "output_cost_per_token": 0,
            "cache_read_input_token_cost": 0,
        },
    }


def apply_free_models(config, free_state):
    models = (free_state or {}).get("models")
    if not isinstance(models, list):
        return 0
    keys = pool_key_indices()
    if not keys:
        print("runtime config: no pool key variables found", file=sys.stderr)
        return 0
    deployments = config.setdefault("model_list", [])
    existing = {deployment.get("model_name") for deployment in deployments}
    added = 0
    for entry in models:
        try:
            name = entry["id"]
            upstream = entry["upstream"]
            if not isinstance(name, str) or not isinstance(upstream, str):
                raise KeyError("id or upstream")
            info_check = model_info_of(entry)
        except (KeyError, TypeError, ValueError) as failure:
            print(f"runtime config: skipping free model entry: {failure}", file=sys.stderr)
            continue
        if name in existing:
            continue
        for index in keys:
            deployments.append(free_deployment(entry, index, info_check))
        existing.add(name)
        added += 1
    return added


def write_config(config, path):
    directory = os.path.dirname(os.path.abspath(path))
    os.makedirs(directory, exist_ok=True)
    handle, tmp = tempfile.mkstemp(prefix=".litellm-config.", dir=directory)
    with os.fdopen(handle, "w", encoding="utf-8") as out:
        yaml.safe_dump(config, out, sort_keys=False, allow_unicode=True)
    os.replace(tmp, path)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", required=True)
    parser.add_argument("--state-dir", default="/tmp/litellm")
    parser.add_argument("--out", required=True)
    args = parser.parse_args()

    with open(args.base, encoding="utf-8") as handle:
        config = yaml.safe_load(handle)
    if not isinstance(config, dict):
        raise SystemExit(f"runtime config: {args.base} is not a mapping")
    prices_path = os.path.join(args.state_dir, "prices.json")
    free_path = os.path.join(args.state_dir, "free-models.json")
    priced = apply_prices(config, read_json(prices_path))
    added = apply_free_models(config, read_json(free_path))
    write_config(config, args.out)
    print(
        f"runtime config: {priced} priced groups, {added} free models -> {args.out}",
        file=sys.stderr,
    )


if __name__ == "__main__":
    main()
