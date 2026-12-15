#!/usr/bin/env python3
import json
import os
import re
import sys

BASH_TOOLS = {"bash", "execute", "run", "shell"}

PYTHON = re.compile(r"^(?:python[0-9.]*|pypy[0-9.]*)$")
SED = re.compile(r"^sed$")
GREP = {"grep", "rg", "ripgrep", "ag", "ack"}
WRAPPERS = {"sudo", "env", "command", "time", "nohup", "stdbuf"}
VALUE_OPTIONS = {"W", "X", "Q"}
SEPARATORS = {";", "|", "&", "(", ")", "\n", "`"}

PYTHON_WRITES = [
    (
        re.compile(
            r"""\b(?:open|io\.open|codecs\.open)\s*\((?:(?:[^()]|\([^()]*\))*),\s*(?:mode\s*=\s*)?["'](?:[rbt]*[wax][rbt+]*|[rbt]*\+[rbt]*)["']"""
        ),
        "open() with a writing mode",
    ),
    (
        re.compile(
            r"\bos\.open\s*\([^\n]*O_(?:WRONLY|RDWR|CREAT|TRUNC|APPEND)"
        ),
        "os.open() with a writing flag",
    ),
    (
        re.compile(
            r"\.(?:write_text|write_bytes|unlink|symlink_to|hardlink_to|mkdir|rmdir|touch)\s*\("
        ),
        "a pathlib mutation",
    ),
    (
        re.compile(
            r"\bos\.(?:write|replace|rename|remove|unlink|makedirs|mkdir|rmdir|chmod|chown|lchown|symlink|link|truncate|system|popen)\s*\("
        ),
        "an os mutation",
    ),
    (
        re.compile(r"\bshutil\.(?:copy\w*|move|copytree|rmtree)\s*\("),
        "a shutil mutation",
    ),
    (
        re.compile(
            r"\bfileinput\.(?:input|FileInput)\s*\([^\n]*inplace\s*=\s*(?:True|1)"
        ),
        "fileinput inplace",
    ),
    (
        re.compile(
            r'''\bsubprocess\.(?:run|call|check_call|check_output|Popen)\s*\(\s*(?:\[\s*["'](?:sudo["']\s*,\s*["'])?(?:sed|perl|tee|cp|mv|rm|install|truncate|dd)["']|["']\s*(?:(?:sudo\s+)?(?:cp|mv|rm|install|truncate|dd)\b|[^"'\n]*(?:sed\b[^"'\n]*-i\b|perl\b[^"'\n]*-[A-Za-z]*i\b|tee\b|>\s*[^\s=])))'''
        ),
        "a shell write through subprocess",
    ),
    (
        re.compile(r"^\s*%%writefile\b", re.MULTILINE),
        "the %%writefile magic",
    ),
]

PYTHON_EDIT = "Python may compute, but file changes go through the write tool (whole file) or edit (targeted change): this command would change a file via "
SED_READ_HINT = "`sed -n` is a file read. Use the read tool: it handles line ranges, folders and binary files."
SED_WRITE_HINT = "`sed` edits files in place here. Use the edit tool for a targeted change or write for a whole file."
SED_READ_CALL = re.compile(
    r"""(?:^|[;&|\n])\s*(?:sudo\s+)?sed\s+(?:-[A-Za-z]*n|--quiet|--silent)\s+(?:"([^"\n]+)"|'([^'\n]+)'|(\d[\d,; p]*))\s+([^\s'"`;&|<>$]+)"""
)
GREP_CALL = re.compile(
    r"""(?:^|[;&|\n])\s*(?:sudo\s+)?(?:grep|rg|ripgrep|ag|ack)\s+(?:(?:-[A-Za-z-]+\d*(?:\s+\d+)?|--[a-z-]+(?:=\S+)?)\s+)*(?:"([^"\n]+)"|'([^'\n]+)')\s+(?:(?:-[A-Za-z-]+\d*(?:\s+\d+)?|--[a-z-]+(?:=\S+)?)\s+)*([^\s'"`;&|<>$-][^\s'"`;&|<>$]*)"""
)
GREP_HINT = "grep in bash is blocked; use the agentgrep tool instead, it respects .gitignore and returns structured matches."


def fail(reason):
    sys.stderr.write(reason.strip() + "\n")
    sys.exit(2)


def allow():
    sys.exit(0)


def grep_replacement(command):
    match = GREP_CALL.search(command)
    if not match:
        return ""
    pattern = match.group(1) or match.group(2) or ""
    path = match.group(3)
    return " Call agentgrep {\"path\":%s,\"pattern\":%s} instead of repeating this command." % (
        json.dumps(path),
        json.dumps(pattern),
    )


