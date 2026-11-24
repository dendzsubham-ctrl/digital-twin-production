

param(
    [string]$ProjectName = 'digital-twin'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# --------------------------------------------------
# 1. Environment restriction
# --------------------------------------------------

# Only the test environment can be destroyed.
$Environment = 'test'

Write-Host "`nPreparing to destroy $ProjectName-$Environment infrastructure..." -ForegroundColor Yellow

# --------------------------------------------------
# 2. Helper: Execute external commands safely
# --------------------------------------------------

function Invoke-ExternalCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    $PreviousPreference = $ErrorActionPreference

    try {
        $ErrorActionPreference = 'Continue'

        $Output = & $Command @Arguments 2>&1
        $ExitCode = $LASTEXITCODE

        return [PSCustomObject]@{
            ExitCode = $ExitCode
            Output   = ($Output | Out-String).Trim()
        }
    }
    catch {
        return [PSCustomObject]@{
            ExitCode = 1
            Output   = $_.Exception.Message
        }
    }
    finally {
        $ErrorActionPreference = $PreviousPreference
    }
}

# --------------------------------------------------
# 3. Check required commands
# --------------------------------------------------

foreach ($command in @('terraform', 'aws')) {
    if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {
        Write-Host "Error: Required command '$command' not found in PATH." -ForegroundColor Red
        exit 1
    }
}

# --------------------------------------------------
# 4. Navigate to Terraform directory
# --------------------------------------------------

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$TerraformDir = Join-Path $ProjectRoot 'terraform'

if (-not (Test-Path $TerraformDir -PathType Container)) {
    Write-Host 'Error: Terraform directory not found.' -ForegroundColor Red
    exit 1
}

Set-Location $TerraformDir

