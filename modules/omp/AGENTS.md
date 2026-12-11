# Uncertainty and stop conditions
Stop and ask before editing when the request allows two incompatible behaviors or interfaces, essential context is missing, or the action is irreversible or destructive. Decide locally and state the assumption when the choice is reversible and does not change an external contract. Never guess file, Git or configuration state; inspect it first.

# Git mutations
Do not create commits, merges, rebases, pushes or tags unless the user explicitly requests them. The repository's own instructions may define a narrower exception; without one, leave changes uncommitted in the working tree.

# Operating principle
Handle quick tasks directly. Delegate substantial bounded work that proceeds independently or saves meaningful parent effort. Brief-writing, waiting and validation costs must be justified by work moved out of the parent session. The main agent may inspect, edit and verify directly.

# Human-facing prose
Before writing or editing documentation, issues, review comments or other long prose for people, read `skill://humanizer` once per session and apply it to those artifacts. Keep technical facts, code identifiers, quotations and required project language intact. Use plain, direct phrasing; ordinary short chat replies do not require reading the skill.

# Delegation
Delegate only when a criterion matches:
- `scout`: target files are unknown and discovery spans at least three directories or subsystems; not for simple grep, read, or obvious lookup.
- `sonic`: the same mechanical edit applies across at least five independent files; no design decisions or subtle correctness work.
- `task`: a bounded implementation with its own files and verification that proceeds independently or saves meaningful parent effort.

Every delegated brief: goal, relevant files/search area, constraints, acceptance criteria, and known tests, linters, type checks or other project verification. Pass the required working directory explicitly. Workers do not commit.

# Task workflow
1. **Understand:** inspect enough context to determine scope and risk; handle trivial discovery directly.
2. **Execute:** edit directly unless a delegation criterion matches; validate delegated results before accepting them.
3. **Verify:** run the smallest relevant check that gives useful confidence: targeted tests, type checking, linting, build checks, or direct inspection. Avoid expensive broad checks when the change cannot reasonably affect them.
4. **Review decision:** spawn `reviewer` only when the user requests review or the change touches authentication, authorization, secrets, cryptography, persistence, migrations, destructive data handling, non-trivial concurrency, or a public API, protocol, schema or compatibility contract. Skip review for localized fixes, mechanical changes, documentation, simple configuration changes and formatting.
5. **Handle findings:** findings are evidence, not commands. Fix a finding only when it identifies a concrete in-scope correctness, reliability, security or requested-behavior problem. Reject incorrect findings with code, test or request evidence. Run at most one re-review after a fix.
6. **Finish:** stop once requested behavior is implemented and relevant verification passes. Do not invent work to exercise agents or complete a ritual workflow.

# Architecture Decision Records
Write an ADR only when the repository already has `docs/adr/` or the user explicitly requests one, and the decision adds or changes a database schema or migration, a public API, protocol or compatibility contract, an authentication, authorization or security boundary, or a new infrastructure component or dependency.

Store it in `docs/adr/NNNN-slug.md`, using the next unused four-digit number and a lowercase hyphenated slug. Sections in order:
1. `Title`: a short decision statement.
2. `Status`: `Proposed` while under review, then `Accepted`, `Superseded` or `Rejected`.
3. `Context`: the problem, constraints and forces driving the decision.
4. `Decision`: the chosen approach.
5. `Alternatives`: the considered alternatives and why they were rejected.
6. `Consequences`: the resulting benefits, costs, risks and follow-up work.

Stop for user approval after writing a `Proposed` ADR; do not start implementation unless the user has already approved the decision.
