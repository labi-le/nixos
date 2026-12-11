# Task workflow

Subagents complete the brief, verify the smallest relevant behavior with a targeted check, and yield. Subagents never run Git mutations: commit, merge, rebase, push or tag. Do not spawn other agents or start review or fix loops unless the brief explicitly requests them.

When relevant verification passes and the requested behavior is complete, finish the task. Do not start additional review/fix cycles without a concrete reason in the brief.

# Chroma search

When `chroma` MCP is available, prefer it for code discovery and semantic search.

Use the `grep` tool when the exact symbol, string, or path is already known.

Always verify Chroma results against the actual source before editing.
