import sys

from litellm.litellm_core_utils import streaming_chunk_builder_utils

_original_stream_builder_response_cost = streaming_chunk_builder_utils._stream_builder_response_cost
_original_stamp_streaming_usage_cost = streaming_chunk_builder_utils._stamp_streaming_usage_cost

OWN_USAGE_COST_PROVIDERS = frozenset({"xai", "perplexity", "opencode_go"})
UPSTREAM_USAGE_COST = "upstream_usage_cost"


def _provider(logging_obj):
    if logging_obj is None:
        return None
    return logging_obj.model_call_details.get("custom_llm_provider")


def _custom_priced(logging_obj):
    return logging_obj is not None and getattr(logging_obj, "custom_pricing", False) is True


def _numeric(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def _patched_stream_builder_response_cost(response, logging_obj):
    if not _custom_priced(logging_obj) or _provider(logging_obj) in OWN_USAGE_COST_PROVIDERS:
        return _original_stream_builder_response_cost(response, logging_obj)
    hidden = getattr(response, "_hidden_params", None)
    if isinstance(hidden, dict) and UPSTREAM_USAGE_COST in hidden:
        usage_cost = _numeric(getattr(getattr(response, "usage", None), "cost", None))
        if usage_cost is not None:
            return usage_cost
    return None


def _patched_stamp_streaming_usage_cost(usage, response, logging_obj):
    if not _custom_priced(logging_obj):
        return _original_stamp_streaming_usage_cost(usage, response, logging_obj)
    if _provider(logging_obj) in OWN_USAGE_COST_PROVIDERS and _numeric(getattr(usage, "cost", None)) is not None:
        return _original_stamp_streaming_usage_cost(usage, response, logging_obj)
    hidden = getattr(response, "_hidden_params", None)
    upstream_cost = _numeric(getattr(usage, "cost", None))
    if isinstance(hidden, dict):
        hidden.pop("response_cost", None)
    try:
        computed_cost = logging_obj.response_cost_calculator(result=response)
    except Exception:
        return
    if isinstance(computed_cost, bool) or not isinstance(computed_cost, (int, float)) or computed_cost < 0:
        return
    if computed_cost > 0 or upstream_cost is not None:
        if isinstance(hidden, dict):
            hidden["response_cost"] = float(computed_cost)
            hidden[UPSTREAM_USAGE_COST] = upstream_cost
        setattr(usage, "cost", float(computed_cost))


def install_stream_cost():
    streaming_chunk_builder_utils._stream_builder_response_cost = _patched_stream_builder_response_cost
    streaming_chunk_builder_utils._stamp_streaming_usage_cost = _patched_stamp_streaming_usage_cost
    print("stream cost: custom-priced streams bill deployment rates over placeholder usage.cost", file=sys.stderr)
