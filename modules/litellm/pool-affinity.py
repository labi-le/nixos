import base64
import sys
import time
from collections import OrderedDict

POOL_SESSION_HEADER = "x-opencode-session"
AFFINITY_TTL_SECONDS = 600.0
MAX_PINS = 4096
ROLLING_WEIGHT = 2.0
LONG_WINDOW_WEIGHT = 0.5
ACTIVE_PIN_WEIGHT = 3.0
LOAD_BAND_SLACK = 2.0
GENERATED_SESSION_KEYS = (
    "litellm_session_id_generated",
    "_litellm_session_id_generated",
)

counters = {"hit": 0, "miss": 0, "rebind": 0}

_pins = OrderedDict()
_usage_by_deployment = {}
_usage_source = {}
_original_async_get_healthy_deployments = None
_original_async_get_available_deployment = None


def _is_pool_deployment(deployment):
    if not isinstance(deployment, dict):
        return False
    if (deployment.get("model_info") or {}).get("pool") is True:
        return True
    headers = (deployment.get("litellm_params") or {}).get("extra_headers")
    if not isinstance(headers, dict):
        return False
    return any(str(name).lower() == POOL_SESSION_HEADER for name in headers)


def _is_pool_group_deployments(deployments):
    return bool(deployments) and all(_is_pool_deployment(deployment) for deployment in deployments)


def _metadata_dicts(request_kwargs):
    result = []
    for name in ("litellm_metadata", "metadata"):
        value = request_kwargs.get(name)
        if isinstance(value, dict):
            result.append(value)
    return result


def _session_id(request_kwargs):
    rk = request_kwargs or {}
    metas = _metadata_dicts(rk)
    generated = any(
        meta.get(key) for meta in metas for key in GENERATED_SESSION_KEYS
    )
    for meta in metas:
        if any(meta.get(key) for key in GENERATED_SESSION_KEYS):
            continue
        value = meta.get("session_id")
        if value:
            return str(value)
    if not generated:
        value = rk.get("litellm_session_id")
        if value:
            return str(value)
    headers = rk.get("extra_headers")
    if isinstance(headers, dict):
        for name, value in headers.items():
            if str(name).lower() == POOL_SESSION_HEADER:
                session = str(value).strip()
                if session:
                    return session
    return None


def _caller_scope(request_kwargs):
    rk = request_kwargs or {}
    for meta in _metadata_dicts(rk):
        for field in ("user_api_key_hash", "user_api_key_alias"):
            value = meta.get(field)
            if value:
                return str(value)
    return "anon"


def _deployment_id(deployment):
    return (deployment.get("model_info") or {}).get("id")


def _decode_previous_response_id(previous_response_id):
    raw = str(previous_response_id)
    try:
        from litellm.responses.utils import ResponsesAPIRequestUtils

        model_id = ResponsesAPIRequestUtils.get_model_id_from_response_id(raw)
        if model_id:
            return str(model_id)
    except Exception:
        pass
    if not raw.startswith("resp_"):
        return None
    encoded = raw[5:]
    decoded = None
    padded = encoded + "=" * (-len(encoded) % 4)
    for decoder in (base64.urlsafe_b64decode, base64.b64decode):
        try:
            decoded = decoder(padded.encode()).decode("utf-8", "ignore")
            break
        except Exception:
            decoded = None
    if not decoded:
        return None
    for part in decoded.split(";"):
        part = part.strip()
        if part.startswith("model_id:"):
            value = part[len("model_id:") :].strip()
            if value:
                return value
    return None


def _evict(now):
    expired = [key for key, (_, expires_at) in _pins.items() if expires_at <= now]
    for key in expired:
        _pins.pop(key, None)
    while len(_pins) > MAX_PINS:
        _pins.popitem(last=False)


def _store_pin(key, model_id, now):
    _evict(now)
    _pins[key] = (model_id, now + AFFINITY_TTL_SECONDS)
    _pins.move_to_end(key)
    while len(_pins) > MAX_PINS:
        _pins.popitem(last=False)


def _active_pin(key, now):
    entry = _pins.get(key)
    if entry is None:
        return None
    model_id, expires_at = entry
    if expires_at <= now:
        _pins.pop(key, None)
        return None
    return model_id


def _percent(value):
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return max(0.0, float(value))
    return 0.0


def update_deployment_usage(usage_by_deployment, active_ids=None, source=None):
    if isinstance(usage_by_deployment, dict):
        for model_id, windows in usage_by_deployment.items():
            if not model_id or not isinstance(windows, dict):
                continue
            key = str(model_id)
            _usage_by_deployment[key] = {
                "rolling": _percent(windows.get("rolling")),
                "weekly": _percent(windows.get("weekly")),
                "monthly": _percent(windows.get("monthly")),
            }
            _usage_source[key] = source
    if active_ids is not None:
        keep = {str(model_id) for model_id in active_ids if model_id}
        stale = [
            model_id
            for model_id in _usage_by_deployment
            if model_id not in keep and _usage_source.get(model_id) == source
        ]
        for model_id in stale:
            _usage_by_deployment.pop(model_id, None)
            _usage_source.pop(model_id, None)


