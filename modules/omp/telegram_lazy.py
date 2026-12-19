from __future__ import annotations

import json
from typing import Any, Literal, Optional

from mcp.server.fastmcp import Context
from mcp.types import ToolAnnotations

META_TOOL_NAME = "telegram_tool"

POPULAR_TOOLS = (
    "get_messages",
    "search_messages",
    "send_message",
    "send_file",
    "get_history",
    "get_message_context",
    "search_contacts",
    "get_chat",
    "list_chats",
    "send_voice",
    "search_global",
)


def _first_line(description: str) -> str:
    for line in description.splitlines():
        line = line.strip()
        if line:
            return line
    return ""


def _error(message: str) -> str:
    return json.dumps({"error": message}, ensure_ascii=False)


def install_lazy_tools(mcp: Any, popular: tuple[str, ...] = POPULAR_TOOLS) -> dict[str, Any]:
    manager = mcp._tool_manager
    tools = list(manager.list_tools())
    available = {tool.name for tool in tools}
    missing = [name for name in popular if name not in available]
    if missing:
        raise RuntimeError(f"Missing popular Telegram tools: {', '.join(missing)}")

    hidden: dict[str, Any] = {}
    for tool in tools:
        if tool.name not in popular:
            hidden[tool.name] = tool
            manager.remove_tool(tool.name)

    def resolve(name: Optional[str]) -> Any:
        if not name or name == META_TOOL_NAME:
            return None
        tool = hidden.get(name)
        if tool is not None:
            return tool
        return manager.get_tool(name)

    @mcp.tool(
        name=META_TOOL_NAME,
        title="Telegram Tool",
        description=(
            "Discover and call any Telegram MCP tool. Popular tools are exposed directly; "
            "use action=list to search the rest, action=describe for the schema, and "
            "action=call with tool and arguments to run it."
        ),
        annotations=ToolAnnotations(title="Telegram Tool", openWorldHint=True),
        structured_output=False,
    )
    async def telegram_tool(
        action: Literal["list", "describe", "call"],
        tool: Optional[str] = None,
        query: Optional[str] = None,
        arguments: Optional[dict[str, Any]] = None,
        ctx: Optional[Context] = None,
    ) -> Any:
        if action == "list":
            items = sorted(hidden.values(), key=lambda entry: entry.name)
            if query:
                needle = query.casefold()
                items = [
                    entry
                    for entry in items
                    if needle in entry.name.casefold()
                    or needle in (entry.description or "").casefold()
                ]
            return json.dumps(
                {
                    "tools": [
                        {
                            "name": entry.name,
                            "description": _first_line(entry.description or ""),
                        }
                        for entry in items
                    ],
                    "total": len(items),
                },
                ensure_ascii=False,
            )
        target = resolve(tool)
        if target is None:
            return _error(f"Unknown Telegram tool: {tool}")
        if action == "describe":
            return json.dumps(
                {
                    "name": target.name,
                    "description": target.description,
                    "inputSchema": target.parameters,
                },
                ensure_ascii=False,
            )
        return await target.run(
            arguments if isinstance(arguments, dict) else {},
            context=ctx,
            convert_result=False,
        )

    return hidden


def main() -> None:
    import telegram_mcp.runner as runner

    original_serve = runner._serve

    async def serve(transport: str) -> None:
        install_lazy_tools(runner.mcp)
        await original_serve(transport)

    runner._serve = serve
    runner.main()


if __name__ == "__main__":
    main()
