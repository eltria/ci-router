#!/usr/bin/env bash
# Shared HTTP, integer sanitization, and mode normalization helpers for ci-router.

CI_ROUTER_UA="${CI_ROUTER_USER_AGENT:-CI-Router/1.0}"
GITHUB_API_BASE="${GITHUB_API_URL:-https://api.github.com}"
CIRCLECI_API_BASE="${CIRCLECI_API_URL:-https://circleci.com/api/v2}"
CIRCLECI_V1_API_BASE="${CIRCLECI_V1_API_URL:-https://circleci.com/api/v1.1}"
CLOUDBUILD_API_BASE="${CLOUDBUILD_API_URL:-https://cloudbuild.googleapis.com/v1}"
GCS_UPLOAD_API_BASE="${GCS_UPLOAD_API_URL:-https://storage.googleapis.com/upload/storage/v1}"
GCS_API_BASE="${GCS_API_URL:-https://storage.googleapis.com/storage/v1}"

sanitize_int() {
  local raw="${1:-}" default="$2"
  if [[ "$raw" =~ ^[0-9]+$ ]]; then
    printf '%s' "$raw"
  else
    printf '%s' "$default"
  fi
}

normalize_mode() {
  local raw
  raw="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  case "$raw" in
    auto|hosted|self-hosted|circleci|cloudbuild) printf '%s' "$raw" ;;
    "") printf '' ;;
    *)
      echo "::warning::Ignoring unrecognized runner mode '${raw}'; expected auto|hosted|self-hosted|circleci|cloudbuild." >&2
      printf ''
      ;;
  esac
}

gh_api_get() {
  local token="$1" path="$2" out_file="$3"
  local code
  rm -f "${out_file}"
  code="$(curl -sS \
    --connect-timeout 8 \
    --max-time 20 \
    -A "${CI_ROUTER_UA}" \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -o "${out_file}" \
    -w "%{http_code}" \
    "${GITHUB_API_BASE}${path}" || true)"
  printf '%s' "${code:-000}"
}

cci_api_request() {
  local token="$1" method="$2" full_url="$3" body="${4:-}" out_file="$5"
  local attempt max_attempts="${6:-10}" code curl_rc
  local args=(
    -sS --http1.1 --connect-timeout 10 --max-time 30
    -A "${CI_ROUTER_UA}"
    -X "${method}"
    -H "Circle-Token: ${token}"
    -H "Accept: application/json"
    -o "${out_file}"
    -w "%{http_code}"
  )
  if [ -n "$body" ]; then
    args+=(-H "Content-Type: application/json" --data "${body}")
  fi

  for attempt in $(seq 1 "$max_attempts"); do
    rm -f "${out_file}"
    curl_rc=0
    code="$(curl "${args[@]}" "${full_url}")" || curl_rc=$?
    code="${code:-000}"
    # Retry TLS/transport resets (HTTP 000 before HTTP bytes leave client -> safe even for POST)
    # and transient 429/5xx on idempotent GETs.
    if [ "$code" = "000" ] || { [ "$method" = "GET" ] && [[ "$code" =~ ^(429|500|502|503|504)$ ]]; }; then
      if [ "$attempt" -lt "$max_attempts" ]; then
        sleep 1
        continue
      fi
    fi
    printf '%s' "$code"
    return 0
  done
  printf '000'
}

cci_download_file() {
  local token="$1" url="$2" dest="$3"
  local attempt max_attempts=10 code curl_rc
  for attempt in $(seq 1 "$max_attempts"); do
    rm -f "$dest"
    curl_rc=0
    code="$(curl -sSL --http1.1 --connect-timeout 15 --max-time 300 \
      -A "${CI_ROUTER_UA}" \
      -H "Circle-Token: ${token}" \
      -o "$dest" \
      -w "%{http_code}" \
      "$url")" || curl_rc=$?
    code="${code:-000}"
    if [ "$code" = "200" ] && [ -f "$dest" ]; then
      return 0
    fi
    if [ "$attempt" -lt "$max_attempts" ]; then
      echo "Retrying artifact download $(basename "$dest") (attempt ${attempt}/${max_attempts}, http=${code}, rc=${curl_rc})..." >&2
      sleep 2
    fi
  done
  echo "ERROR: Failed to download artifact from ${url} (last http=${code})" >&2
  return 1
}

gcp_api_request() {
  local token="$1" method="$2" full_url="$3" body="${4:-}" out_file="$5"
  local attempt max_attempts="${6:-8}" code curl_rc
  local args=(
    -sS --http1.1 --connect-timeout 10 --max-time 45
    -A "${CI_ROUTER_UA}"
    -X "${method}"
    -H "Authorization: Bearer ${token}"
    -H "Accept: application/json"
    -o "${out_file}"
    -w "%{http_code}"
  )
  if [ -n "$body" ]; then
    args+=(-H "Content-Type: application/json" --data "${body}")
  fi

  for attempt in $(seq 1 "$max_attempts"); do
    rm -f "${out_file}"
    curl_rc=0
    code="$(curl "${args[@]}" "${full_url}")" || curl_rc=$?
    code="${code:-000}"
    if [ "$code" = "000" ] || { [ "$method" = "GET" ] && [[ "$code" =~ ^(429|500|502|503|504)$ ]]; }; then
      if [ "$attempt" -lt "$max_attempts" ]; then
        sleep 1
        continue
      fi
    fi
    printf '%s' "$code"
    return 0
  done
  printf '000'
}
