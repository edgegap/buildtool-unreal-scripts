<#
Puts an Unreal server image on Edgegap through the Edgegap API, no dashboard needed:
  registry -> short-lived credentials -> docker push -> app + version -> (optional) test deployment
BuildUploadServer.ps1 calls it after the build; you can also run it on any server image you built.

  $env:EDGEGAP_API_TOKEN = "token <your API token>"   # dashboard: User Settings > Tokens
  ./scripts/edgegap-setup.ps1 -Image mygame-server:local -App mygame

Options:
  -Image <local image>   push it and create the app version (omit to only prepare the registry and the app)
  -App <name>            app name, also the image name in the registry (lowercase, digits, -)
  -Tag <tag>             image tag and version name, default: UTC YYYYMMDD-HHMM
  -Port <port>           game port (UDP), default: 7777
  -Cpu <units>           vCPU units, 1024 = 1 vCPU, default: 1024
  -Memory <MB>           memory, default: 1024
  -Deploy                deploy the version near you, wait until it is ready and print its address
  -SmokeTest             same as -Deploy, then stop the deployment
The short-lived registry credentials are deleted right after the push.
#>
param(
  [string]$Image = $env:IMAGE,
  [string]$App = $env:EDGEGAP_APP,
  [string]$Tag = $(if ($env:EDGEGAP_TAG) { $env:EDGEGAP_TAG } else { (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmm') }),
  [int]$Port = 7777,
  [int]$Cpu = 1024,
  [int]$Memory = 1024,
  [switch]$Deploy,
  [switch]$SmokeTest
)
$ErrorActionPreference = 'Stop'
if (-not $env:EDGEGAP_API_TOKEN) { throw 'Set EDGEGAP_API_TOKEN (the value starts with "token ").' }
if (-not $App) { throw 'Give the app name with -App' }
$auth = $env:EDGEGAP_API_TOKEN
if ($auth -notmatch '^(token|Bearer) ') { $auth = "token $auth" }
$Api = if ($env:EDGEGAP_API_URL) { $env:EDGEGAP_API_URL } else { 'https://api.edgegap.com' }

function Invoke-Edgegap($Method, $Path, $Body = $null, [int[]]$Ok = @()) {
  $req = @{ Method = $Method; Uri = "$Api$Path"; Headers = @{ authorization = $auth }; UseBasicParsing = $true }
  if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 12); $req.ContentType = 'application/json' }
  $code = 0; $text = ''
  try { $r = Invoke-WebRequest @req; $code = [int]$r.StatusCode; $text = [string]$r.Content }
  catch {
    if ($_.Exception.Response) {
      $code = [int]$_.Exception.Response.StatusCode
      $text = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message }
              else { try { (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch { '' } }
    } else { throw "$Method $Path -> $($_.Exception.Message)" }
  }
  if ($code -ge 400 -and $Ok -notcontains $code) { throw "$Method $Path -> $code $($text.Substring(0, [Math]::Min(400, $text.Length)))" }
  [pscustomobject]@{ Status = $code; Json = $(if ($text) { $text | ConvertFrom-Json } else { $null }) }
}

# Registry (created on first use) and app
$reg = (Invoke-Edgegap POST '/v3/container-registry').Json
$regHost = if ($reg.registry_host) { $reg.registry_host } else { 'registry.edgegap.com' }
Write-Host "Registry: $regHost/$($reg.project)"
$icon = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='
Invoke-Edgegap POST '/v1/app' @{ name = $App; is_active = $true; image = $icon } @(409) | Out-Null
Write-Host "App: $App"
if (-not $Image) { Write-Host 'No -Image given: registry and app are ready; run again with -Image to push and create the version.'; return }

# Push with short-lived credentials, deleted even when the push fails
$cred = (Invoke-Edgegap POST '/v3/container-registry/short-lived-credentials' @{ label = "unreal-buildutils-$App" }).Json
$remote = "$regHost/$($reg.project)/${App}:$Tag"
try {
  docker tag $Image $remote; if ($LASTEXITCODE) { throw 'docker tag failed' }
  for ($i = 1; ; $i++) { # new credentials can take a few seconds to be accepted
    $cred.secret | docker login $regHost --username $cred.username --password-stdin
    docker push $remote
    if ($LASTEXITCODE -eq 0) { break }
    if ($i -ge 4) { throw 'docker push failed' }
    Start-Sleep 5
  }
} finally {
  Invoke-Edgegap DELETE "/v3/container-registry/short-lived-credentials/$($cred.id)" $null @(404) | Out-Null
  docker logout $regHost *> $null
}
Write-Host "Pushed: $remote"

# App version (an existing version with this name gets the new image)
$tagOnly = @{ docker_tag = $Tag; docker_image = "$($reg.project)/$App" }
$upd = Invoke-Edgegap PATCH "/v1/app/$App/version/$Tag" $tagOnly @(404)
if ($upd.Status -eq 404) {
  $body = @{
    name = $Tag; is_active = $true; docker_repository = $regHost; registry_profile = 'Edgegap'
    req_cpu = $Cpu; req_memory = $Memory; req_video = 0; max_duration = 60; termination_grace_period_seconds = 5
    ports = @(@{ port = $Port; protocol = 'UDP'; to_check = $true; tls_upgrade = $false; name = 'gameport' })
    envs = @()
  } + $tagOnly
  Invoke-Edgegap POST "/v1/app/$App/version" $body | Out-Null
}
Write-Host "Version: $App/$Tag (gameport $Port/UDP, $Cpu vCPU units / $Memory MB)"
if (-not ($Deploy -or $SmokeTest)) {
  Write-Host "Deploy it: POST $Api/v1/deploy {`"app_name`":`"$App`",`"version_name`":`"$Tag`",`"ip_list`":[`"<player public IP>`"]}"
  return
}

# Test deployment near this machine
$ip = (Invoke-Edgegap GET '/v1/ip').Json.public_ip
$rid = (Invoke-Edgegap POST '/v1/deploy' @{ app_name = $App; version_name = $Tag; ip_list = @($ip) }).Json.request_id
Write-Host "Deployment: $rid"
$st = $null
for ($i = 0; $i -lt 90; $i++) {
  $st = (Invoke-Edgegap GET "/v1/status/$rid").Json
  if (@('Status.READY', 'Status.ERROR', 'Status.TERMINATED') -contains $st.current_status) { break }
  Start-Sleep 5
}
if ($st.current_status -ne 'Status.READY') { throw "Deployment $rid ended as $($st.current_status); read its container logs in the dashboard or GET /v1/deployment/$rid/container-logs" }
Write-Host "Ready: $($st.fqdn):$($st.ports.gameport.external) (UDP)"
if ($SmokeTest) {
  Invoke-Edgegap DELETE "/v1/stop/$rid" | Out-Null
  Write-Host "Deployment $rid stopped"
} else {
  Write-Host "Stop it: DELETE $Api/v1/stop/$rid"
}
