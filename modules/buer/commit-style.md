---
description: Commit messages and pull request titles
condition: '\b(?:git\b[^\n]*\b(?:commit|merge|rebase|push)\b|gh\b[^\n]*\bpr\b)'
scope: tool
interruptMode: tool-only
---

Commits are one line: `COMPONENT: imperative description` — the component is
the module or package the change belongs to (`murmur:`, `tuic:`, `listener:`,
`process:`), at most three words before the colon. At most 70 characters, no
trailing period, no body, no trailers (`Fixes #N` belongs in the PR body, not
the commit), no `fix(scope):` or other conventional-commit prefix, and no
generated `Co-authored-by:` / `Generated with` lines or emoji.

Use one literal `-m 'COMPONENT: imperative description'`: no `-F`, no multiple
`-m` flags, no `$VAR`/`$(…)`/backtick expansion. Never merge `origin/main` into
the worktree branch; rebase onto `origin/<base>` instead, so the PR history has
no merge commits. Amend or `git rebase -i` to fix a rejected commit; the
`gh_push_branch` and `gh_open_pr` gates refuse commits that break these rules.

The PR title follows the same `COMPONENT: imperative description` form and
70-character ceiling. The PR body follows the repository's PR template and
carries `Fixes #N`.