def sed_read_replacement(command):
    match = SED_READ_CALL.search(command)
    if not match:
        return ""
    script = (match.group(1) or match.group(2) or match.group(3) or "").strip()
    if not re.match(r"^(?:\d+(?:,\d+)?p;?)+$", script):
        return ""
    ranges = [
        "%s-%s" % (start, end) if end else start
        for start, end in re.findall(r"(\d+)(?:,(\d+))?p", script)
    ]
    if not ranges:
        return ""
    calls = ", ".join(
        'read {"path":"%s:%s"}' % (match.group(4), span) for span in ranges[:3]
    )
    return " Call %s instead of repeating this command." % calls


def unquoted(command):
    out = []
    quote = ""
    i = 0
    while i < len(command):
        ch = command[i]
        if quote:
            if ch == "\\" and quote == '"':
                out.append("  ")
                i += 2
                continue
            if ch == quote:
                quote = ""
            out.append(" ")
            i += 1
            continue
        if ch == "\\":
            out.append(" ")
            i += 2
            continue
        if ch in ('"', "'"):
            quote = ch
            out.append(" ")
            i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def segments(probe):
    out = []
    tokens = []
    token = []
    piped = False
    next_piped = False

    def end_token():
        nonlocal token
        if token:
            tokens.append("".join(token))
            token = []

    def end_segment():
        nonlocal tokens, piped, next_piped
        end_token()
        if tokens:
            out.append((tokens, piped))
        tokens = []
        piped = next_piped
        next_piped = False

    i = 0
    while i < len(probe):
        ch = probe[i]
        if ch == "|":
            nxt = probe[i + 1] if i + 1 < len(probe) else ""
            if nxt == "|":
                i += 1
            else:
                next_piped = True
                if nxt == "&":
                    i += 1
            end_segment()
            i += 1
            continue
        if ch in SEPARATORS:
            end_segment()
            i += 1
            continue
        if ch in (" ", "\t", "\r"):
            end_token()
        else:
            token.append(ch)
        i += 1
    end_segment()
    return out


def command_index(tokens):
    i = 0
    while i < len(tokens):
        token = tokens[i]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", token):
            i += 1
            continue
        if token == "uv" and i + 1 < len(tokens) and tokens[i + 1] == "run":
            i += 2
            while i < len(tokens) and tokens[i].startswith("-"):
                i += 1
            continue
        if token in WRAPPERS:
            i += 1
            while i < len(tokens) and tokens[i].startswith("-"):
                i += 1
            continue
        break
    return i


def command_name(token):
    return (token or "").rsplit("/", 1)[-1]


def python_inline(tokens, at):
    i = at + 1
    while i < len(tokens):
        arg = tokens[i]
        if arg.startswith("<<"):
            return True
        if arg == "-":
            return True
        if arg == "--":
            return False
        if not arg.startswith("-"):
            return False
        if arg.startswith("--"):
            i += 1
            continue
        short = arg[1:]
        code = short.find("c")
        module = short.find("m")
        if module >= 0 and (code < 0 or module < code):
            return False
        if code >= 0:
            return True
        if short in VALUE_OPTIONS:
            i += 1
        i += 1
    return False


def sed_action(tokens, at):
    quiet = False
    i = at + 1
    while i < len(tokens):
        arg = tokens[i]
        if arg == "--in-place" or arg.startswith("--in-place="):
            return "write"
        if arg in ("--quiet", "--silent"):
            quiet = True
        elif arg.startswith("--"):
            pass
        elif arg.startswith("-") and len(arg) > 1:
            short = arg[1:]
            if "i" in short:
                return "write"
            if "n" in short:
                quiet = True
        i += 1
    return "read" if quiet else None


def python_write(command):
    for pattern, what in PYTHON_WRITES:
        if pattern.search(command):
            return what
    return None


def bash_edit(command):
    probe = unquoted(command)
    for tokens, piped in segments(probe):
        at = command_index(tokens)
        name = command_name(tokens[at] if at < len(tokens) else "")
        if PYTHON.match(name) and python_inline(tokens, at):
            what = python_write(command)
            if what:
                return PYTHON_EDIT + what + "."
        if SED.match(name):
            action = sed_action(tokens, at)
            if action == "read" and not piped:
                return SED_READ_HINT + sed_read_replacement(command)
            if action == "write":
                return SED_WRITE_HINT
        if name in GREP and not piped:
            return GREP_HINT + grep_replacement(command)
    return None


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
    if tool not in BASH_TOOLS:
        allow()

    command = payload.get("command")
    if not isinstance(command, str):
        allow()

    reason = bash_edit(command)
    if reason:
        fail(reason)
    allow()


if __name__ == "__main__":
    main()
