# Repository Guidelines for Agents & Contributors

This repository is **public**. Follow these rules strictly on every change:

## 1. Canonical Routing Priority (Do Not Reorder Without Explicit Approval)

- **All non-Apple workloads** (Linux, Android, Docker, Server, Web):
  `github-hosted` → `circleci` → `self-hosted` (`orange-linux`, spread across self-hosted Linux clusters). GCP Cloud Build is retired from default routing and kept only as an opt-in override / pluggable provider.
- **Apple workloads** (iOS, macOS, Xcode):
  `self-hosted` (`pack-jump`) **ONLY**. Never add `circleci`, `github-hosted`, or `cloudbuild` failover for macOS/iOS. When `pack-jump` is offline or unregistered, caller workflows must check `pack_jump_status == 'online'` to skip CI cleanly and fall back to local macOS signing/packaging.
- **Publish / OIDC jobs**:
  `github-hosted` → `self-hosted` (`orange-dispatch`) only (never CircleCI or Cloud Build).
- **Explicit `runner_mode=circleci` / `runner_mode=cloudbuild` overrides**:
  Apply to Linux/Android only; `macos_backend` must remain `self-hosted`.

## 2. Public Repository Privacy Rules

Never commit any of the following into code, comments, tests, or documentation:
- Personal emails, real names, phone numbers, account IDs, or personal contact info in User-Agent headers.
- Real GCP Project IDs, private domains, IP addresses, internal host details, or credential/key file paths.
- Private downstream repository names or private release details.

## 3. Required Verification

Before committing or updating the floating `v1` tag, run and verify all tests pass:

```bash
bash tests/test-router.sh
```
