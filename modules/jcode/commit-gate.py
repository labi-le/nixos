#!/usr/bin/env python3
import json
import os
import re
import subprocess
import sys

BASH_TOOLS = {"bash", "execute", "run", "shell"}
RULE = "the commit-style skill."
SUBJECT_CEILING = 70
WRAPPERS = {
    "command", "ssh", "sudo", "doas", "su", "sh", "bash", "zsh", "env", "docker", "podman",
    "nice", "ionice", "time", "nohup", "stdbuf", "xargs",
}
FOREIGN = {"ssh", "docker", "podman"}
WRAPPER_VALUE_OPTIONS = {
    "-u", "-g", "-C", "-p", "--user", "--group", "-i", "-l", "-o", "-F", "-L", "-R", "-e", "-J",
}
EXEMPT_FLAGS = {
    "--dry-run", "--fixup", "--squash", "-C", "--reuse-message", "-c", "--reedit-message",
}
ADD_SWEEP = re.compile(r"^-[a-zA-Z]*[Au][a-zA-Z]*$")
AMEND = "\u0000amend"
EXPAND = "\u0000expand"
ELSEWHERE = "`--amend` targets another worktree, where HEAD cannot be checked from here; point the tool's `cwd` at that directory instead of moving with `cd`"
MR_SOURCE_FLAGS = re.compile(
    r"^--(?:fill(?:-first|-verbose|-commit-body)?|template|editor|recover|attach|signoff|web|body-file|description-file|title-file)(?:=|$)"
)


def fail(reason):
    sys.stderr.write(
        "Blocked: " + reason.strip() + "\n\nAdjust the command and run it again. Commit convention: " + RULE + "\n"
    )
    sys.exit(2)


def allow():
    sys.exit(0)


def basename(token):
    return token.rsplit("/", 1)[-1] if token else ""


def expansion_end(src, at):
    c = src[at]
    if c == "`":
        end = src.find("`", at + 1)
        return len(src) if end < 0 else end + 1
    if c != "$":
        return 0
    nxt = src[at + 1] if at + 1 < len(src) else ""
    if nxt == "(":
        depth = 1
        j = at + 2
        while j < len(src) and depth > 0:
            if src[j] == "(":
                depth += 1
            elif src[j] == ")":
                depth -= 1
            j += 1
        return j
    if nxt == "{":
        end = src.find("}", at + 2)
        return len(src) if end < 0 else end + 1
    if nxt and nxt in "0123456789@*#?$!'\"": return at + 2
    if not (nxt and (nxt.isalpha() or nxt == "_")):
        return 0
    j = at + 1
    while j < len(src) and (src[j].isalnum() or src[j] == "_"):
        j += 1
    return j


def split_commands(src):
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
                inner = expansion_end(src, i)
                if inner:
                    tok += EXPAND
                    i = inner
                    continue
                tok += src[i]
                i += 1
            i += 1
            started = True
            continue
        expand = expansion_end(src, i)
        if expand:
            tok += EXPAND
            started = True
            i = expand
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


def command_start(cmd):
    at = 0
    while at < len(cmd):
        tok = cmd[at]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tok):
            at += 1
            continue
        if tok == "uv" and at + 1 < len(cmd) and cmd[at + 1] == "run":
            at += 2
            while at < len(cmd) and cmd[at].startswith("-"):
                at += 1
            continue
        if basename(tok) in WRAPPERS:
            at += 1
            while at < len(cmd) and cmd[at].startswith("-"):
                opt = cmd[at]
                at += 1
                if opt in WRAPPER_VALUE_OPTIONS and at < len(cmd) and not cmd[at].startswith("-"):
                    at += 1
            continue
        break
    return at


def wrapped_index(cmd, names):
    if not cmd:
        return -1
    at = command_start(cmd)
    if at < len(cmd) and basename(cmd[at]) in names:
        return at
    if basename(cmd[0]) in WRAPPERS:
        for idx in range(1, len(cmd)):
            if basename(cmd[idx]) in names:
                return idx
    return -1


