#!/usr/bin/env bash
# Generic Google Cloud Build REST API v1 dispatcher and watcher (zero gcloud CLI dependency).
# Supports both Way B (source tarball -> GCS staging -> regional build submit, no repo binding)
# and Way A (2nd-gen Cloud Build trigger :run).
# Reused across repositories via `eltria/ci-router/actions/dispatch-cloudbuild@v1`.
set -euo pipefail

ROUTER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROUTER_ROOT}/lib/common.sh"

MODE="submit"
PROJECT="${GCP_PROJECT_ID:-}"
REGION="${GCP_REGION:-asia-southeast1}"
CONFIG_PATH="cloudbuild.yaml"
SOURCE_DIR="."
STAGING_BUCKET=""
TRIGGER_ID=""
BRANCH=""
GIT_TAG=""
SUBSTITUTIONS=""
SUBSTITUTIONS_JSON="{}"
MACHINE_TYPE=""
BUILD_TIMEOUT=""
SERVICE_ACCOUNT=""
WAIT_FOR_COMPLETION="true"
PRINT_PAYLOAD_ONLY="false"
POLL_SECONDS=10
TIMEOUT_SECONDS=3600

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode) MODE="$2"; shift 2 ;;
    --project) PROJECT="$2"; shift 2 ;;
    --region) REGION="$2"; shift 2 ;;
    --config) CONFIG_PATH="$2"; shift 2 ;;
    --source-dir) SOURCE_DIR="$2"; shift 2 ;;
    --staging-bucket) STAGING_BUCKET="$2"; shift 2 ;;
    --trigger) TRIGGER_ID="$2"; shift 2 ;;
    --branch) BRANCH="$2"; shift 2 ;;
    --tag) GIT_TAG="$2"; shift 2 ;;
    --substitutions) SUBSTITUTIONS="$2"; shift 2 ;;
    --substitutions-json) SUBSTITUTIONS_JSON="$2"; shift 2 ;;
    --machine-type) MACHINE_TYPE="$2"; shift 2 ;;
    --build-timeout) BUILD_TIMEOUT="$2"; shift 2 ;;
    --service-account) SERVICE_ACCOUNT="$2"; shift 2 ;;
    --no-wait) WAIT_FOR_COMPLETION="false"; shift ;;
    --print-payload) PRINT_PAYLOAD_ONLY="true"; shift ;;
    --poll-seconds) POLL_SECONDS="$2"; shift 2 ;;
    --timeout-seconds) TIMEOUT_SECONDS="$2"; shift 2 ;;
    -h|--help)
      echo "usage: dispatch-cloudbuild.sh --project <gcp-project> [--region asia-southeast1] [--mode submit|trigger] [options]"
      exit 0 ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      exit 2 ;;
  esac
done

case "$MODE" in
  submit|trigger) ;;
  *) echo "ERROR: --mode must be 'submit' or 'trigger' (got '${MODE}')" >&2; exit 2 ;;
esac

if [ -z "$PROJECT" ]; then
  echo "ERROR: --project (or GCP_PROJECT_ID) is required." >&2
  exit 1
fi
if [ "$MODE" = "trigger" ] && [ -z "$TRIGGER_ID" ]; then
  echo "ERROR: --trigger is required when --mode=trigger." >&2
  exit 1
fi
if [ -z "$STAGING_BUCKET" ]; then
  STAGING_BUCKET="${PROJECT}_cloudbuild"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

EXTRA_SUBS_JSON="${SUBSTITUTIONS_JSON:-}"
[ -z "$EXTRA_SUBS_JSON" ] && EXTRA_SUBS_JSON='{}'

# Auto-inject _SHORT_SHA when running in GitHub Actions if caller did not supply it
if [ -n "${GITHUB_SHA:-}" ]; then
  SHORT_SHA="${GITHUB_SHA:0:7}"
  EXTRA_SUBS_JSON="$(jq -cn --argjson base "$EXTRA_SUBS_JSON" --arg sha "$SHORT_SHA" '
    (if ($base | has("_SHORT_SHA")) then $base else ($base + {_SHORT_SHA: $sha}) end)
  ')"
fi

RUN_STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$$"
REPO_SLUG="$(printf '%s' "${GITHUB_REPOSITORY:-local-build}" | tr '/.' '--' | tr -cd 'A-Za-z0-9_-')"
OBJ_NAME="source/${REPO_SLUG}/${RUN_STAMP}.tar.gz"

build_trigger_payload() {
  local subs_obj="$EXTRA_SUBS_JSON"
  if [ -n "$SUBSTITUTIONS" ]; then
    subs_obj="$(python3 - "$subs_obj" "$SUBSTITUTIONS" <<'PY'
import json, sys
d = json.loads(sys.argv[1] or "{}")
for pair in sys.argv[2].split(","):
    pair = pair.strip()
    if not pair:
        continue
    k, v = pair.split("=", 1)
    d[k.strip()] = v.strip()
print(json.dumps(d, separators=(",", ":")))
PY
)"
  fi
  jq -cn \
    --arg branch "$BRANCH" \
    --arg tag "$GIT_TAG" \
    --argjson subs "$subs_obj" '
    (if $tag != "" then {tagName: $tag} elif $branch != "" then {branchName: $branch} else {} end)
    + (if ($subs | length) > 0 then {substitutions: $subs} else {} end)
  '
}

