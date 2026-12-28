#!/usr/bin/env python3
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

JCODE = pathlib.Path(__file__).resolve().parent
COMMENT_GATE = JCODE / "comment-gate.py"
COMMIT_GATE = JCODE / "commit-gate.py"
FILE_EDIT_GATE = JCODE / "file-edit-gate.py"
UPSTREAM = JCODE / "git_upstream_gate.py"
REGISTER = JCODE / "repo-register.sh"

COMMIT_CASES = [
    ('git commit -qm "test: seed"', 0),
    ('git commit -m "test: seed"', 0),
    ('git commit -m "wip"', 2),
    ('git commit -m "fixed stuff"', 2),
    ('git commit -qam "jcode: fix thing"', 0),
    ('git commit --message="jcode: fix thing"', 0),
    ('git commit -mjcode:fix', 2),
    ('git commit -m "a: b" -m "c"', 2),
    ('git commit -m "a(x): b"', 2),
    ('git commit -m "jcode: trailing."', 2),
    ('git commit -m "jcode: body\n\nmore"', 2),
    ('git commit --amend --no-edit', 2),
    ('git commit --dry-run', 0),
    ('git commit -F msg.txt', 2),
    ('git commit -m "$(cat msg.txt)"', 2),
    ('git commit -m "jcode: ok" && git status', 0),
    ('echo git commit -m "not really"', 0),
    ('echo git commit -m "wip"', 0),
    ('sudo git commit -m "wip"', 2),
    ('sudo git commit -m "jcode: ok"', 0),
    ("""bash -c 'git commit -m "jcode: ok"'""", 0),
    ('git commit -m "omp: fix gate"', 0),
    ('git commit -m "one two three: x"', 0),
    ('git commit -m "one two three four: x"', 2),
    ('git commit -m "merge branch topic"', 0),
    ("""git commit -m 'Revert "topic"'""", 0),
    ('git commit -m "fixup! topic"', 0),
    ('git commit -m "squash! topic"', 0),
    ('git commit -m "amend! topic"', 0),
    ('git commit --fixup HEAD', 0),
    ('git commit --fixup=HEAD', 0),
    ('git commit --squash HEAD', 0),
    ('git commit --squash=HEAD', 0),
    ('git commit -C HEAD', 0),
    ('git commit --reedit-message HEAD', 0),
    ('git commit --reuse-message HEAD', 0),
    ('git commit --amend -m "repo: ok"', 2),
    ('git commit', 2),
    ('git commit --message', 2),
    ('git commit -m ""', 2),
    ('git commit -m "omp: ok" -m "trailer"', 2),
    ("""git commit -m 'omp: $HOME costs $5'""", 0),
    ('git commit -m "omp: $HOME costs $5"', 2),
    ("""git commit -m 'omp: `echo x` now'""", 0),
    ('git commit -m "omp: `echo x` now"', 2),
    ('git commit -m omp:$HOME', 2),
    ("git commit -m 'omp: " + "x" * 65 + "'", 0),
    ("git commit -m 'omp: " + "x" * 66 + "'", 2),
    ('git commit -m "omp: done."', 2),
    ('git commit -m "fix(scope): thing"', 2),
    ('git commit -m "omp: ok \U0001f916"', 2),
    ('GIT_EDITOR=vim git commit -m "omp: ok"', 2),
    ('EDITOR=true git commit -m "omp: ok"', 2),
    ('git -c core.editor=vim commit -m "omp: ok"', 2),
    ('git -c commit.template=tmpl commit -m "omp: ok"', 2),
    ('git commit --edit -m "omp: ok"', 2),
    ('git commit -e -m "omp: ok"', 2),
    ('git commit -m "omp: ok" --file msg', 2),
    ('git commit -m "omp: ok" && git commit -m "wip"', 2),
    ('git commit -m "wip" && git commit -m "omp: ok"', 2),
    ('git commit -m "omp: ok" && git commit -m "omp: ok"', 0),
    ('time git commit -m "wip"', 2),
    ("""ssh host 'git commit -m "wip"'""", 2),
    ('docker exec ctr git commit -m "wip"', 2),
    ('git add -A', 2),
    ('git add --all', 2),
    ('git add -u', 2),
    ('git add --update', 2),
    ('git add .', 2),
    ('git add :/', 2),
    ('git add *', 2),
    ('git add file.txt', 0),
    ('git add -N .', 0),
    ('git reset --hard', 2),
    ('git reset --hard HEAD~1', 2),
    ('git reset --soft HEAD~1', 0),
    ('git push -f', 2),
    ('git push --force', 2),
    ('git push --force=yes', 2),
    ('git push --force-with-lease', 0),
    ('git -C . commit --amend -m "repo: ok"', 2),
    ('cd . && git commit --amend -m "repo: ok"', 2),
    ("""ssh host 'git commit --amend'""", 2),
    ("""docker exec ctr sh -c 'git commit --amend'""", 2),
]

