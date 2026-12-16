#!/usr/bin/env python3

import argparse
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.request

MODELS_URL = "https://opencode.ai/inference/go/v1/models"
STATE_DIR = "/tmp/litellm"
PRICES_FILE = "prices.json"
FREE_FILE = "free-models.json"
STATE_PATH = "/var/lib/litellm-price-sync/state.json"
METRIC_PATH = "/var/lib/prometheus-node-textfile-collector/litellm-price-sync.prom"
PROXY = "http://127.0.0.1:27015"
CONTAINER = "litellm"
MAX_RATIO = 5.0
VERIFY_TIMEOUT_SECONDS = 180


class Abort(Exception):
    pass


def run(cmd, capture=False, timeout=None):
    result = subprocess.run(
        cmd,
        check=True,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
        timeout=timeout,
    )
    return (result.stdout or "").strip()


def fetch(catalog):
    if catalog:
        with open(catalog, encoding="utf-8") as handle:
            return handle.read()
    request = urllib.request.Request(
        MODELS_URL,
        headers={"Accept": "application/json", "User-Agent": "labile-nix-price-sync/1.0"},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read().decode("utf-8")


def model_catalog(text):
    try:
        payload = json.loads(text)
        return {model["id"]: model for model in payload["data"]}
    except (ValueError, KeyError, TypeError) as failure:
        raise Abort(f"the Go models endpoint did not return a model catalog: {failure}")


def entry_of(name, catalog):
    model = catalog.get(name)
    if model is None:
        raise Abort(f"the Go models endpoint no longer lists {name!r}")
    try:
        cost = model["cost"]
        text = cost["text"]
        base = {
            "input": text["input"]["price"],
            "output": text["output"]["price"],
            "cacheRead": text["input"]["cache"]["read"],
        }
        factors = [1.0] + [multiplier["factor"] for multiplier in cost.get("multipliers") or []]
    except (KeyError, TypeError) as failure:
        raise Abort(f"{name}: the Go models endpoint changed its cost shape ({failure})")
    peak = {field: value * max(factors) / 1e6 for field, value in base.items()}
    off = {field: value * min(factors) / 1e6 for field, value in base.items()}
    entry = dict(peak)
    entry["offPeak"] = None if peak == off else off
    return entry


def ratios(name, old, new):
    if old.get("offPeak") is None and new["offPeak"] is not None:
        raise Abort(f"{name}: an off-peak tariff appeared, which needs a human")
    if old.get("offPeak") is not None and new["offPeak"] is None:
        raise Abort(f"{name}: the off-peak tariff disappeared, which needs a human")
    pairs = [
        (f"{name}.{field}", old.get(field, 0.0), new[field])
        for field in ("input", "output", "cacheRead")
    ]
    if new["offPeak"] is not None:
        pairs += [
            (f"{name}.offPeak.{field}", (old.get("offPeak") or {}).get(field, 0.0), new["offPeak"][field])
            for field in ("input", "output", "cacheRead")
        ]
    for field, before, after in pairs:
        if before == after:
            continue
        if before == 0.0 or after == 0.0 or max(after / before, before / after) > MAX_RATIO:
            raise Abort(
                f"{field} moves {before:g} -> {after:g} per token, "
                f"outside the {MAX_RATIO:g}x bound this script is allowed to apply"
            )


def diffs(name, old, new):
    def fmt(value):
        return "none" if value is None else f"{value:g}"

    lines = []
    for field in ("input", "output", "cacheRead"):
        before, after = old.get(field), new[field]
        if before != after:
            lines.append(f"{name}.{field}: {fmt(before)} -> {fmt(after)} per token")
    for field in ("input", "output", "cacheRead"):
        before = (old.get("offPeak") or {}).get(field)
        after = (new["offPeak"] or {}).get(field)
        if before != after:
            lines.append(f"{name}.offPeak.{field}: {fmt(before)} -> {fmt(after)} per token")
    return lines


def any_paid_price(value):
    if isinstance(value, dict):
        for key, item in value.items():
            if key == "price" and isinstance(item, (int, float)) and item != 0:
                return True
            if any_paid_price(item):
                return True
        return False
    if isinstance(value, list):
        return any(any_paid_price(item) for item in value)
    return False


def free_entry(model):
    if model.get("type") != "chat":
        return None
    cost = model.get("cost")
    if not isinstance(cost, dict):
        return None
    try:
        text = cost["text"]
        price = (
            float(text["input"]["price"]),
            float(text["output"]["price"]),
            float(text["input"]["cache"]["read"]),
        )
    except (KeyError, TypeError, ValueError):
        return None
    if any(value != 0.0 for value in price):
        return None
    if any_paid_price(cost):
        return None
    name = model.get("id")
    try:
        limit = model["limit"]
        context = int(limit["context"])
        output = int(limit["output"])
        if context <= 0 or output <= 0:
            raise ValueError("non-positive limit")
    except (KeyError, TypeError, ValueError) as failure:
        raise Abort(f"{name}: the free model carries no usable context limits ({failure})")
    capabilities = model.get("capabilities") or {}
    reasoning = capabilities.get("reasoning") or {}
    tools = capabilities.get("tools") or {}
    modalities = (model.get("modalities") or {}).get("input") or []
    effort = [str(level) for level in (reasoning.get("effort") or [])]
    return {
        "id": name,
        "upstream": f"openai/{name}",
        "max_input_tokens": context,
        "max_output_tokens": output,
        "supports_reasoning": bool(reasoning.get("supported")),
        "reasoning_effort_levels": effort,
        "supports_vision": any(
            isinstance(modality, str) and modality.startswith("image/")
            for modality in modalities
        ),
        "supports_function_calling": bool(tools.get("supported")),
    }


def free_models(catalog):
    models = []
    for model in catalog.values():
        entry = free_entry(model)
        if entry is not None:
            models.append(entry)
    return sorted(models, key=lambda entry: entry["id"])


def free_map(models):
    return {entry["id"]: entry for entry in models}


def free_changes(old, new):
    old_by_id = free_map(old)
    new_by_id = free_map(new)
    names = sorted(set(old_by_id) | set(new_by_id))
    changes = {}
    summary = []
    for name in names:
        before = old_by_id.get(name)
        after = new_by_id.get(name)
        if before == after:
            changes[name] = False
            continue
        changes[name] = True
        if before is None:
            summary.append(f"free model added: {name}")
        elif after is None:
            summary.append(f"free model removed: {name}")
        else:
            fields = [
                key
                for key in sorted(set(before) | set(after))
                if before.get(key) != after.get(key)
            ]
            summary.append(f"free model changed: {name} ({', '.join(fields)})")
    return changes, summary


def read_json(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        return None


def current_prices(repo, state_dir):
    payload = read_json(os.path.join(state_dir, PRICES_FILE))
    if payload is not None:
        models = payload.get("models") if isinstance(payload, dict) else None
        if not isinstance(models, dict):
            raise Abort(f"{os.path.join(state_dir, PRICES_FILE)} has no models mapping")
        return models
    with open(os.path.join(repo, "modules/litellm/models/prices.json"), encoding="utf-8") as handle:
        return json.load(handle)["models"]


def current_free(state_dir):
    payload = read_json(os.path.join(state_dir, FREE_FILE))
    if payload is None:
        return []
    models = payload.get("models") if isinstance(payload, dict) else None
    if not isinstance(models, list):
        raise Abort(f"{os.path.join(state_dir, FREE_FILE)} has no models list")
    return models


def snapshot(path):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except FileNotFoundError:
        return None


def restore(path, content):
    if content is None:
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
        return
    directory = os.path.dirname(path)
    handle, tmp = tempfile.mkstemp(prefix=f".{os.path.basename(path)}.", dir=directory)
    with os.fdopen(handle, "wb") as out:
        out.write(content)
        os.fchmod(out.fileno(), 0o644)
    os.replace(tmp, path)


def write_json(path, document):
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    handle, tmp = tempfile.mkstemp(prefix=f".{os.path.basename(path)}.", dir=directory)
    with os.fdopen(handle, "w", encoding="utf-8") as out:
        json.dump(document, out, indent=2)
        out.write("\n")
        os.fchmod(out.fileno(), 0o644)
    os.replace(tmp, path)


def live_costs(proxy):
    key = run(["docker", "exec", CONTAINER, "printenv", "LITELLM_MASTER_KEY"], capture=True)
    request = urllib.request.Request(
        f"{proxy}/model/info",
        headers={"Authorization": f"Bearer {key}"},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        payload = json.load(response)
    live = {}
    for row in payload["data"]:
        params = row["litellm_params"]
        info = row.get("model_info") or {}
        costs = (
            params.get("input_cost_per_token"),
            params.get("output_cost_per_token"),
            params.get("cache_read_input_token_cost"),
        )
        off = info.get("off_peak_pricing")
        off_costs = (
            None
            if not isinstance(off, dict)
            else (
                off.get("input_cost_per_token"),
                off.get("output_cost_per_token"),
                off.get("cache_read_input_token_cost"),
            )
        )
        live.setdefault(row["model_name"], set()).add((costs, off_costs))
    return live


def expected_costs(entries):
    expected = {}
    for name, want in entries.items():
        want_off = want["offPeak"]
        expected_off = (
            None
            if want_off is None
            else (want_off["input"], want_off["output"], want_off["cacheRead"])
        )
        expected[name] = ((want["input"], want["output"], want["cacheRead"]), expected_off)
    return expected


def verify_live(proxy, entries, free_expected, removed_free, timeout):
    expected = expected_costs(entries)
    free_ids = [entry["id"] for entry in free_expected]
    deadline = time.time() + timeout
    last_error = "the proxy did not answer /model/info"
    while time.time() < deadline:
        try:
            live = live_costs(proxy)
        except Exception as failure:
            last_error = f"{type(failure).__name__}: {failure}"
            time.sleep(3)
            continue
        problems = []
        for name, want in expected.items():
            if live.get(name) != {want}:
                problems.append(f"{name} serves {live.get(name)}, not {want}")
        for name in free_ids:
            want = ((0, 0, 0), None)
            if live.get(name) != {want}:
                problems.append(f"free {name} serves {live.get(name)}, not {want}")
        for name in removed_free:
            if name in live:
                problems.append(f"removed free model {name} is still served")
        if not problems:
            return
        last_error = "; ".join(problems)
        time.sleep(2)
    raise Abort(last_error)


def restart(container):
    run(["docker", "restart", container], timeout=120)


def read_state():
    try:
        with open(STATE_PATH, encoding="utf-8") as handle:
            return json.load(handle)
    except (FileNotFoundError, PermissionError):
        return {"last_success": 0}


def write_state(state):
    os.makedirs(os.path.dirname(STATE_PATH), exist_ok=True)
    with open(STATE_PATH, "w", encoding="utf-8") as handle:
        json.dump(state, handle, indent=2)
        handle.write("\n")


def write_metric(state, changes, error):
    now = int(time.time())
    lines = [
        "# HELP litellm_price_sync_last_run_timestamp_seconds When the price sync last ran.",
        "# TYPE litellm_price_sync_last_run_timestamp_seconds gauge",
        f"litellm_price_sync_last_run_timestamp_seconds {now}",
        "# HELP litellm_price_sync_last_success_timestamp_seconds When the price sync last finished without an error.",
        "# TYPE litellm_price_sync_last_success_timestamp_seconds gauge",
        f"litellm_price_sync_last_success_timestamp_seconds {state.get('last_success', 0)}",
        "# HELP litellm_price_sync_state Current sync outcome, one series is 1.",
        "# TYPE litellm_price_sync_state gauge",
        f'litellm_price_sync_state{{state="{state.get("last_state", "unknown")}"}} 1',
        "# HELP litellm_price_sync_anomaly 1 when the sync refused to apply what the Go table said.",
        "# TYPE litellm_price_sync_anomaly gauge",
        f"litellm_price_sync_anomaly {1 if error else 0}",
        "# HELP litellm_price_sync_change 1 for a model whose price or free status this run changed.",
        "# TYPE litellm_price_sync_change gauge",
    ]
    for name, changed in sorted(changes.items()):
        lines.append(f'litellm_price_sync_change{{model="{name}"}} {1 if changed else 0}')
    lines.append("")
    directory = os.path.dirname(METRIC_PATH)
    if not os.path.isdir(directory):
        return
    handle, tmp = tempfile.mkstemp(prefix=".litellm-price-sync.", dir=directory)
    with os.fdopen(handle, "w", encoding="utf-8") as out:
        os.fchmod(out.fileno(), 0o644)
        out.write("\n".join(lines))
    os.replace(tmp, METRIC_PATH)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", default="/home/labile/nix")
    parser.add_argument("--groups", help="JSON list of the Zen group names; defaults to the snapshot's keys")
    parser.add_argument("--catalog", help="read the models endpoint from a file instead of the network")
    parser.add_argument("--state-dir", default=STATE_DIR)
    parser.add_argument("--proxy", default=PROXY)
    parser.add_argument("--container", default=CONTAINER)
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("--metric", action="store_true")
    args = parser.parse_args()

    changes = {}
    applied = False
    error = None
    try:
        prices = current_prices(args.repo, args.state_dir)
        if args.groups:
            with open(args.groups, encoding="utf-8") as handle:
                groups = json.load(handle)
        else:
            groups = sorted(prices)
        if not groups:
            raise Abort("the group list is empty")
        free_old = current_free(args.state_dir)
        catalog = model_catalog(fetch(args.catalog))
        entries = {name: entry_of(name, catalog) for name in groups}
        free_new = free_models(catalog)
        changes = {name: False for name in groups}
        changes.update(free_changes(free_old, free_new)[0])
        summary = []
        drift = []
        for name in groups:
            old = prices.get(name) or {}
            ratios(name, old, entries[name])
            if old != entries[name]:
                changes[name] = True
                drift.append(name)
                summary += diffs(name, old, entries[name])
        summary += free_changes(free_old, free_new)[1]
        changed = any(changes.values())
        for line in summary:
            print(line)
        if not changed:
            if args.apply:
                for filename in (PRICES_FILE, FREE_FILE):
                    try:
                        os.utime(os.path.join(args.state_dir, filename))
                    except (FileNotFoundError, PermissionError):
                        pass
            print("no drift: the live prices and free models match the Go table")
        elif not args.apply:
            print(
                f"drift in {', '.join(name for name, changed_item in changes.items() if changed_item)}; "
                "rerun with --apply to write it"
            )
            return 1
        else:
            paths = {
                os.path.join(args.state_dir, PRICES_FILE): snapshot(os.path.join(args.state_dir, PRICES_FILE)),
                os.path.join(args.state_dir, FREE_FILE): snapshot(os.path.join(args.state_dir, FREE_FILE)),
            }
            prices_doc = {
                "source": MODELS_URL,
                "models": {name: entries[name] for name in sorted(groups)},
            }
            free_doc = {"source": MODELS_URL, "models": free_new}
            write_json(os.path.join(args.state_dir, PRICES_FILE), prices_doc)
            write_json(os.path.join(args.state_dir, FREE_FILE), free_doc)
            try:
                restart(args.container)
                removed_free = sorted(
                    set(free_map(free_old)) - set(free_map(free_new))
                )
                verify_live(args.proxy, entries, free_new, removed_free, VERIFY_TIMEOUT_SECONDS)
            except Exception as failure:
                prices_path = os.path.join(args.state_dir, PRICES_FILE)
                free_path = os.path.join(args.state_dir, FREE_FILE)
                restore(prices_path, paths[prices_path])
                restore(free_path, paths[free_path])
                try:
                    restart(args.container)
                except Exception as rollback:
                    raise Abort(
                        f"verification failed: {failure}; restoring and restarting also failed: {rollback}"
                    )
                raise Abort(f"verification failed: {failure}; restored the previous snapshots and restarted")
            applied = True
            print(
                f"applied: {', '.join(name for name, changed_item in changes.items() if changed_item)}"
            )
    except Abort as failure:
        error = str(failure)
        print(f"refusing to apply: {error}", file=sys.stderr)
    except Exception as failure:
        error = f"{type(failure).__name__}: {failure}"
        print(f"failed: {error}", file=sys.stderr)

    state = read_state()
    state["last_state"] = "failed" if error else ("changed" if applied else "ok")
    if error is None:
        state["last_success"] = int(time.time())
        state["last_error"] = ""
    else:
        state["last_error"] = error
    if args.metric:
        try:
            write_state(state)
            write_metric(state, changes, error)
        except OSError as failure:
            print(f"could not publish the sync state: {failure}", file=sys.stderr)
            error = error or f"{type(failure).__name__}: {failure}"
            return 1
    return 1 if error else 0


if __name__ == "__main__":
    sys.exit(main())
