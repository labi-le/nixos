---
name: commit-style
description: Commit messages and merge request text
---

The subject is `COMPONENT: SHORT DESCRIPTION`. The component is the module,
host or package the change belongs to (`omp:`, `pc:`, `nginx:`, `flake:`,
`server:`, `JIRA-1234:`), spanning at most three space-separated words. The
text after the colon is imperative. The median subject is under 30 characters;
treat 70 as the hard ceiling.

The message is that one line and nothing more. A newline inside `-m` is
refused, a second `-m` is refused, and a decision the diff cannot show belongs
in `docs/`, not in a body. The message is raw literal text: a value built from
`$VAR`, `$(…)` or backticks is refused, and so are `-F`, `--file`, `-t`,
`--template`, `-e`, `--edit`, editor overrides such as `GIT_EDITOR=` and
config overrides such as `-c core.editor=` or `-c commit.template=`. A commit
with no `-m` at all is refused too.

MR and PR titles must be nonempty, one line and at most 70 Unicode characters.
Creation requires a literal title: `--title 'short title'` for `gh` and
`glab`, or `-o 'merge_request.title=short title'` for `git push`. Never
generate the title from commit history, files, editors, recovery data or shell
expansions. Descriptions and metadata-only edits remain allowed.

Do not commit unless the user requests it or the surrounding workflow
explicitly requires it.