def read_commit(cmd):
    git_at = wrapped_index(cmd, {"git"})
    if git_at < 0:
        return None

    i = git_at + 1
    globals_ = []
    while i < len(cmd) and cmd[i].startswith("-"):
        pair = cmd[i] in ("-C", "-c")
        globals_.append(cmd[i])
        if pair and i + 1 < len(cmd):
            globals_.append(cmd[i + 1])
        i += 2 if pair else 1
    if i >= len(cmd) or cmd[i] != "commit":
        return None

    inv = {"messages": [], "indirect": None, "exempt": False}
    for token in cmd[:git_at]:
        m = re.match(r"^((GIT_)?(EDITOR|VISUAL|SEQUENCE_EDITOR)|GIT_CONFIG\w*)=", token)
        if m:
            inv["indirect"] = "an environment override (`%s`)" % token.split("=", 1)[0]
            break
    for token in globals_:
        hit = re.search(r"(^|=)(core\.editor|sequence\.editor|commit\.template)=", token, re.I)
        if hit:
            inv["indirect"] = "a config override (`%s`)" % hit.group(2).lower()
            break

    i += 1
    while i < len(cmd):
        t = cmd[i]
        if t in EXEMPT_FLAGS or t.startswith("--fixup=") or t.startswith("--squash="):
            inv["exempt"] = True
            i += 1
            continue
        cluster = "" if t.startswith("--") else t.split("m")[0]
        if t == "--edit" or re.match(r"^-[a-zA-Z]*e", cluster):
            inv["indirect"] = "`--edit`, which hands the message to an editor"
            i += 1
            continue
        if t == "--message" or re.match(r"^-[a-zA-Z]*m$", t):
            if i + 1 < len(cmd):
                inv["messages"].append(cmd[i + 1])
                i += 2
            else:
                i += 1
            continue
        if t.startswith("--message="):
            inv["messages"].append(t[10:])
            i += 1
            continue
        attached = re.match(r"^-[a-zA-Z]*m(.+)$", t)
        if attached:
            inv["messages"].append(attached.group(1))
            i += 1
            continue
        if t in ("--file", "-F", "--template", "-t"):
            inv["indirect"] = "`%s`" % t
            i += 2
            continue
        if t.startswith("--file=") or t.startswith("--template="):
            inv["indirect"] = "`%s`" % t.split("=", 1)[0]
            i += 1
            continue
        i += 1
    return inv


def check_message(messages):
    text = "\n\n".join(messages)
    subject = text.split("\n")[0]

    if EXPAND in text:
        return "the message is assembled by the shell, so what git would record cannot be read; pass the literal text"

    if re.match(r"^(?:merge|revert)\b|^(?:fixup!|squash!|amend!)", subject, re.I):
        return None

    if len(messages) > 1:
        return "the message is split across repeated `-m` flags; pass a single `-m` holding one line"
    if "\n" in text.strip():
        return "the message carries a body; it is one line only -- a decision the diff cannot show belongs in `docs/`"
    if not subject.strip():
        return "the subject is empty"

    if re.match(r"^[a-zA-Z]+\([^)]*\):", subject):
        return "the subject uses the conventional-commits `type(scope):` form; the prefix is a component -- the module, host or package the change belongs to (`jcode:`, `nginx:`, `server:`)"
    word = r"[a-zA-Z0-9][a-zA-Z0-9._/-]*"
    if not re.match(r"^%s( %s){0,2}: \S" % (word, word), subject):
        return "the subject is not `component: what changed`, with at most three words before the colon"
    if len(subject) > SUBJECT_CEILING:
        return "the subject is %d characters; %d is the hard ceiling and the median belongs under 30" % (
            len(subject),
            SUBJECT_CEILING,
        )
    if subject.endswith("."):
        return "the subject ends with a period"

    trailer = re.search(r"^(co-authored-by:|generated with\b)|\U0001f916", text, re.I | re.M)
    if trailer:
        return "the message carries a generated trailer (`%s`)" % trailer.group(0).strip()

    return None


