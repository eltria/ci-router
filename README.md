# ci-router

Pluggable, TOML-driven multi-tier CI/CD runner router and remote build dispatcher for GitHub Actions.

## Why

Instead of copy-pasting routing scripts into every repository, all adopting repositories reference:

- `eltria/ci-router/actions/route@v1`
- `eltria/ci-router/actions/dispatch-cloudbuild@v1`
- `eltria/ci-router/actions/dispatch-circleci@v1`

Change `policy.toml` (or add a new provider under `providers/*.sh`) once in this repository and update the floating `v1` tag — every repository switches automatically on its next run.

## Default Routing Policy (`policy.toml`)

- **macOS / iOS**: `self-hosted (pack-jump)` only — never routed to CircleCI or GitHub-hosted. When `pack-jump` is offline/unregistered (`pack_jump_status != 'online'`), workflows skip iOS CI and build/sign locally.
- **Linux / Android / Docker**: `github-hosted (ubuntu-latest)` → `cloudbuild (asia-southeast1, 2,500m/mo free)` → `circleci (Linux Docker)` → `self-hosted (orange-sg)`
- **Rust (C toolchain / `ring`)**: `ubuntu-latest` when Linux runs on GitHub-hosted, else `pack-jump` (`rust_runs_on`)
- **Publish**: `github-hosted` → `self-hosted` (keeps native GitHub OIDC intact; never billed to Cloud Build or CircleCI)

> **Note**: Neither Google Cloud Build nor CircleCI serves macOS/iOS. If `gcp-project-id` / GCP credentials are not supplied by a repository, `cloudbuild` is skipped in 0ms with zero breaking changes.

## Usage in Business Repositories

### 1. Routing Job (`actions/route@v1`)

```yaml
jobs:
  route:
    runs-on: ["self-hosted", "linux", "x64", "orange-sg"]
    permissions:
      contents: read
      actions: read
      checks: read
      id-token: write # Only needed when using GCP Workload Identity Federation OIDC
    outputs:
      linux_backend: ${{ steps.route.outputs.linux_backend }}
      macos_backend: ${{ steps.route.outputs.macos_backend }}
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

### 2. Dispatching Linux/Docker Builds to Google Cloud Build (`actions/dispatch-cloudbuild@v1`)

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

Pass `policy-file: .github/ci-policy.toml` or `policy-repo: owner/config-repo` + `policy-path: ci/policy.toml` to override `policy.toml` without modifying this repository.

## Updating Global Policy

```bash
# Edit policy.toml, run tests, commit, and move floating v1 tag:
bash tests/test-router.sh
git add policy.toml && git commit -m "chore(policy): update global routing policy"
git push origin main
git tag -f v1 && git push -f origin v1
```
