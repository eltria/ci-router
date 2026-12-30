# ci-router

Pluggable, TOML-driven multi-tier CI/CD runner router and remote build dispatcher for GitHub Actions.

## Why

Instead of copy-pasting routing scripts into every repository, all adopting repositories reference:

- `eltria/ci-router/actions/route@v1`
- `eltria/ci-router/actions/dispatch-cloudbuild@v1`
- `eltria/ci-router/actions/dispatch-circleci@v1`

Change `policy.toml` (or add a new provider under `providers/*.sh`) once in this repository and update the floating `v1` tag — every repository switches automatically on its next run.

## Routing Priority & Non-Negotiable Rules (`policy.toml`)

This repository defines the **canonical routing order** across all workloads. Any future workflow or policy change MUST preserve these priorities and hard boundaries unless explicitly approved otherwise:

| Workload | Canonical Priority (High → Low) | Hard Boundaries / Fallback |
|---|---|---|
| **Non-Apple Builds** (Linux, Android, Docker, Server, Web) | `github-hosted` → `circleci` → `self-hosted` (`orange-linux`) | Walked top-to-bottom; providers without credentials on a repo skip in `0ms`. GCP Cloud Build is retired from default routing (kept as opt-in plugin/override only). Self-hosted builds shard across multi-region Linux runner pools (`orange-linux`) with persistent local caches & BuildKit. |
| **Apple Builds** (iOS, macOS, Xcode) | `self-hosted` (`pack-jump`) → **Local build** | **NEVER** route to CircleCI, GitHub-hosted macOS, or GCP Cloud Build. When `pack-jump` is offline or unregistered (`pack_jump_status != 'online'`), workflows MUST cleanly skip the iOS/macOS job (never queue-wait or fall back to unsigned cloud builds) and build/sign locally. |
| **Publish / Release** (OIDC) | `github-hosted` → `self-hosted` (`orange-dispatch`) | **NEVER** bill or dispatch to CircleCI or Cloud Build; preserves native GitHub OIDC and uses lightweight control-plane slots so publishing never queues behind heavy local builds. |
| **Rust (C linker / `ring`)** | `ubuntu-latest` (when Linux uses `github-hosted`), else `self-hosted` macOS (`pack-jump`) | Avoids missing C toolchain on minimal Linux self-hosted runners (`rust_runs_on`). |
| **Router & Dispatchers** (`route`, `dispatch-*`) | `self-hosted` Linux (`orange-dispatch`) | Runs at `$0` on dedicated lightweight sidecar slots (isolated from heavy `orange-linux` build slots) so concurrent workflows run in parallel without blocking each other. |

### Non-Negotiable Guardrails

1. **No CircleCI / GitHub-hosted / Cloud Build for Apple (iOS/macOS)**:
   - `providers/circleci.sh` and `providers/cloudbuild.sh` both hard-reject `macos` even if a custom policy file lists them.
   - Explicit `runner_mode=circleci` or `runner_mode=cloudbuild` overrides affect **Linux/Android only**; `macos_backend` stays `self-hosted`.
   - Do **not** rationalize adding CircleCI iOS jobs by "building unsigned IPAs for verification" — Apple builds are strictly `pack-jump` or local macOS.
2. **Caller Workflow Guard for `pack-jump` Availability**:
   - Export `pack_jump_status` from the `route` job and guard the iOS/macOS job with `needs.route.outputs.macos_backend == 'self-hosted' && needs.route.outputs.pack_jump_status == 'online'` so repositories without an online `pack-jump` runner skip cleanly instead of timing out in the queue.
3. **CircleCI Tag Filter Requirement**:
   - Any repository triggering CircleCI on Git tags via `dispatch-circleci@v1` MUST configure `filters: { branches: { only: /.*/ }, tags: { only: /.*/ } }` on its CircleCI release job. Without a `tags` filter, CircleCI creates a tag pipeline with 0 workflows and the dispatcher will wait until timeout.
4. **Signing Key Isolation**:
   - Keep Android release keystores and Apple signing certificates/profiles off third-party CI builders; download unsigned artifacts back to a controlled GitHub Actions runner (or local macOS for Apple) for final signing and OIDC publishing.

## Usage in Business Repositories

### 1. Routing Job (`actions/route@v1`)

