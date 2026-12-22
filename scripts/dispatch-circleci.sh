#!/usr/bin/env bash
# Generic CircleCI API v2 pipeline dispatcher, watcher, and artifact downloader.
# Reused across repositories via `eltria/ci-router/actions/dispatch-circleci@v1`.
set -euo pipefail

ROUTER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROUTER_ROOT}/lib/common.sh"

REPO="${GITHUB_REPOSITORY:-}"
BRANCH=""
GIT_TAG=""
WORKFLOW_MODE="release"
RELEASE_TAG=""
SHOULD_PUBLISH="false"
IOS_UNSIGNED="false"
EXTRA_PARAMS_JSON="{}"
DOWNLOAD_DIR=""
ARTIFACT_PREFIX=""
WAIT_FOR_COMPLETION="true"
PRINT_PAYLOAD_ONLY="false"
POLL_SECONDS=15
TIMEOUT_SECONDS=3600

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --branch) BRANCH="$2"; shift 2 ;;
    --tag) GIT_TAG="$2"; shift 2 ;;
    --mode) WORKFLOW_MODE="$2"; shift 2 ;;
    --release-tag) RELEASE_TAG="$2"; shift 2 ;;
    --publish) SHOULD_PUBLISH="$2"; shift 2 ;;
    --ios-unsigned) IOS_UNSIGNED="$2"; shift 2 ;;
    --extra-params-json) EXTRA_PARAMS_JSON="$2"; shift 2 ;;
    --download-artifacts) DOWNLOAD_DIR="$2"; shift 2 ;;
    --artifact-prefix) ARTIFACT_PREFIX="$2"; shift 2 ;;
    --no-wait) WAIT_FOR_COMPLETION="false"; shift ;;
    --print-payload) PRINT_PAYLOAD_ONLY="true"; shift ;;
    --poll-seconds) POLL_SECONDS="$2"; shift 2 ;;
    --timeout-seconds) TIMEOUT_SECONDS="$2"; shift 2 ;;
    -h|--help)
      echo "usage: dispatch-circleci.sh --repo <owner/name> (--branch <b>|--tag <t>) --mode <m> [options]"
      exit 0 ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      exit 2 ;;
  esac
done

TOKEN="${CIRCLECI_TOKEN:-}"
if [ -z "$TOKEN" ]; then
  echo "ERROR: CIRCLECI_TOKEN environment variable is required." >&2
  exit 1
fi
if [ -z "$REPO" ]; then
  echo "ERROR: --repo (or GITHUB_REPOSITORY) is required." >&2
  exit 1
fi
if [ -n "$BRANCH" ] && [ -n "$GIT_TAG" ]; then
  echo "ERROR: Specify at most one of --branch or --tag." >&2
  exit 2
fi
if [ -z "$BRANCH" ] && [ -z "$GIT_TAG" ]; then
  BRANCH="main"
fi
for b in "$SHOULD_PUBLISH" "$IOS_UNSIGNED"; do
  case "$b" in
    true|false) ;;
    *) echo "ERROR: boolean flags require true or false (got '${b}')" >&2; exit 2 ;;
  esac
done

PROJECT_SLUG="gh/${REPO}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

EXTRA_JSON="${EXTRA_PARAMS_JSON:-}"
[ -z "$EXTRA_JSON" ] && EXTRA_JSON='{}'

PAYLOAD="$(jq -cn \
  --arg branch "$BRANCH" \
  --arg tag "$GIT_TAG" \
  --arg mode "$WORKFLOW_MODE" \
  --arg rtag "$RELEASE_TAG" \
  --argjson pub "$SHOULD_PUBLISH" \
  --argjson uns "$IOS_UNSIGNED" \
  --argjson extra "$EXTRA_JSON" '
  (if $tag != "" then {tag: $tag} else {branch: $branch} end)
  + {
      parameters: (
        {
          workflow_mode: $mode,
          release_tag: $rtag,
          should_publish: $pub,
          ios_unsigned: $uns
        } + $extra
      )
    }
')"

if [ "$PRINT_PAYLOAD_ONLY" = "true" ]; then
  printf '%s\n' "$PAYLOAD"
  exit 0
fi

TRIG_OUT="${TMP_DIR}/trigger.json"
HTTP_CODE="$(cci_api_request "$TOKEN" POST "${CIRCLECI_API_BASE}/project/${PROJECT_SLUG}/pipeline" "$PAYLOAD" "$TRIG_OUT" 12)"
if [ "$HTTP_CODE" != "201" ] && [ "$HTTP_CODE" != "200" ]; then
  echo "ERROR: CircleCI trigger failed (HTTP ${HTTP_CODE}):" >&2
  [ -s "$TRIG_OUT" ] && cat "$TRIG_OUT" >&2 || true
  echo >&2
  exit 1
