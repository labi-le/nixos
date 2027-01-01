#!/usr/bin/env python3

import argparse
import hashlib
import json
import os
import sys
import tempfile

import yaml

POOL_API_BASE = "https://opencode.ai/zen/go/v1"
TOKENHARBOR_API_BASE = "https://tokenharbor.ai/v1"
POOL_SESSION_HEADER = "x-opencode-session"
POOL_KEY_PREFIX = "LITELLM_OPENCODE_GO_KEY_"
BYESU_API_BASE = "https://ru.byesu.com/v1"
BYESU_GROUP = "byesu"
BYESU_PREFIX = "byesu-"
BYESU_MAX_INPUT_TOKENS = 1048576
BYESU_MAX_OUTPUT_TOKENS = 65536
BYESU_REASONING_LEVELS = ["low", "medium", "high"]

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


def pricing_rule(deployment):
    params = (deployment.get("litellm_params") or {})
    info = deployment.get("model_info") or {}
    if is_pool_deployment(params):
        return deployment.get("model_name"), 1.0
    source = info.get("price_source")
    if params.get("api_base") == TOKENHARBOR_API_BASE and isinstance(source, str):
        factor = info.get("price_discount")
        if isinstance(factor, (int, float)) and not isinstance(factor, bool):
            return source, float(factor)
    return None


def apply_prices(config, prices):
    models = (prices or {}).get("models")
    if not isinstance(models, dict):
        return 0
    applied = 0
    for deployment in config.get("model_list") or []:
        params = deployment.get("litellm_params") or {}
        rule = pricing_rule(deployment)
        if rule is None:
            continue
        name, factor = rule
        entry = models.get(name)
        if not isinstance(entry, dict):
            continue
        for price_key, param_key in PRICE_FIELDS:
            value = entry.get(price_key)
            if isinstance(value, (int, float)) and not isinstance(value, bool):
                params[param_key] = value * factor
        off_peak = entry.get("offPeak")
        if isinstance(off_peak, dict):
            info = deployment.setdefault("model_info", {})
            pricing = info.setdefault("off_peak_pricing", {})
            for price_key, param_key in PRICE_FIELDS:
                value = off_peak.get(price_key)
                if isinstance(value, (int, float)) and not isinstance(value, bool):
                    pricing[param_key] = value * factor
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


def byesu_deployment(name, upstream, info):
    return {
        "model_name": name,
        "model_info": dict(info),
        "litellm_params": {
            "model": f"byesu/{upstream}",
            "api_base": BYESU_API_BASE,
            "api_key": "os.environ/BYESU_API_KEY",
            "timeout": 900,
            "stream_timeout": 300,
            "max_retries": 0,
            "num_retries": 0,
            "input_cost_per_token": 0,
            "output_cost_per_token": 0,
            "cache_read_input_token_cost": 0,
        },
    }


def apply_byesu(config, roster):
    upstreams = (roster or {}).get("models")
    if not isinstance(upstreams, list):
        return 0
    deployments = config.setdefault("model_list", [])
    existing = {deployment.get("model_name") for deployment in deployments}
    served = {
        (deployment.get("litellm_params") or {}).get("model")
        for deployment in deployments
        if (deployment.get("litellm_params") or {}).get("api_base") == BYESU_API_BASE
    }
    info = {
        "max_input_tokens": BYESU_MAX_INPUT_TOKENS,
        "max_output_tokens": BYESU_MAX_OUTPUT_TOKENS,
        "supports_reasoning": True,
        "reasoning_effort_levels": list(BYESU_REASONING_LEVELS),
        "supports_vision": True,
        "supports_function_calling": True,
        "cooldown_time": 0,
        "access_groups": [BYESU_GROUP],
    }
    added = 0
    for upstream in upstreams:
        if not isinstance(upstream, str) or not upstream:
            continue
        if f"byesu/{upstream}" in served:
            continue
        name = upstream if upstream not in existing else f"{BYESU_PREFIX}{upstream}"
        if name in existing:
            continue
        deployments.append(byesu_deployment(name, upstream, info))
        served.add(f"byesu/{upstream}")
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
    byesu_path = os.path.join(args.state_dir, "byesu-models.json")
    priced = apply_prices(config, read_json(prices_path))
    added = apply_free_models(config, read_json(free_path))
    byesu = apply_byesu(config, read_json(byesu_path))
    write_config(config, args.out)
    print(
        f"runtime config: {priced} priced groups, {added} free models, "
        f"{byesu} byesu models -> {args.out}",
        file=sys.stderr,
    )


if __name__ == "__main__":
    main()
