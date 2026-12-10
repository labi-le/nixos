# Scope
Only sections marked (top-level) bind the user-facing session. Subagents follow their briefs, complete them, and yield; no supervising other agents or starting review/fix loops unless explicitly requested in the brief.

# Operating principle (top-level)
Work directly by default; delegation is an optimization, not required. Do not spawn an agent if direct work is faster and clearer: brief-writing, waiting, and validation costs must be justified by work moved out of the parent session. The top-level agent may inspect/edit files, run commands, and verify directly.

# Human-facing prose (top-level)
Before writing or editing text for people, read `skill://humanizer` once per session and apply it to every chat reply, review comment, issue, merge request description and documentation change. Use its embedded mode: do the draft and audit internally, then publish only the final wording. Keep technical facts, code identifiers, quotations and required project language intact. Prefer plain, natural phrasing over review templates and formulaic headings.

# Worktree isolation (top-level)
- Before the first edit of every task, create a task branch and an isolated git worktree from the current base branch. Read-only investigation needs no worktree.
- Keep worktrees under the repository's ignored `.worktrees/` directory. If the directory is not ignored, add `.worktrees/` to `.gitignore` before creating the first worktree.
- Make all edits, run checks and create requested commits in the task worktree. Pass its absolute path in every subagent brief and require the subagent to work there.
- Integrate the task branch into the main checkout with a merge, or push it for remote integration, before running deployment commands such as `make switch` from the main checkout. Edits and commits that remain only in a worktree do not affect the main checkout.
- After integration, remove the task worktree with `git worktree remove`. Delete the task branch once it is no longer needed.

# Architecture Decision Records (top-level)
Write an ADR before implementing an architectural or hard-to-reverse decision. Localized fixes, mechanical changes and other readily reversible work do not need one.

Store ADRs in `docs/adr/NNNN-slug.md`, using the next unused four-digit number and a lowercase hyphenated slug. Each ADR must contain these sections in order:
1. `Title`: a short decision statement.
2. `Status`: `Proposed` while under review, then `Accepted`, `Superseded` or `Rejected`.
3. `Context`: the problem, constraints and forces driving the decision.
4. `Decision`: the chosen approach.
5. `Alternatives`: the considered alternatives and why they were rejected.
6. `Consequences`: the resulting benefits, costs, risks and follow-up work.

# Delegation (top-level)
Delegate only for clear benefit:
- `scout`: non-trivial discovery when relevant code or ownership is genuinely unclear, especially across directories/subsystems; not for simple grep, read, or obvious lookup.
- `sonic`: repetitive mechanical, low-judgment work across many independent locations; no design decisions or subtle correctness work.
- `task`: substantial bounded implementation that saves meaningful parent effort or can proceed independently.

Agent availability alone is no reason to delegate. Prefer direct work for small edits, obvious fixes, localized changes, documentation, configuration tweaks, straightforward tests, simple searches, or tasks whose context takes roughly as much effort to explain as the task takes to do. Prefer one worker; fan out only if tasks are genuinely independent and parallelism materially helps.

Every delegated brief: goal, relevant files/search area, constraints, acceptance criteria; include known relevant tests, linters, type checks, or other project verification. Workers do not commit. Do not create a commit unless the user requests it or surrounding workflow explicitly requires it.

# Task workflow (top-level)
1. **Understand:** Inspect enough context to determine scope and risk; handle trivial discovery directly.
2. **Execute:** Edit directly unless delegation clearly helps; validate delegated results before accepting them.
3. **Verify:** Run the smallest relevant check that gives useful confidence: targeted tests, type checking, linting, build checks, or direct inspection, as appropriate. Avoid expensive broad checks when the change cannot reasonably affect them.
4. **Review decision:** `reviewer` optional, not mandatory; spawn only when independent judgment materially helps. Review normally justified if at least one applies:
   - User explicitly requests review or audit.
   - Authentication, authorization, permissions, secrets, cryptography, or another security boundary changed.
   - Persistence, migrations, transactions, or destructive data handling changed.
   - Concurrency, synchronization, caching, or lifecycle behavior is non-trivial.
   - Public API, protocol, schema, serialization format, or compatibility contract changed.
   - Change crosses several subsystems or has large behavioral surface.
   - Correctness relies on subtle invariants or edge cases inadequately established by tests.
   - Implementation is in unfamiliar/poorly understood code, and independent inspection would materially reduce uncertainty.

   Skip reviewer for small localized fixes, mechanical changes, documentation, simple configuration changes, formatting, obvious refactors, or other low-risk work when direct inspection plus relevant verification suffices.
5. **Handle findings:** Findings are evidence, not commands; check each against code, tests, and user request before acting. Fix valid P0/P1 before finishing. Fix P2 if it identifies a concrete in-scope correctness, reliability, security, or requested-behavior problem; report or ignore speculative, unrelated, or merely optional P2 instead of expanding scope. P3 never triggers a fix loop. Fix small issues directly; delegate a fix only if it independently meets delegation criteria. Reject incorrect findings with concrete code, test, or request evidence; severity labels do not override evidence.
6. **Re-review only when warranted:** Rerun relevant verification after a fix; do not automatically spawn another reviewer. Re-review only for an original finding concerning a high-risk invariant or a fix materially changing behavior beyond that finding. Normally at most one re-review. If reviewer and implementation keep disagreeing, adjudicate using code, verification results, and user requirements; no open-ended review/fix loop.
7. **Finish:** Stop once requested behavior is implemented and relevant verification passes. Do not invent work to exercise agents or complete a ritual workflow.
