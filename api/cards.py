"""Input validation for photocards (pure functions, easy to test)."""

STATUSES = ("have", "wanted", "trade")
CONTENT_TYPES = ("image/jpeg", "image/png", "image/webp")
MAX_TEXT = 60


class ValidationError(Exception):
    pass


def _text(data: dict, field: str, required: bool = True) -> str:
    value = data.get(field, "")
    if not isinstance(value, str):
        raise ValidationError(f"{field} must be text")
    value = value.strip()
    if required and not value:
        raise ValidationError(f"{field} is required")
    if len(value) > MAX_TEXT:
        raise ValidationError(f"{field} is longer than {MAX_TEXT} characters")
    return value


def parse_status(data: dict) -> str:
    status = data.get("status")
    if status not in STATUSES:
        raise ValidationError(f"status must be one of {', '.join(STATUSES)}")
    return status


def parse_new_card(data) -> dict:
    if not isinstance(data, dict):
        raise ValidationError("body must be a JSON object")
    content_type = data.get("contentType")
    if content_type not in CONTENT_TYPES:
        raise ValidationError("only JPEG, PNG or WebP images are allowed")
    return {
        "group": _text(data, "group"),
        "member": _text(data, "member"),
        "album": _text(data, "album", required=False),
        "status": parse_status(data),
        "contentType": content_type,
    }
