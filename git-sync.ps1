param(
    [string]$Message = "Update $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
)

git add -A

$staged = git diff --cached --name-only
if (-not $staged) {
    Write-Host "Nothing to sync — working tree clean."
    exit 0
}

git commit -m "$Message"
git push

Write-Host "Synced to GitHub."
