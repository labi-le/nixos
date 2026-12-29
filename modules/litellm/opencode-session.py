import hashlib

import litellm
from litellm.integrations.custom_logger import CustomLogger

SESSION_HEADER = "x-opencode-session"
MAX_SESSION_LENGTH = 200
MAX_TEXT_LENGTH = 4096
CLIENT_SESSION_HEADERS = (
    "x-litellm-session-id",
    "x-session-id",
    "session-id",
    "x-claude-code-session-id",
)
RESPONSE_CALL_TYPES = {"responses", "aresponses", "_aresponses_websocket"}
GENERATED_SESSION_KEYS = (
    "litellm_session_id_generated",
    "_litellm_session_id_generated",
)
MANAGEMENT_CALL_TYPES = {
    "aget_responses",
    "adelete_responses",
    "acancel_responses",
    "alist_input_items",
    "acompact_responses",
}

counters = {"client": 0, "derived": 0, "fallback": 0}


def _request_headers(data):
    headers = (data.get("proxy_server_request") or {}).get("headers") or {}
    return headers if isinstance(headers, dict) else {}


def _header_value(headers, target):
    for name, value in headers.items():
        if str(name).lower() == target:
            if value is None:
                return None
            session = str(value).strip()[:MAX_SESSION_LENGTH]
            return session or None
    return None


def _metadata_dicts(data):
    result = []
    for name in ("metadata", "litellm_metadata"):
        value = data.get(name)
        if isinstance(value, dict):
            result.append(value)
    return result


def client_session(data):
    return _header_value(_request_headers(data), SESSION_HEADER)


def proxy_session(data):
    metas = _metadata_dicts(data)
    generated = any(
        meta.get(key) for meta in metas for key in GENERATED_SESSION_KEYS
    )
    if not generated:
        value = data.get("litellm_session_id")
        if value:
            session = str(value).strip()[:MAX_SESSION_LENGTH]
            if session:
                return session
        for meta in metas:
            value = meta.get("session_id")
            if value:
                session = str(value).strip()[:MAX_SESSION_LENGTH]
                if session:
                    return session
    headers = _request_headers(data)
    for name in CLIENT_SESSION_HEADERS:
        session = _header_value(headers, name)
        if session:
            return session
    return None


def _extract_content_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for part in content:
            if isinstance(part, str):
                parts.append(part)
            elif isinstance(part, dict):
                text = part.get("text")
                if isinstance(text, str):
                    parts.append(text)
        return "\n".join(parts)
    return ""


def _message_text(message):
    if not isinstance(message, dict):
        return ""
    return _extract_content_text(message.get("content"))


def _collect_messages(data):
    items = []
    messages = data.get("messages")
    if isinstance(messages, list):
        items.extend(messages)
    payload = data.get("input")
    if isinstance(payload, list):
        items.extend(payload)
    return items


def _prefix_texts(data):
    system_text = ""
    user_text = ""
    for message in _collect_messages(data):
        if not isinstance(message, dict):
            continue
        role = message.get("role")
        if role in ("system", "developer") and not system_text:
            text = _message_text(message)
            if text:
                system_text = text
        elif role == "user" and not user_text:
            text = _message_text(message)
            if text:
                user_text = text
        if system_text and user_text:
            break
    if not system_text:
        system_text = _extract_content_text(data.get("system"))
    if not system_text:
        instructions = data.get("instructions")
        if isinstance(instructions, str):
            system_text = instructions
    if not user_text:
        payload = data.get("input")
        if isinstance(payload, str):
            user_text = payload
    return system_text[:MAX_TEXT_LENGTH], user_text[:MAX_TEXT_LENGTH]


def caller_identity(user_api_key_dict, data):
    sources = [user_api_key_dict] + _metadata_dicts(data)
    for source in sources:
        if not isinstance(source, dict):
            continue
        for field in ("user_api_key_hash", "user_api_key_alias"):
            value = source.get(field)
            if value:
                return str(value)
    return ""


def derived_session(data, user_api_key_dict):
    if data.get("previous_response_id"):
        return None
    system_text, user_text = _prefix_texts(data)
    if not user_text.strip():
        return None
    identity = caller_identity(user_api_key_dict, data)
    payload = f"{identity}\0{system_text}\0{user_text}".encode()
    digest = hashlib.sha256(payload).hexdigest()
    return f"{digest[:8]}-{digest[8:12]}-{digest[12:16]}-{digest[16:20]}-{digest[20:32]}"


def resolve_session(data, user_api_key_dict):
    session = client_session(data)
    if session:
        return session, "client"
    session = proxy_session(data)
    if session:
        return session, "client"
    session = derived_session(data, user_api_key_dict)
    if session:
        return session, "derived"
    return None, None


class SessionForwarder(CustomLogger):
    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        kind = str(call_type)
        if kind in MANAGEMENT_CALL_TYPES:
            return data
        if (
            "completion" not in kind
            and kind not in RESPONSE_CALL_TYPES
            and kind != "anthropic_messages"
        ):
            return data
        session, source = resolve_session(data, user_api_key_dict)
        if session is None:
            counters["fallback"] += 1
            return data
        counters[source] += 1
        headers = dict(data.get("extra_headers") or {})
        headers[SESSION_HEADER] = session
        data["extra_headers"] = headers
        metas = _metadata_dicts(data)
        generated = any(
            meta.get(key) for meta in metas for key in GENERATED_SESSION_KEYS
        )
        replace = generated or not data.get("litellm_session_id")
        if replace:
            data["litellm_session_id"] = session
        for meta in metas:
            if replace or not meta.get("session_id"):
                meta["session_id"] = session
            if generated:
                for key in GENERATED_SESSION_KEYS:
                    meta.pop(key, None)
        return data


def install_session_forwarder():
    litellm.logging_callback_manager.add_litellm_callback(SessionForwarder())
