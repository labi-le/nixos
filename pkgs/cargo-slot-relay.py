#!/usr/bin/env python3
import hashlib
import json
import os
import pwd
import shutil
import socket
import struct
import subprocess
import sys

SOCKET_PATH = os.environ.get("CARGO_SLOT_SOCKET", "/run/cargo-slot/socket")
ALLOWED_ROOTS = tuple(
    root
    for root in os.environ.get(
        "CARGO_SLOT_ALLOWED_ROOTS", "/drive/state/buer/workspaces"
    ).split(":")
    if root
)
MAX_REQUEST = 1 << 16
SAFE_PATH = os.environ.get("PATH", "/run/current-system/sw/bin")
SAFE_ENV = {
    "PATH": SAFE_PATH,
    "HOME": pwd.getpwnam("labile").pw_dir,
    "USER": "labile",
    "LOGNAME": "labile",
    "CARGO_SLOT_DIR": "/drive/tmp/cargo-slots",
}
CARGO_SLOT_BIN = shutil.which("cargo-slot", path=SAFE_PATH)
RSYNC_BIN = shutil.which("rsync", path=SAFE_PATH)
CHOWN_BIN = shutil.which("chown", path=SAFE_PATH)
SETPRIV_BIN = os.environ.get("CARGO_SLOT_SETPRIV") or shutil.which("setpriv", path=SAFE_PATH)


def parse_uids(value: str) -> set[int]:
    uids: set[int] = set()
    for part in value.split(","):
        if not part:
            continue
        if "-" in part:
            start, end = part.split("-", 1)
            uids.update(range(int(start), int(end) + 1))
        else:
            uids.add(int(part))
    return uids


PRIVILEGED_UIDS = {0, pwd.getpwnam("labile").pw_uid}
ALLOWED_UIDS = PRIVILEGED_UIDS | parse_uids(
    os.environ.get("CARGO_SLOT_ALLOWED_UIDS", "2001-2006")
)


def translate(path: str) -> str:
    mappings = os.environ.get(
        "CARGO_SLOT_PATH_MAP", "/data/workspaces:/drive/state/buer/workspaces"
    )
    for pair in mappings.split(";"):
        if ":" not in pair:
            continue
        source, target = pair.split(":", 1)
        if path == source or path.startswith(source + "/"):
            return target + path[len(source):]
    return path


def resolve_allowed(path: str, peer_uid: int) -> str | None:
    if not path:
        return None
    real = os.path.realpath(path)
    for root in ALLOWED_ROOTS:
        if real == root:
            continue
        prefix = root.rstrip("/") + "/"
        if not real.startswith(prefix):
            continue
        if peer_uid in PRIVILEGED_UIDS:
            return real
        relative = real[len(prefix):]
        workspace = os.path.join(root, relative.split("/", 1)[0])
        try:
            if os.stat(workspace).st_uid == peer_uid:
                return real
        except OSError:
            return None
    return None


def stage(path: str):
    root = os.environ.get("CARGO_SLOT_STAGING", "/var/lib/cargo-slot/staging")
    target = os.path.join(root, hashlib.sha256(path.encode()).hexdigest()[:16])
    os.makedirs(root, exist_ok=True)
    if RSYNC_BIN is None:
        return None
    sync = subprocess.run(
        [
            RSYNC_BIN,
            "-a",
            "--delete",
            "--exclude",
            "target",
            "--exclude",
            ".git",
            path.rstrip("/") + "/",
            target + "/",
        ],
        env=SAFE_ENV,
        capture_output=True,
        text=True,
    )
    if sync.returncode != 0 or CHOWN_BIN is None:
        return None
    owned = subprocess.run(
        [CHOWN_BIN, "-R", "labile:users", target],
        env=SAFE_ENV,
        capture_output=True,
    )
    if owned.returncode != 0:
        return None
    return target


def handle(cwd: str, args: list[str], extra: dict, peer_uid: int) -> dict:
    resolved = resolve_allowed(translate(cwd), peer_uid)
    if (
        resolved is None
        or not args
        or args[0] != "cargo"
        or CARGO_SLOT_BIN is None
        or SETPRIV_BIN is None
    ):
        return {"rc": 2, "output": "cargo-slot relay: denied"}
    work = stage(resolved)
    if work is None:
        return {"rc": 2, "output": "cargo-slot relay: staging failed"}
    proc = subprocess.run(
        [
            SETPRIV_BIN,
            "--reuid=labile",
            "--regid=users",
            "--init-groups",
            CARGO_SLOT_BIN,
            *args,
        ],
        cwd=work,
        env=SAFE_ENV,
        capture_output=True,
        text=True,
    )
    return {"rc": proc.returncode, "output": (proc.stdout or "") + (proc.stderr or "")}


def serve() -> int:
    os.makedirs(os.path.dirname(SOCKET_PATH), exist_ok=True)
    if os.path.exists(SOCKET_PATH):
        os.unlink(SOCKET_PATH)
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(SOCKET_PATH)
    os.chmod(SOCKET_PATH, 0o666)
    server.listen(16)
    while True:
        conn, _ = server.accept()
        try:
            creds = conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
            _, peer_uid, _ = struct.unpack("3i", creds)
            if peer_uid not in ALLOWED_UIDS:
                continue
            with conn:
                data = b""
                while not data.endswith(b"\n") and len(data) < MAX_REQUEST:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    data += chunk
                try:
                    request = json.loads(data.decode() or "{}")
                except (UnicodeDecodeError, json.JSONDecodeError):
                    conn.sendall(b'{"rc":2,"output":"bad request"}\n')
                    continue
                cwd = request.get("cwd") if isinstance(request.get("cwd"), str) else ""
                args = request.get("args") if isinstance(request.get("args"), list) else []
                args = [arg for arg in args if isinstance(arg, str)]
                extra = request.get("env") if isinstance(request.get("env"), dict) else {}
                try:
                    reply = handle(cwd, args, extra, peer_uid)
                except Exception as error:
                    reply = {"rc": 2, "output": f"cargo-slot relay: {type(error).__name__}"}
                conn.sendall(json.dumps(reply).encode() + b"\n")
        except OSError:
            continue
    return 0


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--serve":
        sys.exit(serve())
    print("cargo-slot-relay: use --serve", file=sys.stderr)
    sys.exit(2)
