#!/usr/bin/env python3
import json
import os
import re
import subprocess
import sys

BASH_TOOLS = {"bash", "execute", "run", "shell"}
PROTECTED = re.compile(r"^(?:master|main|develop|trunk|RELEASE-.*|release/.*|releases/.*)$")
SWITCHES = re.compile(r"^(?:checkout|switch)$")
OPAQUE_SWITCH = re.compile(r"^(?:--|--detach|-d|-p|--patch|--orphan|--merge|-m)$")
NO_WRITE = re.compile(r"^(?:--dry-run|-n|--help)$")
TAKES_VALUE = re.compile(r"^(?:-o|--push-option|--receive-pack|--exec|--repo)$")
WRAPPERS = {"sudo", "doas", "env", "command", "nice", "ionice", "time", "nohup", "stdbuf", "xargs", "ssh"}
WRAPPER_VALUE_OPTIONS = {
    "-u", "-g", "-C", "-p", "--user", "--group", "-i", "-l", "-o", "-F", "-L", "-R",
}
HOW = "Point the branch at its own remote branch, then push:\n  git branch --unset-upstream\n  git push -u origin <branch>"
SKIP = object()


def fail(reason):
    sys.stderr.write("Blocked: " + reason.strip() + "\n")
    sys.exit(2)


def allow():
    sys.exit(0)


def basename(token):
    return token.rsplit("/", 1)[-1] if token else ""


def lex_commands(src):
    cmds = []
    cur = []
    tok = ""
    started = False
    i = 0

    def push_tok():
        nonlocal tok, started
        if started:
            if cur or tok not in ("{", "}", "!"):
                cur.append(tok)
            tok = ""
            started = False

    def end_cmd():
        nonlocal cur
        push_tok()
        if cur:
            cmds.append(cur)
        cur = []

    while i < len(src):
        c = src[i]
        if c == "\\":
            tok += src[i + 1] if i + 1 < len(src) else ""
            started = True
            i += 2
            continue
        if c == "'":
            end = src.find("'", i + 1)
            tok += src[i + 1:] if end < 0 else src[i + 1:end]
            started = True
            i = len(src) if end < 0 else end + 1
            continue
        if c == '"':
            i += 1
            while i < len(src) and src[i] != '"':
                if src[i] == "\\":
                    tok += src[i + 1] if i + 1 < len(src) else ""
                    i += 2
                    continue
                tok += src[i]
                i += 1
            i += 1
            started = True
            continue
        if (c == "&" and i + 1 < len(src) and src[i + 1] == "&") or (
            c == "|" and i + 1 < len(src) and src[i + 1] == "|"
        ):
            end_cmd()
            i += 2
            continue
        if c in (";", "|", "&", "\n", ")") or (not started and c == "("):
            end_cmd()
            i += 1
            continue
        if c in (" ", "\t", "\r"):
            push_tok()
            i += 1
            continue
        tok += c
        started = True
        i += 1
    end_cmd()
    return cmds


def command_start(argv):
    at = 0
    while at < len(argv):
        token = argv[at]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", token):
            at += 1
            continue
        if token == "uv" and at + 1 < len(argv) and argv[at + 1] == "run":
            at += 2
            while at < len(argv) and argv[at].startswith("-"):
                at += 1
            continue
        if basename(token) in WRAPPERS:
            at += 1
            while at < len(argv) and argv[at].startswith("-"):
                opt = argv[at]
                at += 1
                if opt in WRAPPER_VALUE_OPTIONS and at < len(argv) and not argv[at].startswith("-"):
                    at += 1
            continue
        break
    return at


def resolve(base, directory):
    if directory.startswith("/") or directory.startswith("~"):
        return directory
    return base.rstrip("/") + "/" + directory


def switched_to(argv, at):
    for i in range(at + 1, len(argv)):
        arg = argv[i]
        if OPAQUE_SWITCH.match(arg):
            return None
        if arg.startswith("-"):
            continue
        return arg
    return None


