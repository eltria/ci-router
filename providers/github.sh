#!/usr/bin/env bash
# Pluggable provider: github-hosted
# Detects public-repo free bypass and private-repo monthly Actions quota via Billing API / audits.

GH_QUOTA_SOURCE="unchecked"
GH_QUOTA_USED_MIN=0
GH_QUOTA_REMAINING_MIN=0
GH_QUOTA_DETAIL=""
GH_REPO_IS_PUBLIC="false"

_gh_audit_repo_month() {
  local token="$1" repo="$2" check_lockout="$3"
  local page=1 run_list="${TMP_DIR}/gh_run_ids.tsv" results_dir="${TMP_DIR}/gh_job_results"
  : > "$run_list"
  rm -rf "$results_dir"
  mkdir -p "$results_dir"

  while [ "$page" -le 5 ]; do
    local runs_file="${TMP_DIR}/gh_runs_p${page}.json"
    local code
    code="$(gh_api_get "$token" "/repos/${repo}/actions/runs?created=%3E%3D${MONTH_START}&per_page=100&page=${page}" "$runs_file")"
    [ "$code" != "200" ] && break
    local run_count
    run_count="$(jq -r '.workflow_runs | length' "$runs_file" 2>/dev/null || echo 0)"
    [ "$run_count" -eq 0 ] && break
    jq -r '.workflow_runs[]? | select(.status == "completed") | "\(.id)\t\(.conclusion // "")"' "$runs_file" >> "$run_list" 2>/dev/null || true
    [ "$run_count" -lt 100 ] && break
    page=$((page + 1))
  done

  if [ ! -s "$run_list" ]; then
    printf '0 0\n'
    return 0
  fi

  local active=0 fail_checked=0
  while IFS=$'\t' read -r run_id run_conclusion; do
    [ -n "$run_id" ] || continue
    local do_lock=0
    if [ "$check_lockout" = "1" ] && [ "$run_conclusion" = "failure" ] && [ "$fail_checked" -lt 5 ]; then
      do_lock=1
      fail_checked=$((fail_checked + 1))
    fi
    (
      jobs_file="${results_dir}/jobs_${run_id}.json"
      jcode="$(gh_api_get "$token" "/repos/${repo}/actions/runs/${run_id}/jobs?per_page=100" "$jobs_file")"
      rmin=0
      rlock=0
      if [ "$jcode" = "200" ]; then
        rmin="$(jq -r '
          [
            .jobs[]?
            | select(.status == "completed")
            | select(.started_at != null and .completed_at != null)
            | select(((.labels // []) | map(ascii_downcase) | any(. == "self-hosted")) | not)
            | ((.completed_at | fromdateiso8601) - (.started_at | fromdateiso8601)) as $sec
            | select($sec > 0)
            | (($sec + 59) / 60 | floor) as $raw_min
            | ((.labels // []) | map(ascii_downcase)) as $lbls
            | (
                if ($lbls | any(startswith("macos"))) then 10
                elif ($lbls | any(startswith("windows"))) then 2
                elif ($lbls | any(. == "ubuntu-slim")) then 0.3334
                else 1
                end
              ) as $mult
            | ($raw_min * $mult)
          ] | add // 0 | ceil
        ' "$jobs_file" 2>/dev/null || echo 0)"
        if [ "$do_lock" = "1" ]; then
          while IFS= read -r job_id; do
            [ -n "$job_id" ] || continue
            ann_file="${results_dir}/ann_${job_id}.json"
            acode="$(gh_api_get "$token" "/repos/${repo}/check-runs/${job_id}/annotations" "$ann_file")"
            if [ "$acode" = "200" ] && jq -e '
              any(.[]; ((.message // "") + " " + (.title // "")) | test("spending limit|actions budget|budget.*preventing|payments have failed|account.*billing|billing.*limit"; "i"))
            ' "$ann_file" >/dev/null 2>&1; then
              rlock=1
              break
            fi
          done < <(jq -r '
            .jobs[]?
            | select(.conclusion == "failure")
            | select(((.steps // []) | length) == 0)
            | select(((.labels // []) | map(ascii_downcase) | any(. == "self-hosted")) | not)
            | .id
          ' "$jobs_file" 2>/dev/null || true)
        fi
      fi
      printf '%s %s\n' "${rmin:-0}" "${rlock:-0}" > "${results_dir}/res_${run_id}.txt"
    ) &
    active=$((active + 1))
    if [ "$active" -ge 8 ]; then
      if wait -n 2>/dev/null; then
        active=$((active - 1))
      else
        wait
        active=0
      fi
    fi
  done < "$run_list"
  wait

  local total_min=0 lockout=0 m l
  for f in "${results_dir}"/res_*.txt; do
    [ -f "$f" ] || continue
    read -r m l < "$f"
    total_min=$((total_min + m))
    [ "$l" = "1" ] && lockout=1
  done
  printf '%s %s\n' "$total_min" "$lockout"
}

provider_probe_github_hosted() {
  GH_QUOTA_SOURCE=""
  GH_QUOTA_USED_MIN=0
  GH_QUOTA_REMAINING_MIN="${LIMIT_MIN}"
  GH_QUOTA_DETAIL=""
  GH_REPO_IS_PUBLIC="false"

  local billing_token="${GH_QUOTA_CHECK_TOKEN:-}"
  local repo_token="${GITHUB_TOKEN:-}"
  local lockout_detected=0

  if [ "${CI_REPO_IS_PUBLIC:-}" = "true" ]; then
    GH_REPO_IS_PUBLIC="true"
  elif [ -n "$REPO" ] && [ -n "${repo_token:-$billing_token}" ] && [ -z "${CI_TEST_QUOTA_REMAINING_MIN:-}" ]; then
    local meta_file="${TMP_DIR}/gh_repo_meta.json"
    local rmcode
    rmcode="$(gh_api_get "${repo_token:-$billing_token}" "/repos/${REPO}" "$meta_file")"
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
      else
        local repos_file="${TMP_DIR}/gh_priv_repos.json"
        local rcode
        rcode="$(gh_api_get "$billing_token" "/user/repos?visibility=private&affiliation=owner&per_page=100" "$repos_file")"
        if [ "$rcode" = "200" ] && jq -e 'type == "array"' "$repos_file" >/dev/null 2>&1; then
          local sum_min=0 full_name check_lock r_min r_lock
          while IFS= read -r full_name; do
            [ -n "$full_name" ] || continue
            check_lock=0
            [ "$full_name" = "$REPO" ] && check_lock=1
            read -r r_min r_lock < <(_gh_audit_repo_month "$billing_token" "$full_name" "$check_lock")
            sum_min=$((sum_min + r_min))
            [ "$r_lock" = "1" ] && lockout_detected=1
          done < <(jq -r '.[] | select(.archived == false) | .full_name' "$repos_file")
          GH_QUOTA_SOURCE="cross-repo-audit"
          GH_QUOTA_USED_MIN="$sum_min"
        fi
      fi
    fi
  fi

  if [ -z "$GH_QUOTA_SOURCE" ]; then
    if [ -n "$repo_token" ] && [ -n "$REPO" ]; then
      local r_min r_lock
      read -r r_min r_lock < <(_gh_audit_repo_month "$repo_token" "$REPO" 1)
      GH_QUOTA_USED_MIN=$((r_min + OTHER_REPOS_OFFSET))
      lockout_detected="$r_lock"
      GH_QUOTA_SOURCE="repo-audit"
    else
      GH_QUOTA_USED_MIN="${OTHER_REPOS_OFFSET}"
      GH_QUOTA_SOURCE="no-token-fallback"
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