try {

    # --------------------------------------------------
    # 5. Verify AWS identity
    # --------------------------------------------------

    Write-Host "`nChecking AWS account..." -ForegroundColor Cyan

    $IdentityResult = Invoke-ExternalCommand -Command 'aws' -Arguments @(
        'sts',
        'get-caller-identity',
        '--query',
        'Account',
        '--output',
        'text'
    )

    if ($IdentityResult.ExitCode -ne 0 -or
        [string]::IsNullOrWhiteSpace($IdentityResult.Output)) {

        throw "AWS identity verification failed. $($IdentityResult.Output)"
    }

    $awsAccountId = $IdentityResult.Output.Trim()

    Write-Host "AWS Account: $awsAccountId" -ForegroundColor Green

    # --------------------------------------------------
    # 6. Determine AWS region
    # --------------------------------------------------

    $awsRegion = if ($env:DEFAULT_AWS_REGION) {
        $env:DEFAULT_AWS_REGION
    }
    else {
        'ap-southeast-2'
    }

    Write-Host "AWS Region: $awsRegion" -ForegroundColor Green

    # --------------------------------------------------
    # 7. Configure S3 remote backend
    # --------------------------------------------------

    $StateBucket = "twin-terraform-state-$awsAccountId"
    $LockTable = 'twin-terraform-locks'

    Write-Host "`nTerraform remote backend configuration:" -ForegroundColor Cyan

    Write-Host "State bucket : $StateBucket"
    Write-Host "State key    : $Environment/terraform.tfstate"
    Write-Host "Lock table   : $LockTable"
    Write-Host "AWS region   : $awsRegion"

    # Verify remote state bucket exists.
    $StateBucketResult = Invoke-ExternalCommand -Command 'aws' -Arguments @(
        's3api',
        'head-bucket',
        '--bucket',
        $StateBucket
    )

    if ($StateBucketResult.ExitCode -ne 0) {
        throw "Terraform state bucket '$StateBucket' does not exist or cannot be accessed. $($StateBucketResult.Output)"
    }

    # Verify DynamoDB locking table exists.
    $LockTableResult = Invoke-ExternalCommand -Command 'aws' -Arguments @(
        'dynamodb',
        'describe-table',
        '--table-name',
        $LockTable,
        '--region',
        $awsRegion
    )

    if ($LockTableResult.ExitCode -ne 0) {
        throw "DynamoDB locking table '$LockTable' does not exist or cannot be accessed. $($LockTableResult.Output)"
    }

    Write-Host 'Remote backend resources verified.' -ForegroundColor Green

    # Initialize Terraform using the SAME backend configuration
    # as deploy.ps1.

    $InitResult = Invoke-ExternalCommand -Command 'terraform' -Arguments @(
        'init',
        '-input=false',
        "-backend-config=bucket=$StateBucket",
        "-backend-config=key=$Environment/terraform.tfstate",
        "-backend-config=region=$awsRegion",
        "-backend-config=dynamodb_table=$LockTable",
        '-backend-config=encrypt=true'
    )

    if ($InitResult.ExitCode -ne 0) {
        throw "Terraform initialization failed. $($InitResult.Output)"
    }

    Write-Host 'Terraform initialized with S3 remote backend.' -ForegroundColor Green

    # --------------------------------------------------
    # 8. Check Terraform workspace
    # --------------------------------------------------

    Write-Host "`nChecking Terraform workspaces..." -ForegroundColor Cyan

    $WorkspaceResult = Invoke-ExternalCommand -Command 'terraform' -Arguments @(
        'workspace',
        'list',
        '-no-color'
    )

    if ($WorkspaceResult.ExitCode -ne 0) {
        throw "Could not list Terraform workspaces. $($WorkspaceResult.Output)"
    }

    $workspaceNames = @(
        $WorkspaceResult.Output -split "`r?`n" |
        ForEach-Object {
            ($_ -replace '^\s*\*?\s*', '').Trim()
        } |
        Where-Object { $_ }
    )

    if ($workspaceNames -notcontains $Environment) {
        throw "Test workspace does not exist. Available workspaces: $($workspaceNames -join ', ')"
    }

    # --------------------------------------------------
    # 9. Select test workspace
    # --------------------------------------------------

    $SelectResult = Invoke-ExternalCommand -Command 'terraform' -Arguments @(
        'workspace',
        'select',
        $Environment
    )

    if ($SelectResult.ExitCode -ne 0) {
        throw "Could not select test workspace. $($SelectResult.Output)"
    }

    Write-Host "Selected Terraform workspace: $Environment" -ForegroundColor Green

    # --------------------------------------------------
    # 10. Define test S3 buckets
    # --------------------------------------------------

    $FrontendBucket = "$ProjectName-$Environment-frontend-$awsAccountId"
    $MemoryBucket = "$ProjectName-$Environment-memory-$awsAccountId"

    Write-Host "`nFrontend Bucket: $FrontendBucket"
    Write-Host "Memory Bucket  : $MemoryBucket"

    # --------------------------------------------------
    # 11. Confirm destruction
    # --------------------------------------------------

    Write-Host "`n========================================" -ForegroundColor Red
    Write-Host " WARNING: DESTRUCTIVE OPERATION" -ForegroundColor Red
    Write-Host "========================================" -ForegroundColor Red

    Write-Host "This will destroy TEST infrastructure and data." -ForegroundColor Red

    Write-Host "`nThe following resources may be deleted:" -ForegroundColor Yellow
    Write-Host "- Lambda functions"
    Write-Host "- API Gateway"
    Write-Host "- CloudFront distribution"
    Write-Host "- Application S3 buckets"
    Write-Host "- IAM resources managed by Terraform"
    Write-Host "- Other Terraform-managed TEST resources"

    Write-Host "`nDevelopment and production are not intentionally targeted." -ForegroundColor Green

    $confirmation = Read-Host "`nType DESTROY TEST to continue"

    if ($confirmation -cne 'DESTROY TEST') {
        Write-Host 'Destruction cancelled.' -ForegroundColor Yellow
        exit 0
    }

    # --------------------------------------------------
    # 12. Empty test S3 buckets
    # --------------------------------------------------

    foreach ($Bucket in @($FrontendBucket, $MemoryBucket)) {

        Write-Host "`nChecking bucket: $Bucket" -ForegroundColor Cyan

        $BucketResult = Invoke-ExternalCommand -Command 'aws' -Arguments @(
            's3',
            'ls',
            "s3://$Bucket"
        )

        if ($BucketResult.ExitCode -ne 0) {
            Write-Host "Bucket not found or inaccessible: $Bucket" -ForegroundColor Yellow
            Write-Host 'Skipping bucket cleanup.' -ForegroundColor Yellow
            continue
        }

        Write-Host "Emptying bucket: $Bucket" -ForegroundColor Yellow

        $DeleteResult = Invoke-ExternalCommand -Command 'aws' -Arguments @(
            's3',
            'rm',
            "s3://$Bucket",
            '--recursive'
        )

        if ($DeleteResult.ExitCode -ne 0) {
            throw "Failed to empty bucket $Bucket. $($DeleteResult.Output)"
        }

        Write-Host "Bucket emptied successfully: $Bucket" -ForegroundColor Green
    }

    # --------------------------------------------------
    # 13. Run Terraform destroy for TEST only
    # --------------------------------------------------

    Write-Host "`nRunning Terraform destroy for TEST..." -ForegroundColor Yellow

    $DestroyArguments = @(
        'destroy',
        '-input=false',
        "-var=project_name=$ProjectName",
        "-var=environment=$Environment",
        '-auto-approve'
    )

    $DestroyResult = Invoke-ExternalCommand -Command 'terraform' -Arguments $DestroyArguments

    if ($DestroyResult.Output) {
        Write-Host $DestroyResult.Output
    }

    if ($DestroyResult.ExitCode -ne 0) {
        throw 'Terraform destroy failed. Check Terraform state and AWS resources.'
    }

    # --------------------------------------------------
    # 14. Success message
    # --------------------------------------------------

    Write-Host "`n========================================" -ForegroundColor Green
    Write-Host ' TEST INFRASTRUCTURE DESTROYED!' -ForegroundColor Green
    Write-Host '========================================' -ForegroundColor Green

    Write-Host "`nEnvironment     : $Environment" -ForegroundColor Cyan
    Write-Host "AWS Account     : $awsAccountId" -ForegroundColor Cyan
    Write-Host "AWS Region      : $awsRegion" -ForegroundColor Cyan
    Write-Host "State bucket    : $StateBucket" -ForegroundColor Cyan
    Write-Host "Lock table      : $LockTable" -ForegroundColor Cyan

    Write-Host "`nThe following resources have NOT been intentionally deleted:" -ForegroundColor Yellow
    Write-Host "- Terraform state S3 bucket"
    Write-Host "- DynamoDB locking table"
    Write-Host "- Terraform test workspace"

    Write-Host "`nTo remove the workspace manually, run:" -ForegroundColor Cyan
    Write-Host 'terraform workspace select default' -ForegroundColor White
    Write-Host 'terraform workspace delete test' -ForegroundColor White

}
catch {
    Write-Host "`nDESTROY OPERATION FAILED!" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red

    exit 1
}
finally {
    Set-Location $ProjectRoot
}