```yaml
jobs:
  route:
    runs-on: ["self-hosted", "linux", "x64", "orange-sg-dispatch"]
    permissions:
      contents: read
      actions: read
      checks: read
      id-token: write # Only needed when using GCP Workload Identity Federation OIDC
    outputs:
      linux_backend: ${{ steps.route.outputs.linux_backend }}
      macos_backend: ${{ steps.route.outputs.macos_backend }}
      pack_jump_status: ${{ steps.route.outputs.pack_jump_status }}
      linux_runs_on: ${{ steps.route.outputs.linux_runs_on }}
      macos_runs_on: ${{ steps.route.outputs.macos_runs_on }}
      rust_runs_on: ${{ steps.route.outputs.rust_runs_on }}
      publish_runs_on: ${{ steps.route.outputs.publish_runs_on }}
      full_circleci: ${{ steps.route.outputs.full_circleci }}
    steps:
      - id: gcp_auth
        if: vars.GCP_WIF_PROVIDER != '' && vars.GCP_CLOUDBUILD_SA != ''
        uses: google-github-actions/auth@v2
        with:
          workload_identity_provider: ${{ vars.GCP_WIF_PROVIDER }}
          service_account: ${{ vars.GCP_CLOUDBUILD_SA }}
          token_format: access_token

      - id: route
        uses: eltria/ci-router/actions/route@v1
        with:
          runner-mode: ${{ inputs.runner_mode || '' }}
          ci-runner-mode: ${{ vars.CI_RUNNER_MODE || '' }}
          github-token: ${{ secrets.GITHUB_TOKEN }}
          quota-check-token: ${{ secrets.GH_QUOTA_CHECK_TOKEN }}
          runner-check-token: ${{ secrets.GH_RUNNER_CHECK_TOKEN }}
          gcp-project-id: ${{ vars.GCP_CLOUDBUILD_PROJECT || '' }}
          gcp-region: ${{ vars.GCP_CLOUDBUILD_REGION || '' }}
          gcp-access-token: ${{ steps.gcp_auth.outputs.access_token }}
          gcp-sa-key: ${{ secrets.GCP_CLOUDBUILD_SA_KEY }}
          circleci-token: ${{ secrets.CIRCLECI_TOKEN }}
```

### 2. Apple (iOS/macOS) Job Guard

```yaml
  ios:
    needs: route
    if: needs.route.outputs.macos_backend == 'self-hosted' && needs.route.outputs.pack_jump_status == 'online'
    runs-on: ${{ fromJSON(needs.route.outputs.macos_runs_on) }}
```

### 3. Dispatching Linux/Docker Builds to Google Cloud Build (`actions/dispatch-cloudbuild@v1`)

No GitHub App repo binding required (`mode: submit` uploads source tarball to GCS staging and submits directly to regional Cloud Build REST API v1, auto-enforcing `logging: CLOUD_LOGGING_ONLY`):

```yaml
  build-cloudbuild:
    needs: route
    if: needs.route.outputs.linux_backend == 'cloudbuild'
    runs-on: ${{ fromJSON(needs.route.outputs.linux_runs_on) }}
    permissions:
      contents: read
      id-token: write
    steps:
      - uses: actions/checkout@v4
      - id: gcp_auth
        uses: google-github-actions/auth@v2
        with:
          workload_identity_provider: ${{ vars.GCP_WIF_PROVIDER }}
          service_account: ${{ vars.GCP_CLOUDBUILD_SA }}
          token_format: access_token
      - uses: eltria/ci-router/actions/dispatch-cloudbuild@v1
        with:
          project: ${{ vars.GCP_CLOUDBUILD_PROJECT }}
          region: ${{ vars.GCP_CLOUDBUILD_REGION || 'asia-southeast1' }}
          config: cloudbuild.yaml
          substitutions: _IMAGE_NAME=my-app,_GHCR_OWNER=${{ github.repository_owner }}
          gcp-access-token: ${{ steps.gcp_auth.outputs.access_token }}
```

See [templates/cloudbuild-docker.yaml](templates/cloudbuild-docker.yaml) for a ready-to-use Artifact Registry + GHCR `cloudbuild.yaml` and [templates/setup-gcp-wif.sh](templates/setup-gcp-wif.sh) for one-shot GCP WIF OIDC setup.

### Per-Repo Policy Override (Optional)

Pass `policy-file: .github/ci-policy.toml` or `policy-repo: owner/config-repo` + `policy-path: ci/policy.toml` to override `policy.toml` without modifying this repository. Note that Apple hard boundaries (`providers/circleci.sh` and `providers/cloudbuild.sh` rejecting `macos`) remain enforced even with a custom policy file.

## Updating Global Policy

```bash
# Edit policy.toml, run tests, commit, and move floating v1 tag:
bash tests/test-router.sh
git add policy.toml && git commit -m "chore(policy): update global routing policy"
git push origin main
git tag -f v1 && git push --force-with-lease origin v1
```
