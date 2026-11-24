
param(
    [ValidateSet('dev', 'test', 'prod')]
    [string]$Environment = 'dev',

    [string]$ProjectName = 'digital-twin'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# --------------------------------------------------
# Helper: Execute command and check exit code
# --------------------------------------------------

function Invoke-Checked {
    param(
        [string]$Label,
        [scriptblock]$Command
    )

    Write-Host "`n$Label" -ForegroundColor Yellow

    & $Command

    if ($LASTEXITCODE -ne 0) {
        throw "$Label failed (exit code $LASTEXITCODE)."
    }
}

# --------------------------------------------------
# 1. Define project directories
# --------------------------------------------------

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$BackendDir = Join-Path $ProjectRoot 'backend'
$TerraformDir = Join-Path $ProjectRoot 'terraform'
$FrontendDir = Join-Path $ProjectRoot 'frontend'

foreach ($dir in @($BackendDir, $TerraformDir, $FrontendDir)) {
    if (-not (Test-Path -Path $dir -PathType Container)) {
        throw "Missing directory: $dir"
    }
}

# --------------------------------------------------
# 2. Check required commands
# --------------------------------------------------

foreach ($command in @('uv', 'terraform', 'npm', 'aws')) {
    if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {
        throw "Required command '$command' was not found in PATH."
    }
}

Write-Host "`nDeploying $ProjectName to $Environment" -ForegroundColor Green

try {

    # --------------------------------------------------
    # 3. Retrieve AWS account and region
    # --------------------------------------------------

    Write-Host "`nRetrieving AWS account information..." -ForegroundColor Yellow

    $awsAccountId = aws sts get-caller-identity `
        --query Account `
        --output text

    if ($LASTEXITCODE -ne 0 -or -not $awsAccountId) {
        throw 'Could not retrieve AWS account ID. Check AWS credentials.'
    }

    $awsRegion = if ($env:DEFAULT_AWS_REGION) {
        $env:DEFAULT_AWS_REGION
    } else {
        'ap-southeast-2'
    }

    Write-Host "AWS Account : $awsAccountId" -ForegroundColor Cyan
    Write-Host "AWS Region  : $awsRegion" -ForegroundColor Cyan

    # --------------------------------------------------
    # 4. Build Lambda deployment package
    # --------------------------------------------------

    Set-Location $BackendDir

    if (-not (Test-Path './deploy.py')) {
        throw 'Missing backend/deploy.py'
    }

    Invoke-Checked 'Building Lambda package' {
        uv run deploy.py
    }

    if (-not (Test-Path './lambda-deployment.zip')) {
        throw 'Expected backend/lambda-deployment.zip was not created.'
    }

    # --------------------------------------------------
    # 5. Initialize Terraform with S3 remote backend
    # --------------------------------------------------

    Set-Location $TerraformDir

    $StateBucket = "twin-terraform-state-$awsAccountId"
    $LockTable = 'twin-terraform-locks'

    Write-Host "`nTerraform remote backend configuration:" -ForegroundColor Cyan
    Write-Host "State bucket : $StateBucket"
    Write-Host "State key    : $Environment/terraform.tfstate"
    Write-Host "Lock table   : $LockTable"
    Write-Host "AWS region   : $awsRegion"

    # Check whether this workspace already has a local state file.
    $LocalStateExists = Test-Path './terraform.tfstate'

    if ($LocalStateExists) {
        Write-Host "`nExisting local Terraform state detected." -ForegroundColor Yellow

        Invoke-Checked 'Migrating Terraform state to S3' {
            terraform init -input=false -migrate-state `
                -backend-config="bucket=$StateBucket" `
                -backend-config="key=$Environment/terraform.tfstate" `
                -backend-config="region=$awsRegion" `
                -backend-config="dynamodb_table=$LockTable" `
                -backend-config="encrypt=true"
        }
    }
    else {
        Invoke-Checked 'Initializing Terraform with S3 backend' {
            terraform init -input=false `
                -backend-config="bucket=$StateBucket" `
                -backend-config="key=$Environment/terraform.tfstate" `
                -backend-config="region=$awsRegion" `
                -backend-config="dynamodb_table=$LockTable" `
                -backend-config="encrypt=true"
        }
    }

    # --------------------------------------------------
    # 6. Select or create Terraform workspace
    # --------------------------------------------------

    $workspaceNames = @(
        terraform workspace list -no-color |
        ForEach-Object {
            ($_ -replace '^\s*\*?\s*', '').Trim()
        } |
        Where-Object { $_ }
    )

    if ($LASTEXITCODE -ne 0) {
        throw 'Could not list Terraform workspaces.'
    }

    if ($workspaceNames -contains $Environment) {
        Invoke-Checked "Selecting workspace $Environment" {
            terraform workspace select $Environment
        }
    }
    else {
        Invoke-Checked "Creating workspace $Environment" {
            terraform workspace new $Environment
        }
    }

    # --------------------------------------------------
    # 7. Set Terraform variables
    # --------------------------------------------------

    $tfArgs = @(
        '-var', "project_name=$ProjectName",
        '-var', "environment=$Environment"
    )

    if ($Environment -eq 'prod') {

        if (-not (Test-Path './prod.tfvars')) {
            throw 'Production requires terraform/prod.tfvars.'
        }

        $tfArgs += '-var-file=prod.tfvars'
    }

    # --------------------------------------------------
    # 8. Validate Terraform
    # --------------------------------------------------

    Invoke-Checked 'Validating Terraform' {
        terraform validate
    }

    # --------------------------------------------------
    # 9. Generate Terraform plan
    # --------------------------------------------------

    Invoke-Checked 'Planning infrastructure changes' {
        terraform plan @tfArgs -out=tfplan
    }

    Write-Host "`nReview the Terraform plan before approving." -ForegroundColor Cyan

    # --------------------------------------------------
    # 10. Apply Terraform plan
    # --------------------------------------------------

    Invoke-Checked 'Applying reviewed Terraform plan' {
        terraform apply -input=false tfplan
    }

    # --------------------------------------------------
    # 11. Retrieve Terraform outputs
    # --------------------------------------------------

    $ApiUrl = terraform output -raw api_gateway_url

    if ($LASTEXITCODE -ne 0 -or -not $ApiUrl) {
        throw 'Could not read API Gateway URL.'
    }

    $ApiUrl = $ApiUrl.Trim()

    $FrontendBucket = terraform output -raw s3_frontend_bucket

    if ($LASTEXITCODE -ne 0 -or -not $FrontendBucket) {
        throw 'Could not read frontend S3 bucket.'
    }

    $FrontendBucket = $FrontendBucket.Trim()

    $CfUrl = terraform output -raw cloudfront_url

    if ($LASTEXITCODE -ne 0 -or -not $CfUrl) {
        throw 'Could not read CloudFront URL.'
    }

    $CfUrl = $CfUrl.Trim()

    # --------------------------------------------------
    # 12. Build frontend
    # --------------------------------------------------

    Set-Location $FrontendDir

    "NEXT_PUBLIC_API_URL=$ApiUrl" |
        Set-Content -Path '.env.production' -Encoding utf8

    Invoke-Checked 'Installing frontend dependencies' {
        npm ci
    }

    Invoke-Checked 'Building static frontend' {
        npm run build
    }

    if (-not (Test-Path './out' -PathType Container)) {
        throw 'Frontend build did not create frontend/out.'
    }

    # --------------------------------------------------
    # 13. Upload frontend to S3
    # --------------------------------------------------

    Invoke-Checked 'Uploading frontend to S3' {
        aws s3 sync './out' "s3://$FrontendBucket/" --delete
    }

    # --------------------------------------------------
    # 14. Deployment summary
    # --------------------------------------------------

    Write-Host "`n========================================" -ForegroundColor Green
    Write-Host "       DEPLOYMENT COMPLETE!" -ForegroundColor Green
    Write-Host "========================================" -ForegroundColor Green

    Write-Host "`nEnvironment     : $Environment" -ForegroundColor Cyan
    Write-Host "AWS Account     : $awsAccountId" -ForegroundColor Cyan
    Write-Host "AWS Region      : $awsRegion" -ForegroundColor Cyan
    Write-Host "CloudFront URL  : $CfUrl" -ForegroundColor Cyan
    Write-Host "API Gateway     : $ApiUrl" -ForegroundColor Cyan
    Write-Host "Frontend bucket : $FrontendBucket" -ForegroundColor Cyan
    Write-Host "State bucket    : $StateBucket" -ForegroundColor Cyan

}
catch {
    Write-Host "`nDEPLOYMENT FAILED!" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red

    throw
}
finally {
    Set-Location $ProjectRoot
}
