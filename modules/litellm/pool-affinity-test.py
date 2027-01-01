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
    proxy = types.ModuleType("litellm.proxy")
    proxy_server = types.ModuleType("litellm.proxy.proxy_server")
    httpx = types.ModuleType("httpx")
    custom_logger.CustomLogger = CustomLogger
    proxy_server.llm_router = None
    proxy_server.app = None

    class AsyncClient:
        def __init__(self, *args, **kwargs):
            pass

        async def __aenter__(self):
            return self

        async def __aexit__(self, exc_type, exc, tb):
            return False

    httpx.AsyncClient = AsyncClient

    class LoggingCallbackManager:
        def __init__(self):
            self.callbacks = []

        def add_litellm_callback(self, callback):
            self.callbacks.append(callback)

    litellm.logging_callback_manager = LoggingCallbackManager()
    litellm.Router = FakeRouter
    litellm.integrations = integrations
    litellm.proxy = proxy
    proxy.proxy_server = proxy_server
    integrations.custom_logger = custom_logger
    sys.modules["litellm"] = litellm
    sys.modules["litellm.integrations"] = integrations
    sys.modules["litellm.integrations.custom_logger"] = custom_logger
    sys.modules["litellm.proxy"] = proxy
    sys.modules["litellm.proxy.proxy_server"] = proxy_server
    sys.modules.setdefault("httpx", httpx)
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
OPENCODE_USAGE = _load("opencode_go_usage", "opencode-usage.py")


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


