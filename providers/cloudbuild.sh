#!/usr/bin/env bash
# Pluggable provider: cloudbuild (Google Cloud Build)
# Probes real-time current-month build-minute usage against the monthly free tier
# (2,500 min/month on e2-medium). Serves Linux/Docker/Android only; never macOS or Publish.

GCB_AVAILABLE="false"
GCB_USED_MIN=0
GCB_REMAINING_MIN=0
GCB_SOURCE="unchecked"

_gcb_resolve_access_token() {
  if [ -n "${GCP_ACCESS_TOKEN:-}" ]; then
    printf '%s' "${GCP_ACCESS_TOKEN}"
    return 0
  fi
  if [ -n "${GCP_SA_KEY_JSON:-}" ]; then
    python3 "${ROUTER_ROOT}/lib/cloudbuild-helper.py" mint-token 2>/dev/null || true
    return 0
  fi
  return 0
}

provider_probe_cloudbuild() {
  GCB_AVAILABLE="false"
  GCB_USED_MIN=0
  GCB_REMAINING_MIN=0
  GCB_SOURCE="unchecked"

  if [ -n "${CI_TEST_CLOUDBUILD_AVAILABLE:-}" ]; then
    GCB_AVAILABLE="${CI_TEST_CLOUDBUILD_AVAILABLE}"
    GCB_USED_MIN="$(sanitize_int "${CI_TEST_CLOUDBUILD_USED_MIN:-}" 0)"
    GCB_SOURCE="test-override"
    if [ "$GCB_AVAILABLE" = "true" ]; then
      GCB_REMAINING_MIN=$((GCB_LIMIT_MIN - GCB_USED_MIN))
      [ "$GCB_REMAINING_MIN" -lt 0 ] && GCB_REMAINING_MIN=0
    fi
    return 0
  fi

  local project="${GCP_PROJECT_ID:-}"
  local region="${GCP_REGION:-${POLICY_GCB_DEFAULT_REGION:-asia-southeast1}}"
  if [ -z "$project" ]; then
    GCB_SOURCE="no-project"
    return 0
  fi

  local token
  token="$(_gcb_resolve_access_token)"
  if [ -z "$token" ]; then
    GCB_SOURCE="no-credentials"
    return 0
  fi

  local pages=0 page_token="" total_min=0 bfile code page_min has_older next_tok url
  while [ "$pages" -lt 10 ]; do
    pages=$((pages + 1))
    url="${CLOUDBUILD_API_BASE}/projects/${project}/locations/${region}/builds?pageSize=100"
    if [ -n "$page_token" ]; then
      url="${url}&pageToken=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$page_token")"
    fi
    bfile="${TMP_DIR}/gcb_builds_p${pages}.json"
    code="$(gcp_api_request "$token" GET "$url" "" "$bfile" 6)"
    if [ "$code" != "200" ]; then
      if [ "$pages" -eq 1 ]; then
        GCB_SOURCE="api-error-${code}"
        return 0
      fi
      break
    fi
    read -r page_min has_older next_tok < <(
      python3 "${ROUTER_ROOT}/lib/cloudbuild-helper.py" sum-minutes \
        --month-prefix "${MONTH_PREFIX}" \
        --month-start "${MONTH_START}" \
        --file "$bfile"
    )
    total_min=$((total_min + ${page_min:-0}))
    [ "${has_older:-0}" = "1" ] && break
    [ -z "${next_tok:-}" ] && break
    page_token="$next_tok"
  done

  GCB_AVAILABLE="true"
  GCB_USED_MIN="$total_min"
  GCB_REMAINING_MIN=$((GCB_LIMIT_MIN - GCB_USED_MIN))
  if [ "$GCB_REMAINING_MIN" -lt 0 ]; then
    GCB_REMAINING_MIN=0
  fi
  GCB_SOURCE="builds-api(${region})"
  return 0
}

provider_can_serve_cloudbuild() {
  local platform="$1"
  [ "$GCB_AVAILABLE" = "true" ] || return 1
  case "$platform" in
    # Cloud Build workers are Linux containers only (no native macOS/Xcode; Publish stays on GHA OIDC).
    linux) [ "$GCB_REMAINING_MIN" -ge "$GCB_RESERVE_LINUX_MIN" ] ;;
    *)     return 1 ;;
  esac
}

provider_runs_on_cloudbuild() {
  # Cloud Build jobs are submitted/watched by the lightweight dispatcher runner (e.g. orange-sg, $0).
  printf '%s' "$GCB_DISPATCHER_JSON"
}
