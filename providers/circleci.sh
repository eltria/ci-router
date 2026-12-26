#!/usr/bin/env bash
# Pluggable provider: circleci
# Probes real-time current-month CircleCI credits used across all followed projects in the org.

CCI_AVAILABLE="false"
CCI_USED_CR=0
CCI_REMAINING_CR=0
CCI_SOURCE="unchecked"

provider_probe_circleci() {
  CCI_AVAILABLE="false"
  CCI_USED_CR=0
  CCI_REMAINING_CR=0
  CCI_SOURCE="unchecked"

  if [ -n "${CI_TEST_CIRCLECI_AVAILABLE:-}" ]; then
    CCI_AVAILABLE="${CI_TEST_CIRCLECI_AVAILABLE}"
    CCI_USED_CR="$(sanitize_int "${CI_TEST_CIRCLECI_USED_CREDITS:-}" 0)"
    CCI_SOURCE="test-override"
    if [ "$CCI_AVAILABLE" = "true" ]; then
      CCI_REMAINING_CR=$((CCI_LIMIT_CR - CCI_USED_CR))
      [ "$CCI_REMAINING_CR" -lt 0 ] && CCI_REMAINING_CR=0
    fi
    return 0
  fi

  local token="${CIRCLECI_TOKEN:-}"
  if [ -z "$token" ]; then
    CCI_SOURCE="no-token"
    return 0
  fi

  if [ -n "$REPO" ]; then
    local pfile="${TMP_DIR}/cci_project.json"
    local pcode
    pcode="$(cci_api_request "$token" GET "${CIRCLECI_API_BASE}/project/gh/${REPO}" "" "$pfile" 8)"
    if [ "$pcode" != "200" ]; then
      CCI_SOURCE="project-unavailable-${pcode}"
      return 0
    fi
  fi

  local projs_file="${TMP_DIR}/cci_projects.json"
  local lcode
  lcode="$(cci_api_request "$token" GET "${CIRCLECI_V1_API_BASE}/projects" "" "$projs_file" 8)"
  local slugs=()
  if [ "$lcode" = "200" ] && jq -e 'type == "array"' "$projs_file" >/dev/null 2>&1; then
    local s
    while IFS= read -r s; do
      [ -n "$s" ] && slugs+=("$s")
    done < <(jq -r '.[] | select(.username != null and .reponame != null) | "gh/\(.username)/\(.reponame)"' "$projs_file" | sort -u)
  fi
  if [ "${#slugs[@]}" -eq 0 ] && [ -n "$REPO" ]; then
    slugs=("gh/${REPO}")
  fi

  local known_wfs="${POLICY_CCI_KNOWN_WORKFLOWS:-ci android-ci release android-release build deploy}"
  if [ -n "${CI_CIRCLECI_WORKFLOWS:-}" ]; then
    known_wfs="${known_wfs} ${CI_CIRCLECI_WORKFLOWS}"
  fi
  if [ -f ".circleci/config.yml" ]; then
    local parsed_wfs
    parsed_wfs="$(awk '
      /^workflows:[[:space:]]*$/ { in_wf=1; next }
      in_wf && /^[^[:space:]#]/ { in_wf=0 }
      in_wf && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
        name=$1; sub(/:$/, "", name); print name
      }
    ' .circleci/config.yml 2>/dev/null || true)"
    [ -n "$parsed_wfs" ] && known_wfs="${known_wfs} ${parsed_wfs}"
  fi

  local cci_res_dir="${TMP_DIR}/cci_cr"
  mkdir -p "$cci_res_dir"
  local idx=0 slug wf wlist_file wcode wf_names_str
  for slug in "${slugs[@]}"; do
    wlist_file="${TMP_DIR}/cci_wfs_${idx}.json"
    wcode="$(cci_api_request "$token" GET "${CIRCLECI_API_BASE}/insights/${slug}/workflows?all-branches=true&reporting-window=last-30-days" "" "$wlist_file" 6)"
    wf_names_str="${known_wfs}"
    if [ "$wcode" = "200" ] && jq -e '.items | type == "array"' "$wlist_file" >/dev/null 2>&1; then
      wf_names_str="${wf_names_str} $(jq -r '.items[]?.name // empty' "$wlist_file")"
    fi

    while IFS= read -r wf; do
      [ -n "$wf" ] || continue
      idx=$((idx + 1))
      (
        local page_token="" pages=0 wf_cr=0 url wf_file rc page_cr has_older
        while [ "$pages" -lt 10 ]; do
          pages=$((pages + 1))
          url="${CIRCLECI_API_BASE}/insights/${slug}/workflows/${wf}?all-branches=true&reporting-window=last-30-days"
          [ -n "$page_token" ] && url="${url}&page-token=${page_token}"
          wf_file="${cci_res_dir}/wf_${idx}_p${pages}.json"
          rc="$(cci_api_request "$token" GET "$url" "" "$wf_file" 6)"
          if [ "$rc" != "200" ] || ! jq -e '.items | type == "array"' "$wf_file" >/dev/null 2>&1; then
            break
          fi
          read -r page_cr has_older page_token < <(jq -r --arg mp "$MONTH_PREFIX" --arg ms "$MONTH_START" '
            ([.items[]? | select((.created_at // "") | startswith($mp)) | (.credits_used // 0)] | add // 0) as $cr
            | (any(.items[]?; ((.created_at // "") != "") and ((.created_at // "") < $ms))) as $older
            | "\($cr) \(if $older then 1 else 0 end) \(.next_page_token // "")"
          ' "$wf_file")
          wf_cr=$((wf_cr + page_cr))
          [ "$has_older" = "1" ] && break
          [ -z "$page_token" ] && break
        done
        printf '%s\n' "$wf_cr" > "${cci_res_dir}/sum_${idx}.txt"
      ) &
    done < <(printf '%s\n' $wf_names_str | sort -u)
  done
  wait

  local total_cr=0 f val
  for f in "${cci_res_dir}"/sum_*.txt; do
    [ -f "$f" ] || continue
    read -r val < "$f"
    total_cr=$((total_cr + ${val:-0}))
  done

  CCI_AVAILABLE="true"
  CCI_USED_CR="$total_cr"
  CCI_REMAINING_CR=$((CCI_LIMIT_CR - CCI_USED_CR))
  if [ "$CCI_REMAINING_CR" -lt 0 ]; then
    CCI_REMAINING_CR=0
  fi
  CCI_SOURCE="insights-realtime"
  return 0
}

provider_can_serve_circleci() {
  local platform="$1"
  [ "$CCI_AVAILABLE" = "true" ] || return 1
  case "$platform" in
    # CircleCI serves Linux/Android/Docker builds only; macOS/iOS must stay on pack-jump or local builds.
    linux) [ "$CCI_REMAINING_CR" -ge "$CCI_RESERVE_LINUX_CR" ] ;;
    *)     return 1 ;;
  esac
}

provider_runs_on_circleci() {
  # CircleCI jobs are triggered by the lightweight dispatcher runner (e.g. orange-sg, $0).
  printf '%s' "$CCI_DISPATCHER_JSON"
}