build_submit_payload() {
  local args=(
    --config "$CONFIG_PATH"
    --bucket "$STAGING_BUCKET"
    --object "$OBJ_NAME"
    --substitutions-json "$EXTRA_SUBS_JSON"
  )
  [ -n "$SUBSTITUTIONS" ] && args+=(--substitutions "$SUBSTITUTIONS")
  [ -n "$MACHINE_TYPE" ] && args+=(--machine-type "$MACHINE_TYPE")
  [ -n "$BUILD_TIMEOUT" ] && args+=(--timeout "$BUILD_TIMEOUT")
  [ -n "$SERVICE_ACCOUNT" ] && args+=(--service-account "$SERVICE_ACCOUNT")
  python3 "${ROUTER_ROOT}/lib/cloudbuild-helper.py" build-payload "${args[@]}"
}

if [ "$PRINT_PAYLOAD_ONLY" = "true" ]; then
  if [ "$MODE" = "trigger" ]; then
    build_trigger_payload
  else
    build_submit_payload
  fi
  exit 0
fi

# Resolve OAuth2 access token (WIF OIDC token or SA JSON key exchange)
TOKEN="${GCP_ACCESS_TOKEN:-}"
if [ -z "$TOKEN" ] && [ -n "${GCP_SA_KEY_JSON:-}" ]; then
  TOKEN="$(python3 "${ROUTER_ROOT}/lib/cloudbuild-helper.py" mint-token)"
fi
if [ -z "$TOKEN" ]; then
  echo "ERROR: GCP_ACCESS_TOKEN or GCP_SA_KEY_JSON is required to authenticate to Cloud Build." >&2
  exit 1
fi

gcs_upload_tarball() {
  local tarball="$1" bucket="$2" obj="$3"
  local bcheck="${TMP_DIR}/bucket_check.json"
  local bcode
  bcode="$(gcp_api_request "$TOKEN" GET "${GCS_API_BASE}/b/${bucket}" "" "$bcheck" 5)"
  if [ "$bcode" = "404" ]; then
    echo "Creating Cloud Build staging bucket gs://${bucket} in ${REGION}..."
    local create_body create_out ccode
    create_body="$(jq -cn --arg name "$bucket" --arg loc "$REGION" '{
      name: $name,
      location: $loc,
      storageClass: "STANDARD",
      iamConfiguration: {uniformBucketLevelAccess: {enabled: true}}
    }')"
    create_out="${TMP_DIR}/bucket_create.json"
    ccode="$(gcp_api_request "$TOKEN" POST "${GCS_API_BASE}/b?project=${PROJECT}" "$create_body" "$create_out" 5)"
    if [ "$ccode" != "200" ] && [ "$ccode" != "409" ]; then
      echo "ERROR: Failed to create staging bucket gs://${bucket} (HTTP ${ccode}):" >&2
      cat "$create_out" >&2 || true
      exit 1
    fi
  elif [ "$bcode" != "200" ]; then
    echo "ERROR: Failed to inspect staging bucket gs://${bucket} (HTTP ${bcode}):" >&2
    cat "$bcheck" >&2 || true
    exit 1
  fi

  local enc_obj upload_out ucode attempt
  enc_obj="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$obj")"
  upload_out="${TMP_DIR}/gcs_upload.json"
  for attempt in $(seq 1 6); do
    rm -f "$upload_out"
    ucode="$(curl -sS --http1.1 --connect-timeout 15 --max-time 300 \
      -A "${CI_ROUTER_UA}" \
      -X POST \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "Content-Type: application/gzip" \
      --data-binary "@${tarball}" \
      -o "${upload_out}" \
      -w "%{http_code}" \
      "${GCS_UPLOAD_API_BASE}/b/${bucket}/o?uploadType=media&name=${enc_obj}" || true)"
    ucode="${ucode:-000}"
    if [ "$ucode" = "200" ]; then
      return 0
    fi
    if [ "$ucode" = "000" ] || [[ "$ucode" =~ ^(429|500|502|503|504)$ ]]; then
      sleep 2
      continue
    fi
    break
  done
  echo "ERROR: Failed to upload source tarball to gs://${bucket}/${obj} (HTTP ${ucode}):" >&2
  cat "$upload_out" >&2 || true
  exit 1
}

