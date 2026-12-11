"""Clients for Cosmos DB, Key Vault and (from Azure) AWS. No static keys anywhere."""
import os
import time
from functools import lru_cache

import boto3
from azure.cosmos import CosmosClient
from azure.identity import ManagedIdentityCredential
from azure.keyvault.secrets import SecretClient
from botocore.config import Config


@lru_cache
def _identity() -> ManagedIdentityCredential:
    return ManagedIdentityCredential(client_id=os.environ["IDENTITY_CLIENT_ID"])


@lru_cache
def container():
    client = CosmosClient(os.environ["COSMOS_ENDPOINT"], credential=_identity())
    return client.get_database_client("photocards").get_container_client("cards")


@lru_cache
def callback_secret() -> str:
    client = SecretClient(os.environ["KEY_VAULT_URL"], credential=_identity())
    return client.get_secret("callback-secret").value


_s3 = {"client": None, "expires": 0.0}


def s3():
    """S3 client using temporary credentials obtained through OIDC federation."""
    if _s3["client"] and time.time() < _s3["expires"] - 900:
        return _s3["client"]

    region = os.environ["AWS_REGION_NAME"]
    token = _identity().get_token(os.environ["AWS_FEDERATION_SCOPE"]).token
    sts = boto3.client("sts", region_name=region)
    creds = sts.assume_role_with_web_identity(
        RoleArn=os.environ["AWS_ROLE_ARN"],
        RoleSessionName="photocards-api",
        WebIdentityToken=token,
        DurationSeconds=3600,
    )["Credentials"]

    _s3["client"] = boto3.client(
        "s3",
        region_name=region,
        endpoint_url=f"https://s3.{region}.amazonaws.com",
        aws_access_key_id=creds["AccessKeyId"],
        aws_secret_access_key=creds["SecretAccessKey"],
        aws_session_token=creds["SessionToken"],
        config=Config(signature_version="s3v4", s3={"addressing_style": "virtual"}),
    )
    _s3["expires"] = creds["Expiration"].timestamp()
    return _s3["client"]