MR_CASES = [
    ("git push -u origin KID-4637 -o merge_request.create -o merge_request.title=Short -o 'merge_request.description=Long prose'", 0),
    ("git push -u origin KID-4637 -o merge_request.create -o merge_request.title=Short -o merge_request.description=", 0),
    ("git push -o merge_request.create -o merge_request.title=Short", 0),
    ("git push -o merge_request.create -o merge_request.description=", 2),
    ("git push -u origin feature/topic", 0),
    ('git push origin "$BRANCH"', 0),
    ("git push --push-option merge_request.description=prose", 0),
    (f"git push --push-option=merge_request.title={'x' * 71}", 2),
    (f"git push -omerge_request.title={'x' * 71}", 2),
    (f"git push -o=merge_request.title={'x' * 71}", 2),
    ("git push -o merge_request.description=prose -o merge_request.description=", 0),
    ("git push -o 'merge_request.description= '", 0),
    (f"git push -o merge_request.title={'😀' * 70}", 0),
    ("git -c push.pushOption=merge_request.description=prose push", 0),
    (f"git -c push.pushOption=merge_request.title={'x' * 71} push", 2),
    (f"git -cpush.pushOption=merge_request.title={'x' * 71} push", 2),
    ("git -c push.pushOption=merge_request.create -c push.pushOption=merge_request.title=Short push", 0),
    ("git config --add push.pushOption merge_request.description=prose", 0),
    ("git config --add push.pushOption merge_request.description=", 0),
    (f"git push -o merge_request.title={'😀' * 71}", 2),
    ('git push -o "merge_request.description=$DESC"', 0),
    ('git push -o "merge_request.title=$TITLE"', 2),
    ("git push -o '$MR_OPTION'", 2),
    ("gh pr create --title Short --body ''", 0),
    ("gh pr new -t Short -b ''", 0),
    ("glab mr create -t Short -d ''", 0),
    ("glab mr new --title Short --description ''", 0),
    ("gh pr create --body ''", 2),
    ("gh pr create --title Short", 0),
    ("glab mr create --title Short", 0),
    ("glab mr create --description ''", 2),
    ("gh pr create --title Short --body prose", 0),
    ("glab mr create --title Short --description prose", 0),
    ("gh pr create -t '' -b ''", 2),
    ("gh pr create -t 'First\nSecond' -b ''", 2),
    ("gh pr create -t 'First\rSecond' -b ''", 2),
    ("gh pr create -t $'First\\nSecond' -b ''", 2),
    ('gh pr create -t "$TITLE" -b ""', 2),
    ('gh pr create -t "$1" -b ""', 2),
    ('gh pr create -t "$(cat title.txt)" -b ""', 2),
    ('gh pr create -t "`cat title.txt`" -b ""', 2),
    ("gh pr create -t '$TITLE costs $5' -b ''", 0),
    ("gh pr create --fill -t Short -b ''", 2),
    ("gh pr create -f -t Short -b ''", 2),
    ("glab mr create -f -t Short -d ''", 2),
    ("gh pr create -e -t Short -b ''", 2),
    ("glab mr create -e -t Short -d ''", 2),
    ("glab mr create --fill-commit-body -t Short -d ''", 0),
    ("gh pr create -t Short -b '' --body-file body.txt", 0),
    ("gh pr create -t Short -F body.txt", 0),
    ("gh pr create -t Short -b -f", 0),
    ("gh pr create -t Short -bfoo", 0),
    ("gh pr create --title-file title.txt", 2),
    ("gh -R team/project pr create -t Short -b prose", 0),
    ("gh -R team/project pr create -t '' -b prose", 2),
    ("gh pr create -d -t Short -b ''", 0),
    ("glab --repo team/project mr update 1 -d prose", 0),
    ("glab --repo team/project mr update 1 -t ''", 2),
    ("gh pr create -t 'First\u2028Second' -b ''", 2),
    ("gh pr create -t Short -b '' --template template.md", 0),
    ("gh pr create -t Short -b '' --recover id", 2),
    ("glab mr create -t Short -d '' --attach file", 0),
    ("glab mr create -t Short -d '' --signoff", 0),
    ("gh pr edit 1 --add-label reviewed", 0),
    ("glab mr update 1 --label reviewed", 0),
    ("gh pr edit 1 --body prose", 0),
    ("glab mr update 1 --description=prose", 0),
    ("gh pr edit 1 --body ''", 0),
    ('gh pr create -t Short -b "" --head "$BRANCH"', 0),
    ("env GH_HOST=github.com gh pr create -t '' -b prose", 2),
    ("""bash -lc "gh pr create -t '' -b prose" """, 2),
    ("""command env bash -lc "glab mr create -t '' -d prose" """, 2),
    (f"""ssh host 'git push -o merge_request.title={"x" * 71}'""", 2),
    ("git push -o merge_request.title=Short", 0),
    (f"git push -o merge_request.title={'x' * 71} -o merge_request.title=Short", 2),
    ("git push --push-option merge_request.title=Short --push-option merge_request.description=prose", 0),
    ("git push --force-with-lease origin main", 0),
    (f"git push --force-with-lease=main -o merge_request.title={'x' * 71}", 2),
    ("git push -o merge_request.create -o merge_request.title=Short -o merge_request.description=prose --force-with-lease", 0),
    (f"git config --add push.pushOption merge_request.title={'x' * 71}", 2),
    ("gh pr create --title 'Fix this.' --body ''", 0),
    ("gh pr create -tShort -b=prose", 0),
    ("gh pr create -tfix", 0),
    ("gh pr edit 1 --body=", 0),
    ("gh pr edit 1 --body=prose", 0),
    ("gh pr edit 1 -b prose -b ''", 0),
    ("gh pr edit 1 --title Short", 0),
    ("gh pr edit 1 --body-file -", 0),
    ("gh pr create -t ' ' -b ''", 2),
    (f"gh pr create -t '{'😀' * 70}' -b ''", 0),
    (f"gh pr create -t '{'😀' * 71}' -b ''", 2),
    ("gh pr create -T template.md -t Short -b ''", 0),
    ("gh pr create --fill-verbose -t Short -b ''", 2),
    ("gh pr create --editor -t Short -b ''", 2),
    ("gh pr create --recover state -t Short -b ''", 2),
    ("glab mr create --fill -t Short -d ''", 2),
    ("glab mr create -t Short --description @body.txt", 0),
    ("glab mr create -t Short -d '' --description=prose", 0),
    ("gh pr edit 1 --add-label reviewed; gh pr edit 1 -t ''", 2),
]

