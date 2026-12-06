#!/usr/bin/env bash
set -Eeuo pipefail

# --------------------------------------------------
# Digital Twin deployment (Linux / GitHub Actions)
# --------------------------------------------------

ENVIRONMENT="${1:-dev}"
PROJECT_NAME="${2:-digital-twin}"
AWS_REGION="${DEFAULT_AWS_REGION:-ap-southeast-2}"

case "$ENVIRONMENT" in
  dev|test|prod) ;;
  *)
    echo "Unsupported environment: $ENVIRONMENT" >&2
    exit 1
    ;;
esac

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BACKEND_DIR="$PROJECT_ROOT/backend"
TERRAFORM_DIR="$PROJECT_ROOT/terraform"
FRONTEND_DIR="$PROJECT_ROOT/frontend"

for directory in "$BACKEND_DIR" "$TERRAFORM_DIR" "$FRONTEND_DIR"; do
  [[ -d "$directory" ]] || { echo "Missing directory: $directory" >&2; exit 1; }
done

for command in aws terraform python3 docker npm; do
  command -v "$command" >/dev/null 2>&1 || {
    echo "Required command not found: $command" >&2
    exit 1
  }
done

echo "Deploying $PROJECT_NAME to $ENVIRONMENT"
echo "AWS region: $AWS_REGION"

AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
[[ "$AWS_ACCOUNT_ID" =~ ^[0-9]{12}$ ]] || {
  echo "Could not determine a valid AWS account ID." >&2
  exit 1
}

STATE_BUCKET="twin-terraform-state-$AWS_ACCOUNT_ID"
LOCK_TABLE="twin-terraform-locks"

# --------------------------------------------------
# 1. Build Lambda package for AWS Lambda Python 3.12
# --------------------------------------------------

echo "Building Lambda deployment package..."
cd "$BACKEND_DIR"
python3 deploy.py
[[ -f "$BACKEND_DIR/lambda-deployment.zip" ]] || {
  echo "Lambda deployment ZIP was not created." >&2
  exit 1
}

# --------------------------------------------------
# 2. Initialize the existing S3 Terraform backend
# --------------------------------------------------

cd "$TERRAFORM_DIR"

echo "Initializing Terraform remote backend..."
terraform init -input=false -reconfigure \
  -backend-config="bucket=$STATE_BUCKET" \
  -backend-config="key=terraform.tfstate" \
  -backend-config="region=$AWS_REGION" \
  -backend-config="dynamodb_table=$LOCK_TABLE" \
  -backend-config="encrypt=true"

# Select the existing workspace only. Do not create a new
# workspace automatically: that could result in a fresh state.
echo "Selecting existing Terraform workspace: $ENVIRONMENT"
if ! terraform workspace select "$ENVIRONMENT"; then
  echo "Workspace '$ENVIRONMENT' does not exist in the remote backend." >&2
  echo "Refusing to create a new workspace during deployment." >&2
  exit 1
fi

# --------------------------------------------------
# 3. Validate, plan, and apply
# --------------------------------------------------

echo "Validating Terraform configuration..."
terraform validate

echo "Generating Terraform plan..."
terraform plan \
  -input=false \
  -var="project_name=$PROJECT_NAME" \
  -var="environment=$ENVIRONMENT" \
  -out=tfplan

echo "Applying the saved Terraform plan..."
terraform apply -input=false -auto-approve tfplan

# --------------------------------------------------
# 4. Read Terraform outputs
# --------------------------------------------------

API_URL="$(terraform output -raw api_gateway_url)"
CLOUDFRONT_URL="$(terraform output -raw cloudfront_url)"
FRONTEND_BUCKET="$(terraform output -raw s3_frontend_bucket)"

[[ -n "$API_URL" && -n "$CLOUDFRONT_URL" && -n "$FRONTEND_BUCKET" ]] || {
  echo "One or more required Terraform outputs are empty." >&2
  exit 1
}

# --------------------------------------------------
# 5. Build the static frontend
# --------------------------------------------------

echo "Building frontend..."
cd "$FRONTEND_DIR"
printf 'NEXT_PUBLIC_API_URL=%s\n' "$API_URL" > .env.production

npm ci
npm run build

[[ -d "$FRONTEND_DIR/out" ]] || {
  echo "Frontend build did not create frontend/out." >&2
  exit 1
}

# --------------------------------------------------
# 6. Upload frontend to S3
# --------------------------------------------------

echo "Syncing frontend to s3://$FRONTEND_BUCKET/ ..."
aws s3 sync "$FRONTEND_DIR/out/" "s3://$FRONTEND_BUCKET/" --delete

# --------------------------------------------------
# 7. Export deployment outputs for GitHub Actions
# --------------------------------------------------

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "cloudfront_url=$CLOUDFRONT_URL"
    echo "api_url=$API_URL"
    echo "frontend_bucket=$FRONTEND_BUCKET"
  } >> "$GITHUB_OUTPUT"
fi

echo
echo "========================================"
echo "       DEPLOYMENT COMPLETE!"
echo "========================================"
echo "Environment     : $ENVIRONMENT"
echo "AWS Account     : $AWS_ACCOUNT_ID"
echo "AWS Region      : $AWS_REGION"
echo "CloudFront URL  : $CLOUDFRONT_URL"
echo "API Gateway     : $API_URL"
echo "Frontend bucket : $FRONTEND_BUCKET"
echo "State bucket    : $STATE_BUCKET"
