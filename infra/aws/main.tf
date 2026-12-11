terraform {
  required_version = ">= 1.10"
  required_providers {
    aws     = { source = "hashicorp/aws", version = "~> 6.0" }
    archive = { source = "hashicorp/archive", version = "~> 2.4" }
  }
  backend "s3" {
    key          = "aws.tfstate"
    region       = "eu-north-1"
    use_lockfile = true
    # bucket is passed with -backend-config
  }
}

provider "aws" {
  region = var.aws_region
}

variable "aws_region" {
  type    = string
  default = "eu-north-1"
}
variable "tfstate_storage_account" { type = string }

data "aws_caller_identity" "current" {}

data "terraform_remote_state" "azure" {
  backend = "azurerm"
  config = {
    resource_group_name  = "rg-photocards-ops"
    storage_account_name = var.tfstate_storage_account
    container_name       = "tfstate"
    key                  = "azure.tfstate"
    use_azuread_auth     = true
  }
}

locals {
  azure  = data.terraform_remote_state.azure.outputs
  issuer = "sts.windows.net/${local.azure.tenant_id}/"
  bucket = "photocards-${data.aws_caller_identity.current.account_id}-${var.aws_region}"
}

# ---------- Object storage (private) ----------
resource "aws_s3_bucket" "photos" {
  bucket        = local.bucket
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "photos" {
  bucket                  = aws_s3_bucket.photos.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "photos" {
  bucket = aws_s3_bucket.photos.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_cors_configuration" "photos" {
  bucket = aws_s3_bucket.photos.id
  cors_rule {
    allowed_origins = [trimsuffix(local.azure.web_url, "/")]
    allowed_methods = ["POST", "GET"]
    allowed_headers = ["*"]
  }
}

# ---------- Role assumed by the Azure API (OIDC federation, no access keys) ----------
resource "aws_iam_openid_connect_provider" "entra" {
  url            = "https://${local.issuer}"
  client_id_list = [local.azure.aws_federation_uri]
}

resource "aws_iam_role" "api" {
  name = "photocards-api"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.entra.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.issuer}:aud" = local.azure.aws_federation_uri
          "${local.issuer}:sub" = local.azure.api_identity_principal_id
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "api" {
  name = "photos"
  role = aws_iam_role.api.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.photos.arn}/uploads/*" },
      { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.photos.arn}/thumbs/*" },
      { Effect = "Allow", Action = "s3:DeleteObject", Resource = "${aws_s3_bucket.photos.arn}/*" },
    ]
  })
}

# ---------- Secrets ----------
resource "aws_secretsmanager_secret" "callback" {
  name                    = "photocards-callback-secret"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "callback" {
  secret_id     = aws_secretsmanager_secret.callback.id
  secret_string = local.azure.callback_secret
}

# ---------- Event-driven function: S3 upload -> thumbnail ----------
data "archive_file" "thumbnail" {
  type        = "zip"
  source_dir  = "${path.module}/../../build/thumbnail" # scripts/build_lambda.sh
  output_path = "${path.module}/../../build/thumbnail.zip"
}

resource "aws_iam_role" "thumbnail" {
  name = "photocards-thumbnail"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_cloudwatch_log_group" "thumbnail" {
  name              = "/aws/lambda/photocards-thumbnail"
  retention_in_days = 7
}

resource "aws_iam_role_policy" "thumbnail" {
  name = "thumbnail"
  role = aws_iam_role.thumbnail.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "s3:GetObject", Resource = "${aws_s3_bucket.photos.arn}/uploads/*" },
      { Effect = "Allow", Action = "s3:PutObject", Resource = "${aws_s3_bucket.photos.arn}/thumbs/*" },
      { Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = aws_secretsmanager_secret.callback.arn },
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.thumbnail.arn}:*" },
    ]
  })
}

resource "aws_lambda_function" "thumbnail" {
  function_name    = "photocards-thumbnail"
  role             = aws_iam_role.thumbnail.arn
  runtime          = "python3.13"
  handler          = "handler.handler"
  filename         = data.archive_file.thumbnail.output_path
  source_code_hash = data.archive_file.thumbnail.output_base64sha256
  timeout          = 90
  memory_size      = 512

  environment {
    variables = {
      CALLBACK_URL = "${local.azure.api_url}/internal/thumbnail"
      SECRET_ARN   = aws_secretsmanager_secret.callback.arn
    }
  }

  depends_on = [aws_cloudwatch_log_group.thumbnail, aws_iam_role_policy.thumbnail]
}

resource "aws_lambda_permission" "s3" {
  statement_id   = "AllowS3"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.thumbnail.function_name
  principal      = "s3.amazonaws.com"
  source_arn     = aws_s3_bucket.photos.arn
  source_account = data.aws_caller_identity.current.account_id
}

resource "aws_s3_bucket_notification" "uploads" {
  bucket = aws_s3_bucket.photos.id
  lambda_function {
    lambda_function_arn = aws_lambda_function.thumbnail.arn
    events              = ["s3:ObjectCreated:*"]
    filter_prefix       = "uploads/"
  }
  depends_on = [aws_lambda_permission.s3]
}

output "photos_bucket" { value = aws_s3_bucket.photos.bucket }
