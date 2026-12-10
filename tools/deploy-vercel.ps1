$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$backend = Join-Path $root "backend"
$requirements = Join-Path $backend "requirements.txt"
$apiRequirements = Join-Path $backend "requirements.api.txt"

# The API image only needs the web dependencies. The full requirements file
# includes the LiveKit worker stack, which is deployed separately and would
# make the Vercel bundle much larger than necessary.
$original = Get-Content $requirements -Raw
Copy-Item $apiRequirements $requirements -Force
try {
    vercel deploy --prod --yes --cwd $backend
    if ($LASTEXITCODE -ne 0) {
        throw "Vercel deployment failed."
    }
}
finally {
    Set-Content -Path $requirements -Value $original -NoNewline
}
