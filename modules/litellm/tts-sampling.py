import contextvars
from functools import wraps

import litellm.main as litellm_main
from litellm.llms.openai.openai import OpenAIChatCompletion

_tts_extra_body = contextvars.ContextVar("tts_sampling_extra_body", default=None)


def _wrap_speech(original):
    @wraps(original)
    def speech(*args, **kwargs):
        extra = {}
        for key in ("temperature", "top_p", "seed", "language", "repetition_penalty"):
            if key in kwargs:
                extra[key] = kwargs.pop(key)
        if not extra:
            return original(*args, **kwargs)
        token = _tts_extra_body.set(extra)
        try:
            return original(*args, **kwargs)
        finally:
            _tts_extra_body.reset(token)

    return speech


def _wrap_audio_speech(original):
    @wraps(original)
    def audio_speech(self, *args, **kwargs):
        extra = _tts_extra_body.get()
        optional_params = kwargs.get("optional_params")
        if extra and isinstance(optional_params, dict):
            merged = dict(optional_params)
            body = dict(merged.get("extra_body") or {})
            body.update(extra)
            merged["extra_body"] = body
            kwargs["optional_params"] = merged
        return original(self, *args, **kwargs)

    return audio_speech


def install_tts_sampling_params():
    litellm_main.speech = _wrap_speech(litellm_main.speech)
    OpenAIChatCompletion.audio_speech = _wrap_audio_speech(OpenAIChatCompletion.audio_speech)
