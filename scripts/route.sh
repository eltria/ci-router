#!/usr/bin/env bash
# Policy-driven pluggable CI/CD runner router.
# Loads a TOML policy (bundled policy.toml, local override, or remote policy repo),
# dynamically loads provider plugins from providers/*.sh, and walks each platform's
# configured `order` array to pick the first healthy provider with quota headroom.
#
# Usage:
#   scripts/route.sh [--policy-file <path>] [--policy-repo <owner/repo> --policy-path <path> [--policy-ref <ref>]]
set -euo pipefail

ROUTER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROUTER_ROOT}/lib/common.sh"

POLICY_FILE="${CI_POLICY_FILE:-}"
POLICY_REPO="${CI_POLICY_REPO:-}"
POLICY_PATH="${CI_POLICY_PATH:-policy.toml}"
POLICY_REF="${CI_POLICY_REF:-main}"
EXTRA_PROVIDERS_DIR="${CI_EXTRA_PROVIDERS_DIR:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --policy-file) POLICY_FILE="$2"; shift 2 ;;
    --policy-repo) POLICY_REPO="$2"; shift 2 ;;
    --policy-path) POLICY_PATH="$2"; shift 2 ;;
    --policy-ref)  POLICY_REF="$2"; shift 2 ;;
    --providers-dir) EXTRA_PROVIDERS_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0 ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      exit 2 ;;
  esac
done

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

# 1. Resolve policy.toml source: explicit local file -> remote repo -> bundled default
RESOLVED_POLICY="${ROUTER_ROOT}/policy.toml"
POLICY_SOURCE="bundled:policy.toml"

if [ -n "$POLICY_FILE" ]; then
  if [ ! -f "$POLICY_FILE" ]; then
    echo "ERROR: Specified --policy-file not found: ${POLICY_FILE}" >&2
    exit 1
  fi
  RESOLVED_POLICY="$POLICY_FILE"
  POLICY_SOURCE="file:${POLICY_FILE}"
elif [ -n "$POLICY_REPO" ]; then
  REMOTE_POLICY="${TMP_DIR}/remote-policy.toml"
  POLICY_TOK="${CI_POLICY_TOKEN:-${GH_QUOTA_CHECK_TOKEN:-${GITHUB_TOKEN:-}}}"
  if [ -z "$POLICY_TOK" ]; then
    echo "::warning::CI_POLICY_REPO=${POLICY_REPO} set without token; falling back to bundled policy.toml" >&2
  else
    PCODE="$(curl -sS --connect-timeout 8 --max-time 20 \
      -A "${CI_ROUTER_UA}" \
      -H "Authorization: Bearer ${POLICY_TOK}" \
      -H "Accept: application/vnd.github.raw+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      -o "${REMOTE_POLICY}" -w "%{http_code}" \
      "${GITHUB_API_BASE}/repos/${POLICY_REPO}/contents/${POLICY_PATH}?ref=${POLICY_REF}" || true)"
    if [ "$PCODE" = "200" ] && [ -s "$REMOTE_POLICY" ]; then
      RESOLVED_POLICY="$REMOTE_POLICY"
      POLICY_SOURCE="repo:${POLICY_REPO}/${POLICY_PATH}@${POLICY_REF}"
    else
      echo "::warning::Failed to fetch ${POLICY_REPO}/${POLICY_PATH}@${POLICY_REF} (HTTP ${PCODE:-000}); falling back to bundled policy.toml" >&2
    fi
  fi
fi

# 2. Load TOML policy into shell variables
eval "$(python3 "${ROUTER_ROOT}/lib/parse-policy.py" "${RESOLVED_POLICY}")"

HOSTED_LINUX_JSON="${POLICY_HOSTED_LINUX_JSON}"
HOSTED_MACOS_JSON="${POLICY_HOSTED_MACOS_JSON}"
SELF_LINUX_JSON="${POLICY_SELF_LINUX_JSON}"
SELF_PUBLISH_JSON="${POLICY_SELF_PUBLISH_JSON:-${POLICY_SELF_LINUX_JSON}}"
SELF_MACOS_JSON="${POLICY_SELF_MACOS_JSON}"
SELF_RUST_JSON="${POLICY_SELF_RUST_JSON}"
GCB_DISPATCHER_JSON="${POLICY_GCB_DISPATCHER_JSON}"
CCI_DISPATCHER_JSON="${POLICY_CCI_DISPATCHER_JSON}"
MACOS_HEALTH_LABEL="${POLICY_MACOS_HEALTH_LABEL}"

