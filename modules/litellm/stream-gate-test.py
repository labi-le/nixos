import asyncio
import importlib.util
import os
import sys
import types
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))


class _StatusError(Exception):
    def __init__(self, message="", status_code=None):
        super().__init__(message)
        self.status_code = status_code


class Timeout(_StatusError):
    pass


class RateLimitError(_StatusError):
    pass


class APIConnectionError(_StatusError):
    pass


class InternalServerError(_StatusError):
    pass


class ServiceUnavailableError(_StatusError):
    pass


class BadGatewayError(_StatusError):
    pass


class APIError(_StatusError):
    pass


class BadRequestError(_StatusError):
    pass


class ContextWindowExceededError(_StatusError):
    pass


class ContentPolicyViolationError(_StatusError):
    pass


class AuthenticationError(_StatusError):
    pass


class PermissionDeniedError(_StatusError):
    pass


class NotFoundError(_StatusError):
    pass


class UnprocessableEntityError(_StatusError):
    pass


class FakeRouter:
    def __init__(self, model_list, outcomes=None):
        self.model_list = list(model_list)
        self.outcomes = list(outcomes or [])
        self.calls = []

    def _get_stream_timeout(self, kwargs, data):
        return 120.0

    async def async_function_with_fallbacks(self, *args, **kwargs):
        self.calls.append(dict(kwargs))
        outcome = self.outcomes.pop(0)
        if isinstance(outcome, BaseException):
            raise outcome
        return outcome


def _install_stub():
    litellm = types.ModuleType("litellm")
    passthrough = types.ModuleType("litellm.passthrough")
    timeout_utils = types.ModuleType("litellm.passthrough.timeout_utils")

    def resolve_llm_passthrough_timeout(**_kwargs):
        return 120.0

    timeout_utils.resolve_llm_passthrough_timeout = resolve_llm_passthrough_timeout
    passthrough.timeout_utils = timeout_utils

    litellm.Router = FakeRouter
    litellm.passthrough = passthrough
    litellm.Timeout = Timeout
    litellm.RateLimitError = RateLimitError
    litellm.APIConnectionError = APIConnectionError
    litellm.InternalServerError = InternalServerError
    litellm.ServiceUnavailableError = ServiceUnavailableError
    litellm.BadGatewayError = BadGatewayError
    litellm.APIError = APIError
    litellm.BadRequestError = BadRequestError
    litellm.ContextWindowExceededError = ContextWindowExceededError
    litellm.ContentPolicyViolationError = ContentPolicyViolationError
    litellm.AuthenticationError = AuthenticationError
    litellm.PermissionDeniedError = PermissionDeniedError
    litellm.NotFoundError = NotFoundError
    litellm.UnprocessableEntityError = UnprocessableEntityError

    sys.modules["litellm"] = litellm
    sys.modules["litellm.passthrough"] = passthrough
    sys.modules["litellm.passthrough.timeout_utils"] = timeout_utils
    return litellm


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, filename))
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


_install_stub()
STREAM_GATE = _load("stream_gate", "stream-gate.py")
STREAM_GATE.install_stream_gate()


def _tokenharbor_model(name="th/deepseek-v4.1-flash"):
    return {
        "model_name": name,
        "litellm_params": {
            "api_base": "https://tokenharbor.ai/v1",
        },
    }


def _pool_model(name="beam-contributor"):
    return {
        "model_name": name,
        "litellm_params": {
            "extra_headers": {"x-opencode-session": "fallback-uuid"},
        },
    }


class StreamGateRetryTest(unittest.IsolatedAsyncioTestCase):
    def test_4xx_api_errors_except_408_and_429_are_not_retryable(self):
        for code in (400, 401, 402, 403, 404, 413, 422, 451, 499):
            with self.subTest(status_code=code):
                err = APIError("This model is not available in your country", status_code=code)
                self.assertFalse(STREAM_GATE._retryable(err))

    def test_408_429_5xx_and_statusless_retryable_errors_remain_retryable(self):
        cases = [
            APIError("request timeout", status_code=408),
            APIError("rate limited", status_code=429),
            APIError("internal error", status_code=500),
            APIError("bad gateway", status_code=502),
            APIError("service unavailable", status_code=503),
            APIError("upstream stream broke", status_code=None),
            APIError("rate limited string code", status_code="429"),
            Timeout("timed out", status_code=408),
            RateLimitError("slow down", status_code=429),
            APIConnectionError("connection reset", status_code=None),
            asyncio.TimeoutError(),
        ]
        for err in cases:
            with self.subTest(err=repr(err)):
                self.assertTrue(STREAM_GATE._retryable(err))

    def test_string_4xx_status_code_is_not_retryable(self):
        err = APIError("geo blocked", status_code="403")
        self.assertFalse(STREAM_GATE._retryable(err))

    async def test_geo_block_api_error_stops_without_retrying_rounds(self):
        err = APIError("OpenAIException - This model is not available in your country", status_code=403)
        router = FakeRouter([_pool_model()], outcomes=[err, "should-not-run"])
        with mock.patch.object(STREAM_GATE.asyncio, "sleep", new=mock.AsyncMock()) as sleep_mock:
            with self.assertRaises(APIError):
                await router.async_function_with_fallbacks(model="beam-contributor")
        self.assertEqual(len(router.calls), 1)
        sleep_mock.assert_not_awaited()

    async def test_5xx_api_error_retries_next_round_until_success(self):
        err = APIError("transient 502", status_code=502)
        router = FakeRouter([_pool_model()], outcomes=[err, "ok"])
        with mock.patch.object(STREAM_GATE.asyncio, "sleep", new=mock.AsyncMock()) as sleep_mock:
            result = await router.async_function_with_fallbacks(model="beam-contributor")
        self.assertEqual(result, "ok")
        self.assertEqual(len(router.calls), 2)
        sleep_mock.assert_awaited_once()

    def test_tokenharbor_api_base_caps_first_byte_timeout(self):
        model = _tokenharbor_model()
        router = FakeRouter([model])
        STREAM_GATE._attempt.set(0)
        capped = router._get_stream_timeout({}, model["litellm_params"])
        self.assertEqual(capped, STREAM_GATE.ATTEMPT_BUDGETS_SECONDS[0])

    async def test_tokenharbor_api_base_retries_retryable_round_failure(self):
        err = APIError("transient 502", status_code=502)
        router = FakeRouter([_tokenharbor_model()], outcomes=[err, "ok"])
        with mock.patch.object(STREAM_GATE.asyncio, "sleep", new=mock.AsyncMock()) as sleep_mock:
            result = await router.async_function_with_fallbacks(model="th/deepseek-v4.1-flash")
        self.assertEqual(result, "ok")
        self.assertEqual(len(router.calls), 2)
        sleep_mock.assert_awaited_once()


if __name__ == "__main__":
    unittest.main()