PUSH_CASES = [
    ("git push", 2),
    ("git push -u origin feature/x", 0),
    ("git push origin HEAD", 2),
    ("git push --dry-run", 0),
    ("git push --force", 2),
    ("git push upstream main", 2),
    ("git push --force-with-lease origin main", 2),
    ("git push --force-with-lease=main origin main", 2),
    ("git status", 0),
    ("cd /nonexistent && git push", 0),
    ("git checkout -B feature/y origin/main && git push", 0),
    ('git commit -m "jcode: ok" && git push', 2),
    ("git push --force-with-lease origin feature/x", 0),
    ("git push origin feature/x", 0),
    ("sudo git push", 2),
    ("env FOO=1 git push", 2),
    ("git -C . push", 2),
    ("cd . && git push", 2),
    ("echo git push", 0),
]

FILE_EDIT_CASES = [
    ("python heredoc write", "python3 - <<'EOF'\np='src/lib.rs'\ns=open(p).read()\nopen(p,'w').write(s)\nEOF", 2),
    ("python heredoc compute", "python3 - <<'EOF'\nprint(sum(range(10)))\nEOF", 0),
    ("python compute one-liner", "python3 -c \"print(1)\"", 0),
    ("python read one-liner", "python3 -c \"print(open('x').read())\"", 0),
    ("python write leading space", "  python3 -c \"open('x','w')\"", 2),
    ("python write tab indent", "\tpython3 -c \"open('x','w')\"", 2),
    ("python write after cd", "cd crate && python3 -c \"open('x','w')\"", 2),
    ("python write flags", "python3 -u -c \"open('x','w')\"", 2),
    ("python write attached code", "python3 -c\"open('x','w')\"", 2),
    ("python write absolute path", "/usr/bin/python3 -c \"open('x','w')\"", 2),
    ("python write env wrapper", "env python3 -c \"open('x','w')\"", 2),
    ("python write command substitution", "echo $(python3 -c \"open('x','w')\")", 2),
    ("python write uv run", "uv run python -c \"open('x','w')\"", 2),
    ("python write value option", "python3 -W ignore -c \"open('x','w')\"", 2),
    ("python write pathlib", "python3 -c \"from pathlib import Path; Path('x').write_text('y')\"", 2),
    ("python write os remove", "python3 -c \"import os; os.remove('x')\"", 2),
    ("python write subprocess sed", "python3 -c \"import subprocess; subprocess.run(['sed','-i','s/a/b/','x'])\"", 2),
    ("python module", "python3 -m pytest -q", 0),
    ("python module with -c", "python3 -m pytest -c setup.cfg", 0),
    ("python script", "python3 scripts/check.py", 0),
    ("sed range read", "sed -n 50,60p maksut-macros/src/lib.rs", 2),
    ("sed leading space", "  sed -n 1,5p src/lib.rs", 2),
    ("sed absolute path", "/bin/sed -n 1,5p src/lib.rs", 2),
    ("sed range after chain", "true && sed -n '148,160p' maksut-macros/src/lib.rs", 2),
    ("sed logical or", "false || sed -n '1,5p' src/lib.rs", 2),
    ("sed range in pipe", "cat src/lib.rs | sed -n '1,5p'", 0),
    ("sed on cargo output", "cargo tree 2>&1 | sed -n '1,5p'", 0),
    ("sed on stderr pipe", "cargo tree 2>&1 |& sed -n '1,5p'", 0),
    ("sed substitution", "sed 's/a/b/' src/lib.rs", 0),
    ("sed in place", "sed -i 's/a/b/' src/lib.rs", 2),
    ("sed in place after quiet", "sed -n -i 's/a/b/p' src/lib.rs", 2),
    ("sed combined in place", "sed -in 's/a/b/' src/lib.rs", 2),
    ("quoted python text", "git log --grep 'python3 -c'", 0),
    ("quoted sed text", "git log --grep 'sed -n'", 0),
    ("quoted separator python", 'git log --grep "setup && python3 -c"', 0),
    ("quoted separator sed", 'git commit -m "x; sed -n y"', 0),
    ("bash rg", "rg open\\( src", 2),
    ("piped grep", "cargo tree 2>&1 | grep maksut", 0),
    ("grep", 'grep -n "rejects_self" maksut-macros/src/expand_test.rs', 2),
    ("grep context flags", 'grep -n "fn rejects_self" -A 6 maksut-macros/src/expand_test.rs', 2),
    ("ripgrep", "ripgrep foo src", 2),
    ("ag", "ag foo src", 2),
    ("ack", "ack foo src", 2),
    ("piped rg", "printf '%s\\n' x | rg foo", 0),
    ("quoted rg", "git log --grep 'rg open'", 0),
    ("dynamic sed path", "sed -n '1,5p' \"$FILE\"", 2),
    ("multi range sed", "sed -n '20,40p;225,240p' src/main.rs", 2),
]

