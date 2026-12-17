#!/usr/bin/env bash
# Puts an Unreal server image on Edgegap through the Edgegap API, no dashboard needed:
#   registry -> short-lived credentials -> docker push -> app + version -> (optional) test deployment
# BuildUploadServer.sh calls it after the build; you can also run it on any server image you built.
#
#   export EDGEGAP_API_TOKEN="token <your API token>"   # dashboard: User Settings > Tokens
#   ./scripts/edgegap-setup.sh --image mygame-server:local --app mygame
#
# Options: --image <local image>   push it and create the app version (omit to only prepare the registry and the app)
#          --app <name>            app name, also the image name in the registry (lowercase, digits, -)
#          --tag <tag>             image tag and version name, default: UTC YYYYMMDD-HHMM
#          --port <port>           game port (UDP), default: 7777
#          --cpu <units>           vCPU units, 1024 = 1 vCPU, default: 1024
#          --memory <MB>           memory, default: 1024
#          --deploy                deploy the version near you, wait until it is ready and print its address
#          --smoke-test            same as --deploy, then stop the deployment
# Needs curl and jq. The short-lived registry credentials are deleted right after the push.
set -euo pipefail

IMAGE="${IMAGE:-}"; APP="${EDGEGAP_APP:-}"; TAG="${EDGEGAP_TAG:-$(date -u +%Y%m%d-%H%M)}"
PORT=7777; CPU=1024; MEMORY=1024; DEPLOY=0; STOP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --image) IMAGE="$2"; shift 2;; --app) APP="$2"; shift 2;; --tag) TAG="$2"; shift 2;;
    --port) PORT="$2"; shift 2;; --cpu) CPU="$2"; shift 2;; --memory) MEMORY="$2"; shift 2;;
    --deploy) DEPLOY=1; shift;; --smoke-test) DEPLOY=1; STOP=1; shift;;
    *) echo "Unknown option $1" >&2; exit 1;;
  esac
done
: "${EDGEGAP_API_TOKEN:?Set EDGEGAP_API_TOKEN (the value starts with \"token \").}"
[ -n "$APP" ] || { echo "Give the app name with --app" >&2; exit 1; }
AUTH="$EDGEGAP_API_TOKEN"; case "$AUTH" in token\ *|Bearer\ *) ;; *) AUTH="token $AUTH";; esac
API="${EDGEGAP_API_URL:-https://api.edgegap.com}"
command -v jq >/dev/null || { echo "jq is required (https://jqlang.github.io/jq/)" >&2; exit 1; }

# call METHOD PATH [JSON]: sets CODE and BODY; fails on >= 400 unless the status is in $OK
call() {
  local method="$1" path="$2" body="${3:-}" out
  if [ -n "$body" ]; then
    out="$(curl -sS -X "$method" "$API$path" -H "authorization: $AUTH" -H 'content-type: application/json' -d "$body" -w '\n%{http_code}')"
  else
    out="$(curl -sS -X "$method" "$API$path" -H "authorization: $AUTH" -w '\n%{http_code}')"
  fi
  CODE="${out##*$'\n'}"; BODY="${out%$'\n'*}"
  if [ "$CODE" -ge 400 ] && [[ " ${OK:-} " != *" $CODE "* ]]; then echo "$method $path -> $CODE ${BODY:0:400}" >&2; exit 1; fi
}

# Registry (created on first use) and app
call POST /v3/container-registry
HOST="$(jq -r '.registry_host // "registry.edgegap.com"' <<<"$BODY")"; PROJECT="$(jq -r .project <<<"$BODY")"
echo "Registry: $HOST/$PROJECT"
OK=409 call POST /v1/app "$(jq -n --arg n "$APP" '{name:$n,is_active:true,image:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="}')"
echo "App: $APP"
if [ -z "$IMAGE" ]; then echo "No --image given: registry and app are ready; run again with --image to push and create the version."; exit 0; fi

# Push with short-lived credentials, deleted even when the push fails
call POST /v3/container-registry/short-lived-credentials "$(jq -n --arg a "$APP" '{label:("unreal-buildutils-"+$a)}')"
CID="$(jq -r .id <<<"$BODY")"; CUSER="$(jq -r .username <<<"$BODY")"; CSECRET="$(jq -r .secret <<<"$BODY")"
REMOTE="$HOST/$PROJECT/$APP:$TAG"
cleanup() { OK=404 call DELETE "/v3/container-registry/short-lived-credentials/$CID" || true; docker logout "$HOST" >/dev/null 2>&1 || true; }
trap cleanup EXIT
docker tag "$IMAGE" "$REMOTE"
for i in 1 2 3 4; do # new credentials can take a few seconds to be accepted
  printf '%s' "$CSECRET" | docker login "$HOST" --username "$CUSER" --password-stdin
  docker push "$REMOTE" && break
  [ "$i" = 4 ] && { echo "docker push failed" >&2; exit 1; }
  sleep 5
done
cleanup; trap - EXIT
echo "Pushed: $REMOTE"

# App version (an existing version with this name gets the new image)
TAGONLY="$(jq -n --arg t "$TAG" --arg i "$PROJECT/$APP" '{docker_tag:$t,docker_image:$i}')"
OK=404 call PATCH "/v1/app/$APP/version/$TAG" "$TAGONLY"
if [ "$CODE" = 404 ]; then
  call POST "/v1/app/$APP/version" "$(jq -n --arg t "$TAG" --arg h "$HOST" --arg i "$PROJECT/$APP" \
    --argjson p "$PORT" --argjson c "$CPU" --argjson m "$MEMORY" \
    '{name:$t,is_active:true,docker_repository:$h,registry_profile:"Edgegap",docker_tag:$t,docker_image:$i,
      req_cpu:$c,req_memory:$m,req_video:0,max_duration:60,termination_grace_period_seconds:5,
      ports:[{port:$p,protocol:"UDP",to_check:true,tls_upgrade:false,name:"gameport"}],envs:[]}')"
fi
echo "Version: $APP/$TAG (gameport $PORT/UDP, $CPU vCPU units / $MEMORY MB)"
[ "$DEPLOY" = 1 ] || { echo "Deploy it: POST $API/v1/deploy {\"app_name\":\"$APP\",\"version_name\":\"$TAG\",\"ip_list\":[\"<player public IP>\"]}"; exit 0; }

# Test deployment near this machine
call GET /v1/ip; IP="$(jq -r .public_ip <<<"$BODY")"
call POST /v1/deploy "$(jq -n --arg a "$APP" --arg v "$TAG" --arg ip "$IP" '{app_name:$a,version_name:$v,ip_list:[$ip]}')"
RID="$(jq -r .request_id <<<"$BODY")"; echo "Deployment: $RID"
STATUS=""
for _ in $(seq 90); do
  call GET "/v1/status/$RID"; STATUS="$(jq -r .current_status <<<"$BODY")"
  case "$STATUS" in Status.READY|Status.ERROR|Status.TERMINATED) break;; esac
  sleep 5
done
if [ "$STATUS" != Status.READY ]; then echo "Deployment $RID ended as $STATUS; read its container logs in the dashboard or GET /v1/deployment/$RID/container-logs" >&2; exit 1; fi
echo "Ready: $(jq -r '.fqdn + ":" + (.ports.gameport.external|tostring)' <<<"$BODY") (UDP)"
if [ "$STOP" = 1 ]; then
  call DELETE "/v1/stop/$RID"; echo "Deployment $RID stopped"
else
  echo "Stop it: DELETE $API/v1/stop/$RID"
fi
