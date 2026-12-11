"""Triggered by S3 ObjectCreated: make a thumbnail, then tell the Azure API."""
import hashlib
import hmac
import io
import json
import logging
import os
import time
import urllib.request
from functools import lru_cache
from urllib.parse import unquote_plus

from PIL import Image, ImageOps

log = logging.getLogger()
log.setLevel(logging.INFO)

THUMB_SIZE = (400, 600)
MAX_PIXELS = 40_000_000


@lru_cache
def _client(name):
    import boto3  # provided by the Lambda runtime

    return boto3.client(name)


@lru_cache
def _secret():
    return _client("secretsmanager").get_secret_value(SecretId=os.environ["SECRET_ARN"])["SecretString"]


def parse_key(key):
    """uploads/<userId>/<cardId> -> (userId, cardId)"""
    parts = key.split("/")
    if len(parts) != 3 or parts[0] != "uploads":
        raise ValueError(f"unexpected key: {key}")
    return parts[1], parts[2]


def make_thumbnail(data: bytes) -> bytes:
    with Image.open(io.BytesIO(data)) as img:
        if img.width * img.height > MAX_PIXELS:
            raise ValueError("image too large")
        img = ImageOps.exif_transpose(img).convert("RGB")
        img.thumbnail(THUMB_SIZE)
        out = io.BytesIO()
        img.save(out, "JPEG", quality=85)  # re-encoding also drops EXIF/GPS data
        return out.getvalue()


def notify(user_id, card_id, ok):
    body = json.dumps({"userId": user_id, "cardId": card_id, "ok": ok}).encode()
    timestamp = str(int(time.time()))
    signature = hmac.new(_secret().encode(), timestamp.encode() + b"." + body, hashlib.sha256).hexdigest()
    request = urllib.request.Request(
        os.environ["CALLBACK_URL"],
        data=body,
        headers={"Content-Type": "application/json", "X-Timestamp": timestamp, "X-Signature": signature},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=60) as response:
        log.info("callback returned %s", response.status)


def handler(event, context):
    for record in event["Records"]:
        bucket = record["s3"]["bucket"]["name"]
        key = unquote_plus(record["s3"]["object"]["key"])
        user_id, card_id = parse_key(key)

        data = _client("s3").get_object(Bucket=bucket, Key=key)["Body"].read()
        try:
            thumb = make_thumbnail(data)
        except Exception:
            log.exception("could not process %s", key)
            notify(user_id, card_id, False)
            continue

        _client("s3").put_object(
            Bucket=bucket, Key=f"thumbs/{user_id}/{card_id}.jpg", Body=thumb, ContentType="image/jpeg"
        )
        notify(user_id, card_id, True)
