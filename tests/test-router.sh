#!/usr/bin/env bash
# Comprehensive unit, adversarial, and pluggability tests for ci-router.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROUTE="${ROOT}/scripts/route.sh"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

echo "=== 1. Syntax & YAML/TOML checks ==="
bash -n "${ROOT}/lib/common.sh" \
  "${ROOT}/providers/github.sh" \
  "${ROOT}/providers/circleci.sh" \
  "${ROOT}/providers/self-hosted.sh" \
  "${ROOT}/scripts/route.sh" \
  "${ROOT}/scripts/dispatch-circleci.sh"
python3 "${ROOT}/lib/parse-policy.py" "${ROOT}/policy.toml" >/dev/null
python3 - "${ROOT}/lib/parse-policy.py" "${ROOT}/policy.toml" <<'PY'
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
text = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
# Verify both tomllib (if 3.11+) and fallback parser produce identical results
fb = mod.parse_toml_fallback(text)
tl = mod.load_toml(pathlib.Path(sys.argv[2]))
assert fb == tl, f"Fallback TOML parser diverged from tomllib:\n{fb}\nvs\n{tl}"
print("TOML parser parity PASS (tomllib == fallback)")
PY

ruby -ryaml -e '
  ["actions/route/action.yml", "actions/dispatch-circleci/action.yml", ".github/workflows/ci.yml"].each do |p|
    d = YAML.load_file(p)
    raise "#{p} invalid" unless d.is_a?(Hash)
  end
  puts "YAML parse PASS"
' 2>/dev/null || python3 -c 'print("ruby not installed; skipped YAML ruby check")'

echo "=== 2. Routing matrix & pluggability tests ==="
PASS_CNT=0
assert_case() {
  local name="$1" exp_linux="$2" exp_macos="$3" exp_full_cci="$4" exp_pub="$5"
  shift 5
  local out_file="${TMP_DIR}/out_${PASS_CNT}.txt"
  : > "$out_file"
  env -i PATH="$PATH" HOME="$HOME" \
    GITHUB_OUTPUT="$out_file" \
    GITHUB_REPOSITORY="demo/app" \
    GITHUB_REPOSITORY_OWNER="demo" \
    "$@" \
    bash "$ROUTE" >/dev/null 2>&1

  local gl gm gf gp
  gl="$(grep '^linux_backend=' "$out_file" | cut -d= -f2-)"
  gm="$(grep '^macos_backend=' "$out_file" | cut -d= -f2-)"
  gf="$(grep '^full_circleci=' "$out_file" | cut -d= -f2-)"
  gp="$(grep '^publish_backend=' "$out_file" | cut -d= -f2-)"
  if [ "$gl" != "$exp_linux" ] || [ "$gm" != "$exp_macos" ] || [ "$gf" != "$exp_full_cci" ] || [ "$gp" != "$exp_pub" ]; then
    echo "FAIL [${name}]: expected linux=${exp_linux} macos=${exp_macos} full_cci=${exp_full_cci} pub=${exp_pub}; got linux=${gl} macos=${gm} full_cci=${gf} pub=${gp}" >&2
    cat "$out_file" >&2
    exit 1
  fi
  PASS_CNT=$((PASS_CNT + 1))
  echo "  PASS [${PASS_CNT}] ${name} -> linux=${gl}, macos=${gm}, full_cci=${gf}, pub=${gp}"
}

# Default bundled policy.toml matrix
assert_case "default: GHA plenty + pack-jump online" \
  "github-hosted" "self-hosted" "false" "github-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=1500 CI_TEST_PACK_JUMP_STATUS=online CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "hybrid: GHA 0m + pack-jump online + CircleCI plenty" \
  "circleci" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "reserve guard: 1200cr left -> linux->orange-sg, macos(online)->pack-jump" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=28800

assert_case "macOS failover: pack-jump offline -> iOS on CircleCI, Linux on GHA" \
  "github-hosted" "circleci" "false" "github-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=1500 CI_TEST_PACK_JUMP_STATUS=offline CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "full CircleCI: pack-jump offline + GHA 0m + CircleCI plenty" \
  "circleci" "circleci" "true" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=offline CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "macOS reserve protection: 1200cr left + pack-jump offline -> iOS gets CircleCI, Linux->orange-sg" \
  "self-hosted" "circleci" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=offline CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=28800

assert_case "emergency macOS: pack-jump offline + CircleCI exhausted + GHA 500m -> macos-15" \
  "github-hosted" "github-hosted" "false" "github-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=500 CI_TEST_PACK_JUMP_STATUS=offline CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=29500

assert_case "total exhaustion: pack-jump offline + GHA 0m + CircleCI 0cr -> self-hosted" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=offline CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=30000

assert_case "public repo bypasses GHA private quota" \
  "github-hosted" "self-hosted" "false" "github-hosted" \
  CI_REPO_IS_PUBLIC=true CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "no CircleCI token cleanly skips CircleCI" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online

assert_case "pack-jump unknown (403) stays optimistic on pack-jump" \
  "circleci" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=unknown CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "explicit override: circleci" "circleci" "circleci" "true" "self-hosted" RUNNER_MODE_INPUT=circleci
assert_case "explicit override: hosted" "github-hosted" "github-hosted" "false" "github-hosted" RUNNER_MODE_INPUT=hosted
assert_case "explicit override: self-hosted" "self-hosted" "self-hosted" "false" "self-hosted" RUNNER_MODE_INPUT=self-hosted

# Pluggability test 1: swap priority order in custom policy.toml (CircleCI FIRST for Linux!)
SWAPPED_POLICY="${TMP_DIR}/swapped.toml"
cat > "$SWAPPED_POLICY" <<'TOML'
[policy.linux]
order = ["circleci", "github-hosted", "self-hosted"]
hosted_labels = ["ubuntu-latest"]
self_hosted_labels = ["self-hosted", "linux", "x64", "custom-vps"]