def check_mr_title(title):
    if EXPAND in title or "\u0000" in title:
        return "the MR title is assembled by the shell; pass literal text"
    if not title.strip() or any(ch in title for ch in "\r\n\u2028\u2029"):
        return "the MR title must be nonempty and one line"
    if len(title) > SUBJECT_CEILING:
        return "the MR title exceeds 70 Unicode characters"
    return None


def check_mr_options(options, create):
    title = False
    description = False
    for option in options:
        if EXPAND in option or "\u0000" in option or option.startswith("$") or option.startswith("`"):
            return "an MR push option is assembled by the shell; pass literal text"
        if option == "merge_request.create":
            create = True
            continue
        if option.startswith("merge_request.title="):
            title = True
            broken = check_mr_title(option[len("merge_request.title="):])
            if broken:
                return broken
        if option.startswith("merge_request.description="):
            description = True
            if option[len("merge_request.description="):] != "":
                return "the MR description must be exactly empty"
    if create and (not title or not description):
        return "MR creation requires an explicit literal title and empty description"
    return None


def read_mr_risk(cmd):
    git_at = wrapped_index(cmd, {"git"})
    if git_at >= 0:
        i = git_at + 1
        global_options = []
        while i < len(cmd) and cmd[i].startswith("-"):
            token = cmd[i]
            i += 1
            if token == "-c":
                if i < len(cmd):
                    global_options.append(cmd[i])
                    i += 1
            elif token.startswith("-c") and len(token) > 2:
                global_options.append(token[2:])
            elif token in ("-C", "--git-dir", "--work-tree"):
                i += 1
        action = cmd[i] if i < len(cmd) else None
        i += 1
        if action not in ("push", "config"):
            return None
        options = []
        for token in global_options:
            if re.match(r"^push\.pushOption=", token, re.I):
                options.append(token[token.index("=") + 1:])
        if action == "config":
            rest = cmd[i:]
            at = next((idx for idx, token in enumerate(rest) if re.match(r"^push\.pushOption$", token, re.I)), -1)
            if at < 0 or at + 1 >= len(rest):
                return None
            return check_mr_options([rest[at + 1]], False)
        while i < len(cmd):
            token = cmd[i]
            i += 1
            if token in ("-o", "--push-option"):
                if i >= len(cmd):
                    return "a push option has no readable value"
                options.append(cmd[i])
                i += 1
            elif token.startswith("--push-option="):
                options.append(token[len("--push-option="):])
            elif token.startswith("-o") and len(token) > 2:
                options.append(token[3:] if token[2] == "=" else token[2:])
        return check_mr_options(options, False)

    cli_at = wrapped_index(cmd, {"gh", "glab"})
    if cli_at < 0:
        return None
    cli = basename(cmd[cli_at])
    group_at = cli_at + 1
    while group_at < len(cmd) and cmd[group_at].startswith("-"):
        flag = cmd[group_at]
        group_at += 1
        if flag in ("-R", "--repo", "--hostname", "-h"):
            group_at += 1
    if cmd[group_at:group_at + 1] != [("pr" if cli == "gh" else "mr")]:
        return None
    action = cmd[group_at + 1] if group_at + 1 < len(cmd) else ""
    create = action in ("create", "new")
    if not create and action != ("edit" if cli == "gh" else "update"):
        return None
    title = False
    description = False
    i = group_at + 2
    while i < len(cmd):
        token = cmd[i]
        i += 1
        if (
            MR_SOURCE_FLAGS.match(token)
            or re.match(r"^-[A-Za-z]*[fe][A-Za-z]*$", token)
            or (cli == "gh" and re.match(r"^-[FT](?:=|.|$)", token))
        ):
            return "MR text from a file, template, editor or generated source cannot be checked"
        kind = None
        value = None
        if (
            token in ("--title", "-t")
            or (cli == "gh" and token in ("--body", "-b"))
            or (cli == "glab" and token in ("--description", "-d"))
        ):
            kind = "title" if token in ("--title", "-t") else "description"
            if i < len(cmd):
                value = cmd[i]
                i += 1
        else:
            long = re.match(r"^--(title|body|description)=(.*)$", token, re.S)
            short = re.match(r"^-([tbd])=?(.*)$", token, re.S)
            if long and (
                long.group(1) == "title" or long.group(1) == ("body" if cli == "gh" else "description")
            ):
                kind = "title" if long.group(1) == "title" else "description"
                value = long.group(2)
            elif short and (
                short.group(1) == "t" or short.group(1) == ("b" if cli == "gh" else "d")
            ):
                kind = "title" if short.group(1) == "t" else "description"
                value = short.group(2)
        if kind is None:
            continue
        if kind == "title":
            title = True
        else:
            description = True
        if value is None:
            return "MR text flag has no literal value"
        broken = check_mr_title(value) if kind == "title" else (
            None if value == "" else "the MR description must be exactly empty"
        )
        if broken:
            return broken
    if create and (not title or not description):
        return "MR creation requires an explicit literal title and empty description"
    return None