fi

PIPELINE_ID="$(jq -er '.id' "$TRIG_OUT")"
PIPELINE_NUMBER="$(jq -er '.number' "$TRIG_OUT")"
PIPELINE_URL="https://app.circleci.com/pipelines/github/${REPO}/${PIPELINE_NUMBER}"
echo "Triggered CircleCI pipeline #${PIPELINE_NUMBER} (${PIPELINE_ID}, mode=${WORKFLOW_MODE})"
echo "URL: ${PIPELINE_URL}"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "pipeline_id=${PIPELINE_ID}"
    echo "pipeline_number=${PIPELINE_NUMBER}"
    echo "pipeline_url=${PIPELINE_URL}"
  } >> "${GITHUB_OUTPUT}"
fi

if [ "$WAIT_FOR_COMPLETION" != "true" ]; then
  exit 0
fi

START_TS="$(date +%s)"
WORKFLOW_JSON="${TMP_DIR}/workflows.json"
PIPELINE_JSON="${TMP_DIR}/pipeline.json"

while true; do
  NOW_TS="$(date +%s)"
  ELAPSED=$((NOW_TS - START_TS))
  if [ "$ELAPSED" -ge "$TIMEOUT_SECONDS" ]; then
    echo "ERROR: Timed out after ${TIMEOUT_SECONDS}s waiting for CircleCI pipeline ${PIPELINE_ID}" >&2
    exit 1
  fi

  PCODE="$(cci_api_request "$TOKEN" GET "${CIRCLECI_API_BASE}/pipeline/${PIPELINE_ID}" "" "$PIPELINE_JSON" 12)"
  if [ "$PCODE" = "200" ]; then
    PSTATE="$(jq -r '.state // ""' "$PIPELINE_JSON")"
    ERR_COUNT="$(jq -r '(.errors // []) | length' "$PIPELINE_JSON")"
    if [ "$ERR_COUNT" -gt 0 ]; then
      echo "ERROR: CircleCI pipeline ${PIPELINE_ID} reported config/pipeline errors:" >&2
      jq -r '.errors[] | "  [\(.type)] \(.message)"' "$PIPELINE_JSON" >&2
      exit 1
    fi
    if [ "$PSTATE" = "errored" ]; then
      echo "ERROR: CircleCI pipeline ${PIPELINE_ID} entered state=errored" >&2
      cat "$PIPELINE_JSON" >&2
      exit 1
    fi
  fi

  WCODE="$(cci_api_request "$TOKEN" GET "${CIRCLECI_API_BASE}/pipeline/${PIPELINE_ID}/workflow" "" "$WORKFLOW_JSON" 12)"
  if [ "$WCODE" != "200" ]; then
    echo "[${ELAPSED}s] Waiting for workflows (HTTP ${WCODE})..."
    sleep "$POLL_SECONDS"
    continue
  fi

  WF_COUNT="$(jq -r '(.items // []) | length' "$WORKFLOW_JSON")"
  if [ "$WF_COUNT" -eq 0 ]; then
    echo "[${ELAPSED}s] Waiting for CircleCI workflow creation..."
    sleep "$POLL_SECONDS"
    continue
  fi

  SUMMARY_LINE="$(jq -r '.items | map("\(.name)=\(.status)") | join(", ")' "$WORKFLOW_JSON")"
  echo "[${ELAPSED}s] Workflows: ${SUMMARY_LINE}"

  ACTIVE="$(jq -r '[.items[] | select(.status == "running" or .status == "on_hold" or .status == "failing")] | length' "$WORKFLOW_JSON")"
  [ "$ACTIVE" -eq 0 ] && break
  sleep "$POLL_SECONDS"
done

ALL_OK="true"
SUMMARY_MD="${TMP_DIR}/summary.md"
{
  echo "### CircleCI Pipeline #${PIPELINE_NUMBER} (\`${WORKFLOW_MODE}\`)"
  echo ""
  echo "- **Pipeline**: ${PIPELINE_URL}"
  echo "- **Parameters**: \`should_publish=${SHOULD_PUBLISH}\`, \`ios_unsigned=${IOS_UNSIGNED}\`"
  echo ""
  echo "| Workflow | Job | Status | Job # |"
  echo "|---|---|---|---|"
} > "$SUMMARY_MD"

