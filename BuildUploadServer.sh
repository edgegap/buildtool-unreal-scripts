#!/bin/bash

# edit these values
github_pat='<GITHUB_PERSONAL_ACCESS_TOKEN>';
github_username='<GITHUB_USERNAME>';

ue_image_tag='dev-slim-5.5.4';
server_config='Development';
project_file_name='LyraStarterGame';
target_file_name='LyraServer';
# server maps to cook, separated by '+' (e.g. '/Game/Maps/Arena+/Game/Maps/Lobby'); empty cooks all maps
server_maps='';
# derived data cache options; replace to use your studio's shared DDC
ddc_args='-NoSharedDDC -ddc=noshared';

# Edgegap: before running, set your API token (dashboard: User Settings > Tokens):
#   export EDGEGAP_API_TOKEN="token <your API token>"
# The script pushes with short-lived registry credentials and creates the app version through the Edgegap API.
app_name='';          # Edgegap app and image name; empty uses this project's folder name
server_port=7777;     # game port (UDP)
server_cpu=1024;      # vCPU units, 1024 = 1 vCPU
server_memory=1024;   # MB
test_deploy=false;    # true: deploy the new version once, wait until it is ready, then stop it
local_image='';       # push a server image you already built (e.g. 'mygame-server:local') instead of building

# leave the rest of the script unchanged
if ! command -v jq >/dev/null 2>&1; then
    echo "'jq' is not installed. Installing with apt-get...";
    sudo apt-get update;
    sudo apt-get install -y jq;
    if [ $? -ne 0 ]; then
        echo "Failed to install jq. Please install jq manually and rerun the script.";
        read -p "Press Enter to exit";
        exit 1;
    fi
fi

if [ -z "${EDGEGAP_API_TOKEN:-}" ]; then
    echo 'Set EDGEGAP_API_TOKEN first: export EDGEGAP_API_TOKEN="token <your API token>" (dashboard: User Settings > Tokens)';
    read -p "Press Enter to exit";
    exit 1;
fi

build_utils_path=$(pwd);
cd ..

if docker ps 2>&1 | grep -Eq "not recognized|could not be found"; then
    echo "Docker not installed or not running, visit https://www.docker.com";
    read -p "Press Enter to exit";
    exit 1;
fi

metadata_file_path="$build_utils_path/package.json"

if [ ! -f "$metadata_file_path" ]; then
    echo "Couldn't find package.json, re-download latest version from https://github.com/edgegap/buildtool-unreal-scripts";
    read -p "Press Enter to exit";
    exit 1;
fi

local_version=$(jq -r '.version // empty' "$metadata_file_path");

if [ -z "$local_version" ]; then
    echo "Error reading or parsing local package.json: Version not found.";
    read -p "Press Enter to exit";
    exit 1;
fi

response=$( \
    curl -sL \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        -H "User-Agent: Bash" \
        --max-time 30 \
        "https://api.github.com/repos/edgegap/buildtool-unreal-scripts/releases/latest"
);

latest_version=$(echo "$response" | jq -r '.name // empty');

if [ -z "$latest_version" ]; then
    echo "Error fetching release information or latest version not found.";
    read -p "Press Enter to exit";
    exit 1;
fi

if [ "$local_version" != "$latest_version" ] \
   && [ "$(printf '%s\n' "$local_version" "$latest_version" | sort -V | head -n1)" = "$local_version" ]; then
    echo "Update now - new buildutils version is available at https://github.com/edgegap/buildtool-unreal-scripts"
fi

if [ -n "$app_name" ]; then image="$app_name"; else
    image=$(basename "$PWD" | tr -d '\n' | sed 's/[[:space:]]\+/-/g' | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]//g');
fi
tag=$(date -u +%Y%m%d-%H%M);

if [ -n "$local_image" ]; then
    echo "Pushing $local_image without building";
else
    login_output=$(echo "$github_pat" | docker login ghcr.io -u "$github_username" --password-stdin 2>&1);

    if echo "$login_output" | grep -q "unauthorized"; then
        echo "Docker GHCR login failed: unauthorized. Please verify your PAT.";
        read -p "Press Enter to exit";
        exit 1;
    fi

    if [ $? -ne 0 ]; then
        echo "Docker GHCR login failed: $login_output";
        read -p "Press Enter to exit";
        exit $?;
    fi

    echo "Docker GHCR login succeeded!";

    docker pull "ghcr.io/epicgames/unreal-engine:$ue_image_tag";

    arch=$(uname -m)
    docker_build_platform_option=""
    if [[ "$arch" =~ ^aarch64$|^arm ]]; then
        docker_build_platform_option="--platform linux/amd64"
    fi

    local_image="${image}:${tag}";

    docker build . \
        -f "$build_utils_path/Dockerfile" \
        -t "$local_image" \
        --build-arg BUILDUTILS_FOLDER=$(basename "$build_utils_path") \
        --build-arg UE_IMAGE_TAG=$ue_image_tag \
        --build-arg SERVER_CONFIG=$server_config \
        --build-arg PROJECT_FILE_NAME=$project_file_name \
        --build-arg TARGET_FILE_NAME=$target_file_name \
        --build-arg "SERVER_MAPS=$server_maps" \
        --build-arg "DDC_ARGS=$ddc_args" \
        $docker_build_platform_option;

    if [ $? -ne 0 ]; then
        echo "Docker build failed.";
        read -p "Press Enter to exit";
        exit $?;
    fi
fi

# push with short-lived registry credentials and create the app version through the Edgegap API
setup_args=(--image "$local_image" --app "$image" --tag "$tag" --port "$server_port" --cpu "$server_cpu" --memory "$server_memory");
if [ "$test_deploy" = true ]; then setup_args+=(--smoke-test); fi

if ! bash "$build_utils_path/scripts/edgegap-setup.sh" "${setup_args[@]}"; then
    echo "Edgegap upload failed.";
    read -p "Press Enter to exit";
    exit 1;
fi

echo "Done: app $image, version $tag. Deploy it from your backend or matchmaker, or with POST https://api.edgegap.com/v1/deploy.";

read -p "Press Enter to exit";
