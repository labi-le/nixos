import importlib.util
import os
import sys
import types
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))


class FakeCooldownCache:
    def __init__(self):
        self.calls = []

    def add_deployment_to_cooldown(self, **kwargs):
        self.calls.append(kwargs)


class FakeRouter:
    def __init__(self, deployments):
        self.model_list = deployments
        self.cooldown_cache = FakeCooldownCache()


class PoolAffinityStub(types.ModuleType):
    def __init__(self):
        super().__init__("pool_affinity")
        self.calls = []

    def update_deployment_usage(self, usage_by_deployment, active_ids=None, source=None):
        self.calls.append(
            {
                "usage": dict(usage_by_deployment),
                "active_ids": active_ids,
                "source": source,
            }
        )


def _install_stub():
    litellm = types.ModuleType("litellm")
    proxy = types.ModuleType("litellm.proxy")
    proxy_server = types.ModuleType("litellm.proxy.proxy_server")
    proxy_server.llm_router = None
    litellm.proxy = proxy
    proxy.proxy_server = proxy_server
    sys.modules["litellm"] = litellm
    sys.modules["litellm.proxy"] = proxy
    sys.modules["litellm.proxy.proxy_server"] = proxy_server
    if "httpx" not in sys.modules:
        httpx = types.ModuleType("httpx")

        class AsyncClient:
            def __init__(self, *args, **kwargs):
                pass

            async def __aenter__(self):
                return self

            async def __aexit__(self, exc_type, exc, tb):
                return False

        httpx.AsyncClient = AsyncClient
        sys.modules["httpx"] = httpx
    return proxy_server


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, filename))
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


PROXY_SERVER = _install_stub()
POOL_AFFINITY = PoolAffinityStub()
sys.modules["pool_affinity"] = POOL_AFFINITY
TOKENHARBOR_USAGE = _load("tokenharbor_usage", "tokenharbor-usage.py")


def _deployment(model_id, key):
    return {
        "model_name": "th/deepseek-v4.1-flash",
        "model_info": {"id": model_id},
        "litellm_params": {"model": "openai/x", "api_key": key, "api_base": "https://tokenharbor.ai/v1"},
    }


class ExhaustedReasonTest(unittest.TestCase):
    def test_models_disabled(self):
        self.assertEqual(
            TOKENHARBOR_USAGE.exhausted_reason({"models_enabled": False}),
            "models_disabled",
        )

    def test_free_unavailable(self):
        self.assertEqual(
            TOKENHARBOR_USAGE.exhausted_reason({"free_unavailable": True}),
            "free_unavailable",
        )

    def test_exhausted(self):
        self.assertEqual(
            TOKENHARBOR_USAGE.exhausted_reason({"exhausted": True}),
            "exhausted",
        )

    def test_used_pct_at_limit(self):
        self.assertEqual(
            TOKENHARBOR_USAGE.exhausted_reason(
                {"used_pct": TOKENHARBOR_USAGE.LIMIT_PERCENT}
            ),
            "used_pct",
        )

    def test_used_pct_above_limit(self):
        self.assertEqual(
            TOKENHARBOR_USAGE.exhausted_reason(
                {"used_pct": TOKENHARBOR_USAGE.LIMIT_PERCENT + 1}
            ),
            "used_pct",
        )

    def test_healthy(self):
        self.assertIsNone(
            TOKENHARBOR_USAGE.exhausted_reason(
                {
                    "models_enabled": True,
                    "free_unavailable": False,
                    "exhausted": False,
                    "used_pct": 10,
                }
            )
        )


class SyncOnceTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        POOL_AFFINITY.calls.clear()
        self.deployments = [
            _deployment("th-exhausted", "key-exhausted"),
            _deployment("th-healthy", "key-healthy"),
            _deployment("th-error", "key-error"),
        ]
        self.router = FakeRouter(self.deployments)
        PROXY_SERVER.llm_router = self.router

    async def _fake_fetch(self, client, key):
        if key == "key-exhausted":
            return {"exhausted": True, "used_pct": 100}
        if key == "key-healthy":
            return {"exhausted": False, "used_pct": 42}
        raise RuntimeError("transient failure")

    async def test_exhausted_cooldown_and_usage_published(self):
        env = {
            "LITELLM_TOKENHARBOR_KEY_A": "key-exhausted",
            "LITELLM_TOKENHARBOR_KEY_B": "key-healthy",
            "LITELLM_TOKENHARBOR_KEY_C": "key-error",
        }
        with mock.patch.dict(os.environ, env, clear=False), mock.patch.object(
            TOKENHARBOR_USAGE, "fetch_allowance", side_effect=self._fake_fetch
        ):
            await TOKENHARBOR_USAGE.sync_once()
        cooldowns = self.router.cooldown_cache.calls
        self.assertEqual(len(cooldowns), 1)
        self.assertEqual(cooldowns[0]["model_id"], "th-exhausted")
        self.assertEqual(cooldowns[0]["exception_status"], 429)
        self.assertEqual(cooldowns[0]["cooldown_time"], TOKENHARBOR_USAGE.COOLDOWN_SECONDS)
        self.assertIn("tokenharbor allowance exhausted", str(cooldowns[0]["original_exception"]))
        self.assertEqual(len(POOL_AFFINITY.calls), 1)
        call = POOL_AFFINITY.calls[0]
        self.assertEqual(call["source"], "tokenharbor")
        self.assertEqual(
            set(call["active_ids"]), {"th-exhausted", "th-healthy", "th-error"}
        )
        self.assertEqual(
            call["usage"]["th-exhausted"],
            {"rolling": 0, "weekly": 100, "monthly": 0},
        )
        self.assertEqual(
            call["usage"]["th-healthy"],
            {"rolling": 0, "weekly": 42, "monthly": 0},
        )
        self.assertNotIn("th-error", call["usage"])

    async def test_exhausted_without_numeric_pct_defaults_to_hundred(self):
        async def fetch(client, key):
            return {"models_enabled": False}

        env = {"LITELLM_TOKENHARBOR_KEY_A": "key-exhausted"}
        with mock.patch.dict(os.environ, env, clear=False), mock.patch.object(
            TOKENHARBOR_USAGE, "fetch_allowance", side_effect=fetch
        ):
            await TOKENHARBOR_USAGE.sync_once()
        self.assertEqual(
            self.router.cooldown_cache.calls[0]["original_exception"].args[0],
            "tokenharbor allowance models_disabled",
        )
        self.assertEqual(
            POOL_AFFINITY.calls[0]["usage"]["th-exhausted"]["weekly"], 100
        )

    async def test_used_pct_limit_triggers_cooldown(self):
        async def fetch(client, key):
            return {"used_pct": TOKENHARBOR_USAGE.LIMIT_PERCENT + 5}

        env = {"LITELLM_TOKENHARBOR_KEY_A": "key-healthy"}
        with mock.patch.dict(os.environ, env, clear=False), mock.patch.object(
            TOKENHARBOR_USAGE, "fetch_allowance", side_effect=fetch
        ):
            await TOKENHARBOR_USAGE.sync_once()
        self.assertEqual(len(self.router.cooldown_cache.calls), 1)
        self.assertEqual(
            self.router.cooldown_cache.calls[0]["model_id"], "th-healthy"
        )
        self.assertEqual(
            POOL_AFFINITY.calls[0]["usage"]["th-healthy"]["weekly"],
            TOKENHARBOR_USAGE.LIMIT_PERCENT + 5,
        )

    async def test_fetch_allowance_retries_429_after_retry_after(self):
        sleeps = []

        async def fake_sleep(delay):
            sleeps.append(delay)

        class FakeResponse:
            def __init__(self, status_code, headers, body):
                self.status_code = status_code
                self.headers = headers
                self._body = body

            def raise_for_status(self):
                if self.status_code >= 400:
                    raise RuntimeError(f"HTTP {self.status_code}")

            def json(self):
                return self._body

        class FakeClient:
            def __init__(self):
                self.responses = [
                    FakeResponse(429, {"Retry-After": "3"}, {}),
                    FakeResponse(200, {}, {"used_pct": 7}),
                ]
                self.calls = 0

            async def get(self, url, headers=None):
                self.calls += 1
                return self.responses.pop(0)

        client = FakeClient()
        TOKENHARBOR_USAGE._last_allowance_at = 0.0
        with mock.patch.object(TOKENHARBOR_USAGE, "MIN_INTERVAL_SECONDS", 0), mock.patch.object(
            TOKENHARBOR_USAGE.asyncio, "sleep", new=fake_sleep
        ):
            result = await TOKENHARBOR_USAGE.fetch_allowance(client, "key")
        self.assertEqual(result, {"used_pct": 7})
        self.assertEqual(client.calls, 2)
        self.assertEqual(sleeps, [3.0])

    async def test_fetch_allowance_spaces_requests(self):
        sleeps = []

        async def fake_sleep(delay):
            sleeps.append(delay)

        class FakeResponse:
            status_code = 200
            headers = {}

            def raise_for_status(self):
                return None

            def json(self):
                return {"used_pct": 1}

        class FakeClient:
            def __init__(self):
                self.calls = 0

            async def get(self, url, headers=None):
                self.calls += 1
                return FakeResponse()

        client = FakeClient()
        TOKENHARBOR_USAGE._last_allowance_at = 0.0
        with mock.patch.object(TOKENHARBOR_USAGE, "MIN_INTERVAL_SECONDS", 5), mock.patch.object(
            TOKENHARBOR_USAGE.time, "monotonic", side_effect=[100.0, 100.0, 101.0, 101.0]
        ), mock.patch.object(
            TOKENHARBOR_USAGE.asyncio, "sleep", new=fake_sleep
        ):
            await TOKENHARBOR_USAGE.fetch_allowance(client, "key-a")
            await TOKENHARBOR_USAGE.fetch_allowance(client, "key-b")
        self.assertEqual(client.calls, 2)
        self.assertEqual(sleeps, [4.0])

    def test_model_ids_by_key_filters_and_resolves(self):
        self.deployments.append(
            {
                "model_name": "other",
                "model_info": {"id": "other-1"},
                "litellm_params": {"api_key": "key-exhausted"},
            }
        )
        self.deployments.append(
            {
                "model_name": "group",
                "model_info": {"id": "group-1", "access_groups": ["tokenharbor"]},
                "litellm_params": {"api_key": "os.environ/LITELLM_TOKENHARBOR_KEY_B"},
            }
        )
        env = {"LITELLM_TOKENHARBOR_KEY_B": "key-healthy"}
        with mock.patch.dict(os.environ, env, clear=False):
            mapping = TOKENHARBOR_USAGE.model_ids_by_key()
        self.assertEqual(mapping["key-exhausted"], ["th-exhausted"])
        self.assertEqual(mapping["key-healthy"], ["th-healthy", "group-1"])
        self.assertNotIn("other-1", mapping.get("key-exhausted", []))


if __name__ == "__main__":
    unittest.main()
