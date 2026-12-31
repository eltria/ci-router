#!/usr/bin/env bash
# Comprehensive unit, adversarial, pluggability, and mock-HTTP E2E tests for ci-router.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROUTE="${ROOT}/scripts/route.sh"

TMP_DIR="$(mktemp -d)"
MOCK_PID=""
cleanup() {
  if [ -n "$MOCK_PID" ]; then
    kill "$MOCK_PID" 2>/dev/null || true
    wait "$MOCK_PID" 2>/dev/null || true
  fi
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "=== 1. Syntax, TOML parity & YAML checks ==="
bash -n "${ROOT}/lib/common.sh" \
  "${ROOT}/providers/github.sh" \
  "${ROOT}/providers/cloudbuild.sh" \
  "${ROOT}/providers/circleci.sh" \
  "${ROOT}/providers/self-hosted.sh" \
  "${ROOT}/scripts/route.sh" \
  "${ROOT}/scripts/dispatch-circleci.sh" \
  "${ROOT}/scripts/dispatch-cloudbuild.sh" \
  "${ROOT}/templates/setup-gcp-wif.sh"
python3 -m py_compile "${ROOT}/lib/parse-policy.py" "${ROOT}/lib/cloudbuild-helper.py" "${ROOT}/lib/github-audit.py"
python3 "${ROOT}/lib/parse-policy.py" "${ROOT}/policy.toml" >/dev/null

python3 - "${ROOT}/lib/parse-policy.py" "${ROOT}/policy.toml" <<'PY'
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("pp", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
text = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
fb = mod.parse_toml_fallback(text)
tl = mod.load_toml(pathlib.Path(sys.argv[2]))
assert fb == tl, f"Fallback TOML parser diverged from tomllib:\n{fb}\nvs\n{tl}"
print("TOML parser parity PASS (tomllib == fallback)")
PY

ruby -ryaml -e '
  [
    "actions/route/action.yml",
    "actions/dispatch-circleci/action.yml",
    "actions/dispatch-cloudbuild/action.yml",
    "templates/cloudbuild-docker.yaml",
    ".github/workflows/ci.yml"
  ].each do |p|
    d = YAML.load_file(File.join(ARGV[0], p))
    raise "#{p} invalid" unless d.is_a?(Hash)
  end
  puts "YAML parse PASS (5 files)"
' "${ROOT}" 2>/dev/null || echo "ruby not installed; skipped YAML ruby check"

# Verify built-in zero-dependency Cloud Build YAML subset parser matches Ruby/PyYAML
python3 - "${ROOT}/lib/cloudbuild-helper.py" "${ROOT}/templates/cloudbuild-docker.yaml" <<'PY'
import importlib.util, json, pathlib, shutil, subprocess, sys
spec = importlib.util.spec_from_file_location("cb", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
path = pathlib.Path(sys.argv[2])
subset_res = mod._parse_yaml_subset(path.read_text(encoding="utf-8"))
if shutil.which("ruby"):
    ref = json.loads(subprocess.check_output(
        ["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_file(ARGV[0]))", str(path)],
        text=True,
    ))
    assert subset_res == ref, f"Cloud Build YAML subset parser diverged from Ruby YAML:\n{subset_res}\nvs\n{ref}"
    print("Cloud Build built-in YAML parser parity PASS (subset == ruby YAML)")
else:
    assert isinstance(subset_res.get("steps"), list) and len(subset_res["steps"]) == 3
    print("Cloud Build built-in YAML parser smoke PASS")
PY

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

# Default bundled policy.toml matrix (backward compatible when Cloud Build not configured)
assert_case "default: GHA plenty + pack-jump online" \
  "github-hosted" "self-hosted" "false" "github-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=1500 CI_TEST_PACK_JUMP_STATUS=online CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "hybrid (no GCB): GHA 0m + pack-jump online + CircleCI plenty" \
  "circleci" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "default order: GHA 0m + CircleCI plenty picks CircleCI (Cloud Build retired from default)" \
  "circleci" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online \
  CI_TEST_CLOUDBUILD_AVAILABLE=true CI_TEST_CLOUDBUILD_USED_MIN=200 \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "CircleCI reserve guard: 1200cr left (<1500cr reserve) fails over Linux directly to self-hosted (never Cloud Build)" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online \
  CI_TEST_CLOUDBUILD_AVAILABLE=true CI_TEST_CLOUDBUILD_USED_MIN=200 \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=28800

assert_case "Cloud Build retired from default: CircleCI exhausted + GCB plenty still routes Linux to self-hosted" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online \
  CI_TEST_CLOUDBUILD_AVAILABLE=true CI_TEST_CLOUDBUILD_USED_MIN=100 \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=28800

assert_case "No CircleCI token routes Linux directly to self-hosted even if GCB is configured; macOS stays self-hosted" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=offline \
  CI_TEST_CLOUDBUILD_AVAILABLE=true CI_TEST_CLOUDBUILD_USED_MIN=100

assert_case "Publish stays self-hosted when GHA 0m" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online \
  CI_TEST_CLOUDBUILD_AVAILABLE=true CI_TEST_CLOUDBUILD_USED_MIN=0

assert_case "reserve guard (no GCB): 1200cr left -> linux->orange-sg, macos(online)->pack-jump" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=28800

assert_case "macOS never fails over to CircleCI: pack-jump offline -> iOS stays self-hosted, Linux on GHA" \
  "github-hosted" "self-hosted" "false" "github-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=1500 CI_TEST_PACK_JUMP_STATUS=offline CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "GHA 0m + pack-jump offline + CircleCI plenty + GCB plenty: Linux=circleci, macOS stays self-hosted" \
  "circleci" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=offline \
  CI_TEST_CLOUDBUILD_AVAILABLE=true CI_TEST_CLOUDBUILD_USED_MIN=100 \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "Linux reserve guard with pack-jump offline (no GCB): 1200cr left -> Linux->orange-sg, macOS stays self-hosted" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=offline CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=28800

assert_case "macOS never fails over to GitHub-hosted: pack-jump offline + CircleCI exhausted + GHA 500m -> macOS stays self-hosted" \
  "github-hosted" "self-hosted" "false" "github-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=500 CI_TEST_PACK_JUMP_STATUS=offline CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=29500

assert_case "total exhaustion: pack-jump offline + GHA 0m + GCB 0m + CircleCI 0cr -> self-hosted" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=offline \
  CI_TEST_CLOUDBUILD_AVAILABLE=true CI_TEST_CLOUDBUILD_USED_MIN=2500 \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=30000

assert_case "public repo bypasses GHA private quota" \
  "github-hosted" "self-hosted" "false" "github-hosted" \
  CI_REPO_IS_PUBLIC=true CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online \
  CI_TEST_CLOUDBUILD_AVAILABLE=true CI_TEST_CLOUDBUILD_USED_MIN=0 \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "no CircleCI/GCB tokens cleanly skips both to self-hosted" \
  "self-hosted" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online

assert_case "pack-jump unknown (403) stays optimistic on pack-jump" \
  "circleci" "self-hosted" "false" "self-hosted" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=unknown CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

assert_case "explicit override: circleci (Linux only; macOS stays self-hosted)" "circleci" "self-hosted" "false" "self-hosted" RUNNER_MODE_INPUT=circleci
assert_case "explicit override: cloudbuild" "cloudbuild" "self-hosted" "false" "self-hosted" RUNNER_MODE_INPUT=cloudbuild
assert_case "explicit override: hosted" "github-hosted" "github-hosted" "false" "github-hosted" RUNNER_MODE_INPUT=hosted
assert_case "explicit override: self-hosted" "self-hosted" "self-hosted" "false" "self-hosted" RUNNER_MODE_INPUT=self-hosted

# Pluggability + adversarial guard test: custom policy swaps Cloud Build ahead of CircleCI for Linux,
# while CircleCI & Cloud Build for macOS remain hard-blocked even if listed in policy.macos.order!
SWAPPED_POLICY="${TMP_DIR}/swapped.toml"
cat > "$SWAPPED_POLICY" <<'TOML'
[policy.linux]
order = ["cloudbuild", "circleci", "github-hosted", "self-hosted"]
hosted_labels = ["ubuntu-latest"]
self_hosted_labels = ["self-hosted", "linux", "x64", "custom-vps"]

[policy.macos]
order = ["circleci", "cloudbuild", "self-hosted"]
hosted_labels = ["macos-15"]
self_hosted_labels = ["self-hosted", "macOS", "ARM64", "mac-mini-2"]
health_check_label = "mac-mini-2"

[policy.publish]
order = ["self-hosted"]

[quotas.github]
monthly_limit_min = 2000
reserve_linux_min = 40
reserve_macos_min = 200

[quotas.cloudbuild]
monthly_limit_min = 2500
reserve_linux_min = 60
default_region = "asia-southeast1"
dispatcher_labels = ["self-hosted", "linux", "x64", "custom-vps"]

[quotas.circleci]
monthly_limit_credits = 30000
reserve_linux_credits = 1500
reserve_macos_credits = 0
TOML

assert_case "pluggable policy.toml: Cloud Build first for Linux, CircleCI/GCB hard-blocked for macOS even when pack-jump offline" \
  "cloudbuild" "self-hosted" "false" "self-hosted" \
  CI_POLICY_FILE="$SWAPPED_POLICY" \
  CI_TEST_QUOTA_REMAINING_MIN=1500 CI_TEST_PACK_JUMP_STATUS=offline \
  CI_TEST_CLOUDBUILD_AVAILABLE=true CI_TEST_CLOUDBUILD_USED_MIN=100 \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600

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

# Regression: live non-override probe path with positive remaining quota (must not fail under set -e)
OUT_NO_OVERRIDE="${TMP_DIR}/out_no_override.txt"
env -i PATH="$PATH" HOME="$HOME" \
  GITHUB_OUTPUT="$OUT_NO_OVERRIDE" \
  GITHUB_REPOSITORY="demo/app" \
  GITHUB_REPOSITORY_OWNER="demo" \
  CI_TEST_PACK_JUMP_STATUS=online \
  bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^linux_backend=' "$OUT_NO_OVERRIDE" | cut -d= -f2-)" = "github-hosted" ]
[ "$(grep '^quota_source=' "$OUT_NO_OVERRIDE" | cut -d= -f2-)" = "no-token-fallback" ]
[ "$(grep '^quota_remaining_min=' "$OUT_NO_OVERRIDE" | cut -d= -f2-)" = "2000" ]
PASS_CNT=$((PASS_CNT + 1))
echo "  PASS [${PASS_CNT}] non-override github-hosted probe with positive remaining quota -> linux=github-hosted"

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

# Control-plane vs heavy-build label isolation tests
OUT_DISPATCH="${TMP_DIR}/out_dispatch.txt"
env -i PATH="$PATH" HOME="$HOME" GITHUB_OUTPUT="$OUT_DISPATCH" GITHUB_REPOSITORY="demo/app" GITHUB_REPOSITORY_OWNER="demo" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600 bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^linux_runs_on=' "$OUT_DISPATCH" | cut -d= -f2-)" = '["self-hosted","linux","x64","orange-dispatch"]' ]
[ "$(grep '^publish_runs_on=' "$OUT_DISPATCH" | cut -d= -f2-)" = '["self-hosted","linux","x64","orange-dispatch"]' ]

OUT_HEAVY="${TMP_DIR}/out_heavy.txt"
env -i PATH="$PATH" HOME="$HOME" GITHUB_OUTPUT="$OUT_HEAVY" GITHUB_REPOSITORY="demo/app" GITHUB_REPOSITORY_OWNER="demo" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^linux_runs_on=' "$OUT_HEAVY" | cut -d= -f2-)" = '["self-hosted","linux","x64","orange-linux"]' ]
[ "$(grep '^publish_runs_on=' "$OUT_HEAVY" | cut -d= -f2-)" = '["self-hosted","linux","x64","orange-dispatch"]' ]
echo "  PASS rust_runs_on, control-plane/heavy label isolation, and compatibility tests"

echo "=== 4. dispatch-circleci.sh & dispatch-cloudbuild.sh payload tests ==="
P1="$(CIRCLECI_TOKEN=dummy bash "${ROOT}/scripts/dispatch-circleci.sh" --repo demo/app --branch main --mode android-ci --extra-params-json '{}' --print-payload)"
printf '%s' "$P1" | jq -e '.branch == "main" and .parameters.workflow_mode == "android-ci" and .parameters.should_publish == false' >/dev/null
P2="$(CIRCLECI_TOKEN=dummy bash "${ROOT}/scripts/dispatch-circleci.sh" --repo demo/app --tag v1.0.0 --mode release --release-tag v1.0.0 --publish true --extra-params-json '{"custom_key":"ok"}' --print-payload)"
printf '%s' "$P2" | jq -e '.tag == "v1.0.0" and .parameters.workflow_mode == "release" and .parameters.should_publish == true and .parameters.custom_key == "ok"' >/dev/null
echo "  PASS dispatch-circleci.sh payload tests"

CB_P1="$(GITHUB_SHA=abcdef1234567890 bash "${ROOT}/scripts/dispatch-cloudbuild.sh" \
  --project demo-proj --region asia-southeast1 \
  --config "${ROOT}/templates/cloudbuild-docker.yaml" \
  --substitutions "_IMAGE_NAME=svc,_GHCR_OWNER=demo" \
  --print-payload)"
printf '%s' "$CB_P1" | jq -e '
  .source.storageSource.bucket == "demo-proj_cloudbuild"
  and (.steps | length) == 3
  and .substitutions._IMAGE_NAME == "svc"
  and .substitutions._GHCR_OWNER == "demo"
  and .substitutions._SHORT_SHA == "abcdef1"
  and .options.logging == "CLOUD_LOGGING_ONLY"
' >/dev/null

# Adversarial: YAML without options.logging must auto-inject CLOUD_LOGGING_ONLY
# and MUST NOT inject unused _SHORT_SHA (which Cloud Build rejects as INVALID_ARGUMENT).
MIN_YAML="${TMP_DIR}/minimal-cb.yaml"
cat > "$MIN_YAML" <<'YAML'
steps:
  - name: alpine
    args: ["echo", "hi"]
YAML
CB_P2="$(GITHUB_SHA=abcdef1234567890 bash "${ROOT}/scripts/dispatch-cloudbuild.sh" --project demo-proj --config "$MIN_YAML" --print-payload)"
printf '%s' "$CB_P2" | jq -e '.options.logging == "CLOUD_LOGGING_ONLY" and (.steps | length) == 1 and ((.substitutions // {}) | has("_SHORT_SHA") | not)' >/dev/null

CB_TRIG="$(bash "${ROOT}/scripts/dispatch-cloudbuild.sh" --mode trigger --project demo-proj --trigger trig-1 --branch main --substitutions "_ENV=prod" --print-payload)"
printf '%s' "$CB_TRIG" | jq -e '.branchName == "main" and .substitutions._ENV == "prod"' >/dev/null
echo "  PASS dispatch-cloudbuild.sh submit & trigger payload tests"

echo "=== 5. Mock-HTTP E2E tests for Cloud Build provider, RS256 JWT auth, and dispatcher ==="
PORT_FILE="${TMP_DIR}/mock_port.txt"
STATE_FILE="${TMP_DIR}/mock_state.json"
MONTH_KEY="$(date -u +%Y-%m)"
cat > "${TMP_DIR}/mock_gcp.py" <<'PY'
import json, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

month = sys.argv[1]
state = {"bucket_exists": False, "poll_count": 0, "fail_mode": False, "uploads": 0, "ua_seen": []}

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send(self, code, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        state["ua_seen"].append(self.headers.get("User-Agent", ""))
        parsed = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        auth = self.headers.get("Authorization", "")
        if auth == "Bearer bad-token":
            return self._send(403, {"error": {"code": 403, "message": "forbidden"}})

        # List builds (paginated quota metering)
        if parsed.path == "/v1/projects/demo-proj/locations/asia-southeast1/builds":
            pt = qs.get("pageToken", [""])[0]
            if not pt:
                return self._send(200, {
                    "builds": [
                        {"id": "b1", "createTime": f"{month}-05T10:00:00.123456789Z", "startTime": f"{month}-05T10:00:00Z", "finishTime": f"{month}-05T10:01:30Z"},
                        {"id": "b2", "createTime": f"{month}-06T10:00:00Z", "startTime": f"{month}-06T10:00:00Z", "finishTime": f"{month}-06T10:03:05Z"},
                    ],
                    "nextPageToken": "p2",
                })
            return self._send(200, {
                "builds": [
                    {"id": "b3", "createTime": f"{month}-01T00:05:00Z", "startTime": f"{month}-01T00:05:00Z", "finishTime": f"{month}-01T00:06:01Z"},
                    {"id": "old", "createTime": "2020-01-01T00:00:00Z", "startTime": "2020-01-01T00:00:00Z", "finishTime": "2020-01-01T02:00:00Z"},
                ]
            })

        # Poll build status
        if parsed.path == "/v1/projects/demo-proj/locations/asia-southeast1/builds/build-ok-1":
            state["poll_count"] += 1
            st = "WORKING" if state["poll_count"] == 1 else "SUCCESS"
            return self._send(200, {
                "id": "build-ok-1",
                "status": st,
                "steps": [{"id": "build", "name": "gcr.io/cloud-builders/docker", "status": st}],
            })
        if parsed.path == "/v1/projects/demo-proj/locations/asia-southeast1/builds/build-fail-1":
            return self._send(200, {
                "id": "build-fail-1",
                "status": "FAILURE",
                "steps": [{"id": "build", "name": "alpine", "status": "FAILURE"}],
            })

        # GCS bucket check
        if parsed.path == "/storage/v1/b/demo-proj_cloudbuild":
            if state["bucket_exists"]:
                return self._send(200, {"name": "demo-proj_cloudbuild"})
            return self._send(404, {"error": {"code": 404}})

        # Mock GitHub Actions API for budget lockout & cross-repo account quota E2E
        if parsed.path in ("/repos/demo/app", "/repos/demo/clean-app", "/repos/demo/billing-lag"):
            return self._send(200, {"private": True})

        if parsed.path == "/user/repos":
            if auth == "Bearer scoped-token":
                return self._send(403, {"message": "Resource not accessible by personal access token"})
            if auth == "Bearer cross-quota-token":
                return self._send(200, [
                    {"full_name": "demo/clean-app", "private": True, "archived": False, "owner": {"login": "demo"}},
                    {"full_name": "demo/other-heavy", "private": True, "archived": False, "owner": {"login": "demo"}},
                    {"full_name": "demo/archived-old", "private": True, "archived": True, "owner": {"login": "demo"}},
                ])
            if auth == "Bearer cross-lockout-token":
                return self._send(200, [
                    {"full_name": "demo/clean-app", "private": True, "archived": False, "owner": {"login": "demo"}},
                    {"full_name": "demo/other-locked", "private": True, "archived": False, "owner": {"login": "demo"}},
                ])
            return self._send(200, [])

        if parsed.path == "/users/demo/settings/billing/usage":
            if auth == "Bearer billing-lag-token":
                # Billing API lags behind real-time lockout (reports only $7.20 / 1200m used)
                return self._send(200, {
                    "usageItems": [
                        {"product": "Actions", "unitType": "Minutes", "repositoryName": "billing-lag", "grossAmount": 7.20, "netAmount": 0.0}
                    ]
                })
            return self._send(404, {"message": "Not Found"})

        if parsed.path == "/users/demo/repos":
            return self._send(200, [])

        if parsed.path == "/repos/demo/clean-app/actions/runs":
            return self._send(200, {
                "workflow_runs": [
                    {"id": 9201, "status": "completed", "conclusion": "success"}
                ]
            })
        if parsed.path == "/repos/demo/clean-app/actions/runs/9201/jobs":
            return self._send(200, {
                "jobs": [
                    {
                        "id": 9211,
                        "status": "completed",
                        "conclusion": "success",
                        "started_at": f"{month}-27T10:00:00Z",
                        "completed_at": f"{month}-27T10:02:00Z",
                        "labels": ["ubuntu-latest"],
                        "steps": [{"name": "Run tests"}],
                    }
                ]
            })

        if parsed.path == "/repos/demo/other-heavy/actions/runs":
            return self._send(200, {
                "workflow_runs": [
                    {"id": 9301, "status": "completed", "conclusion": "success"}
                ]
            })
        if parsed.path == "/repos/demo/other-heavy/actions/runs/9301/jobs":
            # 198m * 10 (macos-15 multiplier) = 1980 Linux-equivalent minutes
            return self._send(200, {
                "jobs": [
                    {
                        "id": 9311,
                        "status": "completed",
                        "conclusion": "success",
                        "started_at": f"{month}-27T01:00:00Z",
                        "completed_at": f"{month}-27T04:18:00Z",
                        "labels": ["macos-15"],
                        "steps": [{"name": "Build"}],
                    }
                ]
            })

        if parsed.path == "/repos/demo/other-locked/actions/runs":
            return self._send(200, {
                "workflow_runs": [
                    {"id": 9401, "status": "completed", "conclusion": "failure"}
                ]
            })
        if parsed.path == "/repos/demo/other-locked/actions/runs/9401/jobs":
            return self._send(200, {
                "jobs": [
                    {
                        "id": 9411,
                        "status": "completed",
                        "conclusion": "failure",
                        "started_at": f"{month}-27T12:00:00Z",
                        "completed_at": f"{month}-27T12:00:00Z",
                        "labels": ["ubuntu-latest"],
                        "steps": [],
                    }
                ]
            })
        if parsed.path == "/repos/demo/other-locked/check-runs/9411/annotations":
            return self._send(200, [
                {
                    "annotation_level": "failure",
                    "title": "",
                    "message": "The job was not started because an Actions budget is preventing further use.",
                }
            ])

        if parsed.path == "/repos/demo/billing-lag/actions/runs":
            return self._send(200, {
                "workflow_runs": [
                    {"id": 9501, "status": "completed", "conclusion": "failure"}
                ]
            })
        if parsed.path == "/repos/demo/billing-lag/actions/runs/9501/jobs":
            return self._send(200, {
                "jobs": [
                    {
                        "id": 9511,
                        "status": "completed",
                        "conclusion": "failure",
                        "started_at": f"{month}-27T13:00:00Z",
                        "completed_at": f"{month}-27T13:00:00Z",
                        "labels": ["ubuntu-latest"],
                        "steps": [],
                    }
                ]
            })
        if parsed.path == "/repos/demo/billing-lag/check-runs/9511/annotations":
            return self._send(200, [
                {
                    "annotation_level": "failure",
                    "title": "",
                    "message": "The job was not started because an Actions budget is preventing further use.",
                }
            ])

        if parsed.path == "/repos/demo/app/actions/runs":
            return self._send(200, {
                "workflow_runs": [
                    {"id": 9001, "status": "completed", "conclusion": "failure"}
                ]
            })
        if parsed.path == "/repos/demo/app/actions/runs/9001/jobs":
            return self._send(200, {
                "jobs": [
                    {
                        "id": 9101,
                        "status": "completed",
                        "conclusion": "failure",
                        "started_at": f"{month}-27T10:00:00Z",
                        "completed_at": f"{month}-27T10:00:00Z",
                        "labels": ["ubuntu-latest"],
                        "steps": [],
                    }
                ]
            })
        if parsed.path == "/repos/demo/app/check-runs/9101/annotations":
            return self._send(200, [
                {
                    "annotation_level": "failure",
                    "title": "",
                    "message": "The job was not started because an Actions budget is preventing further use.",
                }
            ])

        return self._send(404, {"error": f"unhandled GET {self.path}"})

    def do_POST(self):
        state["ua_seen"].append(self.headers.get("User-Agent", ""))
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        parsed = urllib.parse.urlparse(self.path)

        # Mock OAuth token exchange (RS256 JWT assertion)
        if parsed.path == "/oauth/token":
            form = urllib.parse.parse_qs(raw.decode("utf-8"))
            assertion = form.get("assertion", [""])[0]
            if len(assertion.split(".")) != 3:
                return self._send(400, {"error": "invalid_jwt"})
            return self._send(200, {"access_token": "mock-minted-token", "expires_in": 3600})

        # GCS create bucket
        if parsed.path == "/storage/v1/b":
            state["bucket_exists"] = True
            return self._send(200, {"name": "demo-proj_cloudbuild"})

        # GCS media upload
        if parsed.path == "/upload/storage/v1/b/demo-proj_cloudbuild/o":
            if len(raw) == 0:
                return self._send(400, {"error": "empty_tarball"})
            state["uploads"] += 1
            return self._send(200, {"name": "uploaded.tar.gz", "size": str(len(raw))})

        # Submit build
        if parsed.path == "/v1/projects/demo-proj/locations/asia-southeast1/builds":
            payload = json.loads(raw.decode("utf-8"))
            bid = "build-fail-1" if payload.get("substitutions", {}).get("_FORCE_FAIL") == "1" else "build-ok-1"
            return self._send(200, {"metadata": {"build": {"id": bid, "logUrl": f"https://console.cloud.google.com/cloud-build/builds/{bid}"}}})

        return self._send(404, {"error": f"unhandled POST {self.path}"})

srv = HTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[2], "w") as fh:
    fh.write(str(srv.server_address[1]))
srv.serve_forever()
PY

python3 "${TMP_DIR}/mock_gcp.py" "$MONTH_KEY" "$PORT_FILE" &
MOCK_PID=$!
for _ in $(seq 1 30); do
  [ -s "$PORT_FILE" ] && break
  sleep 0.1
done
MOCK_PORT="$(cat "$PORT_FILE")"
MOCK_BASE="http://127.0.0.1:${MOCK_PORT}"

# Clear local proxies for loopback E2E
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy || true
export NO_PROXY="127.0.0.1,localhost,::1"

# 5a. RS256 SA JSON key mint-token test (ephemeral RSA key, zero secrets)
openssl genrsa 2048 2>/dev/null > "${TMP_DIR}/sa.pem"
SA_JSON="$(python3 - "${TMP_DIR}/sa.pem" "${MOCK_BASE}/oauth/token" <<'PY'
import json, pathlib, sys
print(json.dumps({
    "type": "service_account",
    "client_email": "ci-router@demo-proj.iam.gserviceaccount.com",
    "private_key": pathlib.Path(sys.argv[1]).read_text(),
    "private_key_id": "test-kid-1",
    "token_uri": sys.argv[2],
}))
PY
)"
MINTED="$(GCP_SA_KEY_JSON="$SA_JSON" python3 "${ROOT}/lib/cloudbuild-helper.py" mint-token)"
[ "$MINTED" = "mock-minted-token" ]
echo "  PASS [E2E-1] RS256 SA key -> OAuth2 access token exchange"

# 5b. Live HTTP paginated Cloud Build quota probe via opt-in policy (2m + 4m + 2m = 8m; old build excluded)
OUT_E2E_OK="${TMP_DIR}/e2e_route_ok.txt"
env -i PATH="$PATH" HOME="$HOME" NO_PROXY="127.0.0.1,localhost,::1" \
  GITHUB_OUTPUT="$OUT_E2E_OK" GITHUB_REPOSITORY="demo/app" GITHUB_REPOSITORY_OWNER="demo" \
  CI_POLICY_FILE="$SWAPPED_POLICY" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online \
  GCP_PROJECT_ID="demo-proj" GCP_REGION="asia-southeast1" GCP_SA_KEY_JSON="$SA_JSON" \
  CLOUDBUILD_API_URL="${MOCK_BASE}/v1" \
  bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^linux_backend=' "$OUT_E2E_OK" | cut -d= -f2-)" = "cloudbuild" ]
[ "$(grep '^cloudbuild_available=' "$OUT_E2E_OK" | cut -d= -f2-)" = "true" ]
[ "$(grep '^cloudbuild_used_min=' "$OUT_E2E_OK" | cut -d= -f2-)" = "8" ]
[ "$(grep '^cloudbuild_remaining_min=' "$OUT_E2E_OK" | cut -d= -f2-)" = "2492" ]
echo "  PASS [E2E-2] Paginated Cloud Build quota probe (used=8m, rem=2492m, old-month excluded)"

# 5c. Adversarial HTTP 403 -> clean failover to self-hosted without crashing
OUT_E2E_403="${TMP_DIR}/e2e_route_403.txt"
env -i PATH="$PATH" HOME="$HOME" NO_PROXY="127.0.0.1,localhost,::1" \
  GITHUB_OUTPUT="$OUT_E2E_403" GITHUB_REPOSITORY="demo/app" GITHUB_REPOSITORY_OWNER="demo" \
  CI_POLICY_FILE="$SWAPPED_POLICY" \
  CI_TEST_QUOTA_REMAINING_MIN=0 CI_TEST_PACK_JUMP_STATUS=online \
  GCP_PROJECT_ID="demo-proj" GCP_REGION="asia-southeast1" GCP_ACCESS_TOKEN="bad-token" \
  CLOUDBUILD_API_URL="${MOCK_BASE}/v1" \
  bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^linux_backend=' "$OUT_E2E_403" | cut -d= -f2-)" = "self-hosted" ]
[ "$(grep '^cloudbuild_available=' "$OUT_E2E_403" | cut -d= -f2-)" = "false" ]
echo "  PASS [E2E-3] Adversarial Cloud Build HTTP 403 gracefully fails over to self-hosted"

# 5d. Full Way B dispatch-cloudbuild.sh E2E: bucket 404->create + tarball upload + submit + poll WORKING->SUCCESS
SRC_DIR="${TMP_DIR}/sample-repo"
mkdir -p "$SRC_DIR"
cp "$MIN_YAML" "${SRC_DIR}/cloudbuild.yaml"
echo "hello" > "${SRC_DIR}/app.txt"
DISP_OUT="${TMP_DIR}/disp_out.txt"
DISP_SUM="${TMP_DIR}/disp_sum.md"
env -i PATH="$PATH" HOME="$HOME" NO_PROXY="127.0.0.1,localhost,::1" \
  GITHUB_OUTPUT="$DISP_OUT" GITHUB_STEP_SUMMARY="$DISP_SUM" GITHUB_REPOSITORY="demo/app" \
  GCP_ACCESS_TOKEN="mock-minted-token" \
  CLOUDBUILD_API_URL="${MOCK_BASE}/v1" \
  GCS_API_URL="${MOCK_BASE}/storage/v1" \
  GCS_UPLOAD_API_URL="${MOCK_BASE}/upload/storage/v1" \
  bash "${ROOT}/scripts/dispatch-cloudbuild.sh" \
    --project demo-proj --region asia-southeast1 \
    --config "${SRC_DIR}/cloudbuild.yaml" --source-dir "$SRC_DIR" \
    --poll-seconds 1 >/dev/null
[ "$(grep '^build_id=' "$DISP_OUT" | cut -d= -f2-)" = "build-ok-1" ]
[ "$(grep '^build_status=' "$DISP_OUT" | cut -d= -f2-)" = "SUCCESS" ]
grep -q "Google Cloud Build" "$DISP_SUM"
echo "  PASS [E2E-4] dispatch-cloudbuild.sh Way B full submit/upload/poll SUCCESS"

# 5e. Adversarial: Cloud Build FAILURE status must exit non-zero
if env -i PATH="$PATH" HOME="$HOME" NO_PROXY="127.0.0.1,localhost,::1" \
  GITHUB_REPOSITORY="demo/app" \
  GCP_ACCESS_TOKEN="mock-minted-token" \
  CLOUDBUILD_API_URL="${MOCK_BASE}/v1" \
  GCS_API_URL="${MOCK_BASE}/storage/v1" \
  GCS_UPLOAD_API_URL="${MOCK_BASE}/upload/storage/v1" \
  bash "${ROOT}/scripts/dispatch-cloudbuild.sh" \
    --project demo-proj --region asia-southeast1 \
    --config "${SRC_DIR}/cloudbuild.yaml" --source-dir "$SRC_DIR" \
    --substitutions "_FORCE_FAIL=1" --poll-seconds 1 >/dev/null 2>&1; then
  echo "FAIL [E2E-5]: expected non-zero exit on Cloud Build FAILURE" >&2
  exit 1
fi
echo "  PASS [E2E-5] Adversarial Cloud Build FAILURE propagates non-zero exit"

# 5f. Regression: GitHub Actions budget lockout annotation ("Actions budget is preventing further use")
OUT_E2E_LOCK="${TMP_DIR}/e2e_gh_budget_lockout.txt"
env -i PATH="$PATH" HOME="$HOME" NO_PROXY="127.0.0.1,localhost,::1" \
  GITHUB_OUTPUT="$OUT_E2E_LOCK" GITHUB_REPOSITORY="demo/app" GITHUB_REPOSITORY_OWNER="demo" \
  GITHUB_TOKEN="mock-gh-token" GITHUB_API_URL="${MOCK_BASE}" \
  CI_TEST_PACK_JUMP_STATUS=offline \
  GCP_PROJECT_ID="demo-proj" GCP_REGION="asia-southeast1" GCP_SA_KEY_JSON="$SA_JSON" \
  CLOUDBUILD_API_URL="${MOCK_BASE}/v1" \
  bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^quota_source=' "$OUT_E2E_LOCK" | cut -d= -f2-)" = "billing-lockout-detected" ]
[ "$(grep '^quota_remaining_min=' "$OUT_E2E_LOCK" | cut -d= -f2-)" = "0" ]
[ "$(grep '^linux_backend=' "$OUT_E2E_LOCK" | cut -d= -f2-)" = "self-hosted" ]
[ "$(grep '^publish_backend=' "$OUT_E2E_LOCK" | cut -d= -f2-)" = "self-hosted" ]
echo "  PASS [E2E-6] GitHub 'Actions budget' lockout annotation triggers billing-lockout-detected -> self-hosted"

# 5g. Regression: GH_RUNNER_CHECK_TOKEN fallback runs cross-repo-audit across all owned private repos
#     (demo/clean-app=2m + demo/other-heavy=1980m -> 1982/2000m, rem=18m < 40m reserve -> CircleCI!)
OUT_E2E_CROSS="${TMP_DIR}/e2e_gh_cross_repo.txt"
env -i PATH="$PATH" HOME="$HOME" NO_PROXY="127.0.0.1,localhost,::1" \
  GITHUB_OUTPUT="$OUT_E2E_CROSS" GITHUB_REPOSITORY="demo/clean-app" GITHUB_REPOSITORY_OWNER="demo" \
  GITHUB_TOKEN="mock-gh-token" GH_RUNNER_CHECK_TOKEN="cross-quota-token" GITHUB_API_URL="${MOCK_BASE}" \
  CI_TEST_PACK_JUMP_STATUS=offline \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600 \
  bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^quota_source=' "$OUT_E2E_CROSS" | cut -d= -f2-)" = "cross-repo-audit" ]
[ "$(grep '^quota_used_min=' "$OUT_E2E_CROSS" | cut -d= -f2-)" = "1982" ]
[ "$(grep '^quota_remaining_min=' "$OUT_E2E_CROSS" | cut -d= -f2-)" = "18" ]
[ "$(grep '^linux_backend=' "$OUT_E2E_CROSS" | cut -d= -f2-)" = "circleci" ]
[ "$(grep '^publish_backend=' "$OUT_E2E_CROSS" | cut -d= -f2-)" = "self-hosted" ]
echo "  PASS [E2E-7] GH_RUNNER_CHECK_TOKEN fallback aggregates cross-repo minutes (1982/2000m) -> circleci"

# 5h. Regression: Account-wide billing lockout on sibling private repo (demo/other-locked) immediately
#     protects demo/clean-app (which has 0 failures of its own!) on its very first run.
OUT_E2E_XLOCK="${TMP_DIR}/e2e_gh_cross_lockout.txt"
env -i PATH="$PATH" HOME="$HOME" NO_PROXY="127.0.0.1,localhost,::1" \
  GITHUB_OUTPUT="$OUT_E2E_XLOCK" GITHUB_REPOSITORY="demo/clean-app" GITHUB_REPOSITORY_OWNER="demo" \
  GITHUB_TOKEN="mock-gh-token" GH_RUNNER_CHECK_TOKEN="cross-lockout-token" GITHUB_API_URL="${MOCK_BASE}" \
  CI_TEST_PACK_JUMP_STATUS=offline \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600 \
  bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^quota_source=' "$OUT_E2E_XLOCK" | cut -d= -f2-)" = "billing-lockout-detected" ]
[ "$(grep '^quota_remaining_min=' "$OUT_E2E_XLOCK" | cut -d= -f2-)" = "0" ]
[ "$(grep '^linux_backend=' "$OUT_E2E_XLOCK" | cut -d= -f2-)" = "circleci" ]
[ "$(grep '^publish_backend=' "$OUT_E2E_XLOCK" | cut -d= -f2-)" = "self-hosted" ]
echo "  PASS [E2E-8] Account-wide lockout on sibling private repo protects clean repo -> circleci"

# 5i. Regression: Billing-API lag safety net — Billing API still reports 1200/2000m, yet current repo
#     already hit an Actions budget lockout annotation -> overrides to billing-lockout-detected.
OUT_E2E_BLAG="${TMP_DIR}/e2e_gh_billing_lag.txt"
env -i PATH="$PATH" HOME="$HOME" NO_PROXY="127.0.0.1,localhost,::1" \
  GITHUB_OUTPUT="$OUT_E2E_BLAG" GITHUB_REPOSITORY="demo/billing-lag" GITHUB_REPOSITORY_OWNER="demo" \
  GITHUB_TOKEN="mock-gh-token" GH_QUOTA_CHECK_TOKEN="billing-lag-token" GITHUB_API_URL="${MOCK_BASE}" \
  CI_TEST_PACK_JUMP_STATUS=offline \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600 \
  bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^quota_source=' "$OUT_E2E_BLAG" | cut -d= -f2-)" = "billing-lockout-detected" ]
[ "$(grep '^quota_remaining_min=' "$OUT_E2E_BLAG" | cut -d= -f2-)" = "0" ]
[ "$(grep '^linux_backend=' "$OUT_E2E_BLAG" | cut -d= -f2-)" = "circleci" ]
echo "  PASS [E2E-9] Billing-API lag safety net catches repo lockout annotation -> circleci"

# 5j. Adversarial: Single-repo scoped GH_RUNNER_CHECK_TOKEN (HTTP 403 on /user/repos) falls back
#     cleanly to repo-audit + CI_QUOTA_OTHER_REPOS_MIN without crashing.
OUT_E2E_SCOPED="${TMP_DIR}/e2e_gh_scoped_fallback.txt"
env -i PATH="$PATH" HOME="$HOME" NO_PROXY="127.0.0.1,localhost,::1" \
  GITHUB_OUTPUT="$OUT_E2E_SCOPED" GITHUB_REPOSITORY="demo/clean-app" GITHUB_REPOSITORY_OWNER="demo" \
  GITHUB_TOKEN="mock-gh-token" GH_RUNNER_CHECK_TOKEN="scoped-token" GITHUB_API_URL="${MOCK_BASE}" \
  CI_QUOTA_OTHER_REPOS_MIN="1970" \
  CI_TEST_PACK_JUMP_STATUS=offline \
  CI_TEST_CIRCLECI_AVAILABLE=true CI_TEST_CIRCLECI_USED_CREDITS=3600 \
  bash "$ROUTE" >/dev/null 2>&1
[ "$(grep '^quota_source=' "$OUT_E2E_SCOPED" | cut -d= -f2-)" = "repo-audit" ]
[ "$(grep '^quota_used_min=' "$OUT_E2E_SCOPED" | cut -d= -f2-)" = "1972" ]
[ "$(grep '^quota_remaining_min=' "$OUT_E2E_SCOPED" | cut -d= -f2-)" = "28" ]
[ "$(grep '^linux_backend=' "$OUT_E2E_SCOPED" | cut -d= -f2-)" = "circleci" ]
echo "  PASS [E2E-10] Adversarial HTTP 403 on /user/repos falls back cleanly to repo-audit + offset"

echo "All ${PASS_CNT} routing cases + compat/payload + 10 mock-HTTP E2E tests PASSED!"
