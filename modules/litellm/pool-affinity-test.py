import base64
import importlib.util
import os
import sys
import types
import unittest
from unittest import mock


HERE = os.path.dirname(os.path.abspath(__file__))


class CustomLogger:
    pass


class FakeRouter:
    def __init__(self, deployments):
        self.deployments = deployments
        self.cooldown_ids = set()

    async def async_get_healthy_deployments(self, model, request_kwargs, *args, **kwargs):
        rk = request_kwargs or {}
        excluded = set(rk.pop("_excluded_deployment_ids", []) or [])
        return [
            deployment
            for deployment in self.deployments
            if deployment["model_info"]["id"] not in excluded
            and deployment["model_info"]["id"] not in self.cooldown_ids
        ]

    async def _async_get_available_deployment(self, model, request_kwargs, *args, **kwargs):
        healthy = await self.async_get_healthy_deployments(model, request_kwargs, *args, **kwargs)
        if not healthy:
            return None
        return healthy[0]


def _install_stub():
    litellm = types.ModuleType("litellm")
    integrations = types.ModuleType("litellm.integrations")
    custom_logger = types.ModuleType("litellm.integrations.custom_logger")
    custom_logger.CustomLogger = CustomLogger

    class LoggingCallbackManager:
        def __init__(self):
            self.callbacks = []

        def add_litellm_callback(self, callback):
            self.callbacks.append(callback)

    litellm.logging_callback_manager = LoggingCallbackManager()
    litellm.Router = FakeRouter
    litellm.integrations = integrations
    integrations.custom_logger = custom_logger
    sys.modules["litellm"] = litellm
    sys.modules["litellm.integrations"] = integrations
    sys.modules["litellm.integrations.custom_logger"] = custom_logger
    return litellm


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, filename))
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


LITELLM = _install_stub()
OPENCODE_SESSION = _load("opencode_session", "opencode-session.py")
POOL_AFFINITY = _load("pool_affinity", "pool-affinity.py")


def _pool_deployment(model_id, key="k1"):
    return {
        "model_name": "opencode-go-pool",
        "model_info": {"id": model_id},
        "litellm_params": {
            "model": "openai/glm",
            "api_key": key,
            "extra_headers": {"x-opencode-session": "pool"},
        },
    }


def _non_pool_deployment(model_id):
    return {
        "model_name": "other",
        "model_info": {"id": model_id},
        "litellm_params": {"model": "openai/x", "api_key": "k"},
    }


class SessionForwarderTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        OPENCODE_SESSION.counters.update({"client": 0, "derived": 0, "fallback": 0})
        self.hook = OPENCODE_SESSION.SessionForwarder()

    async def _pre(self, data, call_type, user_api_key_dict=None):
        return await self.hook.async_pre_call_hook(user_api_key_dict or {}, None, data, call_type)

    async def test_explicit_header_chat_completion(self):
        data = {"proxy_server_request": {"headers": {"X-OpenCode-Session": "  abc  "}}}
        result = await self._pre(data, "acompletion")
        self.assertEqual(result["extra_headers"]["x-opencode-session"], "abc")
        self.assertEqual(result["litellm_session_id"], "abc")
        self.assertEqual(OPENCODE_SESSION.counters["client"], 1)

    async def test_explicit_header_responses(self):
        data = {"proxy_server_request": {"headers": {"x-opencode-session": "resp-s"}}}
        result = await self._pre(data, "aresponses")
        self.assertEqual(result["extra_headers"]["x-opencode-session"], "resp-s")
        self.assertEqual(OPENCODE_SESSION.counters["client"], 1)

    async def test_management_call_ignored(self):
        data = {"proxy_server_request": {"headers": {"x-opencode-session": "abc"}}}
        result = await self._pre(data, "aget_responses")
        self.assertNotIn("extra_headers", result)
        self.assertNotIn("litellm_session_id", result)
        self.assertEqual(OPENCODE_SESSION.counters, {"client": 0, "derived": 0, "fallback": 0})

    async def test_proxy_session_id_forwarded_and_headers_preserved(self):
        data = {"litellm_session_id": "proxy-1", "extra_headers": {"X-Keep": "yes"}}
        result = await self._pre(data, "acompletion")
        self.assertEqual(result["extra_headers"]["x-opencode-session"], "proxy-1")
        self.assertEqual(result["extra_headers"]["X-Keep"], "yes")
        self.assertEqual(OPENCODE_SESSION.counters["client"], 1)

    async def test_generated_session_id_not_forwarded(self):
        data = {
            "litellm_session_id": "generated",
            "metadata": {"_litellm_session_id_generated": True},
            "messages": [],
        }
        result = await self._pre(data, "acompletion")
        self.assertNotIn("extra_headers", result)
        self.assertNotIn("session_id", result["metadata"])
        self.assertEqual(OPENCODE_SESSION.counters["fallback"], 1)

    async def test_derived_session_stable_across_turns(self):
        first = {
            "messages": [
                {"role": "system", "content": "you are helpful"},
                {"role": "user", "content": "hello"},
            ],
            "metadata": {"user_api_key_hash": "hash-a"},
        }
        second = {
            "messages": [
                {"role": "system", "content": "you are helpful"},
                {"role": "user", "content": "hello"},
                {"role": "assistant", "content": "hi"},
                {"role": "user", "content": "more"},
            ],
            "metadata": {"user_api_key_hash": "hash-a"},
        }
        r1 = await self._pre(first, "acompletion")
        r2 = await self._pre(second, "acompletion")
        sid1 = r1["litellm_session_id"]
        sid2 = r2["litellm_session_id"]
        self.assertRegex(sid1, r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
        self.assertEqual(sid1, sid2)
        self.assertEqual(r1["extra_headers"]["x-opencode-session"], sid1)
        self.assertEqual(r1["metadata"]["session_id"], sid1)
        self.assertEqual(OPENCODE_SESSION.counters["derived"], 2)

    async def test_derived_session_differs_by_api_key(self):
        def payload(hash_value):
            return {
                "messages": [
                    {"role": "developer", "content": "sys"},
                    {"role": "user", "content": [{"type": "text", "text": "hello"}]},
                ],
                "metadata": {"user_api_key_hash": hash_value},
            }

        r1 = await self._pre(payload("hash-a"), "acompletion")
        r2 = await self._pre(payload("hash-b"), "acompletion")
        self.assertNotEqual(r1["litellm_session_id"], r2["litellm_session_id"])

    async def test_derived_session_responses_input_and_instructions(self):
        data = {
            "instructions": "system prompt",
            "input": [{"role": "user", "content": "hello"}],
            "metadata": {"user_api_key_alias": "alias-a"},
        }
        result = await self._pre(data, "aresponses")
        self.assertEqual(OPENCODE_SESSION.counters["derived"], 1)
        self.assertIn("x-opencode-session", result["extra_headers"])

    async def test_generated_session_id_no_messages_falls_back(self):
        data = {
            "litellm_session_id": "generated",
            "metadata": {
                "litellm_session_id_generated": True,
                "session_id": "rand-uuid",
            },
            "messages": [],
        }
        result = await self._pre(data, "acompletion")
        self.assertNotIn("extra_headers", result)
        self.assertEqual(OPENCODE_SESSION.counters["fallback"], 1)

    async def test_generated_session_id_replaced_by_derived(self):
        first = {
            "litellm_session_id": "generated",
            "metadata": {
                "litellm_session_id_generated": True,
                "session_id": "rand-uuid",
                "user_api_key_hash": "hash-a",
            },
            "messages": [
                {"role": "system", "content": "you are helpful"},
                {"role": "user", "content": "hello"},
            ],
        }
        second = {
            "litellm_session_id": "generated",
            "metadata": {
                "litellm_session_id_generated": True,
                "session_id": "rand-uuid",
                "user_api_key_hash": "hash-a",
            },
            "messages": [
                {"role": "system", "content": "you are helpful"},
                {"role": "user", "content": "hello"},
                {"role": "assistant", "content": "hi"},
                {"role": "user", "content": "more"},
            ],
        }
        r1 = await self._pre(first, "acompletion")
        r2 = await self._pre(second, "acompletion")
        sid1 = r1["litellm_session_id"]
        self.assertRegex(sid1, r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
        self.assertNotEqual(sid1, "rand-uuid")
        self.assertEqual(sid1, r2["litellm_session_id"])
        self.assertEqual(r1["metadata"]["session_id"], sid1)
        self.assertNotIn("litellm_session_id_generated", r1["metadata"])
        self.assertEqual(OPENCODE_SESSION.counters["derived"], 2)

    async def test_anthropic_messages_header(self):
        data = {
            "proxy_server_request": {
                "headers": {"x-claude-code-session-id": "claude-s1"}
            },
            "system": "sys",
            "messages": [{"role": "user", "content": "hi"}],
        }
        result = await self._pre(data, "anthropic_messages")
        self.assertEqual(result["extra_headers"]["x-opencode-session"], "claude-s1")
        self.assertEqual(result["litellm_session_id"], "claude-s1")
        self.assertEqual(OPENCODE_SESSION.counters["client"], 1)

    async def test_anthropic_messages_system_blocks_derived(self):
        block_data = {
            "system": [
                {"type": "text", "text": "You are Claude."},
                {"type": "text", "text": "Be terse."},
            ],
            "messages": [{"role": "user", "content": "hello"}],
            "metadata": {"user_api_key_hash": "hash-a"},
        }
        str_data = {
            "system": "You are Claude.\nBe terse.",
            "messages": [{"role": "user", "content": "hello"}],
            "metadata": {"user_api_key_hash": "hash-a"},
        }
        other_data = {
            "system": "Different system.",
            "messages": [{"role": "user", "content": "hello"}],
            "metadata": {"user_api_key_hash": "hash-a"},
        }
        r1 = await self._pre(block_data, "anthropic_messages")
        r2 = await self._pre(str_data, "anthropic_messages")
        r3 = await self._pre(other_data, "anthropic_messages")
        self.assertRegex(
            r1["litellm_session_id"],
            r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$",
        )
        self.assertEqual(r1["litellm_session_id"], r2["litellm_session_id"])
        self.assertNotEqual(r1["litellm_session_id"], r3["litellm_session_id"])
        self.assertEqual(
            r1["extra_headers"]["x-opencode-session"], r1["litellm_session_id"]
        )
        self.assertEqual(OPENCODE_SESSION.counters["derived"], 3)

    async def test_previous_response_continuation_skips_derived_session(self):
        data = {
            "previous_response_id": "resp_abc",
            "input": [{"role": "user", "content": "delta"}],
            "metadata": {"user_api_key_hash": "hash-a"},
        }
        result = await self._pre(data, "aresponses")
        self.assertNotIn("extra_headers", result)
        self.assertNotIn("litellm_session_id", result)
        self.assertIsNone(OPENCODE_SESSION.derived_session(data, {}))
        self.assertEqual(OPENCODE_SESSION.counters["fallback"], 1)


class PoolAffinityTest(unittest.IsolatedAsyncioTestCase):
    @classmethod
    def setUpClass(cls):
        POOL_AFFINITY.install_pool_affinity()

    def setUp(self):
        POOL_AFFINITY.counters.update({"hit": 0, "miss": 0, "rebind": 0})
        POOL_AFFINITY._pins.clear()
        self.router = FakeRouter(
            [_pool_deployment("d1"), _pool_deployment("d2", "k2"), _pool_deployment("d3", "k3")]
        )

    def _rk(self, session="s1", **extra):
        rk = {
            "extra_headers": {"x-opencode-session": session},
            "metadata": {"user_api_key_hash": "caller-1"},
        }
        rk.update(extra)
        return rk

    async def _available(self, request_kwargs, model="opencode-go-pool"):
        return await self.router._async_get_available_deployment(model, request_kwargs)

    async def test_new_session_misses_then_pins(self):
        first = await self._available(self._rk())
        self.assertEqual(first["model_info"]["id"], "d1")
        self.assertEqual(POOL_AFFINITY.counters["miss"], 1)
        self.assertEqual(POOL_AFFINITY.counters["hit"], 0)
        second = await self._available(self._rk())
        self.assertEqual(second["model_info"]["id"], "d1")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 1)
        self.assertEqual(POOL_AFFINITY.counters["miss"], 1)

    async def test_failover_rebinds(self):
        first = await self._available(self._rk())
        self.assertEqual(first["model_info"]["id"], "d1")
        failing = self._rk()
        failing["_excluded_deployment_ids"] = ["d1"]
        second = await self._available(failing)
        self.assertEqual(second["model_info"]["id"], "d2")
        self.assertEqual(POOL_AFFINITY.counters["rebind"], 1)
        third = await self._available(self._rk())
        self.assertEqual(third["model_info"]["id"], "d2")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 1)

    async def test_ttl_expiry_remisses(self):
        clock = [1000.0]
        fake_time = types.SimpleNamespace(monotonic=lambda: clock[0])
        with mock.patch.object(POOL_AFFINITY, "time", fake_time):
            await self._available(self._rk())
            self.assertEqual(POOL_AFFINITY.counters["miss"], 1)
            await self._available(self._rk())
            self.assertEqual(POOL_AFFINITY.counters["hit"], 1)
            clock[0] += POOL_AFFINITY.AFFINITY_TTL_SECONDS + 1
            await self._available(self._rk())
            self.assertEqual(POOL_AFFINITY.counters["miss"], 2)

    async def test_previous_response_id_pins_and_falls_back_when_excluded(self):
        rid = "resp_" + base64.urlsafe_b64encode(b"model_id:d2;other:x").decode().rstrip("=")
        first = await self._available(self._rk(session="s-prev", previous_response_id=rid))
        self.assertEqual(first["model_info"]["id"], "d2")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 1)
        excluded = self._rk(session="s-prev", previous_response_id=rid)
        excluded["_excluded_deployment_ids"] = ["d2"]
        second = await self._available(excluded)
        self.assertNotEqual(second["model_info"]["id"], "d2")
        self.assertEqual(POOL_AFFINITY.counters["rebind"], 1)

    async def test_non_pool_group_untouched(self):
        router = FakeRouter([_non_pool_deployment("n1"), _non_pool_deployment("n2")])
        dep = await router._async_get_available_deployment("other", self._rk())
        self.assertEqual(dep["model_info"]["id"], "n1")
        self.assertEqual(POOL_AFFINITY.counters["miss"], 0)

    async def test_proxy_session_id_respected(self):
        rk = {"litellm_session_id": "proxy-s", "metadata": {"user_api_key_hash": "caller-1"}}
        first = await self._available(rk)
        self.assertEqual(first["model_info"]["id"], "d1")
        rk2 = {"litellm_session_id": "proxy-s", "metadata": {"user_api_key_hash": "caller-1"}}
        second = await self._available(rk2)
        self.assertEqual(second["model_info"]["id"], "d1")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 1)

    async def test_single_healthy_deployment_pin_hits(self):
        first = await self._available(self._rk())
        self.assertEqual(first["model_info"]["id"], "d1")
        self.router.cooldown_ids = {"d2", "d3"}
        second = await self._available(self._rk())
        self.assertEqual(second["model_info"]["id"], "d1")
        self.assertEqual(POOL_AFFINITY.counters["miss"], 1)
        self.assertEqual(POOL_AFFINITY.counters["hit"], 1)
        self.assertEqual(POOL_AFFINITY.counters["rebind"], 0)

    async def test_single_healthy_deployment_cooled_pin_rebinds(self):
        first = await self._available(self._rk())
        self.assertEqual(first["model_info"]["id"], "d1")
        self.router.cooldown_ids = {"d1", "d3"}
        second = await self._available(self._rk())
        self.assertEqual(second["model_info"]["id"], "d2")
        self.assertEqual(POOL_AFFINITY.counters["rebind"], 1)
        third = await self._available(self._rk())
        self.assertEqual(third["model_info"]["id"], "d2")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 1)
        self.assertEqual(POOL_AFFINITY.counters["miss"], 1)

    async def test_previous_response_id_pins_without_session_header(self):
        rid = "resp_" + base64.urlsafe_b64encode(b"model_id:d2;other:x").decode().rstrip("=")
        rk = {"previous_response_id": rid, "metadata": {"user_api_key_hash": "caller-1"}}
        first = await self._available(rk)
        self.assertEqual(first["model_info"]["id"], "d2")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 1)
        excluded = {
            "previous_response_id": rid,
            "_excluded_deployment_ids": ["d2"],
            "metadata": {"user_api_key_hash": "caller-1"},
        }
        second = await self._available(excluded)
        self.assertNotEqual(second["model_info"]["id"], "d2")
        self.assertEqual(POOL_AFFINITY.counters["rebind"], 1)

    async def test_unhealthy_previous_response_id_rebinds_instead_of_stale_pin(self):
        await self._available(self._rk(session="s-stale"))
        rid = "resp_" + base64.urlsafe_b64encode(b"model_id:d2;other:x").decode().rstrip("=")
        excluded = self._rk(session="s-stale", previous_response_id=rid)
        excluded["_excluded_deployment_ids"] = ["d2"]
        dep = await self._available(excluded)
        self.assertNotEqual(dep["model_info"]["id"], "d2")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 0)
        self.assertEqual(POOL_AFFINITY.counters["rebind"], 1)


if __name__ == "__main__":
    unittest.main()