# Env vars may override TOML defaults for backward compatibility / emergency tuning
LIMIT_MIN="$(sanitize_int "${CI_QUOTA_LIMIT_MIN:-}" "${POLICY_GH_LIMIT_MIN}")"
RESERVE_LINUX_MIN="$(sanitize_int "${CI_QUOTA_RESERVE_LINUX_MIN:-}" "${POLICY_GH_RESERVE_LINUX_MIN}")"
RESERVE_MACOS_MIN="$(sanitize_int "${CI_QUOTA_RESERVE_MACOS_MIN:-}" "${POLICY_GH_RESERVE_MACOS_MIN}")"
GCB_LIMIT_MIN="$(sanitize_int "${CI_CLOUDBUILD_LIMIT_MIN:-}" "${POLICY_GCB_LIMIT_MIN}")"
GCB_RESERVE_LINUX_MIN="$(sanitize_int "${CI_CLOUDBUILD_RESERVE_LINUX_MIN:-}" "${POLICY_GCB_RESERVE_LINUX_MIN}")"
CCI_LIMIT_CR="$(sanitize_int "${CI_CIRCLECI_LIMIT_CREDITS:-}" "${POLICY_CCI_LIMIT_CR}")"
CCI_RESERVE_LINUX_CR="$(sanitize_int "${CI_CIRCLECI_RESERVE_LINUX_CREDITS:-}" "${POLICY_CCI_RESERVE_LINUX_CR}")"
CCI_RESERVE_MACOS_CR="$(sanitize_int "${CI_CIRCLECI_RESERVE_MACOS_CREDITS:-}" "${POLICY_CCI_RESERVE_MACOS_CR}")"

INPUT_MODE="$(normalize_mode "${RUNNER_MODE_INPUT:-}")"
VAR_MODE="$(normalize_mode "${CI_RUNNER_MODE:-}")"
RELEASE_BACKEND_VAR="$(normalize_mode "${CI_RELEASE_BACKEND:-}")"
if [ -z "$VAR_MODE" ] && [ "$RELEASE_BACKEND_VAR" = "circleci" ]; then
  VAR_MODE="circleci"
fi

REPO="${GITHUB_REPOSITORY:-}"
OWNER="${GITHUB_REPOSITORY_OWNER:-${REPO%%/*}}"
YEAR="$(date -u +%Y)"
MONTH_NUM="$((10#$(date -u +%m)))"
MONTH_PADDED="$(date -u +%m)"
MONTH_KEY="${YEAR}-${MONTH_PADDED}"
MONTH_START="${MONTH_KEY}-01"
MONTH_PREFIX="${MONTH_KEY}-"

OTHER_REPOS_OFFSET=0
RAW_OFFSET="${CI_QUOTA_OTHER_REPOS_MIN:-}"
if [[ "$RAW_OFFSET" =~ ^([0-9]{4}-[0-9]{2}):([0-9]+)$ ]]; then
  [ "${BASH_REMATCH[1]}" = "${MONTH_KEY}" ] && OTHER_REPOS_OFFSET="${BASH_REMATCH[2]}"
else
  OTHER_REPOS_OFFSET="$(sanitize_int "$RAW_OFFSET" 0)"
fi

