#!/usr/bin/env python3

import argparse
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.request

MODELS_URL = "https://ru.byesu.com/v1/models"
STATE_DIR = "/tmp/litellm"
ROSTER_FILE = "byesu-models.json"
PROXY = "http://127.0.0.1:27015"
CONTAINER = "litellm"
VERIFY_TIMEOUT_SECONDS = 180


class Abort(Exception):
    pass


def read_key(path):
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            name, _, value = line.strip().partition("=")
            if name == "BYESU_API_KEY" and value:
                return value
    raise Abort(f"{path} carries no BYESU_API_KEY")


def roster(key):
    request = urllib.request.Request(
        MODELS_URL,
        headers={"Authorization": f"Bearer {key}", "Accept": "application/json"},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        payload = json.load(response)
    rows = payload.get("data") if isinstance(payload, dict) else None
    if not isinstance(rows, list):
        raise Abort("the byesu models endpoint did not return a data list")
    names = []
    for row in rows:
        name = row.get("id") if isinstance(row, dict) else None
        if isinstance(name, str) and name:
            names.append(name)
    if not names:
        raise Abort("the byesu models endpoint returned no model ids")
    return sorted(set(names))


def read_roster(path):
    try:
        with open(path, encoding="utf-8") as handle:
            payload = json.load(handle)
    except (FileNotFoundError, ValueError):
        return None
    if not isinstance(payload, dict):
        return None
    models = payload.get("models")
    return models if isinstance(models, list) else None


def write_roster(path, names):
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    handle, tmp = tempfile.mkstemp(prefix=".byesu-models.", dir=directory)
    with os.fdopen(handle, "w", encoding="utf-8") as out:
        json.dump({"source": MODELS_URL, "models": names}, out, indent=2)
        out.write("\n")
        os.fchmod(out.fileno(), 0o644)
    os.replace(tmp, path)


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
    handle, tmp = tempfile.mkstemp(prefix=".byesu-models.", dir=directory)
    with os.fdopen(handle, "wb") as out:
        out.write(content)
        os.fchmod(out.fileno(), 0o644)
    os.replace(tmp, path)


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


def container_running(container):
    try:
        return run(["docker", "inspect", "-f", "{{.State.Running}}", container], capture=True) == "true"
    except subprocess.CalledProcessError:
        return False


def served_models(proxy, container):
    key = run(["docker", "exec", container, "printenv", "LITELLM_MASTER_KEY"], capture=True)
    request = urllib.request.Request(
        f"{proxy}/model/info",
        headers={"Authorization": f"Bearer {key}"},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        payload = json.load(response)
    return {
        (row.get("litellm_params") or {}).get("model")
        for row in payload.get("data") or []
    }


def verify(proxy, container, names, timeout):
    deadline = time.time() + timeout
    expected = {f"byesu/{name}" for name in names}
    last_error = "the proxy did not answer /model/info"
    while time.time() < deadline:
        try:
            served = served_models(proxy, container)
        except Exception as failure:
            last_error = f"{type(failure).__name__}: {failure}"
            time.sleep(3)
            continue
        missing = sorted(expected - served)
        if not missing:
            return
        last_error = f"{len(missing)} byesu models are not served, first {missing[0]}"
        time.sleep(3)
    raise Abort(last_error)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--env-file", required=True)
    parser.add_argument("--state-dir", default=STATE_DIR)
    parser.add_argument("--proxy", default=PROXY)
    parser.add_argument("--container", default=CONTAINER)
    args = parser.parse_args()

    path = os.path.join(args.state_dir, ROSTER_FILE)
    try:
        names = roster(read_key(args.env_file))
    except (Abort, OSError, ValueError) as failure:
        print(f"refusing to apply: {failure}", file=sys.stderr)
        return 1
    previous = read_roster(path)
    if previous == names and container_running(args.container):
        try:
            verify(args.proxy, args.container, names, VERIFY_TIMEOUT_SECONDS)
            print(f"no drift: byesu still serves {len(names)} models")
            return 0
        except Abort:
            print("roster unchanged but the proxy does not serve it; rewriting and restarting", file=sys.stderr)
    elif previous == names:
        print(f"no drift: byesu still serves {len(names)} models")
        return 0
    raw = snapshot(path)
    write_roster(path, names)
    print(f"wrote {len(names)} byesu models to {path}")
    if not container_running(args.container):
        return 0
    try:
        run(["docker", "restart", args.container], timeout=120)
        verify(args.proxy, args.container, names, VERIFY_TIMEOUT_SECONDS)
    except Exception as failure:
        restore(path, raw)
        try:
            run(["docker", "restart", args.container], timeout=120)
        except Exception as rollback:
            print(f"verification failed and the rollback restart failed: {rollback}", file=sys.stderr)
            return 1
        print(f"verification failed: {failure}; restored the previous roster", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