COMMENT_CASES = [
    ("write", {"file_path": "src/a.rs", "content": "fn main() {}\n// TODO: fix"}, 2),
    ("write", {"file_path": "src/a.rs", "content": "fn main() {}"}, 0),
    ("write", {"file_path": "README.md", "content": "// TODO: fix"}, 0),
    ("write", {"file_path": "test.sh", "content": "case x in\n  a) echo 1;;\nesac\n"}, 0),
    ("write", {"file_path": "src/a.rs", "content": "// prose line one\n// prose line two"}, 0),
    ("edit", {"file_path": "src/a.py", "new_string": "# see /home/someone/x"}, 2),
    ("apply_patch", {"file_path": "src/a.rs", "patch_text": "@@ -1 +1 @@\n-// TODO: x\n+fn main() {}"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# WIP: later"}, 2),
    ("write", {"file_path": "src/a.py", "content": "# TBD"}, 2),
    ("write", {"file_path": "src/a.py", "content": "# FIXME"}, 2),
    ("write", {"file_path": "src/a.ts", "content": "/*\n * TODO: fix\n */"}, 2),
    ("write", {"file_path": "src/a.ts", "content": "/*\n * plain\n */"}, 0),
    ("write", {"file_path": "src/a.ts", "content": "const x = 1; # TODO"}, 0),
    ("write", {"file_path": "default.nix", "content": "a // b"}, 0),
    ("write", {"file_path": "default.nix", "content": "# TODO x"}, 2),
    ("write", {"file_path": "src/a.ts", "content": 'const url = "http://example.com; // TODO";'}, 0),
    ("write", {"file_path": "src/a.py", "content": "# x = y;"}, 2),
    ("write", {"file_path": "src/a.py", "content": "# return x;"}, 2),
    ("write", {"file_path": "src/a.ts", "content": "// console.log(x);"}, 2),
    ("write", {"file_path": "src/a.py", "content": "# prose line, no code."}, 0),
    ("write", {"file_path": "src/a.py", "content": "# mail admin@real-corp.com"}, 2),
    ("write", {"file_path": "src/a.py", "content": "# mail user@example.com"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# 192.0.2.5"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# 198.51.100.7"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# 203.0.113.9"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# 127.0.0.1"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# 0.0.0.0"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# 255.255.255.255"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# 10.0.0.5"}, 2),
    ("write", {"file_path": "src/a.py", "content": "# host db.internal"}, 2),
    ("write", {"file_path": "src/a.py", "content": "# host cache.prod"}, 2),
    ("write", {"file_path": "src/a.py", "content": "# host example.com"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# path /home/alice/x"}, 2),
    ("write", {"file_path": "src/a.py", "content": "# path /home/user/x"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# path /home/foo/x and /home/bar/y"}, 0),
    ("write", {"file_path": "src/a.py", "content": "# path /home/user/x and /home/alice/y"}, 2),
    ("write", {"file_path": "src/a.py", "content": 'token = "' + "ghp_" + "a" * 20 + '"'}, 2),
    ("write", {"file_path": "src/a.py", "content": 'token = "' + "sk-" + "b" * 20 + '"'}, 2),
    ("write", {"file_path": "src/a.py", "content": 'token = "' + "AKIA" + "A" * 16 + '"'}, 2),
    ("write", {"file_path": "src/a.py", "content": 'token = "github' + '_pat_' + 'a' * 20 + '"'}, 2),
    ("write", {"file_path": "src/a.py", "content": 'token = "xox' + 'b-123456"'}, 2),
    ("write", {"file_path": "src/a.py", "content": 'token = "eyJ' + 'hbGciOiJIUzI1NiJ9.sig"'}, 2),
    ("write", {"file_path": "src/a.py", "content": "# -----BEGIN " + "RSA PRIVATE KEY-----"}, 2),
    ("write", {"file_path": "docs/notes.md", "content": "// TODO /home/alice 10.0.0.1"}, 0),
    ("edit", {"file_path": "src/a.py", "edits": [{"new_string": "# TODO: x"}]}, 2),
    ("edit", {"file_path": "src/a.py", "edits": [{"new_string": "print(1)"}]}, 0),
    ("edit", {"file_path": "src/a.py", "edits": [{"file_path": "src/b.ts", "new_string": "// TODO: x"}]}, 2),
    ("edit", {"file_path": "src/a.py", "new_string": "print(1)", "edits": [{"new_string": "# TODO: x"}]}, 2),
    ("multiedit", {"file_path": "src/a.ts", "edits": [{"new_string": "// TODO: x"}]}, 2),
    ("multiedit", {"file_path": "src/a.ts", "edits": [{"new_string": "const x = 1;"}]}, 0),
    ("apply_patch", {"patch_text": "*** Begin Patch\n*** Add File: src/a.py\n+# TODO: fix\n+print(1)\n*** End Patch"}, 2),
    ("apply_patch", {"patch_text": "*** Begin Patch\n*** Add File: src/a.rs\n+fn main() {}\n*** End Patch"}, 0),
    ("apply_patch", {"patch_text": "*** Begin Patch\n*** Update File: src/a.rs\n@@\n-// TODO: removed\n+fn main() {}\n*** End Patch"}, 0),
    ("apply_patch", {"patch_text": "*** Begin Patch\n*** Update File: src/a.ts\n@@\n-fn main() {}\n+// TODO: added\n*** End Patch"}, 2),
    ("apply_patch", {"patch_text": "*** Begin Patch\n*** Update File: src/a.ts\n*** Move to: src/b.py\n@@\n-# TODO: old\n+# TODO: new\n*** End Patch"}, 2),
    ("apply_patch", {"patch_text": "*** Begin Patch\n*** Update File: src/a.py\n*** Move to: docs/notes.md\n@@\n-print(1)\n+// TODO: prose\n*** End Patch"}, 0),
    ("apply_patch", {"patch_text": "--- a/src/a.py\n+++ b/src/a.py\n@@ -1 +1,2 @@\n old\n+# TODO: x"}, 2),
    ("apply_patch", {"patch_text": "--- a/src/a.py\n+++ b/src/a.py\n@@ -1,2 +1,2 @@\n-# TODO: old\n+print(1)"}, 0),
    ("apply_patch", {"patch_text": "--- a/docs/notes.md\n+++ b/docs/notes.md\n@@ -1 +1 @@\n+// TODO: prose"}, 0),
    ("apply_patch", {"patch_text": "--- a/src/a.rs\n+++ b/src/a.rs\n@@\n+fn main() {}\n--- a/src/b.py\n+++ b/src/b.py\n@@\n+# TODO: x"}, 2),
    ("apply_patch", {"file_path": "src/a.py", "patch_text": "@@ -1 +1 @@\n-print(1)\n+# TODO: x"}, 2),
    ("patch", {"patch_text": "*** Begin Patch\n*** Update File: src/a.rs\n@@\n-// TODO\n+// TODO: new\n*** End Patch"}, 2),
    ("patch", {"patch_text": "*** Begin Patch\n*** Update File: src/a.rs\n@@\n-fn old() {}\n+fn new() {}\n*** End Patch"}, 0),
    ("patch", {"file_path": "src/a.py", "patch_text": "@@ -1 +1 @@\n-print(1)\n+# TODO: x"}, 2),
]

AMEND_CASES = [
    ("published branch", "repo", 'git commit --amend -m "repo: ok"', 2),
    ("merge commit", "merge", 'git commit --amend -m "repo: ok"', 2),
    ("unpublished head", "unpub", 'git commit --amend -m "repo: ok"', 0),
    ("outside repository", "plain", 'git commit --amend -m "repo: ok"', 2),
]

REGISTER_CASES = [
    ("git repo start", {"cwd": "repo", "mode": "start", "env": {}}, "register"),
    ("non-git start", {"cwd": "plain", "mode": "start", "env": {}}, None),
    ("disabled start", {"cwd": "repo", "mode": "start", "env": {"CODE_INDEXER_DISABLE": "1"}}, None),
    ("no-code-index start", {"cwd": "repo", "mode": "start", "env": {}, "marker": True}, None),
    ("stop", {"cwd": "repo", "mode": "stop", "env": {}}, "unregister"),
]

REASON_CASES = [
    (
        COMMIT_GATE,
        "bash",
        {"command": 'git commit -m "wip"', "cwd": "@repo@"},
        "repo",
        ["Blocked:", "Subject: wip", "Adjust the command and run it again. Commit convention: the commit-style skill."],
    ),
    (
        COMMIT_GATE,
        "bash",
        {"command": 'git commit --amend -m "repo: ok"', "cwd": "@repo@"},
        "repo",
        ["already published"],
    ),
    (
        COMMIT_GATE,
        "bash",
        {"command": """docker exec ctr sh -c 'git commit --amend'""", "cwd": "@repo@"},
        "repo",
        ["another host or container"],
    ),
    (
        COMMIT_GATE,
        "bash",
        {"command": 'git -C . commit --amend -m "repo: ok"', "cwd": "@repo@"},
        "repo",
        ["targets another worktree"],
    ),
    (
        COMMENT_GATE,
        "write",
        {"file_path": "src/a.py", "content": "# TODO: x"},
        None,
        ["Blocked:", "scaffolding marker", "Adjust the edit and run it again. Comment policy: the code-comments skill."],
    ),
    (
        FILE_EDIT_GATE,
        "bash",
        {"command": "python3 -c \"open('x','w').write('y')\""},
        None,
        [
            "Python may compute, but file changes go through the write tool (whole file) or edit (targeted change): this command would change a file via open() with a writing mode."
        ],
    ),
    (
        FILE_EDIT_GATE,
        "bash",
        {"command": "sed -n '343,345p' maksut-macros/src/lib.rs"},
        None,
        ['read {"path":"maksut-macros/src/lib.rs:343-345"}'],
    ),
    (
        FILE_EDIT_GATE,
        "bash",
        {"command": 'grep -n "rejects_self" maksut-macros/src/expand_test.rs'},
        None,
        ['agentgrep {"path":"maksut-macros/src/expand_test.rs","pattern":"rejects_self"}'],
    ),
]


def gate(script, tool, payload, cwd=None):
    env = dict(os.environ)
    env["JCODE_HOOK_TOOL_NAME"] = tool
    if cwd:
        env["JCODE_HOOK_CWD"] = str(cwd)
    else:
        env.pop("JCODE_HOOK_CWD", None)
    proc = subprocess.run(
        [sys.executable, str(script)],
        input=json.dumps(payload),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
    )
    first = (proc.stderr.strip().splitlines() or [""])[0]
    return proc.returncode, first


def gate_full(script, tool, payload):
    env = dict(os.environ)
    env["JCODE_HOOK_TOOL_NAME"] = tool
    env.pop("JCODE_HOOK_CWD", None)
    proc = subprocess.run(
        [sys.executable, str(script)],
        input=json.dumps(payload),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
    )
    return proc.returncode, proc.stderr


def git_cmd(repo, *args):
    subprocess.run(["git", "-C", str(repo), *args], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def init_repo(repo, with_remote=False):
    repo.mkdir(parents=True)
    git_cmd(repo, "init", "-q")
    git_cmd(repo, "config", "user.email", "user@example.com")
    git_cmd(repo, "config", "user.name", "test")
    (repo / "a.txt").write_text("x")
    git_cmd(repo, "add", "a.txt")
    git_cmd(repo, "commit", "-qm", "test: seed")
    git_cmd(repo, "branch", "-M", "main")
    if with_remote:
        git_cmd(repo, "remote", "add", "origin", "https://example.com/repo.git")
        head = subprocess.run(
            ["git", "-C", str(repo), "rev-parse", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        git_cmd(repo, "update-ref", "refs/remotes/origin/main", head)


def make_repo(root):
    repo = root / "repo"
    init_repo(repo, with_remote=True)
    git_cmd(repo, "checkout", "-qb", "feature/x")
    git_cmd(repo, "branch", "-u", "origin/main", "feature/x")
    return repo


def make_unpub_repo(root):
    repo = root / "unpub"
    init_repo(repo)
    return repo


def make_merge_repo(root):
    repo = root / "merge"
    init_repo(repo)
    git_cmd(repo, "checkout", "-qb", "side")
    (repo / "b.txt").write_text("side")
    git_cmd(repo, "add", "b.txt")
    git_cmd(repo, "commit", "-qm", "test: side")
    git_cmd(repo, "checkout", "-q", "main")
    (repo / "c.txt").write_text("main")
    git_cmd(repo, "add", "c.txt")
    git_cmd(repo, "commit", "-qm", "test: main")
    git_cmd(repo, "merge", "--no-ff", "-q", "side", "-m", "merge side")
    return repo


def check_report(failures, label, ok, detail):
    print(f"{'ok  ' if ok else 'FAIL'} {label} {detail}")
    return failures + (0 if ok else 1)


def main():
    fixture_root = os.environ.get("JCODE_GATE_MATRIX_DIR") or "/tmp"
    root = pathlib.Path(tempfile.mkdtemp(prefix="jcode-gate-matrix-", dir=fixture_root))
    failures = 0
    try:
        repo = make_repo(root)
        unpub = make_unpub_repo(root)
        merge = make_merge_repo(root)
        (root / "plain").mkdir()
        (root / "bin").mkdir()
        stub = root / "bin" / "index-repo"
        stub.write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{root}/calls.txt"\n')
        stub.chmod(0o755)

        print("== commit gate")
        for command, expected in COMMIT_CASES:
            code, message = gate(COMMIT_GATE, "bash", {"command": command, "cwd": str(repo)})
            failures = check_report(failures, f"exit={code} want={expected}", code == expected, command[:60])

        print("== commit amend checks")
        fixtures = {"repo": repo, "unpub": unpub, "merge": merge, "plain": root / "plain"}
        for label, fixture, command, expected in AMEND_CASES:
            code, message = gate(COMMIT_GATE, "bash", {"command": command, "cwd": str(fixtures[fixture])})
            failures = check_report(failures, label, code == expected, f"exit={code} want={expected} {command[:50]}")

        print("== MR text gate")
        for command, expected in MR_CASES:
            code, message = gate(COMMIT_GATE, "bash", {"command": command, "cwd": str(repo)})
            failures = check_report(failures, f"exit={code} want={expected}", code == expected, command[:80])

        print("== upstream gate")
        for command, expected in PUSH_CASES:
            code, message = gate(UPSTREAM, "bash", {"command": command}, cwd=repo)
            failures = check_report(failures, f"exit={code} want={expected}", code == expected, command[:60])

        print("== file edit gate")
        for label, command, expected in FILE_EDIT_CASES:
            code, message = gate(FILE_EDIT_GATE, "bash", {"command": command})
            failures = check_report(failures, f"{label} exit={code} want={expected}", code == expected, command[:60])

        print("== comment gate")
        for tool, payload, expected in COMMENT_CASES:
            code, message = gate(COMMENT_GATE, tool, payload)
            detail = f"{tool} {payload.get('file_path') or str(payload.get('patch_text', ''))[:40]}"
            failures = check_report(failures, f"exit={code} want={expected}", code == expected, detail)

        print("== gate reasons")
        for script, tool, payload, fixture, needles in REASON_CASES:
            if "@repo@" in payload.get("cwd", ""):
                payload = dict(payload, cwd=str(repo))
            code, stderr = gate_full(script, tool, payload)
            ok = code == 2 and all(needle in stderr for needle in needles)
            failures = check_report(failures, f"exit={code} want=2", ok, str(needles)[:80])

        print("== repo register hook")
        calls = root / "calls.txt"
        for label, case, expected_call in REGISTER_CASES:
            if case.get("marker"):
                (repo / ".no-code-index").write_text("")
            if calls.exists():
                calls.unlink()
            env = dict(os.environ)
            env["JCODE_HOOK_CWD"] = str(root / case["cwd"])
            env["REPO_REGISTER_INDEX_REPO"] = str(stub)
            for key, value in case["env"].items():
                env[key] = value
            proc = subprocess.run(["/bin/sh", str(REGISTER), case["mode"]], env=env, text=True, capture_output=True)
            if (repo / ".no-code-index").exists():
                (repo / ".no-code-index").unlink()
            recorded = calls.read_text().strip().splitlines() if calls.exists() else []
            ok = True
            detail = f"{label}: exit={proc.returncode} calls={recorded}"
            if recorded and expected_call not in recorded[0]:
                ok = False
            if not recorded and expected_call:
                ok = False
            failures = check_report(failures, label, ok, detail)

        print("failures:", failures)
        return 1 if failures else 0
    finally:
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