def collect_mr_risks(src, depth=0):
    out = []
    for simple in split_commands(src):
        risk = read_mr_risk(simple)
        if risk:
            out.append(risk)
        if depth >= 2 or not simple or basename(simple[0]) not in WRAPPERS:
            continue
        for token in simple[1:]:
            if re.search(r"\b(?:git|gh|glab)\b", token):
                out.extend(collect_mr_risks(token, depth + 1))
    return out


def read_danger(cmd):
    git_at = wrapped_index(cmd, {"git"})
    if git_at < 0:
        return None

    i = git_at + 1
    elsewhere = False
    while i < len(cmd) and cmd[i].startswith("-"):
        t = cmd[i]
        if t == "-C" or re.match(r"^--(git-dir|work-tree)(=|$)", t):
            elsewhere = True
        i += 2 if t in ("-C", "-c", "--git-dir", "--work-tree") else 1
    sub = cmd[i] if i < len(cmd) else None
    rest = cmd[i + 1:]
    if sub == "add":
        if any(t in ("-N", "--intent-to-add") for t in rest):
            return None
        sweep = next((t for t in rest if t in ("--all", "--update") or ADD_SWEEP.match(t)), None)
        if sweep:
            return "`git add %s` stages whatever else sits in the worktree, including work that is not yours; name the paths" % sweep
        if any(t in (".", ":/", "*") for t in rest):
            return "`git add` with a whole-tree pathspec stages work that is not yours; name the paths"
        return None
    if sub == "commit":
        if "--amend" not in rest:
            return None
        return ELSEWHERE if elsewhere else AMEND
    if sub == "reset":
        if "--hard" in rest:
            return "`git reset --hard` throws away uncommitted work in the worktree, including work that is not yours"
        return None
    if sub == "push":
        forced = next(
            (t for t in rest if t in ("-f", "--force") or t.startswith("--force=")),
            None,
        )
        if forced:
            return "`git push %s` overwrites remote history; `--force-with-lease` refuses instead when the remote moved" % forced
        return None
    return None


def collect_dangers(src, depth=0):
    out = []
    moved = False
    for simple in split_commands(src):
        name = basename(simple[0]) if simple else ""
        if name in ("cd", "pushd", "popd", "chdir"):
            moved = True
        risk = read_danger(simple)
        if risk:
            out.append(ELSEWHERE if risk == AMEND and moved else risk)
            continue
        if depth >= 2 or name not in WRAPPERS:
            continue
        for token in simple[1:]:
            if not re.search(r"\bgit\b", token):
                continue
            for nested in collect_dangers(token, depth + 1):
                if nested == AMEND and name in FOREIGN:
                    out.append("`--amend` runs on another host or container, where HEAD cannot be checked from here")
                elif nested == AMEND and moved:
                    out.append(ELSEWHERE)
                else:
                    out.append(nested)
    return out


