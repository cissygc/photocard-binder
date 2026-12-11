"""Token validation (Entra ID) and signature check for the AWS -> Azure callback."""
import hashlib
import hmac
import os
import time
from functools import lru_cache

import jwt

REQUIRED_SCOPE = "access_as_user"
MAX_CLOCK_SKEW = 300


class AuthError(Exception):
    pass


@lru_cache
def _jwks_client(tenant_id: str) -> jwt.PyJWKClient:
    return jwt.PyJWKClient(f"https://login.microsoftonline.com/{tenant_id}/discovery/v2.0/keys")


def user_id_from_token(authorization: str) -> str:
    """Validate a bearer token and return the user's object id."""
    scheme, _, token = (authorization or "").partition(" ")
    if scheme.lower() != "bearer" or not token:
        raise AuthError("missing bearer token")

    tenant_id = os.environ["TENANT_ID"]
    try:
        key = _jwks_client(tenant_id).get_signing_key_from_jwt(token).key
        claims = jwt.decode(
            token,
            key,
            algorithms=["RS256"],
            audience=os.environ["API_CLIENT_ID"],
            issuer=f"https://login.microsoftonline.com/{tenant_id}/v2.0",
            options={"require": ["exp", "iss", "aud", "oid"]},
        )
    except jwt.PyJWTError as exc:
        raise AuthError("invalid token") from exc

    if REQUIRED_SCOPE not in claims.get("scp", "").split():
        raise AuthError("missing scope")
    return claims["oid"]


def sign(secret: str, timestamp: str, body: bytes) -> str:
    return hmac.new(secret.encode(), timestamp.encode() + b"." + body, hashlib.sha256).hexdigest()


def verify_signature(secret: str, timestamp: str, signature: str, body: bytes) -> bool:
    try:
        age = abs(time.time() - int(timestamp))
    except (TypeError, ValueError):
        return False
    if age > MAX_CLOCK_SKEW:
        return False
    return hmac.compare_digest(sign(secret, timestamp, body), signature or "")
