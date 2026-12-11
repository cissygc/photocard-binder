#!/usr/bin/env bash
# Deploy API code and front end. Needs: az login, an initialised infra/azure, GA_MEASUREMENT_ID (optional).
set -euo pipefail
cd "$(dirname "$0")/.."
tf() { terraform -chdir=infra/azure output -raw "$1"; }

mkdir -p build
rm -f build/api.zip
(cd api && zip -qr ../build/api.zip . -x 'tests/*' '*__pycache__*' '.venv/*' 'local.settings.json')
az functionapp deployment source config-zip \
  --resource-group rg-photocards --name "$(tf function_app_name)" \
  --src build/api.zip --build-remote true --output none

cat > frontend/public/config.json <<JSON
{
  "tenantId": "$(tf tenant_id)",
  "spaClientId": "$(tf spa_client_id)",
  "apiScope": "api://$(tf api_client_id)/access_as_user",
  "apiUrl": "$(tf api_url)",
  "gaMeasurementId": "${GA_MEASUREMENT_ID:-}"
}
JSON
(cd frontend && npm ci --silent && npm run build)
az storage blob upload-batch --auth-mode login --account-name "$(tf web_storage_account)" \
  --destination '$web' --source frontend/dist --overwrite --output none
echo "Deployed: $(tf web_url)"
