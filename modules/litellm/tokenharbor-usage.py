import asyncio
import os
import time

import httpx

KEY_ENV_PREFIX = "LITELLM_TOKENHARBOR_KEY_"
POOL_API_BASE = "https://tokenharbor.ai/v1"
USAGE_URL = os.environ.get(
    "TOKENHARBOR_USAGE_URL", "https://tokenharbor.ai/api/cli/free-tier"
)
SYNC_INTERVAL_SECONDS = int(os.environ.get("TOKENHARBOR_USAGE_SYNC_SECONDS", "120"))
COOLDOWN_SECONDS = int(os.environ.get("TOKENHARBOR_USAGE_COOLDOWN_SECONDS", "600"))
LIMIT_PERCENT = float(os.environ.get("TOKENHARBOR_USAGE_LIMIT_PERCENT", "100"))
USER_AGENT = os.environ.get("TOKENHARBOR_USAGE_USER_AGENT", "litellm")
MIN_INTERVAL_SECONDS = float(
    os.environ.get("TOKENHARBOR_USAGE_MIN_INTERVAL_SECONDS", "5")
)
MAX_ATTEMPTS = int(os.environ.get("TOKENHARBOR_USAGE_MAX_ATTEMPTS", "5"))

_task = None
_last_allowance_at = 0.0
_allowance_lock = asyncio.Lock()


def pool_env_keys():
    return {
        name: value
        for name, value in os.environ.items()
        if name.startswith(KEY_ENV_PREFIX) and value
    }


def resolve_api_key(configured):
    if configured.startswith("os.environ/"):
        return os.environ.get(configured.split("/", 1)[1], "")
    return configured


def exhausted_reason(allowance):
    if allowance.get("models_enabled") is False:
        return "models_disabled"
    if allowance.get("free_unavailable") is True:
        return "free_unavailable"
    if allowance.get("exhausted") is True:
        return "exhausted"
    used_pct = allowance.get("used_pct")
    if isinstance(used_pct, (int, float)) and not isinstance(used_pct, bool):
        if used_pct >= LIMIT_PERCENT:
            return "used_pct"
    return None


def retry_after_seconds(value, default=5.0):
    try:
        return max(float(value), 1.0)
    except (TypeError, ValueError):
        return default


async def fetch_allowance(client, key):
    global _last_allowance_at
    async with _allowance_lock:
        for attempt in range(MAX_ATTEMPTS):
            wait = MIN_INTERVAL_SECONDS - (time.monotonic() - _last_allowance_at)
            if wait > 0:
                await asyncio.sleep(wait)
            try:
                response = await client.get(
                    USAGE_URL,
                    headers={
                        "Authorization": f"Bearer {key}",
                        "User-Agent": USER_AGENT,
                    },
                )
            except Exception:
                _last_allowance_at = time.monotonic()
                if attempt + 1 < MAX_ATTEMPTS:
                    await asyncio.sleep(2)
                    continue
                raise
            _last_allowance_at = time.monotonic()
            if response.status_code == 429 and attempt + 1 < MAX_ATTEMPTS:
                await asyncio.sleep(
                    retry_after_seconds(response.headers.get("Retry-After"))
                )
                continue
            response.raise_for_status()
            return response.json() or {}
        raise RuntimeError("tokenharbor allowance retries exhausted")


def model_ids_by_key():
    from litellm.proxy.proxy_server import llm_router

    if llm_router is None:
        return {}
    mapping = {}
    for deployment in llm_router.model_list:
        params = deployment.get("litellm_params") or {}
        info = deployment.get("model_info") or {}
        model_id = info.get("id")
        if params.get("api_base") != POOL_API_BASE and "tokenharbor" not in (
            info.get("access_groups") or []
        ):
            continue
        api_key = resolve_api_key(str(params.get("api_key") or ""))
        if not (api_key and model_id):
            continue
        mapping.setdefault(api_key, []).append(model_id)
    return mapping


def publish_deployment_usage(usage_by_deployment, active_ids):
    try:
        from pool_affinity import update_deployment_usage

        update_deployment_usage(
            usage_by_deployment, active_ids=active_ids, source="tokenharbor"
        )
    except Exception:
        pass


def ensure_task():
    global _task
    if _task is None or _task.done():
        _task = asyncio.create_task(_sync_forever())


async def _sync_forever():
    while True:
        try:
            await sync_once()
        except Exception:
            pass
        await asyncio.sleep(SYNC_INTERVAL_SECONDS)


async def sync_once():
    from litellm.proxy.proxy_server import llm_router

    keys = pool_env_keys()
    if llm_router is None or not keys:
        return
    model_ids = model_ids_by_key()
    if not model_ids:
        return
    active_ids = [
        model_id for key_model_ids in model_ids.values() for model_id in key_model_ids
    ]
    usage_by_deployment = {}
    async with httpx.AsyncClient(timeout=10) as client:
        for key in keys.values():
            key_model_ids = model_ids.get(key) or []
            if not key_model_ids:
                continue
            try:
                allowance = await fetch_allowance(client, key)
            except Exception:
                continue
            reason = exhausted_reason(allowance)
            if reason is not None:
                for model_id in key_model_ids:
                    llm_router.cooldown_cache.add_deployment_to_cooldown(
                        model_id=model_id,
                        original_exception=Exception(
                            f"tokenharbor allowance {reason}"
                        ),
                        exception_status=429,
                        cooldown_time=COOLDOWN_SECONDS,
                    )
            raw_pct = allowance.get("used_pct")
            if isinstance(raw_pct, (int, float)) and not isinstance(raw_pct, bool):
                used_pct = raw_pct
            else:
                used_pct = 100 if reason is not None else 0
            for model_id in key_model_ids:
                usage_by_deployment[model_id] = {
                    "rolling": 0,
                    "weekly": used_pct,
                    "monthly": 0,
                }
    publish_deployment_usage(usage_by_deployment, active_ids)


def install_tokenharbor_usage():
    ensure_task()
