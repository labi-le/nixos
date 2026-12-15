# Jcode context

jcode loads two global instruction files: `~/AGENTS.md` and
`~/.jcode/prompt-overlay.md`. Both apply together; `~/AGENTS.md` governs
top-level scope, uncertainty, Git mutations, delegation, task workflow and
review. Local skills live under `~/.jcode/skills/<name>/SKILL.md` and are invoked
with the `skill_manage` tool (`action = "load"`, `name = "<name>"`) or the
`/<name>` slash command (for example `/commit-style`, `/code-comments`,
`/project-naming`, `/humanizer`).

Repositories are registered with the local code index automatically on
session start and turn start; `.no-code-index` or `CODE_INDEXER_DISABLE`
disables this. No manual registration is needed, and the indexer reaps the
entry after the registered jcode process exits.

# Subagent rules

Applies to subagents only. Complete the brief, verify the smallest relevant
behavior with a targeted check, and yield. Never run Git mutations: commit,
merge, rebase, push or tag. Do not spawn other agents or start review or fix
loops unless the brief explicitly requests them.

# Task workflow

Follow `~/AGENTS.md` for execution, delegation, verification, and review.

A tracker-keyed task does not by itself require delegation or independent
review. Do not create a reviewer merely because an issue key or tracker task
exists.

When relevant verification passes and the requested behavior is complete,
finish the task. Do not start additional review/fix cycles without a concrete
reason defined by `~/AGENTS.md`.

# Jira worklog

When a task is finished and this session has the `jira_worklog` MCP server,
log time before yielding only when the current branch name contains a Jira key
matching `[A-Z]+-[0-9]+`. Otherwise skip logging.

Recover state from the session transcript rather than conversation memory.
Find the newest successful `worklog_add` tool result in the current session's
transcript under `~/.jcode/sessions/`. Read the record's real wall-clock
`timestamp`, not its `started` or `timeSpentSeconds`. Add one second to that
timestamp, normalize the result to an ISO-8601 timestamp with an explicit
offset, and count new commits with
`git log --first-parent --since=<normalized ISO-8601> --format=%H HEAD`.
Never use synthetic billing time as a Git timestamp filter and never infer the
previous boundary from the newest N commits at the current branch tip.

If there is no complete prior worklog record, normalize the current session's
`created_at` timestamp to an ISO-8601 timestamp with an explicit offset. Count
commits with
`git log --first-parent --since=<normalized ISO-8601> --format=%H HEAD`. Do
not use compacted conversation history for either count. If the resulting
count is zero, skip logging.

Call `worklog_add` with the branch's Jira key and `timeSpentSeconds` set to
`3600 × new commit count`. For the first log in a session, use the full
normalized session-start UTC timestamp converted to `+0300` as `started`. For
later logs, use the previous `started` advanced by the previous
`timeSpentSeconds`. Format `started` exactly as accepted by the `worklog_add`
tool schema or a prior successful call in the current session transcript; if
neither source is available, stop and ask for the required format rather than
guessing it. The session transcript is the only state store; do not create a
separate timestamp or SHA file.