def _active_pin_counts(now):
    _evict(now)
    counts = {}
    for model_id, _ in _pins.values():
        counts[model_id] = counts.get(model_id, 0) + 1
    return counts


def _deployment_load_score(model_id, pin_counts):
    windows = _usage_by_deployment.get(model_id)
    quota_score = 0.0
    if windows:
        quota_score = (
            windows["rolling"] * ROLLING_WEIGHT
            + max(windows["weekly"], windows["monthly"]) * LONG_WINDOW_WEIGHT
        )
    return quota_score + pin_counts.get(model_id, 0) * ACTIVE_PIN_WEIGHT


def _least_loaded_deployments(healthy, now):
    if len(healthy) <= 1:
        return healthy
    pin_counts = _active_pin_counts(now)
    if not _usage_by_deployment and not pin_counts:
        return healthy
    scored = [
        (_deployment_load_score(_deployment_id(deployment), pin_counts), index, deployment)
        for index, deployment in enumerate(healthy)
    ]
    lowest = min(score for score, _, _ in scored)
    band = [
        item
        for item in scored
        if item[0] <= lowest + LOAD_BAND_SLACK
    ]
    band.sort(key=lambda item: (item[0], item[1]))
    return [deployment for _, _, deployment in band]


async def _patched_async_get_healthy_deployments(self, model, request_kwargs, *args, **kwargs):
    healthy = await _original_async_get_healthy_deployments(
        self, model, request_kwargs, *args, **kwargs
    )
    if not isinstance(request_kwargs, dict):
        return healthy
    if kwargs.get("health_check_probe") or kwargs.get("specific_deployment"):
        return healthy
    if (
        not isinstance(healthy, list)
        or not healthy
        or not _is_pool_group_deployments(healthy)
    ):
        return healthy
    now = time.monotonic()
    session_id = _session_id(request_kwargs)
    caller_scope = _caller_scope(request_kwargs)
    previous_response_id = request_kwargs.get("previous_response_id")
    if previous_response_id:
        response_model_id = _decode_previous_response_id(previous_response_id)
        if response_model_id:
            for deployment in healthy:
                if _deployment_id(deployment) == response_model_id:
                    if session_id:
                        _store_pin((model, caller_scope, session_id), response_model_id, now)
                    counters["hit"] += 1
                    request_kwargs["_pool_affinity_hit"] = True
                    return [deployment]
            request_kwargs["_pool_affinity_rebind"] = True
            return _least_loaded_deployments(healthy, now)
    if session_id:
        key = (model, caller_scope, session_id)
        pinned = _active_pin(key, now)
        if pinned is not None:
            for deployment in healthy:
                if _deployment_id(deployment) == pinned:
                    _store_pin(key, pinned, now)
                    counters["hit"] += 1
                    request_kwargs["_pool_affinity_hit"] = True
                    return [deployment]
            request_kwargs["_pool_affinity_rebind"] = True
            return _least_loaded_deployments(healthy, now)
    return _least_loaded_deployments(healthy, now)


async def _patched_async_get_available_deployment(self, model, request_kwargs, *args, **kwargs):
    rk = request_kwargs if isinstance(request_kwargs, dict) else {}
    rk.pop("_pool_affinity_hit", None)
    rk.pop("_pool_affinity_rebind", None)
    deployment = await _original_async_get_available_deployment(
        self, model, request_kwargs, *args, **kwargs
    )
    if isinstance(deployment, dict) and _is_pool_deployment(deployment):
        hit = rk.pop("_pool_affinity_hit", False)
        rebind = rk.pop("_pool_affinity_rebind", False)
        session_id = _session_id(rk)
        if session_id and not hit:
            model_id = _deployment_id(deployment)
            if model_id:
                _store_pin(
                    (model, _caller_scope(rk), session_id), model_id, time.monotonic()
                )
                counters["rebind" if rebind else "miss"] += 1
        elif rebind and not hit:
            counters["rebind"] += 1
    return deployment


def _router_class():
    try:
        from litellm.router import Router

        return Router
    except Exception:
        pass
    import litellm

    return litellm.Router


def install_pool_affinity():
    global _original_async_get_healthy_deployments, _original_async_get_available_deployment
    router = _router_class()
    if (
        getattr(router, "async_get_healthy_deployments", None)
        is not _patched_async_get_healthy_deployments
    ):
        _original_async_get_healthy_deployments = router.async_get_healthy_deployments
        router.async_get_healthy_deployments = _patched_async_get_healthy_deployments
    if (
        getattr(router, "_async_get_available_deployment", None)
        is not _patched_async_get_available_deployment
    ):
        _original_async_get_available_deployment = router._async_get_available_deployment
        router._async_get_available_deployment = _patched_async_get_available_deployment
    print(
        "pool affinity: pinning pool sessions for 600s with failover rebind",
        file=sys.stderr,
    )
