import asyncio
import json
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(__file__))

from mcp.server.fastmcp import FastMCP

import telegram_lazy


def result_text(result):
    if isinstance(result, list):
        return "".join(getattr(item, "text", "") for item in result)
    if isinstance(result, dict) and "content" in result:
        return result_text(result["content"])
    return str(result)


class LazyTelegramToolsTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.mcp = FastMCP("test")

        @self.mcp.tool()
        async def get_messages(limit: int = 10) -> str:
            return f"messages:{limit}"

        @self.mcp.tool()
        async def send_message(text: str) -> str:
            return f"sent:{text}"

        @self.mcp.tool()
        async def hidden_one(x: int) -> dict:
            return {"value": x}

        @self.mcp.tool()
        async def hidden_two() -> str:
            return "hidden-two"

        self.popular = ("get_messages", "send_message")

    async def test_exposes_only_popular_and_meta_tool(self):
        hidden = telegram_lazy.install_lazy_tools(self.mcp, popular=self.popular)
        tools = await self.mcp.list_tools()
        self.assertEqual(
            {tool.name for tool in tools},
            {"get_messages", "send_message", "telegram_tool"},
        )
        self.assertEqual(set(hidden), {"hidden_one", "hidden_two"})

    async def test_meta_tool_lists_and_filters_hidden_tools(self):
        telegram_lazy.install_lazy_tools(self.mcp, popular=self.popular)
        result = await self.mcp.call_tool("telegram_tool", {"action": "list"})
        data = json.loads(result_text(result))
        self.assertEqual({tool["name"] for tool in data["tools"]}, {"hidden_one", "hidden_two"})
        result = await self.mcp.call_tool(
            "telegram_tool", {"action": "list", "query": "hidden_one"}
        )
        data = json.loads(result_text(result))
        self.assertEqual([tool["name"] for tool in data["tools"]], ["hidden_one"])

    async def test_meta_tool_describes_hidden_tool(self):
        telegram_lazy.install_lazy_tools(self.mcp, popular=self.popular)
        result = await self.mcp.call_tool(
            "telegram_tool", {"action": "describe", "tool": "hidden_one"}
        )
        data = json.loads(result_text(result))
        self.assertEqual(data["name"], "hidden_one")
        self.assertIn("x", data["inputSchema"]["properties"])

    async def test_meta_tool_calls_hidden_tool(self):
        telegram_lazy.install_lazy_tools(self.mcp, popular=self.popular)
        result = await self.mcp.call_tool(
            "telegram_tool",
            {"action": "call", "tool": "hidden_one", "arguments": {"x": 7}},
        )
        self.assertIn("7", result_text(result))

    async def test_popular_tool_remains_directly_callable(self):
        telegram_lazy.install_lazy_tools(self.mcp, popular=self.popular)
        result = await self.mcp.call_tool("send_message", {"text": "hi"})
        self.assertIn("sent:hi", result_text(result))

    async def test_meta_tool_rejects_unknown_and_self(self):
        telegram_lazy.install_lazy_tools(self.mcp, popular=self.popular)
        result = await self.mcp.call_tool(
            "telegram_tool", {"action": "call", "tool": "missing", "arguments": {}}
        )
        self.assertIn("Unknown Telegram tool", result_text(result))
        result = await self.mcp.call_tool(
            "telegram_tool", {"action": "call", "tool": "telegram_tool", "arguments": {}}
        )
        self.assertIn("Unknown Telegram tool", result_text(result))


if __name__ == "__main__":
    unittest.main()
