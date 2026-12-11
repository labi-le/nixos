# Subagent rules

Applies to subagents only. Complete the brief, verify the smallest relevant behavior with a targeted check, and yield. Never run Git mutations: commit, merge, rebase, push or tag. Do not spawn other agents or start review or fix loops unless the brief explicitly requests them.

# Chroma search

When `chroma` MCP is available, prefer it for code discovery and semantic search.

Use the `grep` tool when the exact symbol, string, or path is already known.

Always verify Chroma results against the actual source before editing.