# 3. Load all built-in + optional extra provider plugins
for pfile in "${ROUTER_ROOT}"/providers/*.sh; do
  [ -f "$pfile" ] && source "$pfile"
done
if [ -n "$EXTRA_PROVIDERS_DIR" ] && [ -d "$EXTRA_PROVIDERS_DIR" ]; then
  for pfile in "${EXTRA_PROVIDERS_DIR}"/*.sh; do
    [ -f "$pfile" ] && source "$pfile"
  done
fi

provider_fn_suffix() {
  printf '%s' "$1" | tr '-' '_'
}

# Select first provider in $2 (space-separated order list) that can serve platform $1.
# Prints: "<provider_name>\t<runs_on_json>"
select_for_platform() {
  local platform="$1" order_str="$2" fallback_provider="$3"
  local prov fn runs_on
  local -a provs=()
  IFS=' ' read -r -a provs <<< "$order_str"
  for prov in "${provs[@]}"; do
    [ -n "$prov" ] || continue
    fn="$(provider_fn_suffix "$prov")"
    if ! declare -F "provider_can_serve_${fn}" >/dev/null 2>&1; then
      echo "::warning::Unknown provider '${prov}' in policy.${platform}.order; skipping." >&2
      continue
    fi
    if "provider_can_serve_${fn}" "$platform"; then
      runs_on="$("provider_runs_on_${fn}" "$platform")"
      printf '%s\t%s\n' "$prov" "$runs_on"
      return 0
    fi
  done
  fn="$(provider_fn_suffix "$fallback_provider")"
  echo "::warning::No provider in [${order_str}] met quota/health for '${platform}'; falling back to '${fallback_provider}'." >&2
  runs_on="$("provider_runs_on_${fn}" "$platform")"
  printf '%s\t%s\n' "$fallback_provider" "$runs_on"
}

LINUX_BACKEND="github-hosted"
MACOS_BACKEND="self-hosted"
PUBLISH_BACKEND="github-hosted"
LINUX_RUNS_ON="${HOSTED_LINUX_JSON}"
MACOS_RUNS_ON="${SELF_MACOS_JSON}"
PUBLISH_RUNS_ON="${HOSTED_LINUX_JSON}"
DECISION_REASON=""

EFFECTIVE_OVERRIDE=""
OVERRIDE_SOURCE=""
if [ -n "$INPUT_MODE" ] && [ "$INPUT_MODE" != "auto" ]; then
  EFFECTIVE_OVERRIDE="$INPUT_MODE"
  OVERRIDE_SOURCE="override-input"
elif [ -z "$INPUT_MODE" ] && [ -n "$VAR_MODE" ] && [ "$VAR_MODE" != "auto" ]; then
  EFFECTIVE_OVERRIDE="$VAR_MODE"
  OVERRIDE_SOURCE="override-var"
fi

if [ -n "$EFFECTIVE_OVERRIDE" ]; then
  GH_QUOTA_SOURCE="${OVERRIDE_SOURCE}"
  case "$EFFECTIVE_OVERRIDE" in
    self-hosted)
      LINUX_BACKEND="self-hosted"
      MACOS_BACKEND="self-hosted"
      PUBLISH_BACKEND="self-hosted"
      LINUX_RUNS_ON="${SELF_LINUX_JSON}"
      MACOS_RUNS_ON="${SELF_MACOS_JSON}"
      PUBLISH_RUNS_ON="${SELF_PUBLISH_JSON}"
      DECISION_REASON="Forced self-hosted (${OVERRIDE_SOURCE})"
      ;;
    circleci)
      # CircleCI serves Linux/Android builds only; macOS/iOS stays self-hosted (pack-jump) or local.
      LINUX_BACKEND="circleci"
      MACOS_BACKEND="self-hosted"
      PUBLISH_BACKEND="self-hosted"
      LINUX_RUNS_ON="${CCI_DISPATCHER_JSON}"
      MACOS_RUNS_ON="${SELF_MACOS_JSON}"
      PUBLISH_RUNS_ON="${SELF_PUBLISH_JSON}"
      DECISION_REASON="Forced CircleCI for Linux (${OVERRIDE_SOURCE}; macOS stays self-hosted)"
      ;;
    cloudbuild)
      # Google Cloud Build runs Linux containers only (no native macOS); keep macOS on self-hosted.
      LINUX_BACKEND="cloudbuild"
      MACOS_BACKEND="self-hosted"
      PUBLISH_BACKEND="self-hosted"
      LINUX_RUNS_ON="${GCB_DISPATCHER_JSON}"
      MACOS_RUNS_ON="${SELF_MACOS_JSON}"
      PUBLISH_RUNS_ON="${SELF_PUBLISH_JSON}"
      DECISION_REASON="Forced Google Cloud Build for Linux (${OVERRIDE_SOURCE}; macOS stays self-hosted)"
      ;;
    hosted)
      LINUX_BACKEND="github-hosted"
      MACOS_BACKEND="github-hosted"
      PUBLISH_BACKEND="github-hosted"
      LINUX_RUNS_ON="${HOSTED_LINUX_JSON}"
      MACOS_RUNS_ON="${HOSTED_MACOS_JSON}"
      PUBLISH_RUNS_ON="${HOSTED_LINUX_JSON}"
      DECISION_REASON="Forced GitHub-hosted (${OVERRIDE_SOURCE})"
      ;;
  esac
else
  # Probe every unique provider referenced in policy orders
  ALL_REFERENCED="$(printf '%s\n' ${POLICY_LINUX_ORDER} ${POLICY_MACOS_ORDER} ${POLICY_PUBLISH_ORDER} | sort -u)"
  while IFS= read -r prov; do
    [ -n "$prov" ] || continue
    fn="$(provider_fn_suffix "$prov")"
    if declare -F "provider_probe_${fn}" >/dev/null 2>&1; then
      "provider_probe_${fn}"
    fi
  done <<< "$ALL_REFERENCED"

  IFS=$'\t' read -r LINUX_BACKEND LINUX_RUNS_ON < <(select_for_platform linux "${POLICY_LINUX_ORDER}" "self-hosted")
  IFS=$'\t' read -r MACOS_BACKEND MACOS_RUNS_ON < <(select_for_platform macos "${POLICY_MACOS_ORDER}" "self-hosted")
  IFS=$'\t' read -r PUBLISH_BACKEND PUBLISH_RUNS_ON < <(select_for_platform publish "${POLICY_PUBLISH_ORDER}" "self-hosted")

  DECISION_REASON="Auto [${POLICY_SOURCE}] (gha=${GH_QUOTA_SOURCE}: ${GH_QUOTA_USED_MIN}/${LIMIT_MIN}m${GH_QUOTA_DETAIL}, rem=${GH_QUOTA_REMAINING_MIN}m; cloudbuild=${GCB_SOURCE}: ${GCB_USED_MIN}/${GCB_LIMIT_MIN}m, rem=${GCB_REMAINING_MIN}m; circleci=${CCI_SOURCE}: ${CCI_USED_CR}/${CCI_LIMIT_CR}cr, rem=${CCI_REMAINING_CR}cr; ${MACOS_HEALTH_LABEL}=${SELF_MACOS_STATUS}; public=${GH_REPO_IS_PUBLIC})"
fi

ANDROID_SELF="false"
IOS_SELF="false"
FULL_CIRCLECI="false"
[ "$LINUX_BACKEND" = "self-hosted" ] && ANDROID_SELF="true"
[ "$MACOS_BACKEND" = "self-hosted" ] && IOS_SELF="true"
if [ "$LINUX_BACKEND" = "circleci" ] && [ "$MACOS_BACKEND" = "circleci" ]; then
  FULL_CIRCLECI="true"
fi

if [ "$FULL_CIRCLECI" = "true" ]; then
  MODE_EFFECTIVE="circleci"
elif [ "$LINUX_BACKEND" = "$MACOS_BACKEND" ]; then
  MODE_EFFECTIVE="$( [ "$LINUX_BACKEND" = "github-hosted" ] && echo "hosted" || echo "$LINUX_BACKEND" )"
else
  MODE_EFFECTIVE="hybrid"
fi

# Rust jobs needing a C toolchain/linker (e.g. `ring`) use hosted Linux when available,
# else self-hosted Rust runner (defaults to pack-jump Apple Silicon with Xcode clang).
if [ "$LINUX_BACKEND" = "github-hosted" ]; then
  RUST_RUNS_ON="${HOSTED_LINUX_JSON}"
elif [ "$SELF_MACOS_STATUS" = "offline" ] && [ "$MACOS_BACKEND" = "github-hosted" ]; then
  RUST_RUNS_ON="${HOSTED_MACOS_JSON}"
else
  RUST_RUNS_ON="${SELF_RUST_JSON}"
fi

echo "Runner routing decision: ${DECISION_REASON}"
echo "  policy_source:    ${POLICY_SOURCE}"
echo "  mode_effective:   ${MODE_EFFECTIVE}"
echo "  linux_backend:    ${LINUX_BACKEND} (android_backend)"
echo "  macos_backend:    ${MACOS_BACKEND} (ios_backend)"
echo "  publish_backend:  ${PUBLISH_BACKEND}"
echo "  full_circleci:    ${FULL_CIRCLECI}"
echo "  pack_jump_status: ${SELF_MACOS_STATUS}"
echo "  cloudbuild_min:   ${GCB_USED_MIN}/${GCB_LIMIT_MIN} (remaining=${GCB_REMAINING_MIN}, available=${GCB_AVAILABLE})"
echo "  circleci_credits: ${CCI_USED_CR}/${CCI_LIMIT_CR} (remaining=${CCI_REMAINING_CR}, available=${CCI_AVAILABLE})"
echo "  linux_runs_on:    ${LINUX_RUNS_ON}"
echo "  macos_runs_on:    ${MACOS_RUNS_ON}"
echo "  rust_runs_on:     ${RUST_RUNS_ON}"
echo "  publish_runs_on:  ${PUBLISH_RUNS_ON}"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "policy_source=${POLICY_SOURCE}"
    echo "mode_effective=${MODE_EFFECTIVE}"
    echo "quota_source=${GH_QUOTA_SOURCE}"
    echo "quota_used_min=${GH_QUOTA_USED_MIN}"
    echo "quota_limit_min=${LIMIT_MIN}"
    echo "quota_remaining_min=${GH_QUOTA_REMAINING_MIN}"
    echo "linux_backend=${LINUX_BACKEND}"
    echo "macos_backend=${MACOS_BACKEND}"
    echo "publish_backend=${PUBLISH_BACKEND}"
    echo "android_backend=${LINUX_BACKEND}"
    echo "ios_backend=${MACOS_BACKEND}"
    echo "full_circleci=${FULL_CIRCLECI}"
    echo "pack_jump_status=${SELF_MACOS_STATUS}"
    echo "cloudbuild_available=${GCB_AVAILABLE}"
    echo "cloudbuild_used_min=${GCB_USED_MIN}"
    echo "cloudbuild_limit_min=${GCB_LIMIT_MIN}"
    echo "cloudbuild_remaining_min=${GCB_REMAINING_MIN}"
    echo "circleci_available=${CCI_AVAILABLE}"
    echo "circleci_used_credits=${CCI_USED_CR}"
    echo "circleci_limit_credits=${CCI_LIMIT_CR}"
    echo "circleci_remaining_credits=${CCI_REMAINING_CR}"
    echo "linux_runs_on=${LINUX_RUNS_ON}"
    echo "macos_runs_on=${MACOS_RUNS_ON}"
    echo "android_runs_on=${LINUX_RUNS_ON}"
    echo "ios_runs_on=${MACOS_RUNS_ON}"
    echo "rust_runs_on=${RUST_RUNS_ON}"
    echo "publish_runs_on=${PUBLISH_RUNS_ON}"
    echo "linux_is_self_hosted=${ANDROID_SELF}"
    echo "android_is_self_hosted=${ANDROID_SELF}"
    echo "ios_is_self_hosted=${IOS_SELF}"
  } >> "${GITHUB_OUTPUT}"
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  linux_desc="${LINUX_RUNS_ON}"
  [ "$LINUX_BACKEND" = "circleci" ] && linux_desc="CircleCI Linux Docker"
  [ "$LINUX_BACKEND" = "cloudbuild" ] && linux_desc="Google Cloud Build (${GCP_REGION:-${POLICY_GCB_DEFAULT_REGION:-asia-southeast1}})"
  macos_desc="${MACOS_RUNS_ON}"
  [ "$MACOS_BACKEND" = "circleci" ] && macos_desc="CircleCI macOS (m4pro.medium)"
  {
    echo "### Pluggable CI/CD Routing (\`${MODE_EFFECTIVE}\`)"
    echo ""
    echo "- **Policy**: \`${POLICY_SOURCE}\`"
    echo "- **Orders**: Linux \`[${POLICY_LINUX_ORDER}]\` · macOS \`[${POLICY_MACOS_ORDER}]\`"
    echo "- **Quotas**: GHA \`${GH_QUOTA_USED_MIN}/${LIMIT_MIN}m\` (rem \`${GH_QUOTA_REMAINING_MIN}m\`) · Cloud Build \`${GCB_USED_MIN}/${GCB_LIMIT_MIN}m\` (rem \`${GCB_REMAINING_MIN}m\`) · CircleCI \`${CCI_USED_CR}/${CCI_LIMIT_CR}cr\` (rem \`${CCI_REMAINING_CR}cr\`) · \`${MACOS_HEALTH_LABEL}\`: \`${SELF_MACOS_STATUS}\`"
    echo ""
    echo "| Platform | Selected Backend | Target |"
    echo "|---|---|---|"
    echo "| Linux / Android | \`${LINUX_BACKEND}\` | \`${linux_desc}\` |"
    echo "| macOS / iOS | \`${MACOS_BACKEND}\` | \`${macos_desc}\` |"
    echo "| Publish | \`${PUBLISH_BACKEND}\` | \`${PUBLISH_RUNS_ON}\` |"
  } >> "${GITHUB_STEP_SUMMARY}"
fi