SUBMIT_OUT="${TMP_DIR}/submit.json"
if [ "$MODE" = "submit" ]; then
  if [ ! -d "$SOURCE_DIR" ]; then
    echo "ERROR: --source-dir not found: ${SOURCE_DIR}" >&2
    exit 1
  fi
  TARBALL="${TMP_DIR}/source.tar.gz"
  tar --exclude='./.git' --exclude='.git' -czf "${TARBALL}" -C "${SOURCE_DIR}" .
  SIZE_KB="$(( ($(wc -c < "${TARBALL}") + 1023) / 1024 ))"
  echo "Uploading source archive (${SIZE_KB} KiB) to gs://${STAGING_BUCKET}/${OBJ_NAME}..."
  gcs_upload_tarball "${TARBALL}" "${STAGING_BUCKET}" "${OBJ_NAME}"

  PAYLOAD="$(build_submit_payload)"
  SCODE="$(gcp_api_request "$TOKEN" POST "${CLOUDBUILD_API_BASE}/projects/${PROJECT}/locations/${REGION}/builds" "$PAYLOAD" "$SUBMIT_OUT" 8)"
else
  PAYLOAD="$(build_trigger_payload)"
  SCODE="$(gcp_api_request "$TOKEN" POST "${CLOUDBUILD_API_BASE}/projects/${PROJECT}/locations/${REGION}/triggers/${TRIGGER_ID}:run" "$PAYLOAD" "$SUBMIT_OUT" 8)"
fi

if [ "$SCODE" != "200" ] && [ "$SCODE" != "201" ]; then
  echo "ERROR: Cloud Build submission failed (HTTP ${SCODE}):" >&2
  [ -s "$SUBMIT_OUT" ] && cat "$SUBMIT_OUT" >&2 || true
  echo >&2
  exit 1
fi

BUILD_ID="$(jq -er '.metadata.build.id // .id' "$SUBMIT_OUT")"
LOG_URL="$(jq -r '.metadata.build.logUrl // .logUrl // ""' "$SUBMIT_OUT")"
BUILD_URL="https://console.cloud.google.com/cloud-build/builds;region=${REGION}/${BUILD_ID}?project=${PROJECT}"
[ -z "$LOG_URL" ] && LOG_URL="$BUILD_URL"

echo "Submitted Google Cloud Build ${BUILD_ID} (region=${REGION}, mode=${MODE})"
echo "Console URL: ${BUILD_URL}"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "build_id=${BUILD_ID}"
    echo "build_url=${BUILD_URL}"
    echo "log_url=${LOG_URL}"
  } >> "${GITHUB_OUTPUT}"
fi

if [ "$WAIT_FOR_COMPLETION" != "true" ]; then
  [ -n "${GITHUB_OUTPUT:-}" ] && echo "build_status=QUEUED" >> "${GITHUB_OUTPUT}"
  exit 0
fi

START_TS="$(date +%s)"
BUILD_JSON="${TMP_DIR}/build_status.json"
FINAL_STATUS="STATUS_UNKNOWN"

while true; do
  NOW_TS="$(date +%s)"
  ELAPSED=$((NOW_TS - START_TS))
  if [ "$ELAPSED" -ge "$TIMEOUT_SECONDS" ]; then
    echo "ERROR: Timed out after ${TIMEOUT_SECONDS}s waiting for Cloud Build ${BUILD_ID}" >&2
    exit 1
  fi

  BCODE="$(gcp_api_request "$TOKEN" GET "${CLOUDBUILD_API_BASE}/projects/${PROJECT}/locations/${REGION}/builds/${BUILD_ID}" "" "$BUILD_JSON" 8)"
  if [ "$BCODE" != "200" ]; then
    echo "[${ELAPSED}s] Waiting for build status (HTTP ${BCODE})..."
    sleep "$POLL_SECONDS"
    continue
  fi

  FINAL_STATUS="$(jq -r '.status // "STATUS_UNKNOWN"' "$BUILD_JSON")"
  echo "[${ELAPSED}s] Cloud Build ${BUILD_ID}: ${FINAL_STATUS}"
  case "$FINAL_STATUS" in
    STATUS_UNKNOWN|PENDING|QUEUED|WORKING)
      sleep "$POLL_SECONDS"
      ;;
    *)
      break
      ;;
  esac
done

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "build_status=${FINAL_STATUS}" >> "${GITHUB_OUTPUT}"
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Google Cloud Build (\`${FINAL_STATUS}\`)"
    echo ""
    echo "- **Build ID**: \`${BUILD_ID}\` (\`${REGION}\`)"
    echo "- **Console**: ${BUILD_URL}"
    echo ""
    echo "| Step | Name | Status |"
    echo "|---|---|---|"
    jq -r '(.steps // []) | to_entries[] | "| \(.key) | `\(.value.id // .value.name)` | `\(.value.status // "N/A")` |"' "$BUILD_JSON"
  } >> "${GITHUB_STEP_SUMMARY}"
fi

if [ "$FINAL_STATUS" != "SUCCESS" ]; then
  echo "ERROR: Google Cloud Build ${BUILD_ID} ended with status=${FINAL_STATUS}. Inspect ${BUILD_URL}" >&2
  exit 1
fi

echo "Google Cloud Build ${BUILD_ID} succeeded."
