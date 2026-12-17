# edit these values
$github_pat = '<GITHUB_PERSONAL_ACCESS_TOKEN>'
$github_username = '<GITHUB_USERNAME>'

$ue_image_tag='dev-slim-5.5.4'
$server_config='Development'
$project_file_name='LyraStarterGame'
$target_file_name='LyraServer'
# server maps to cook, separated by '+' (e.g. '/Game/Maps/Arena+/Game/Maps/Lobby'); empty cooks all maps
$server_maps=''
# derived data cache options; replace to use your studio's shared DDC
$ddc_args='-NoSharedDDC -ddc=noshared'

# Edgegap: before running, set your API token (dashboard: User Settings > Tokens):
#   $env:EDGEGAP_API_TOKEN = "token <your API token>"
# The script pushes with short-lived registry credentials and creates the app version through the Edgegap API.
$app_name=''          # Edgegap app and image name; empty uses this project's folder name
$server_port=7777     # game port (UDP)
$server_cpu=1024      # vCPU units, 1024 = 1 vCPU
$server_memory=1024   # MB
$test_deploy=$false   # $true: deploy the new version once, wait until it is ready, then stop it
$local_image=''       # push a server image you already built (e.g. 'mygame-server:local') instead of building

# leave the rest of the script unchanged
$buildUtilsPath = Get-Location
Set-Location -Path $(Split-Path $PSScriptRoot -Parent)

if (-not $env:EDGEGAP_API_TOKEN) {
    Write-Error 'Set EDGEGAP_API_TOKEN first: $env:EDGEGAP_API_TOKEN = "token <your API token>" (dashboard: User Settings > Tokens)'
    Read-Host -Prompt "Press Enter to exit"
    exit 1
}

$dockerVersion = docker --version 2>&1

if ($dockerVersion -match 'not recognized') {
    Write-Error "Docker not installed, visit https://www.docker.com"
    Read-Host -Prompt "Press Enter to exit"
    exit 1
}

$dockerContainers = docker ps 2>&1

if ($dockerContainers -match 'error during connect') {
    Write-Error "Docker is not running. Please start Docker and try again."
    Read-Host -Prompt "Press Enter to exit"
    exit 1
}

$metadataFilePath = "$buildUtilsPath\package.json"

if (-not (Test-Path -Path $metadataFilePath)) {
    Write-Error "Couldn't find package.json, re-download latest version from https://github.com/edgegap/buildtool-unreal-scripts"
    Read-Host -Prompt "Press Enter to exit"
    exit 1
}

try {
    $localVersion = (Get-Content -Path $metadataFilePath -Raw | ConvertFrom-Json).version

    # Access and print the 'version' property
    if (-not $localVersion) {
        throw 'Version not found.'
    }
} catch {
    Write-Error "Error reading or parsing local package.json: $_"
    Read-Host -Prompt "Press Enter to exit"
    exit 1
}

try {
    $response = Invoke-RestMethod `
        -Uri 'https://api.github.com/repos/edgegap/buildtool-unreal-scripts/releases/latest' `
        -Headers @{
            'Accept'              = 'application/vnd.github+json'
            'X-GitHub-Api-Version'= '2022-11-28'
            'User-Agent'          = 'Powershell'
        } `
        -TimeoutSec 30

    $latestVersion = $response.name

    if (-not $latestVersion) {
        throw 'Version not found.'
    }
} catch {
    Write-Error "Error fetching release information: $_"
    Read-Host -Prompt "Press Enter to exit"
    exit 1
}

if ([version]$localVersion -lt [version]$latestVersion) {
    Write-Warning "Update now - new buildutils version is available at https://github.com/edgegap/buildtool-unreal-scripts"
}

$image = if ($app_name) { $app_name } else { (Split-Path -Leaf $(Get-Location)).ToLower() -replace '\s+','-' -replace '[^a-z0-9-]','' }
$tag = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmm')

if ($local_image) {
    Write-Host "Pushing $local_image without building"
} else {
    $loginResult = echo "$github_pat" | docker login ghcr.io -u "$github_username" --password-stdin 2>&1

    if ($loginResult -match 'unauthorized') {
        Write-Error "Docker GHCR login failed: unauthorized. Please verify your PAT."
        Read-Host -Prompt "Press Enter to exit"
        exit 1
    }

    if ($LASTEXITCODE -ne 0) {
        Write-Error "Docker GHCR login failed: $loginResult"
        Read-Host -Prompt "Press Enter to exit"
        exit $LASTEXITCODE
    }

    Write-Host "Docker GHCR login succeeded!"

    docker pull "ghcr.io/epicgames/unreal-engine:$ue_image_tag"

    $arch = & uname -m
    $dockerBuildPlatformOption = ""
    if ($arch -match '^aarch64$|^arm') {
        $dockerBuildPlatformOption = "--platform linux/amd64"
    }

    $local_image = "${image}:${tag}"

    docker build . `
        -f "${buildUtilsPath}\Dockerfile" `
        -t "$local_image" `
        --build-arg BUILDUTILS_FOLDER=$(Split-Path -Leaf $buildUtilsPath) `
        --build-arg UE_IMAGE_TAG=$ue_image_tag `
        --build-arg SERVER_CONFIG=$server_config `
        --build-arg PROJECT_FILE_NAME=$project_file_name `
        --build-arg TARGET_FILE_NAME=$target_file_name `
        --build-arg "SERVER_MAPS=$server_maps" `
        --build-arg "DDC_ARGS=$ddc_args" `
        $dockerBuildPlatformOption

    if ($LASTEXITCODE -ne 0) {
        Write-Error "Docker build failed."
        Read-Host -Prompt "Press Enter to exit"
        exit $LASTEXITCODE
    }
}

# push with short-lived registry credentials and create the app version through the Edgegap API
$setupArgs = @{ Image = $local_image; App = $image; Tag = $tag; Port = $server_port; Cpu = $server_cpu; Memory = $server_memory; SmokeTest = [bool]$test_deploy }
try {
    & "$PSScriptRoot\scripts\edgegap-setup.ps1" @setupArgs
} catch {
    Write-Error "Edgegap upload failed: $_"
    Read-Host -Prompt "Press Enter to exit"
    exit 1
}

Write-Host "Done: app $image, version $tag. Deploy it from your backend or matchmaker, or with POST https://api.edgegap.com/v1/deploy."

Read-Host -Prompt "Press Enter to exit"