def push_invocations(command, base):
    found = []
    cwd = base
    local = None
    for argv in lex_commands(command):
        if not argv:
            continue
        start = command_start(argv)
        if start >= len(argv):
            continue
        name = basename(argv[start])
        if name == "cd" and start + 1 < len(argv) and not argv[start + 1].startswith("-"):
            cwd = resolve(cwd, argv[start + 1])
            local = None
            continue
        if name != "git":
            continue
        at = start + 1
        chdir = None
        while at < len(argv) and argv[at].startswith("-"):
            token = argv[at]
            if token == "-C" and at + 1 < len(argv):
                chdir = argv[at + 1]
            if token in ("-C", "-c", "--git-dir", "--work-tree"):
                at += 2
            else:
                at += 1
        sub = argv[at] if at < len(argv) else None
        if sub and SWITCHES.match(sub) and not chdir:
            local = switched_to(argv, at)
            continue
        if sub != "push":
            continue
        found.append(
            {
                "args": argv[at + 1:],
                "cwd": resolve(cwd, chdir) if chdir else cwd,
                "local": None if chdir else local,
            }
        )
    return found


def refspec_target(args):
    positional = []
    at = 0
    while at < len(args):
        arg = args[at]
        if NO_WRITE.match(arg):
            return SKIP
        if TAKES_VALUE.match(arg):
            at += 2
            continue
        if arg.startswith("-"):
            at += 1
            continue
        positional.append(arg)
        at += 1
    refspec = positional[1] if len(positional) > 1 else None
    if refspec is None:
        return None
    colon = refspec.rfind(":")
    dst = refspec if colon == -1 else refspec[colon + 1:]
    dst = re.sub(r"^\+", "", dst)
    if dst.startswith("refs/heads/"):
        dst = dst[len("refs/heads/"):]
    return dst or None


def probe_in(cwd):
    def probe(args):
        try:
            out = subprocess.run(
                ["git", *args],
                cwd=cwd,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                timeout=3,
                check=False,
            )
        except Exception:
            return None
        if out.returncode != 0:
            return None
        text = out.stdout.decode("utf-8", "replace").strip()
        return text or None

    return probe


def resolve_target(args, probe, known=None):
    local = known or probe(["symbolic-ref", "--short", "-q", "HEAD"])
    spec = refspec_target(args)
    if spec is SKIP:
        return None
    if spec is not None:
        return {"local": local, "remote": spec, "via": "refspec"}
    if not local:
        return {"local": local, "remote": None, "via": None}
    for suffix, via in (("@{push}", "push"), ("@{upstream}", "upstream")):
        resolved = probe(["rev-parse", "--abbrev-ref", "--symbolic-full-name", local + suffix])
        if not resolved:
            continue
        slash = resolved.find("/")
        return {
            "local": local,
            "remote": resolved if slash == -1 else resolved[slash + 1:],
            "via": via,
        }
    return {"local": local, "remote": None, "via": None}


def push_violation(target):
    local = target["local"]
    remote = target["remote"]
    via = target["via"]
    if not remote or not local or remote == local:
        return None
    if PROTECTED.match(local):
        return None
    source = {
        "refspec": "the refspec you passed",
        "push": "this branch's push target (branch.<name>.pushRemote / push.default)",
        "upstream": "this branch's upstream",
    }.get(via, "the repository state")
    danger = (
        "That is a protected branch — the push would land %s straight in %s." % (local, remote)
        if PROTECTED.match(remote)
        else "Local branch and remote branch disagree, so the push would update the wrong branch."
    )
    return "local branch `%s` would push to `%s` (%s).\n%s\n\n%s" % (local, remote, source, danger, HOW)


def main():
    try:
        raw = sys.stdin.read()
    except Exception:
        allow()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        allow()
    if not isinstance(payload, dict):
        allow()
    tool = os.environ.get("JCODE_HOOK_TOOL_NAME", "").strip().lower()
    if tool not in BASH_TOOLS:
        allow()
    command = payload.get("command")
    if not isinstance(command, str) or "git" not in command:
        allow()
    cwd = payload.get("cwd")
    if not isinstance(cwd, str) or not cwd:
        cwd = os.environ.get("JCODE_HOOK_CWD") or os.getcwd()

    try:
        for invocation in push_invocations(command, cwd):
            target = resolve_target(invocation["args"], probe_in(invocation["cwd"]), invocation["local"])
            if target is None:
                continue
            violation = push_violation(target)
            if violation:
                fail(violation)
    except SystemExit:
        raise
    except Exception:
        allow()
    allow()


if __name__ == "__main__":
    main()