def _model_info_pool_deployment(model_id, key="k1"):
    return {
        "model_name": "th/deepseek-v4.1-flash",
        "model_info": {"id": model_id, "pool": True},
        "litellm_params": {
            "model": "openai/deepseek",
            "api_base": "https://tokenharbor.ai/v1",
            "api_key": key,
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
        if hasattr(POOL_AFFINITY, "_usage_by_deployment"):
            POOL_AFFINITY._usage_by_deployment.clear()
        if hasattr(POOL_AFFINITY, "_usage_source"):
            POOL_AFFINITY._usage_source.clear()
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

    async def test_new_session_prefers_lowest_quota_and_stays_pinned(self):
        POOL_AFFINITY.update_deployment_usage(
            {
                "d1": {"rolling": 10, "weekly": 36, "monthly": 30},
                "d2": {"rolling": 2, "weekly": 20, "monthly": 10},
                "d3": {"rolling": 0, "weekly": 4, "monthly": 2},
            }
        )
        candidates = await self.router.async_get_healthy_deployments(
            "opencode-go-pool", self._rk(session="s-quota")
        )
        self.assertEqual([d["model_info"]["id"] for d in candidates], ["d3"])
        first = await self._available(self._rk(session="s-quota"))
        self.assertEqual(first["model_info"]["id"], "d3")
        POOL_AFFINITY.update_deployment_usage(
            {
                "d1": {"rolling": 0, "weekly": 1, "monthly": 1},
                "d2": {"rolling": 0, "weekly": 1, "monthly": 1},
                "d3": {"rolling": 40, "weekly": 50, "monthly": 50},
            }
        )
        second = await self._available(self._rk(session="s-quota"))
        self.assertEqual(second["model_info"]["id"], "d3")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 1)

    async def test_near_tied_accounts_stay_in_shuffle_band_while_heavy_excluded(self):
        POOL_AFFINITY.update_deployment_usage(
            {
                "d1": {"rolling": 0, "weekly": 36, "monthly": 30},
                "d2": {"rolling": 0, "weekly": 6, "monthly": 3},
                "d3": {"rolling": 0, "weekly": 4, "monthly": 2},
            }
        )
        candidates = await self.router.async_get_healthy_deployments(
            "opencode-go-pool", self._rk(session="s-band")
        )
        self.assertEqual([d["model_info"]["id"] for d in candidates], ["d3", "d2"])

    async def test_active_pins_spread_concurrent_sessions_across_equal_accounts(self):
        POOL_AFFINITY.update_deployment_usage(
            {
                "d1": {"rolling": 0, "weekly": 4, "monthly": 2},
                "d2": {"rolling": 0, "weekly": 4, "monthly": 2},
                "d3": {"rolling": 0, "weekly": 4, "monthly": 2},
            }
        )
        c1 = await self.router.async_get_healthy_deployments(
            "opencode-go-pool", self._rk(session="s1")
        )
        self.assertEqual([d["model_info"]["id"] for d in c1], ["d1", "d2", "d3"])
        p1 = await self._available(self._rk(session="s1"))
        c2 = await self.router.async_get_healthy_deployments(
            "opencode-go-pool", self._rk(session="s2")
        )
        self.assertEqual([d["model_info"]["id"] for d in c2], ["d2", "d3"])
        p2 = await self._available(self._rk(session="s2"))
        c3 = await self.router.async_get_healthy_deployments(
            "opencode-go-pool", self._rk(session="s3")
        )
        self.assertEqual([d["model_info"]["id"] for d in c3], ["d3"])
        p3 = await self._available(self._rk(session="s3"))
        self.assertEqual(
            {p1["model_info"]["id"], p2["model_info"]["id"], p3["model_info"]["id"]},
            {"d1", "d2", "d3"},
        )

    async def test_expired_pins_do_not_penalize_deployment_score(self):
        clock = [1000.0]
        fake_time = types.SimpleNamespace(monotonic=lambda: clock[0])
        POOL_AFFINITY.update_deployment_usage(
            {
                "d1": {"rolling": 0, "weekly": 2, "monthly": 2},
                "d2": {"rolling": 0, "weekly": 10, "monthly": 10},
                "d3": {"rolling": 0, "weekly": 12, "monthly": 12},
            }
        )
        with mock.patch.object(POOL_AFFINITY, "time", fake_time):
            first = await self._available(self._rk(session="s-old"))
            self.assertEqual(first["model_info"]["id"], "d1")
            clock[0] += POOL_AFFINITY.AFFINITY_TTL_SECONDS + 1
            after_expiry = await self._available(self._rk(session="s-new"))
            self.assertEqual(after_expiry["model_info"]["id"], "d1")

    async def test_failover_rebind_selects_least_loaded_remaining_deployment(self):
        first = await self._available(self._rk(session="s-rebind"))
        self.assertEqual(first["model_info"]["id"], "d1")
        POOL_AFFINITY.update_deployment_usage(
            {
                "d1": {"rolling": 0, "weekly": 2, "monthly": 2},
                "d2": {"rolling": 15, "weekly": 40, "monthly": 35},
                "d3": {"rolling": 0, "weekly": 3, "monthly": 2},
            }
        )
        failing = self._rk(session="s-rebind")
        failing["_excluded_deployment_ids"] = ["d1"]
        second = await self._available(failing)
        self.assertEqual(second["model_info"]["id"], "d3")
        self.assertEqual(POOL_AFFINITY.counters["rebind"], 1)
        third = await self._available(self._rk(session="s-rebind"))
        self.assertEqual(third["model_info"]["id"], "d3")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 1)

    async def test_usage_sync_publishes_loads_and_preserves_transient_failures(self):
        cooldowns = []

        class CooldownCache:
            def add_deployment_to_cooldown(self, **kwargs):
                cooldowns.append(kwargs["model_id"])

        free_dep = {
            "model_name": "free-pool",
            "model_info": {"id": "f3", "opencode_usage_metered": False},
            "litellm_params": {"model": "openai/free", "api_key": "k3"},
        }
        fake_llm_router = types.SimpleNamespace(
            model_list=[
                _pool_deployment("d1", "k1"),
                _pool_deployment("d2", "k2"),
                _pool_deployment("d3", "k3"),
                free_dep,
            ],
            cooldown_cache=CooldownCache(),
        )
        responses = {
            "k1": {
                "rolling": {"percent": 0, "status": "ok"},
                "weekly": {"percent": 36, "status": "ok"},
                "monthly": {"percent": 30, "status": "ok"},
            },
            "k2": {
                "rolling": {"percent": 0, "status": "ok"},
                "weekly": {"percent": 4, "status": "ok"},
                "monthly": {"percent": 2, "status": "ok"},
            },
            "k3": {
                "rolling": {"percent": 0, "status": "ok"},
                "weekly": {"percent": 5, "status": "ok"},
                "monthly": {"percent": 100, "status": "rate-limited"},
            },
        }

        async def fake_fetch(_client, key):
            value = responses[key]
            if isinstance(value, Exception):
                raise value
            return value

        env = {
            "LITELLM_OPENCODE_GO_KEY_1": "k1",
            "LITELLM_OPENCODE_GO_KEY_2": "k2",
            "LITELLM_OPENCODE_GO_KEY_3": "k3",
        }
        self.router.cooldown_ids = {"d3"}
        with (
            mock.patch.dict(os.environ, env, clear=False),
            mock.patch.object(LITELLM.proxy.proxy_server, "llm_router", fake_llm_router),
            mock.patch.object(OPENCODE_USAGE, "fetch_usage", fake_fetch),
        ):
            await OPENCODE_USAGE.sync_once()
            self.assertEqual(cooldowns, ["d3"])
            chosen = await self._available(self._rk(session="s-sync-1"))
            self.assertEqual(chosen["model_info"]["id"], "d2")

            POOL_AFFINITY._pins.clear()
            responses["k1"] = RuntimeError("upstream usage timeout")
            responses["k2"] = {
                "rolling": {"percent": 0, "status": "ok"},
                "weekly": {"percent": 5, "status": "ok"},
                "monthly": {"percent": 2, "status": "ok"},
            }
            await OPENCODE_USAGE.sync_once()
            chosen_after_timeout = await self._available(self._rk(session="s-sync-2"))
            self.assertEqual(chosen_after_timeout["model_info"]["id"], "d2")

            fake_llm_router.model_list = [_pool_deployment("d2", "k2")]
            await OPENCODE_USAGE.sync_once()
            self.assertNotIn("d1", POOL_AFFINITY._usage_by_deployment)

    async def test_model_info_pool_pins_hits_balances_and_rebinds(self):
        router = FakeRouter(
            [
                _model_info_pool_deployment("p1"),
                _model_info_pool_deployment("p2", "k2"),
                _model_info_pool_deployment("p3", "k3"),
            ]
        )
        rk = {"metadata": {"user_api_key_hash": "caller-1"}, "litellm_session_id": "th-s1"}
        first = await router._async_get_available_deployment("th/deepseek-v4.1-flash", dict(rk))
        self.assertEqual(first["model_info"]["id"], "p1")
        self.assertEqual(POOL_AFFINITY.counters["miss"], 1)
        second = await router._async_get_available_deployment("th/deepseek-v4.1-flash", dict(rk))
        self.assertEqual(second["model_info"]["id"], "p1")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 1)

        POOL_AFFINITY.update_deployment_usage(
            {
                "p1": {"rolling": 20, "weekly": 40, "monthly": 35},
                "p2": {"rolling": 0, "weekly": 3, "monthly": 2},
                "p3": {"rolling": 10, "weekly": 30, "monthly": 25},
            }
        )
        candidates = await router.async_get_healthy_deployments(
            "th/deepseek-v4.1-flash", {"metadata": {"user_api_key_hash": "caller-1"}}
        )
        self.assertEqual([d["model_info"]["id"] for d in candidates], ["p2"])

        failing = dict(rk)
        failing["_excluded_deployment_ids"] = ["p1"]
        rebound = await router._async_get_available_deployment("th/deepseek-v4.1-flash", failing)
        self.assertEqual(rebound["model_info"]["id"], "p2")
        self.assertEqual(POOL_AFFINITY.counters["rebind"], 1)
        third = await router._async_get_available_deployment("th/deepseek-v4.1-flash", dict(rk))
        self.assertEqual(third["model_info"]["id"], "p2")
        self.assertEqual(POOL_AFFINITY.counters["hit"], 2)

    def test_usage_sources_preserve_each_others_entries(self):
        POOL_AFFINITY.update_deployment_usage(
            {
                "op1": {"rolling": 1, "weekly": 2, "monthly": 3},
                "op2": {"rolling": 4, "weekly": 5, "monthly": 6},
            },
            source="opencode-go",
        )
        POOL_AFFINITY.update_deployment_usage(
            {
                "th1": {"rolling": 10, "weekly": 20, "monthly": 30},
                "th2": {"rolling": 0, "weekly": 1, "monthly": 1},
            },
            source="tokenharbor",
        )
        for model_id in ("op1", "op2", "th1", "th2"):
            self.assertIn(model_id, POOL_AFFINITY._usage_by_deployment)
        self.assertEqual(POOL_AFFINITY._usage_source["op1"], "opencode-go")
        self.assertEqual(POOL_AFFINITY._usage_source["op2"], "opencode-go")
        self.assertEqual(POOL_AFFINITY._usage_source["th1"], "tokenharbor")
        self.assertEqual(POOL_AFFINITY._usage_source["th2"], "tokenharbor")

        POOL_AFFINITY.update_deployment_usage(
            {}, active_ids=["op1"], source="opencode-go"
        )
        self.assertIn("op1", POOL_AFFINITY._usage_by_deployment)
        self.assertNotIn("op2", POOL_AFFINITY._usage_by_deployment)
        self.assertIn("th1", POOL_AFFINITY._usage_by_deployment)
        self.assertIn("th2", POOL_AFFINITY._usage_by_deployment)

        POOL_AFFINITY.update_deployment_usage(
            {}, active_ids=["th1"], source="tokenharbor"
        )
        self.assertIn("th1", POOL_AFFINITY._usage_by_deployment)
        self.assertNotIn("th2", POOL_AFFINITY._usage_by_deployment)
        self.assertIn("op1", POOL_AFFINITY._usage_by_deployment)
        self.assertNotIn("op2", POOL_AFFINITY._usage_by_deployment)


if __name__ == "__main__":
    unittest.main()
