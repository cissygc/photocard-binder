import io
import os
import sys
import time

import pytest
from PIL import Image

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
sys.path[:0] = [os.path.join(ROOT, "api"), os.path.join(ROOT, "lambda", "thumbnail")]

import cards  # noqa: E402
import handler  # noqa: E402
import security  # noqa: E402

VALID = {"group": "G", "member": "M", "status": "have", "contentType": "image/png"}


def test_valid_card():
    assert cards.parse_new_card(VALID)["album"] == ""


@pytest.mark.parametrize("change", [{"group": " "}, {"status": "x"}, {"contentType": "text/html"}, {"member": "a" * 61}])
def test_invalid_card(change):
    with pytest.raises(cards.ValidationError):
        cards.parse_new_card({**VALID, **change})


def test_signature_roundtrip_and_tampering():
    now = str(int(time.time()))
    sig = security.sign("s", now, b"body")
    assert security.verify_signature("s", now, sig, b"body")
    assert not security.verify_signature("s", now, sig, b"other")
    old = str(int(time.time()) - 1000)
    assert not security.verify_signature("s", old, security.sign("s", old, b"body"), b"body")


def test_missing_token_rejected():
    with pytest.raises(security.AuthError):
        security.user_id_from_token(None)


def test_thumbnail_is_small_jpeg():
    source = io.BytesIO()
    Image.new("RGBA", (1200, 1800), "pink").save(source, "PNG")
    with Image.open(io.BytesIO(handler.make_thumbnail(source.getvalue()))) as thumb:
        assert thumb.format == "JPEG" and thumb.width <= 400 and thumb.height <= 600


def test_parse_key():
    assert handler.parse_key("uploads/u/c") == ("u", "c")
    with pytest.raises(ValueError):
        handler.parse_key("thumbs/u/c.jpg")
