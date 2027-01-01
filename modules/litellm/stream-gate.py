import asyncio
import contextvars
import sys

import litellm
from litellm import Router
from litellm.passthrough import timeout_utils

_original_get_stream_timeout = Router._get_stream_timeout
_original_resolve_passthrough_timeout = timeout_utils.resolve_llm_passthrough_timeout
_original_async_function_with_fallbacks = Router.async_function_with_fallbacks

POOL_SESSION_HEADER = "x-opencode-session"
POOL_API_BASES = ("https://tokenharbor.ai/v1",)
ATTEMPT_BUDGETS_SECONDS = (15.0, 15.0, 20.0, 20.0, 25.0)
MAX_FALLBACKS_PER_ROUND = 32
ROUND_PAUSE_SECONDS = 0.2
RETRYABLE_ERRORS = (
    litellm.Timeout,
    litellm.RateLimitError,
    litellm.APIConnectionError,
    litellm.InternalServerError,
    litellm.ServiceUnavailableError,
    litellm.BadGatewayError,
    litellm.APIError,
    asyncio.TimeoutError,
    TimeoutError,
)
FATAL_ERRORS = (
    litellm.BadRequestError,
    litellm.ContextWindowExceededError,
    litellm.ContentPolicyViolationError,
    litellm.AuthenticationError,
    litellm.PermissionDeniedError,
    litellm.NotFoundError,
    litellm.UnprocessableEntityError,
)
_attempt = contextvars.ContextVar("litellm_pool_attempt", default=0)


def _attempt_budget():
    attempt = _attempt.get() + 1
    _attempt.set(attempt)
    index = min(attempt - 1, len(ATTEMPT_BUDGETS_SECONDS) - 1)
    return ATTEMPT_BUDGETS_SECONDS[index]


def first_byte_gate(_request=None):
    return _attempt_budget()


def _is_pool_deployment(params):
    params = params or {}
    headers = params.get("extra_headers") or {}
    if POOL_SESSION_HEADER in headers:
        return True
    return params.get("api_base") in POOL_API_BASES


def _caps_applied(request, params):
    if request.get("stream_timeout") is not None:
        return False
    return _is_pool_deployment(params)


def _capped(resolved):
    gate = first_byte_gate()
    try:
        ceiling = float(resolved)
    except (TypeError, ValueError):
        return gate
    return min(ceiling, gate)


def _patched_get_stream_timeout(self, kwargs, data):
    resolved = _original_get_stream_timeout(self, kwargs, data)
    if not _caps_applied(kwargs, data):
        return resolved
    return _capped(resolved)


def _patched_resolve_passthrough_timeout(
    kwargs=None,
    litellm_params=None,
    router_timeout=None,
    router_stream_timeout=None,
):
    resolved = _original_resolve_passthrough_timeout(
        kwargs=kwargs,
        litellm_params=litellm_params,
        router_timeout=router_timeout,
        router_stream_timeout=router_stream_timeout,
    )
    request = kwargs if kwargs is not None else {}
    if not request.get("stream") or not _caps_applied(request, litellm_params):
        return resolved
    return _capped(resolved)


def _is_pool_group(router, model_group):
    if not isinstance(model_group, str):
        return False
    for deployment in getattr(router, "model_list", []) or []:
        if deployment.get("model_name") != model_group:
            continue
        if _is_pool_deployment(deployment.get("litellm_params")):
            return True
        if (deployment.get("model_info") or {}).get("pool") is True:
            return True
    return False


def _error_status_code(error):
    raw = getattr(error, "status_code", None)
    if isinstance(raw, bool) or raw is None:
        return None
    try:
        return int(raw)
    except (TypeError, ValueError):
        return None


def _retryable(error):
    if isinstance(error, FATAL_ERRORS):
        return False
    status_code = _error_status_code(error)
    if (
        status_code is not None
        and 400 <= status_code < 500
        and status_code not in (408, 429)
    ):
        return False
    return isinstance(error, RETRYABLE_ERRORS)


def _reset_round_state(kwargs):
    kwargs.pop("attempted_targets", None)
    kwargs.pop("fallback_depth", None)
    for bucket in ("metadata", "litellm_metadata"):
        metadata = kwargs.get(bucket)
        if isinstance(metadata, dict):
            metadata.pop("_failover_excluded_ids", None)
            metadata.pop("_retry_skipped_deployment_ids", None)
            metadata.pop("attempted_fallbacks", None)
            metadata.pop("original_model_group", None)


async def _patched_async_function_with_fallbacks(self, *args, **kwargs):
    if kwargs.get("fallback_depth") not in (None, 0):
        return await _original_async_function_with_fallbacks(self, *args, **kwargs)
    if not _is_pool_group(self, kwargs.get("model")):
        return await _original_async_function_with_fallbacks(self, *args, **kwargs)
    _attempt.set(0)
    round_number = 0
    while True:
        round_number += 1
        call_kwargs = dict(kwargs)
        _reset_round_state(call_kwargs)
        call_kwargs["max_fallbacks"] = MAX_FALLBACKS_PER_ROUND
        try:
            return await _original_async_function_with_fallbacks(self, *args, **call_kwargs)
        except Exception as error:
            if not _retryable(error):
                raise
            print(
                f"stream gate: round {round_number} exhausted: "
                f"{type(error).__name__}: {str(error)[:160]}",
                file=sys.stderr,
            )
            await asyncio.sleep(ROUND_PAUSE_SECONDS)


def install_stream_gate():
    Router._get_stream_timeout = _patched_get_stream_timeout
    timeout_utils.resolve_llm_passthrough_timeout = _patched_resolve_passthrough_timeout
    Router.async_function_with_fallbacks = _patched_async_function_with_fallbacks
    budgets = ", ".join(f"{budget:g}s" for budget in ATTEMPT_BUDGETS_SECONDS)
    print(
        f"stream gate: pool streams switch account after silent upstream for "
        f"{budgets} (last value repeats), retrying until success",
        file=sys.stderr,
    )
