import os
import sys

import litellm
from litellm.integrations.custom_logger import CustomLogger
from litellm.proxy._types import ProxyException

MODEL = "gemini-4-argon"
DEFAULT_ALLOWED = "labile,pr-reviewer,murmur-pr-reviewer,buer-agent"


def _allowed_aliases():
    raw = os.environ.get("ARGON_ALLOWED_ALIASES", DEFAULT_ALLOWED)
    return {alias.strip() for alias in raw.split(",") if alias.strip()}


class ArgonAccess(CustomLogger):
    def __init__(self):
        self.allowed = _allowed_aliases()

    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        requested = (data or {}).get("model")
        if not isinstance(requested, str) or requested.split("/")[-1] != MODEL:
            return data
        if (user_api_key_dict.key_alias or "") in self.allowed:
            return data
        if str(user_api_key_dict.user_role or "") in ("proxy_admin", "proxy_admin_viewer"):
            return data
        raise ProxyException(
            message=(
                f"{MODEL} is reserved for the master key and the aliases "
                f"{', '.join(sorted(self.allowed))}"
            ),
            type="invalid_request_error",
            param=None,
            code=403,
        )


def install_argon_access():
    guard = ArgonAccess()
    litellm.logging_callback_manager.add_litellm_callback(guard)
    print(
        f"argon access: {MODEL} limited to the master key and aliases {sorted(guard.allowed)}",
        file=sys.stderr,
    )
