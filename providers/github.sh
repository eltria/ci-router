#!/usr/bin/env bash
# Pluggable provider: github-hosted
# Detects public-repo free bypass and private-repo monthly Actions quota via Billing API,
# fast concurrent cross-repo audit (using GH_QUOTA_CHECK_TOKEN or GH_RUNNER_CHECK_TOKEN
# fallback), single-repo audit, and account-wide billing lockout annotation detection.

GH_QUOTA_SOURCE="unchecked"
GH_QUOTA_USED_MIN=0
GH_QUOTA_REMAINING_MIN=0
GH_QUOTA_DETAIL=""
GH_REPO_IS_PUBLIC="false"

_gh_run_audit_helper() {
  local token="$1"
  shift
  GH_AUDIT_TOKEN="$token" python3 "${ROUTER_ROOT}/lib/github-audit.py" "$@" \
    --api-base "${GITHUB_API_BASE}" \
    --user-agent "${CI_ROUTER_UA}" \
    --month-start "${MONTH_START}" \
    --limit-min "${LIMIT_MIN}"
}

provider_probe_github_hosted() {
  GH_QUOTA_SOURCE=""
  GH_QUOTA_USED_MIN=0
  GH_QUOTA_REMAINING_MIN="${LIMIT_MIN}"
  GH_QUOTA_DETAIL=""
  GH_REPO_IS_PUBLIC="false"

  local billing_token="${GH_QUOTA_CHECK_TOKEN:-}"
  local cross_repo_token="${GH_QUOTA_CHECK_TOKEN:-${GH_RUNNER_CHECK_TOKEN:-}}"
  local repo_token="${GITHUB_TOKEN:-}"
  local lockout_detected=0

  if [ "${CI_REPO_IS_PUBLIC:-}" = "true" ]; then
    GH_REPO_IS_PUBLIC="true"
  elif [ -n "$REPO" ] && [ -n "${repo_token:-$cross_repo_token}" ] && [ -z "${CI_TEST_QUOTA_REMAINING_MIN:-}" ]; then
    local meta_file="${TMP_DIR}/gh_repo_meta.json"
    local rmcode
    rmcode="$(gh_api_get "${repo_token:-$cross_repo_token}" "/repos/${REPO}" "$meta_file")"
    if [ "$rmcode" = "200" ] && [ "$(jq -r '.private // true' "$meta_file" 2>/dev/null)" = "false" ]; then
      GH_REPO_IS_PUBLIC="true"
    fi
  fi

  if [ -n "${CI_TEST_QUOTA_REMAINING_MIN:-}" ]; then
    GH_QUOTA_REMAINING_MIN="$(sanitize_int "$CI_TEST_QUOTA_REMAINING_MIN" 0)"
    GH_QUOTA_USED_MIN=$((LIMIT_MIN - GH_QUOTA_REMAINING_MIN))
    [ "$GH_QUOTA_USED_MIN" -lt 0 ] && GH_QUOTA_USED_MIN=0
    GH_QUOTA_SOURCE="test-override"
    return 0
  fi

  # 1. Preferred: GitHub Enhanced Billing Usage API (requires GH_QUOTA_CHECK_TOKEN with Account Plan: Read).
  if [ -n "$billing_token" ] && [ -n "$OWNER" ]; then
    local usage_file="${TMP_DIR}/gh_billing_usage.json"
    local ucode
    ucode="$(gh_api_get "$billing_token" "/users/${OWNER}/settings/billing/usage?year=${YEAR}&month=${MONTH_NUM}" "$usage_file")"
    if [ "$ucode" = "200" ] && jq -e '.usageItems | type == "array"' "$usage_file" >/dev/null 2>&1; then
      local pub_file="${TMP_DIR}/gh_public_repos.json"
      echo '[]' > "$pub_file"
      local pub_page=1 pub_chunk pcode pub_cnt
      while [ "$pub_page" -le 5 ]; do
        pub_chunk="${TMP_DIR}/gh_pub_p${pub_page}.json"
        pcode="$(gh_api_get "$billing_token" "/users/${OWNER}/repos?type=owner&per_page=100&page=${pub_page}" "$pub_chunk")"
        if [ "$pcode" != "200" ] || ! jq -e 'type == "array"' "$pub_chunk" >/dev/null 2>&1; then
          break
        fi
        pub_cnt="$(jq 'length' "$pub_chunk")"
        jq -s '.[0] + (.[1] | map(select(.private == false) | .name))' "$pub_file" "$pub_chunk" > "${pub_file}.next"
        mv "${pub_file}.next" "$pub_file"
        [ "$pub_cnt" -lt 100 ] && break
        pub_page=$((pub_page + 1))
      done

      local used_api overage priv_usd pub_usd pub_min limit_usd
      read -r used_api overage priv_usd pub_usd pub_min < <(jq -r --slurpfile pub "$pub_file" '
        (($pub[0] // []) | map({key: ascii_downcase, value: true}) | from_entries) as $pub_set
        | [
            .usageItems[]
            | select(((.product // "") | ascii_downcase) == "actions")
            | select(((.unitType // "") | ascii_downcase) | test("minute"))
          ] as $all_items
        | [$all_items[] | select(((.repositoryName // "") | ascii_downcase) as $rn | ($pub_set[$rn] == null))] as $priv_items
        | [$all_items[] | select(((.repositoryName // "") | ascii_downcase) as $rn | ($pub_set[$rn] != null))] as $pub_items
        | ($priv_items | map(.grossAmount // 0) | add // 0) as $priv_usd
        | ($priv_items | map(.netAmount // 0) | add // 0) as $net_usd
        | ($pub_items | map(.grossAmount // 0) | add // 0) as $pub_usd
        | (
            if $priv_usd > 0 then (($priv_usd / 0.006) | ceil)
            else (
              $priv_items
              | map(
                  (.quantity // .grossQuantity // 0) * (
                    if ((.sku // "") | ascii_downcase | test("macos")) then 10
                    elif ((.sku // "") | ascii_downcase | test("windows")) then 2
                    elif ((.sku // "") | ascii_downcase | test("slim")) then 0.3334
                    else 1
                    end
                  )
                )
              | add // 0 | ceil
            )
            end
          ) as $used_min
        | (($pub_usd / 0.006) | ceil) as $pub_min
        | "\($used_min) \(if $net_usd > 0 then 1 else 0 end) \((($priv_usd * 100) | round) / 100) \((($pub_usd * 100) | round) / 100) \($pub_min)"
      ' "$usage_file")
      GH_QUOTA_SOURCE="billing-api"
      GH_QUOTA_USED_MIN="$used_api"
      limit_usd="$(awk -v m="$LIMIT_MIN" 'BEGIN { printf "%.2f", m * 0.006 }')"
      GH_QUOTA_DETAIL="$(awk -v p="$priv_usd" -v l="$limit_usd" -v u="$pub_usd" -v um="$pub_min" 'BEGIN { printf " ($%.2f/$%s; excluded public: $%.2f / %sm)", p, l, u, um }')"
      if [ "$overage" = "1" ] && [ "$GH_QUOTA_USED_MIN" -lt "$LIMIT_MIN" ]; then
        GH_QUOTA_USED_MIN="$LIMIT_MIN"
      fi
    else
      local summary_file="${TMP_DIR}/gh_billing_summary.json"
      local scode
      scode="$(gh_api_get "$billing_token" "/users/${OWNER}/settings/billing/usage/summary?year=${YEAR}&month=${MONTH_NUM}" "$summary_file")"
      if [ "$scode" = "200" ] && jq -e '.usageItems | type == "array"' "$summary_file" >/dev/null 2>&1; then
        local used_api overage
        read -r used_api overage < <(jq -r '
          [.usageItems[] | select(((.product // "") | ascii_downcase) == "actions") | select(((.unitType // "") | ascii_downcase) | test("minute"))] as $items
          | ($items | map(.grossAmount // 0) | add // 0) as $gross_usd
          | ($items | map(.netAmount // 0) | add // 0) as $net_usd
          | (if $gross_usd > 0 then (($gross_usd / 0.006) | ceil) else 0 end) as $used_min
          | "\($used_min) \(if $net_usd > 0 then 1 else 0 end)"
        ' "$summary_file")
        GH_QUOTA_SOURCE="billing-api-summary"
        GH_QUOTA_USED_MIN="$used_api"
        if [ "$overage" = "1" ] && [ "$GH_QUOTA_USED_MIN" -lt "$LIMIT_MIN" ]; then
          GH_QUOTA_USED_MIN="$LIMIT_MIN"
        fi
      fi
    fi
  fi

  # 2. Account-wide cross-repo audit: uses GH_QUOTA_CHECK_TOKEN or GH_RUNNER_CHECK_TOKEN
  #    (`repo` scope PAT) with keep-alive concurrency & early short-circuiting so private repos
  #    without a dedicated Billing PAT still aggregate all owned private repos' monthly minutes
  #    AND detect account-wide billing lockouts in seconds.
  if [ -z "$GH_QUOTA_SOURCE" ] && [ -n "$cross_repo_token" ] && [ "$GH_REPO_IS_PUBLIC" != "true" ]; then
    local cross_out cross_min cross_lock cross_cnt
    if cross_out="$(_gh_run_audit_helper "$cross_repo_token" cross-repo --repo "$REPO" --owner "$OWNER" 2>/dev/null)"; then
      read -r cross_min cross_lock cross_cnt <<< "$cross_out"
      GH_QUOTA_SOURCE="cross-repo-audit"
      GH_QUOTA_USED_MIN="${cross_min:-0}"
      if [ "${cross_cnt:-0}" -gt 1 ]; then
        GH_QUOTA_DETAIL=" (${cross_cnt} private repos)"
      fi
      [ "${cross_lock:-0}" = "1" ] && lockout_detected=1
    fi
  fi

  # 3. Single-repo fallback (zero-PAT or single-repo scoped token) + optional CI_QUOTA_OTHER_REPOS_MIN offset.
  if [ -z "$GH_QUOTA_SOURCE" ]; then
    local fallback_token="${repo_token:-$cross_repo_token}"
    if [ -n "$fallback_token" ] && [ -n "$REPO" ]; then
      local single_out r_min r_lock
      if single_out="$(_gh_run_audit_helper "$fallback_token" single-repo --repo "$REPO" 2>/dev/null)"; then
        read -r r_min r_lock <<< "$single_out"
      else
        r_min=0
        r_lock=0
      fi
      GH_QUOTA_USED_MIN=$((${r_min:-0} + OTHER_REPOS_OFFSET))
      lockout_detected="${r_lock:-0}"
      GH_QUOTA_SOURCE="repo-audit"
    else
      GH_QUOTA_USED_MIN="${OTHER_REPOS_OFFSET}"
      GH_QUOTA_SOURCE="no-token-fallback"
    fi
  fi

  # 4. Billing-API lag safety net: even if Billing API still reports remaining minutes, check the
  #    current repo's latest failed runs for real-time budget lockout annotations.
  if [ "$lockout_detected" != "1" ] && [ "$GH_REPO_IS_PUBLIC" != "true" ] && [ -n "$REPO" ]; then
    if [ "$GH_QUOTA_SOURCE" = "billing-api" ] || [ "$GH_QUOTA_SOURCE" = "billing-api-summary" ]; then
      local est_rem=$((LIMIT_MIN - GH_QUOTA_USED_MIN))
      local lock_token="${repo_token:-$cross_repo_token}"
      if [ "$est_rem" -ge "$RESERVE_LINUX_MIN" ] && [ -n "$lock_token" ]; then
        local lock_flag
        lock_flag="$(_gh_run_audit_helper "$lock_token" check-lockout --repo "$REPO" 2>/dev/null || echo 0)"
        [ "$lock_flag" = "1" ] && lockout_detected=1
      fi
    fi
  fi

  if [ "$lockout_detected" = "1" ]; then
    GH_QUOTA_SOURCE="billing-lockout-detected"
    GH_QUOTA_REMAINING_MIN=0
    if [ "$GH_QUOTA_USED_MIN" -lt "$LIMIT_MIN" ]; then
      GH_QUOTA_USED_MIN="$LIMIT_MIN"
    fi
  else
    GH_QUOTA_REMAINING_MIN=$((LIMIT_MIN - GH_QUOTA_USED_MIN))
    if [ "$GH_QUOTA_REMAINING_MIN" -lt 0 ]; then
      GH_QUOTA_REMAINING_MIN=0
    fi
  fi
  return 0
}

provider_can_serve_github_hosted() {
  local platform="$1"
  [ "$GH_REPO_IS_PUBLIC" = "true" ] && return 0
  case "$platform" in
    linux|publish) [ "$GH_QUOTA_REMAINING_MIN" -ge "$RESERVE_LINUX_MIN" ] ;;
    macos)         [ "$GH_QUOTA_REMAINING_MIN" -ge "$RESERVE_MACOS_MIN" ] ;;
    *) return 1 ;;
  esac
}

provider_runs_on_github_hosted() {
  local platform="$1"
  case "$platform" in
    macos) printf '%s' "$HOSTED_MACOS_JSON" ;;
    *)     printf '%s' "$HOSTED_LINUX_JSON" ;;
  esac
}
