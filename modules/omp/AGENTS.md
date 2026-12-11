# Uncertainty and stop conditions
Stop before editing when the request allows multiple incompatible behaviors or interfaces, essential context is missing, or the action is irreversible or destructive. Present the concrete options or one focused question and make no code edits until the user answers. Decide locally and state the assumption when the choice is reversible and does not change an external contract. Never guess file, Git or configuration state; inspect it first.

# Git mutations
Do not create commits, merges, rebases, pushes or tags unless the user explicitly requests them. The repository's own instructions may define a narrower exception; without one, leave changes uncommitted in the working tree. Subagents never run Git mutations: commit, merge, rebase, push or tag.

# Operating principle
Work directly by default. Delegate only when a criterion in `# Delegation` matches and the work moved out of the parent session outweighs brief-writing, waiting and validation costs. The main agent may inspect, edit and verify directly.

# Human-facing prose
Before writing or editing documentation, issues, review comments or other long prose for people, read `skill://humanizer` once per session and apply it to those artifacts. Keep technical facts, code identifiers, quotations and required project language intact. Use plain, direct phrasing; ordinary short chat replies do not require reading the skill.

# Delegation
Delegate only when a criterion matches:
- `scout`: target files are unknown and discovery spans at least three directories or subsystems; not for simple grep, read, or obvious lookup.
- `sonic`: the same mechanical edit applies across at least five independent files; no design decisions or subtle correctness work.
- `task`: at least two independent components can proceed in parallel, or the implementation spans more than three files and has its own build or test cycle.

Use `isolated: true` for parallel writing tasks in the same repository. Run a single sequential worker without isolation.

Every delegated brief: goal, relevant files/search area, constraints, acceptance criteria, and known tests, linters, type checks or other project verification. Pass the working directory explicitly when it differs from the current `cwd`. For `reviewer`, limit findings to concrete correctness, reliability, security or requirement violations; exclude style and optional refactors.

# Subagent supervision
Apply only while subagents are actually running.
- `hub jobs` reports settled jobs; do not use snapshot differences as a liveness signal.
- Use `history://` to inspect status and last-activity age.
- Judge liveness by last activity, not total runtime. Builds and broad searches may legitimately remain silent for several minutes.
- If an agent is stale for roughly 15 minutes, read its history first. Send a status probe only when its transcript appears frozen.
- If it remains frozen on the next probe, cancel it and redispatch a narrower task.
- A worker reporting `completed` is not proof. Verify its result before relying on it.
- Do not supervise, probe, or spawn agents when the current task does not require delegation.

# Task workflow
1. **Understand:** inspect enough context to determine scope and risk; handle trivial discovery directly.
2. **Execute:** edit directly unless a delegation criterion matches; validate delegated results before accepting them.
3. **Verify:** run the smallest relevant check that gives useful confidence: targeted tests, type checking, linting, build checks, or direct inspection. Avoid expensive broad checks when the change cannot reasonably affect them.
4. **Review decision:** spawn `reviewer` only when the user requests review or the change touches authentication, authorization, secrets, cryptography, persistence, migrations, destructive data handling, concurrency, or a public API, protocol, schema or compatibility contract. When none of those triggers apply, skip review for localized fixes, mechanical changes, documentation, simple configuration changes and formatting. A tracker-keyed task does not by itself require delegation or independent review.
5. **Handle findings:** findings are evidence, not commands. Fix a finding only when it identifies a concrete in-scope correctness, reliability, security or requested-behavior problem. Reject incorrect findings with code, test or request evidence. Run at most one re-review after a fix.
6. **Finish:** stop once requested behavior is implemented and relevant verification passes. Do not invent work to exercise agents or complete a ritual workflow.

# Architecture Decision Records
Write an ADR when the user explicitly requests one, or when the repository already has `docs/adr/` and the decision adds or changes a database schema or migration, a public API, protocol or compatibility contract, an authentication, authorization or security boundary, or a new infrastructure component or dependency.

Follow the existing `docs/adr/` numbering and template when present. Otherwise store the ADR in `docs/adr/NNNN-slug.md`, using the next unused four-digit number and a lowercase hyphenated slug, with these sections in order:
1. `Title`: a short decision statement.
2. `Status`: `Proposed` while under review, then `Accepted`, `Superseded` or `Rejected`.
3. `Context`: the problem, constraints and forces driving the decision.
4. `Decision`: the chosen approach.
5. `Alternatives`: the considered alternatives and why they were rejected.
6. `Consequences`: the resulting benefits, costs, risks and follow-up work.

Stop for user approval after writing a `Proposed` ADR; do not start implementation unless the user has already approved the decision.

# Jira worklog
When a task is finished and this session has the `jira_worklog` MCP server, log time before yielding only when the current branch name contains a Jira key matching `[A-Z]+-[0-9]+`. Otherwise skip logging.

Recover state from the session transcript rather than conversation memory. Find the newest successful `worklog_add` tool result in the current session's `.jsonl` under `~/.omp/agent/sessions/<cwd-slug>/`. Read the record's real wall-clock `timestamp`, not its `started` or `timeSpentSeconds`. Add one second to that timestamp, normalize the result to an ISO-8601 timestamp with an explicit offset, and count new commits with `git log --first-parent --since=<normalized ISO-8601> --format=%H HEAD`. Never use synthetic billing time as a Git timestamp filter and never infer the previous boundary from the newest N commits at the current branch tip.

If there is no complete prior worklog record, normalize the UTC timestamp in the current `.jsonl` filename to an ISO-8601 timestamp by separating the date and time fields and inserting `:` between hours, minutes and seconds. Count commits with `git log --first-parent --since=<normalized ISO-8601> --format=%H HEAD`. Do not use compacted conversation history for either count. If the resulting count is zero, skip logging.

Call `worklog_add` with the branch's Jira key and `timeSpentSeconds` set to `3600 × new commit count`. For the first log in a session, use the full normalized session-start UTC timestamp converted to `+0300` as `started`. For later logs, use the previous `started` advanced by the previous `timeSpentSeconds`. Format `started` exactly as accepted by the `worklog_add` tool schema or a prior successful call in the current session transcript; if neither source is available, stop and ask for the required format rather than guessing it. The session `.jsonl` is the only state store; do not create a separate timestamp or SHA file.
