# Edgegap Unreal Engine Build Utilities

![Unreal Engine Server Build Scripts](docs/images/card.jpg)

## Motivation

Building Linux Servers with Unreal Engine no longer requires building Unreal Engine from source!
- faster builds: down from 2.5 hours to 8.5 minutes,
- smaller builds: only includes critical files,
- less bugs: same build environment regardless of your dev machine.

[Refer to our Unreal Engine Getting Started guide for details.](https://docs.edgegap.com/unreal-engine/more-build-methods#scripts-configure-game-builds)

## Set up with the API

`BuildUploadServer.ps1` / `BuildUploadServer.sh` build your Linux server, push it to your Edgegap registry and create the app version through the Edgegap API, so the whole loop runs from your terminal or CI.

1. Create an API token in the dashboard (User Settings > Tokens) and set it in your shell:
   ```powershell
   $env:EDGEGAP_API_TOKEN = "token <your API token>"     # PowerShell
   ```
   ```bash
   export EDGEGAP_API_TOKEN="token <your API token>"     # bash / WSL
   ```
2. Edit the values at the top of the script (GitHub access for the Unreal images, project, target, and the optional `app_name`, `server_port`, `server_cpu`, `server_memory`).
3. Run the script. It:
   - builds the server image,
   - gets short-lived registry credentials (`POST /v3/container-registry/short-lived-credentials`), logs in, pushes and deletes the credentials right away,
   - creates the app (named after your project folder unless `app_name` is set) and a version named after the UTC time (`YYYYMMDD-HHMM`), with the game port `gameport` on 7777/UDP.

Set `test_deploy` to true to deploy the new version once, wait until it is ready, print its address and stop it. Set `local_image` to push a server image you already built without building again.

The upload step is also its own script, for images built another way (CI, another Dockerfile):

```bash
./scripts/edgegap-setup.sh --image mygame-server:local --app mygame --smoke-test     # needs curl and jq
```
```powershell
./scripts/edgegap-setup.ps1 -Image mygame-server:local -App mygame -SmokeTest
```

Options: `--tag`, `--port`, `--cpu` (1024 = 1 vCPU), `--memory` (MB), `--deploy` (deploy and keep it running), `--smoke-test` (deploy, wait until ready, stop).

### The same calls with curl

```bash
API=https://api.edgegap.com; AUTH="authorization: $EDGEGAP_API_TOKEN"
# registry project (created on first use)
curl -s -X POST "$API/v3/container-registry" -H "$AUTH"                      # -> {"project": "...", ...}
# short-lived push credentials: log in, push, then delete them
curl -s -X POST "$API/v3/container-registry/short-lived-credentials" -H "$AUTH" \
  -H 'content-type: application/json' -d '{"label":"mygame-push"}'           # -> {"id","username","secret",...}
printf '%s' "$SECRET" | docker login registry.edgegap.com --username "$USERNAME" --password-stdin
docker tag mygame-server:local registry.edgegap.com/$PROJECT/mygame:20261217-1200
docker push registry.edgegap.com/$PROJECT/mygame:20261217-1200
curl -s -X DELETE "$API/v3/container-registry/short-lived-credentials/$ID" -H "$AUTH"
# app and version
curl -s -X POST "$API/v1/app" -H "$AUTH" -H 'content-type: application/json' -d '{"name":"mygame","is_active":true}'
curl -s -X POST "$API/v1/app/mygame/version" -H "$AUTH" -H 'content-type: application/json' -d '{
  "name":"20261217-1200","is_active":true,"docker_repository":"registry.edgegap.com","registry_profile":"Edgegap",
  "docker_image":"'"$PROJECT"'/mygame","docker_tag":"20261217-1200","req_cpu":1024,"req_memory":1024,"req_video":0,
  "max_duration":60,"ports":[{"port":7777,"protocol":"UDP","to_check":true,"tls_upgrade":false,"name":"gameport"}]}'
# test deployment near you, then stop it
curl -s -X POST "$API/v1/deploy" -H "$AUTH" -H 'content-type: application/json' \
  -d '{"app_name":"mygame","version_name":"20261217-1200","ip_list":["<your public IP>"]}'   # -> {"request_id": "..."}
curl -s "$API/v1/status/$REQUEST_ID" -H "$AUTH"                              # wait for "Status.READY"
curl -s -X DELETE "$API/v1/stop/$REQUEST_ID" -H "$AUTH"
```

You can also create the app version in the [dashboard](https://app.edgegap.com/application-management/applications) from the pushed image.

## Faster builds

The first build compiles and cooks everything. Later builds reuse the compiled code, cooked content and derived data cache kept by Docker between builds, so they only redo what changed. Run `docker builder prune` only when you want a clean build.

Tested on 2026-11-02 with `dev-slim-5.8.4` and a minimal C++ project: the first build took 1 min 40 s, the rebuild compiled in 12 s instead of 66 s thanks to the cache, and the server image started and listened on its port with no environment in the logs.

Settings at the top of `BuildUploadServer.ps1` / `BuildUploadServer.sh`:
- `server_maps`: the maps your server loads, separated by `+` (for example `/Game/Maps/Arena+/Game/Maps/Lobby`). Leave it empty to cook every map; listing only server maps can cut cook time a lot. On Windows, use `BuildUploadServer.ps1` or run the `.sh` script from WSL: Git Bash rewrites arguments starting with `/` into Windows paths.
- `ddc_args`: derived data cache options. The default keeps a local cache in Docker. See [Share a cache with your team](#share-a-cache-with-your-team).

### Windows: give Docker enough memory and CPU

Docker Desktop runs builds in a WSL 2 virtual machine, which gets half of your RAM by default. Unreal runs fewer compile jobs in parallel when memory is low, so builds use fewer cores than you have. Create `%UserProfile%\.wslconfig` with, for example on a 32 GB / 16-core PC:

```ini
[wsl2]
memory=26GB
processors=16
```

Then run `wsl --shutdown` and restart Docker Desktop.

Builds are also faster when the project lives on the WSL file system (for example `\\wsl$\Ubuntu\home\<you>\MyGame`) and you run `BuildUploadServer.sh` from a WSL terminal, because Docker reads Windows drives much more slowly.

### Keep the build context small

Docker sends your project folder to the build on every run. `Dockerfile.dockerignore` already leaves out `.git`, `Saved`, `Intermediate`, `Binaries`, `DerivedDataCache` and `Packaged`. Add any other large folders your server build doesn't need (raw art, recordings, other platforms' builds).

### Share a cache with your team

Studios with several developers or a CI machine can point every build at one shared derived data cache, so shaders and cooked data built once are reused everywhere. Configure an [Unreal Cloud DDC](https://dev.epicgames.com/documentation/en-us/unreal-engine/how-to-set-up-a-cloud-type-derived-data-cache-for-unreal-engine) or Zen server in your project's `DefaultEngine.ini`, then set `ddc_args` to select that cache. The build runs inside Docker, so the cache must be reachable over the network (a mapped Windows drive won't be).
