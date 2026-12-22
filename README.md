# ci-router

Pluggable, TOML-driven multi-tier CI/CD runner router and CircleCI dispatcher for GitHub Actions.

## Why

Instead of copy-pasting routing scripts into every repository, all adopting repositories reference:

- `eltria/ci-router/actions/route@v1`
- `eltria/ci-router/actions/dispatch-circleci@v1`

Change `policy.toml` (or add a new provider under `providers/*.sh`) once in this repository and update the floating `v1` tag — every repository switches automatically on its next run.

## Default Routing Policy (`policy.toml`)

- **macOS / iOS**: `self-hosted (pack-jump)` → `circleci (m4pro.medium)` → `github-hosted (macos-15)`
- **Linux / Android**: `github-hosted (ubuntu-latest)` → `circleci (Linux Docker)` → `self-hosted (orange-sg)`
- **Publish**: `github-hosted` → `self-hosted` (keeps native GitHub OIDC intact)

## Usage in Business Repositories

```yaml
jobs:
  route:
    runs-on: ["self-hosted", "linux", "x64", "orange-sg"]
    outputs:
      android_backend: ${{ steps.route.outputs.android_backend }}
      ios_backend: ${{ steps.route.outputs.ios_backend }}
      android_runs_on: ${{ steps.route.outputs.android_runs_on }}
      ios_runs_on: ${{ steps.route.outputs.ios_runs_on }}
      publish_runs_on: ${{ steps.route.outputs.publish_runs_on }}
      full_circleci: ${{ steps.route.outputs.full_circleci }}
    steps:
      - id: route
        uses: eltria/ci-router/actions/route@v1
        with:
          runner-mode: ${{ inputs.runner_mode || '' }}
          ci-runner-mode: ${{ vars.CI_RUNNER_MODE || '' }}
          github-token: ${{ secrets.GITHUB_TOKEN }}
          quota-check-token: ${{ secrets.GH_QUOTA_CHECK_TOKEN }}
          runner-check-token: ${{ secrets.MEDIASHELF_PACKAGES_TOKEN }}
          circleci-token: ${{ secrets.CIRCLECI_TOKEN }}
```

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
