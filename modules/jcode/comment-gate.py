#!/usr/bin/env python3
import json
import os
import re
import sys

SYNTAX = {}
for _ext in (
    "ts", "tsx", "js", "jsx", "mjs", "cjs", "vue", "svelte", "astro",
    "scss", "less", "go", "rs", "zig", "c", "h", "cc", "cpp", "hpp",
    "cs", "java", "kt", "kts", "scala", "groovy", "gradle", "swift",
    "dart", "sol", "proto", "php",
):
    SYNTAX[_ext] = "slash"
for _ext in (
    "nix", "py", "sh", "bash", "zsh", "ps1", "rb", "pl", "ex", "exs",
    "jl", "r", "tf", "tfvars", "hcl", "yaml", "yml", "toml",
):
    SYNTAX[_ext] = "hash"
for _ext in ("sql", "lua", "hs"):
    SYNTAX[_ext] = "dash"

EDIT_TOOLS = {"write", "edit", "multiedit", "patch", "apply_patch"}

MARKER = re.compile(r"\b(TODO|FIXME|XXX|HACK|WIP|TBD)\b")
PARKED = [
    re.compile(r"""^(?:[)\]}'"`]+;?|''\s*;)$""", re.ASCII),
    re.compile(r"""^["'[]?[A-Za-z_$][\w$.[\]"'-]*\s*=\s*.+;$""", re.ASCII),
    re.compile(r"""^["'[]?[A-Za-z_$][\w$.[\]"'-]*\s*=\s*[\w$.]+\(.*\)$""", re.ASCII),
    re.compile(r"^(?:if|for|while|switch|return|import|export|from|def|class|fn|func|function|let|const|var|await|async|use|pub)\b.*[;{]$", re.ASCII),
    re.compile(r"^[\w$.]+\([^)]*\);?$", re.ASCII),
]
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)")
SAFE_DOMAIN = re.compile(r"(?:^|\.)(?:example\.(?:com|org|net)|invalid|test|localhost)$", re.I)
IPV4 = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")
SAFE_IP = re.compile(
    r"^(192\.0\.2\.\d{1,3}|198\.51\.100\.\d{1,3}|203\.0\.113\.\d{1,3}|127\.0\.0\.1|0\.0\.0\.0|255\.255\.255\.255)$"
)
INTERNAL_HOST = re.compile(
    r"\b[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.(?:internal|intranet|corp|lan|prod|prd|stage|stg)\b"
)
HOME = re.compile(r"/home/([A-Za-z0-9._-]+)")
SAFE_HOME = re.compile(r"^(user|foo|bar|example)$")
CREDENTIAL = [
    re.compile(r"gh[pousr]_[A-Za-z0-9]{20,}"),
    re.compile(r"github_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"sk-[A-Za-z0-9]{20,}"),
    re.compile(r"AKIA[0-9A-Z]{16}"),
    re.compile(r"xox[baprs]-"),
    re.compile(r"eyJ[A-Za-z0-9_-]{10,}\."),
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
]
CODEX_FILE = re.compile(r"^\*\*\* (Add File|Update File|Delete File):\s*(.*)$")
CODEX_MOVE = re.compile(r"^\*\*\* Move to:\s*(.*)$")
CODEX_DETECT = re.compile(r"^\*\*\* (?:Begin Patch|Add File:|Update File:|Delete File:|Move to:)", re.M)


def fail(reason):
    sys.stderr.write(
        "Blocked: " + reason.strip() + "\n\nAdjust the edit and run it again. Comment policy: the code-comments skill.\n"
    )
    sys.exit(2)


def allow():
    sys.exit(0)


def extension_of(path):
    base = path[path.rfind("/") + 1:]
    dot = base.rfind(".")
    return "" if dot == -1 else base[dot + 1:].lower()


def scan_line(line, syntax, first, in_block):
    comments = []
    block = in_block
    quote = ""
    i = 0
    while i < len(line):
        if block:
            end = line.find("*/", i)
            comments.append(line[i:] if end == -1 else line[i:end])
            if end == -1:
                return comments, True
            i = end + 2
            block = False
            continue
        c = line[i]
        if quote:
            if c == "\\":
                i += 2
                continue
            if c == quote:
                quote = ""
            i += 1
            continue
        if c in ('"', "'", "`"):
            quote = c
            i += 1
            continue
        if syntax == "slash" and c == "/" and i + 1 < len(line) and line[i + 1] == "*":
            block = True
            i += 2
            continue
        if syntax == "slash" and c == "/" and i + 1 < len(line) and line[i + 1] == "/":
            comments.append(line[i + 2:])
            break
        if syntax == "hash" and c == "#":
            if first and i == 0 and i + 1 < len(line) and line[1] == "!":
                break
            comments.append(line[i + 1:])
            break
        if syntax == "dash" and c == "-" and i + 1 < len(line) and line[i + 1] == "-":
            comments.append(line[i + 2:])
            break
        i += 1
    return comments, block


def real_data(text):
    for pattern in CREDENTIAL:
        hit = pattern.search(text)
        if hit:
            return hit.group(0)
    for match in EMAIL.finditer(text):
        if not SAFE_DOMAIN.search(match.group(1)):
            return match.group(0)
    for match in IPV4.finditer(text):
        if not SAFE_IP.match(match.group(0)):
            return match.group(0)
    host = INTERNAL_HOST.search(text)
    if host:
        return host.group(0)
    for home in HOME.finditer(text):
        if not SAFE_HOME.match(home.group(1)):
            return home.group(0)
    return None


def check_added(path, added):
    syntax = SYNTAX.get(extension_of(path))
    if not syntax:
        return None
    block = False
    for number, line in enumerate(added):
        for pattern in CREDENTIAL:
            hit = pattern.search(line)
            if hit:
                return (
                    "the added line carries a credential (`%s`); never write a real token into the tree"
                    % hit.group(0)
                )
        comments, block = scan_line(line, syntax, number == 0, block)
        for raw in comments:
            text = raw.strip()
            if not text:
                continue
            marker = MARKER.search(text)
            if marker:
                return (
                    "the added comment carries a scaffolding marker (`%s`); finish the work or delete the line"
                    % marker.group(1)
                )
            if any(pattern.search(text) for pattern in PARKED):
                return (
                    "the added comment is commented-out code (`%s`); delete it, git remembers"
                    % text[:40]
                )
            data = real_data(text)
            if data:
                return (
                    "the added comment carries real data (`%s`); use a neutral placeholder such as `foo`, `bar`, `user@example.com` or `192.0.2.1`"
                    % data
                )
    return None


def first_path(payload):
    for key in ("file_path", "path", "file", "filename", "target"):
        value = payload.get(key)
        if isinstance(value, str) and value:
            return value
    return ""


def clean_path(path):
    text = path.strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in ('"', "'"):
        text = text[1:-1]
    return text


def clean_diff_path(raw):
    text = raw.split("\t", 1)[0].strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in ('"', "'"):
        text = text[1:-1]
    if text == "/dev/null":
        return None
    if text.startswith("a/") or text.startswith("b/"):
        text = text[2:]
    return text or None


def parse_codex(source, fallback):
    out = []
    current = None
    added = []

    def flush():
        nonlocal current, added
        if current and added:
            out.append((current, added))
        current = None
        added = []

    for line in source.split("\n"):
        line = line.rstrip("\r")
        if line.startswith("*** Begin Patch"):
            flush()
            current = fallback or None
            continue
        if line.startswith("*** End Patch"):
            flush()
            continue
        match = CODEX_FILE.match(line)
        if match:
            flush()
            action = match.group(1)
            path = clean_path(match.group(2))
            if action == "Delete File":
                current = None
            else:
                current = path or fallback or None
            continue
        match = CODEX_MOVE.match(line)
        if match:
            flush()
            current = clean_path(match.group(1)) or fallback or None
            continue
        if line.startswith("*** "):
            continue
        if current is not None and line.startswith("+"):
            added.append(line[1:])
    flush()
    return out


def parse_unified(source, fallback):
    out = []
    current = fallback or None
    added = []
    in_hunk = False

    def flush():
        nonlocal current, added
        if current and added:
            out.append((current, added))
        current = fallback or None
        added = []

    lines = source.split("\n")
    i = 0
    while i < len(lines):
        line = lines[i].rstrip("\r")
        if line.startswith("diff --git "):
            flush()
            current = fallback or None
            in_hunk = False
            i += 1
            continue
        if line.startswith("--- ") and i + 1 < len(lines) and lines[i + 1].startswith("+++ "):
            header = lines[i + 1].rstrip("\r")
            path = clean_diff_path(header[4:])
            flush()
            current = path or fallback or None
            in_hunk = True
            i += 2
            continue
        if line.startswith("--- "):
            i += 1
            continue
        if line.startswith("+++ "):
            if not in_hunk:
                path = clean_diff_path(line[4:])
                flush()
                current = path or fallback or None
                in_hunk = True
            i += 1
            continue
        if line.startswith("@@"):
            in_hunk = True
            i += 1
            continue
        if not in_hunk:
            i += 1
            continue
        if line.startswith("+++"):
            i += 1
            continue
        if line.startswith("+") and current:
            added.append(line[1:])
        i += 1
    flush()
    return out


def parse_patch(source, fallback):
    normalized = source.replace("\r\n", "\n")
    if CODEX_DETECT.search(normalized):
        return parse_codex(normalized, fallback)
    return parse_unified(normalized, fallback)


def candidate_parts(tool, payload):
    out = []
    if tool in ("apply_patch", "patch"):
        text = payload.get("patch_text")
        if not isinstance(text, str):
            text = payload.get("text") if isinstance(payload.get("text"), str) else None
        if isinstance(text, str) and text:
            out.extend(parse_patch(text, first_path(payload)))
        return out

    base = first_path(payload)
    content = payload.get("content")
    new_string = payload.get("new_string")
    if tool == "write":
        if base and isinstance(content, str):
            out.append((base, content.split("\n")))
        return out

    if base and isinstance(new_string, str):
        out.append((base, new_string.split("\n")))
    elif base and isinstance(content, str):
        out.append((base, content.split("\n")))
    for key in ("edits", "edits_list"):
        edits = payload.get(key)
        if not isinstance(edits, list):
            continue
        for item in edits:
            if not isinstance(item, dict):
                continue
            path = first_path(item) or base
            value = None
            for field in ("new_string", "content"):
                if isinstance(item.get(field), str):
                    value = item[field]
                    break
            if path and value is not None:
                out.append((path, value.split("\n")))
    return out


def main():
    try:
        raw = sys.stdin.read()
    except Exception:
        allow()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        payload = {}
    if not isinstance(payload, dict):
        allow()

    tool = os.environ.get("JCODE_HOOK_TOOL_NAME", "").strip().lower()
    if tool not in EDIT_TOOLS:
        allow()

    for path, added in candidate_parts(tool, payload):
        broken = check_added(path, added)
        if broken:
            fail(broken)
    allow()


if __name__ == "__main__":
    main()