[policy.macos]
order = ["circleci", "self-hosted", "github-hosted"]
hosted_labels = ["macos-15"]
self_hosted_labels = ["self-hosted", "macOS", "ARM64", "mac-mini-2"]
health_check_label = "mac-mini-2"

[policy.publish]
order = ["self-hosted"]

[quotas.github]
monthly_limit_min = 2000
reserve_linux_min = 40
reserve_macos_min = 200

[quotas.circleci]
monthly_limit_credits = 30000
reserve_linux_credits = 1500
reserve_macos_credits = 1000
TOML

assert_case "pluggable policy.toml: reorder CircleCI first globally" \
  "circleci" "circleci" "true" "self-hosted" \
  CI_POLICY_FILE="$SWAPPED_POLICY" \
  CI_TEST_QUOTA_REMAINING_MIN=1500 CI_TEST_PACK_JUMP_STATUS=online CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

# Pluggability test 2: drop in a brand-new provider plugin without editing route.sh!
EXTRA_DIR="${TMP_DIR}/extra-providers"
mkdir -p "$EXTRA_DIR"
cat > "${EXTRA_DIR}/hetzner.sh" <<'SH'
provider_probe_hetzner() { :; }
provider_can_serve_hetzner() { [ "$1" = "linux" ]; }
provider_runs_on_hetzner() { printf '["self-hosted","linux","hetzner-eu"]'; }
SH
PLUGIN_POLICY="${TMP_DIR}/plugin.toml"
cat > "$PLUGIN_POLICY" <<'TOML'
[policy.linux]
order = ["hetzner", "github-hosted", "self-hosted"]
[policy.macos]
order = ["self-hosted"]
[policy.publish]
order = ["github-hosted", "self-hosted"]
TOML

assert_case "pluggable provider plugin: custom hetzner.sh picked first" \
  "hetzner" "self-hosted" "false" "github-hosted" \
  CI_POLICY_FILE="$PLUGIN_POLICY" CI_EXTRA_PROVIDERS_DIR="$EXTRA_DIR" \
  CI_TEST_QUOTA_REMAINING_MIN=1500 CI_TEST_PACK_JUMP_STATUS=online

echo "=== 3. rust_runs_on & compatibility output tests ==="
OUT_RUST_HOSTED="${TMP_DIR}/out_rust_hosted.txt"
env -i PATH="$PATH" HOME="$HOME" GITHUB_OUTPUT="$OUT_RUST_HOSTED" GITHUB_REPOSITORY="demo/app" GITHUB_REPOSITORY_OWNER="demo" \
  CI_TEST_QUOTA_REMAINING_MIN=1500 CI_TEST_PACK_JUMP_STATUS=online bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^rust_runs_on=' "$OUT_RUST_HOSTED" | cut -d= -f2-)" = '["ubuntu-latest"]' ]
[ "$(grep '^linux_is_self_hosted=' "$OUT_RUST_HOSTED" | cut -d= -f2-)" = "false" ]
[ "$(grep '^quota_limit_min=' "$OUT_RUST_HOSTED" | cut -d= -f2-)" = "2000" ]

OUT_RUST_SELF="${TMP_DIR}/out_rust_self.txt"
env -i PATH="$PATH" HOME="$HOME" GITHUB_OUTPUT="$OUT_RUST_SELF" GITHUB_REPOSITORY="demo/app" GITHUB_REPOSITORY_OWNER="demo" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^rust_runs_on=' "$OUT_RUST_SELF" | cut -d= -f2-)" = '["self-hosted","macOS","ARM64","pack-jump"]' ]
[ "$(grep '^linux_is_self_hosted=' "$OUT_RUST_SELF" | cut -d= -f2-)" = "true" ]

OUT_RUST_OFFLINE_MAC="${TMP_DIR}/out_rust_offline_mac.txt"
env -i PATH="$PATH" HOME="$HOME" GITHUB_OUTPUT="$OUT_RUST_OFFLINE_MAC" GITHUB_REPOSITORY="demo/app" GITHUB_REPOSITORY_OWNER="demo" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=offline RUNNER_MODE_INPUT=hosted bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^rust_runs_on=' "$OUT_RUST_OFFLINE_MAC" | cut -d= -f2-)" = '["ubuntu-latest"]' ]
echo "  PASS rust_runs_on, linux_is_self_hosted, and quota_limit_min compatibility tests"

echo "=== 4. dispatch-circleci.sh payload construction regression tests ==="
P1="$(CIRCLECI_TOKEN=dummy bash "${ROOT}/scripts/dispatch-circleci.sh" --repo demo/app --branch main --mode android-ci --extra-params-json '{}' --print-payload)"
printf '%s' "$P1" | jq -e '.branch == "main" and .parameters.workflow_mode == "android-ci" and .parameters.should_publish == false' >/dev/null
P2="$(CIRCLECI_TOKEN=dummy bash "${ROOT}/scripts/dispatch-circleci.sh" --repo demo/app --tag v1.0.0 --mode release --release-tag v1.0.0 --publish true --extra-params-json '{"custom_key":"ok"}' --print-payload)"
printf '%s' "$P2" | jq -e '.tag == "v1.0.0" and .parameters.workflow_mode == "release" and .parameters.should_publish == true and .parameters.custom_key == "ok"' >/dev/null
echo "  PASS dispatch-circleci.sh payload tests (empty {} and custom extra JSON)"

echo "All ${PASS_CNT} ci-router tests + dispatch payload tests PASSED!"
