from litellm.types.utils import TranscriptionResponse

_original_model_dump = TranscriptionResponse.model_dump


def _strip_nulls(value):
    if isinstance(value, dict):
        return {key: _strip_nulls(item) for key, item in value.items() if item is not None}
    if isinstance(value, list):
        return [_strip_nulls(item) for item in value]
    return value


def _model_dump_without_nulls(self, *args, **kwargs):
    kwargs["exclude_none"] = True
    return _strip_nulls(_original_model_dump(self, *args, **kwargs))


def install_stt_response():
    TranscriptionResponse.model_dump = _model_dump_without_nulls
