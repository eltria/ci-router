#!/usr/bin/env bash
# Pluggable provider: self-hosted
# Checks online availability of self-hosted runners (e.g. pack-jump for macOS).

SELF_MACOS_STATUS="unknown"

provider_probe_self_hosted() {
  SELF_MACOS_STATUS="unknown"
  if [ -n "${CI_TEST_PACK_JUMP_STATUS:-}" ]; then
    SELF_MACOS_STATUS="${CI_TEST_PACK_JUMP_STATUS}"
    return 0
  fi
  if [ -z "$REPO" ]; then
    return 0
  fi

  local label_lc
  label_lc="$(printf '%s' "${MACOS_HEALTH_LABEL:-pack-jump}" | tr '[:upper:]' '[:lower:]')"
  local tok rfile code online_cnt
  for tok in "${GH_RUNNER_CHECK_TOKEN:-}" "${GH_QUOTA_CHECK_TOKEN:-}" "${GITHUB_TOKEN:-}"; do
    [ -n "$tok" ] || continue
    rfile="${TMP_DIR}/sh_runners.json"
    code="$(gh_api_get "$tok" "/repos/${REPO}/actions/runners?per_page=100" "$rfile")"
    if [ "$code" = "200" ] && jq -e '.runners | type == "array"' "$rfile" >/dev/null 2>&1; then
      online_cnt="$(jq -r --arg lbl "$label_lc" '
        [
          .runners[]
          | select((.status // "" | ascii_downcase) == "online")
          | select(
              ((.name // "" | ascii_downcase) | contains($lbl))
              or ((.labels // []) | map(.name // "" | ascii_downcase) | any(. == $lbl))
            )
        ] | length
      ' "$rfile" 2>/dev/null || echo 0)"
      if [ "$online_cnt" -gt 0 ]; then
        SELF_MACOS_STATUS="online"
      else
        SELF_MACOS_STATUS="offline"
      fi
      return 0
    fi
  done
  return 0
}

provider_can_serve_self_hosted() {
  local platform="$1"
  case "$platform" in
    macos)
      # Only route away from self-hosted macOS when confirmed offline; unknown (e.g. 403)
      # stays optimistic to avoid burning paid/limited cloud macOS credits unnecessarily.
      [ "$SELF_MACOS_STATUS" != "offline" ]
      ;;
    linux|publish)
      return 0
      ;;
    *) return 1 ;;
  esac
}

provider_runs_on_self_hosted() {
  local platform="$1"
  case "$platform" in
    macos)   printf '%s' "$SELF_MACOS_JSON" ;;
    publish) printf '%s' "${SELF_PUBLISH_JSON:-${SELF_LINUX_JSON}}" ;;
    *)       printf '%s' "$SELF_LINUX_JSON" ;;
  esac
}