ARTIFACTS_TSV="${TMP_DIR}/artifacts.tsv"
ARTIFACTS_LIST="${TMP_DIR}/artifacts.txt"
: > "$ARTIFACTS_TSV"
: > "$ARTIFACTS_LIST"

while IFS=$'\t' read -r wf_id wf_name wf_status; do
  [ -n "$wf_id" ] || continue
  [ "$wf_status" != "success" ] && ALL_OK="false"

  JOBS_JSON="${TMP_DIR}/jobs_${wf_id}.json"
  JCODE="$(cci_api_request "$TOKEN" GET "${CIRCLECI_API_BASE}/workflow/${wf_id}/job" "" "$JOBS_JSON" 12)"
  if [ "$JCODE" = "200" ]; then
    while IFS=$'\t' read -r job_name job_status job_num; do
      echo "  Job: ${job_name} -> ${job_status} (#${job_num:-n/a})"
      echo "| ${wf_name} | \`${job_name}\` | ${job_status} | ${job_num:-n/a} |" >> "$SUMMARY_MD"
      if [ -n "${job_num:-}" ] && [ "${job_num}" != "null" ]; then
        ART_JSON="${TMP_DIR}/art_${job_num}.json"
        ACODE="$(cci_api_request "$TOKEN" GET "${CIRCLECI_API_BASE}/project/${PROJECT_SLUG}/${job_num}/artifacts" "" "$ART_JSON" 12)"
        if [ "$ACODE" = "200" ]; then
          jq -r --arg jn "$job_name" '.items[]? | "\($jn)\t\(.path)\t\(.url)"' "$ART_JSON" >> "$ARTIFACTS_TSV"
          jq -r --arg jn "$job_name" '.items[]? | "- `\($jn)`: `\(.path)` (\(.url))"' "$ART_JSON" >> "$ARTIFACTS_LIST"
        fi
      fi
    done < <(jq -r '.items[]? | "\(.name)\t\(.status)\t\(.job_number // "")"' "$JOBS_JSON")
  fi
done < <(jq -r '.items[]? | "\(.id)\t\(.name)\t\(.status)"' "$WORKFLOW_JSON")

if [ -s "$ARTIFACTS_LIST" ]; then
  echo "" >> "$SUMMARY_MD"
  echo "#### Artifacts" >> "$SUMMARY_MD"
  cat "$ARTIFACTS_LIST" >> "$SUMMARY_MD"
  echo "Artifacts:"
  cat "$ARTIFACTS_LIST"
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  cat "$SUMMARY_MD" >> "${GITHUB_STEP_SUMMARY}"
fi

if [ "$ALL_OK" != "true" ]; then
  echo "ERROR: CircleCI pipeline #${PIPELINE_NUMBER} did not succeed. Inspect ${PIPELINE_URL}" >&2
  exit 1
fi

if [ -n "$DOWNLOAD_DIR" ]; then
  mkdir -p "$DOWNLOAD_DIR"
  DL_COUNT=0
  while IFS=$'\t' read -r _jn art_path art_url; do
    [ -n "$art_path" ] || continue
    if [ -n "$ARTIFACT_PREFIX" ]; then
      case "$art_path" in
        "${ARTIFACT_PREFIX}"*) ;;
        *) continue ;;
      esac
    fi
    base_name="$(basename "$art_path")"
    echo "Downloading CircleCI artifact: ${art_path} -> ${DOWNLOAD_DIR}/${base_name}"
    cci_download_file "$TOKEN" "$art_url" "${DOWNLOAD_DIR}/${base_name}"
    DL_COUNT=$((DL_COUNT + 1))
  done < "$ARTIFACTS_TSV"

  if [ "$DL_COUNT" -eq 0 ]; then
    echo "ERROR: Expected downloadable artifacts (prefix='${ARTIFACT_PREFIX}') from CircleCI pipeline #${PIPELINE_NUMBER}, found 0." >&2
    exit 1
  fi

  shopt -s nullglob
  for sumfile in "${DOWNLOAD_DIR}"/SHA256SUMS-*.txt; do
    echo "Verifying checksums: $(basename "$sumfile")"
    (cd "$DOWNLOAD_DIR" && sha256sum -c "$(basename "$sumfile")")
  done
  echo "Downloaded and verified ${DL_COUNT} CircleCI artifact(s) into ${DOWNLOAD_DIR}"
fi

echo "CircleCI pipeline #${PIPELINE_NUMBER} succeeded."
