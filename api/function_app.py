import json
import logging
import os
import uuid
from datetime import datetime, timezone

import azure.functions as func
from azure.cosmos.exceptions import CosmosResourceNotFoundError

import cards
import clouds
import security

app = func.FunctionApp(http_auth_level=func.AuthLevel.ANONYMOUS)

MAX_UPLOAD_BYTES = 5 * 1024 * 1024
URL_TTL = 600


def reply(body=None, status=200):
    return func.HttpResponse(
        None if body is None else json.dumps(body),
        status_code=status,
        mimetype="application/json",
    )


def authenticated(handler):
    """Validate the Entra ID token and pass the user id to the handler."""

    def wrapper(req: func.HttpRequest) -> func.HttpResponse:
        try:
            user_id = security.user_id_from_token(req.headers.get("Authorization"))
        except security.AuthError as exc:
            return reply({"error": str(exc)}, 401)
        try:
            return handler(req, user_id)
        except cards.ValidationError as exc:
            return reply({"error": str(exc)}, 400)
        except CosmosResourceNotFoundError:
            return reply({"error": "card not found"}, 404)

    wrapper.__name__ = handler.__name__
    return wrapper


def body_of(req):
    try:
        return req.get_json()
    except ValueError as exc:
        raise cards.ValidationError("body must be JSON") from exc


def object_keys(user_id, card_id):
    return f"uploads/{user_id}/{card_id}", f"thumbs/{user_id}/{card_id}.jpg"


def public_view(item):
    view = {k: item[k] for k in ("id", "group", "member", "album", "status", "state", "createdAt")}
    if item["state"] == "ready":
        _, thumb_key = object_keys(item["userId"], item["id"])
        view["thumbnailUrl"] = clouds.s3().generate_presigned_url(
            "get_object",
            Params={"Bucket": os.environ["S3_BUCKET"], "Key": thumb_key},
            ExpiresIn=URL_TTL,
        )
    return view


@app.route(route="cards", methods=["GET"])
@authenticated
def list_cards(req, user_id):
    items = clouds.container().query_items(
        "SELECT * FROM c ORDER BY c.createdAt DESC", partition_key=user_id
    )
    return reply([public_view(item) for item in items])


@app.route(route="cards", methods=["POST"])
@authenticated
def create_card(req, user_id):
    data = cards.parse_new_card(body_of(req))
    content_type = data.pop("contentType")
    card_id = str(uuid.uuid4())
    upload_key, _ = object_keys(user_id, card_id)

    clouds.container().create_item(
        {
            **data,
            "id": card_id,
            "userId": user_id,
            "state": "processing",
            "createdAt": datetime.now(timezone.utc).isoformat(),
        }
    )
    upload = clouds.s3().generate_presigned_post(
        os.environ["S3_BUCKET"],
        upload_key,
        Fields={"Content-Type": content_type},
        Conditions=[
            {"Content-Type": content_type},
            ["content-length-range", 1, MAX_UPLOAD_BYTES],
        ],
        ExpiresIn=URL_TTL,
    )
    return reply({"id": card_id, "upload": upload}, 201)


@app.route(route="cards/{card_id}", methods=["PATCH"])
@authenticated
def update_card(req, user_id):
    status = cards.parse_status(body_of(req) or {})
    item = clouds.container().patch_item(
        req.route_params["card_id"],
        partition_key=user_id,
        patch_operations=[{"op": "set", "path": "/status", "value": status}],
    )
    return reply(public_view(item))


@app.route(route="cards/{card_id}", methods=["DELETE"])
@authenticated
def delete_card(req, user_id):
    card_id = req.route_params["card_id"]
    clouds.container().delete_item(card_id, partition_key=user_id)
    for key in object_keys(user_id, card_id):
        clouds.s3().delete_object(Bucket=os.environ["S3_BUCKET"], Key=key)
    return reply(status=204)


@app.route(route="internal/thumbnail", methods=["POST"])
def thumbnail_ready(req: func.HttpRequest) -> func.HttpResponse:
    """Called by the AWS Lambda function; authenticated with an HMAC signature."""
    raw = req.get_body()
    if not security.verify_signature(
        clouds.callback_secret(),
        req.headers.get("X-Timestamp"),
        req.headers.get("X-Signature"),
        raw,
    ):
        return reply({"error": "bad signature"}, 401)

    data = json.loads(raw)
    state = "ready" if data["ok"] else "failed"
    try:
        clouds.container().patch_item(
            data["cardId"],
            partition_key=data["userId"],
            patch_operations=[{"op": "set", "path": "/state", "value": state}],
        )
    except CosmosResourceNotFoundError:
        logging.warning("card %s no longer exists", data["cardId"])
    return reply(status=204)