def collect_invocations(src, depth=0):
    out = []
    for simple in split_commands(src):
        inv = read_commit(simple)
        if inv:
            out.append(inv)
            continue
        if depth >= 2 or not simple or basename(simple[0]) not in WRAPPERS:
            continue
        for token in simple[1:]:
            if re.search(r"\bgit\b", token) and re.search(r"\bcommit\b", token):
                out.extend(collect_invocations(token, depth + 1))
    return out


def git_run(cwd, args):
    try:
        return subprocess.run(
            ["git", *args],
            cwd=cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
    except Exception:
        return None


def amend_risk(cwd):
    head = git_run(cwd, ["log", "-1", "--format=%H %P"])
    if head is None:
        return "`--amend` cannot be checked because git did not run; verify HEAD yourself before rewriting it"
    if head.returncode != 0:
        return "`--amend` cannot be checked here because HEAD does not resolve; run it where the repository is"
    parts = head.stdout.decode("utf-8", "replace").strip().split()
    if not parts:
        return "`--amend` cannot be checked here because HEAD does not resolve; run it where the repository is"
    sha = parts[0]
    parents = parts[1:]
    short = sha[:7]
    if len(parents) > 1:
        return "HEAD %s is a merge commit, so `--amend` would rewrite someone else's merge rather than your own work" % short
    published = git_run(cwd, ["branch", "-r", "--contains", sha])
    if published is None:
        return "`--amend` cannot be checked because git did not run; verify HEAD yourself before rewriting it"
    branches = [
        line.strip()
        for line in published.stdout.decode("utf-8", "replace").split("\n")
        if line.strip()
    ]
    on = next((line for line in branches if "->" not in line), branches[0] if branches else None)
    if published.returncode == 0 and on:
        return "HEAD %s is already published on %s, so `--amend` would rewrite history others have pulled" % (short, on)
    return None


def resolve_cwd(payload):
    base = os.environ.get("JCODE_HOOK_CWD") or os.getcwd()
    where = payload.get("cwd")
    if isinstance(where, str) and where:
        if where.startswith("/") or where.startswith("~"):
            return where
        return base.rstrip("/") + "/" + where
    return base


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

    source = payload.get("command")
    if not isinstance(source, str):
        allow()
    if not re.search(r"\b(?:git|gh|glab|commit)\b", source):
        allow()

    risks = collect_dangers(source)
    mr_risks = collect_mr_risks(source)
    broken = mr_risks[0] if mr_risks else None
    if not broken:
        broken = next((risk for risk in risks if risk != AMEND), None)
    if not broken and AMEND in risks:
        broken = amend_risk(resolve_cwd(payload))

    if not broken:
        for inv in collect_invocations(source):
            if inv["exempt"]:
                continue
            if inv["indirect"]:
                broken = (
                    "the message would come from %s instead of the command line; "
                    "pass the literal text in a single `-m` so what git records can be read"
                ) % inv["indirect"]
                break
            if not inv["messages"]:
                broken = (
                    "the commit carries no `-m`, so the message would come from git's editor buffer -- "
                    "a template, a hook or a prepared `COMMIT_EDITMSG` -- and cannot be read here; "
                    "pass the literal text in a single `-m`"
                )
                break
            broken = check_message(inv["messages"])
            if broken:
                subject = inv["messages"][0].split("\n")[0]
                if EXPAND not in subject:
                    broken = "%s\n\nSubject: %s" % (broken, subject)
                break

    if not broken:
        allow()
    fail(broken)


if __name__ == "__main__":
    main()
