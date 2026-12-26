#!/usr/bin/env python3
"""Parse a ci-router policy.toml file and emit safe shell variable assignments.

Uses Python 3.11+ stdlib `tomllib` when available, with a zero-dependency fallback
supporting the flat/nested TOML subset used by policy.toml (tables, strings, ints,
booleans, and string arrays) for Python 3.8-3.10 runners.
"""
from __future__ import annotations

import json
import re
import shlex
import sys
from pathlib import Path
from typing import Any


def parse_toml_fallback(text: str) -> dict[str, Any]:
    root: dict[str, Any] = {}
    current: dict[str, Any] = root
    for raw in text.splitlines():
        in_str = False
        esc = False
        cut = -1
        for i, ch in enumerate(raw):
            if esc:
                esc = False
                continue
            if ch == "\\" and in_str:
                esc = True
                continue
            if ch == '"':
                in_str = not in_str
            elif ch == "#" and not in_str:
                cut = i
                break
        line = (raw[:cut] if cut >= 0 else raw).strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            parts = [p.strip() for p in line[1:-1].split(".")]
            cur = root
            for p in parts:
                cur = cur.setdefault(p, {})
            current = cur
            continue
        if "=" not in line:
            raise ValueError(f"Unsupported TOML line: {line}")
        key, val_s = [x.strip() for x in line.split("=", 1)]
        if val_s.startswith("["):
            val = json.loads(val_s)
        elif val_s.startswith('"') and val_s.endswith('"'):
            val = json.loads(val_s)
        elif val_s in ("true", "false"):
            val = val_s == "true"
        elif re.fullmatch(r"-?[0-9]+", val_s):
            val = int(val_s)
        else:
            raise ValueError(f"Unsupported TOML value for {key}: {val_s}")
        current[key] = val
    return root


def load_toml(path: Path) -> dict[str, Any]:
    text = path.read_text(encoding="utf-8")
    try:
        import tomllib  # type: ignore[attr-defined]
        return tomllib.loads(text)
    except ModuleNotFoundError:
        return parse_toml_fallback(text)


def dig(data: dict[str, Any], *keys: str, default: Any) -> Any:
    cur: Any = data
    for k in keys:
        if not isinstance(cur, dict) or k not in cur:
            return default
        cur = cur[k]
    return cur


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: parse-policy.py <policy.toml>", file=sys.stderr)
        return 2
    path = Path(sys.argv[1])
    if not path.is_file():
        print(f"ERROR: policy file not found: {path}", file=sys.stderr)
        return 1
    data = load_toml(path)

    linux_order = dig(data, "policy", "linux", "order", default=["github-hosted", "cloudbuild", "circleci", "self-hosted"])
    macos_order = dig(data, "policy", "macos", "order", default=["self-hosted", "circleci", "github-hosted"])
    publish_order = dig(data, "policy", "publish", "order", default=["github-hosted", "self-hosted"])

    hosted_linux = dig(data, "policy", "linux", "hosted_labels", default=["ubuntu-latest"])
    self_linux = dig(data, "policy", "linux", "self_hosted_labels", default=["self-hosted", "linux", "x64", "orange-sg"])
    self_publish = dig(data, "policy", "publish", "self_hosted_labels", default=self_linux)
    hosted_macos = dig(data, "policy", "macos", "hosted_labels", default=["macos-15"])
    self_macos = dig(data, "policy", "macos", "self_hosted_labels", default=["self-hosted", "macOS", "ARM64", "pack-jump"])
    self_rust = dig(data, "policy", "rust", "self_hosted_labels", default=self_macos)
    macos_health_label = dig(data, "policy", "macos", "health_check_label", default="pack-jump")

    gcb_dispatcher = dig(data, "quotas", "cloudbuild", "dispatcher_labels", default=self_linux)
    gcb_region = dig(data, "quotas", "cloudbuild", "default_region", default="asia-southeast1")
    cci_dispatcher = dig(data, "quotas", "circleci", "dispatcher_labels", default=self_linux)
    cci_workflows = dig(
        data,
        "quotas",
        "circleci",
        "known_workflows",
        default=["ci", "android-ci", "ios-ci", "release", "android-release", "ios-release", "build", "deploy"],
    )

    exports = {
        "POLICY_LINUX_ORDER": " ".join(str(x) for x in linux_order),
        "POLICY_MACOS_ORDER": " ".join(str(x) for x in macos_order),
        "POLICY_PUBLISH_ORDER": " ".join(str(x) for x in publish_order),
        "POLICY_HOSTED_LINUX_JSON": json.dumps(hosted_linux, separators=(",", ":")),
        "POLICY_SELF_LINUX_JSON": json.dumps(self_linux, separators=(",", ":")),
        "POLICY_SELF_PUBLISH_JSON": json.dumps(self_publish, separators=(",", ":")),
        "POLICY_HOSTED_MACOS_JSON": json.dumps(hosted_macos, separators=(",", ":")),
        "POLICY_SELF_MACOS_JSON": json.dumps(self_macos, separators=(",", ":")),
        "POLICY_SELF_RUST_JSON": json.dumps(self_rust, separators=(",", ":")),
        "POLICY_MACOS_HEALTH_LABEL": str(macos_health_label),
        "POLICY_GCB_DISPATCHER_JSON": json.dumps(gcb_dispatcher, separators=(",", ":")),
        "POLICY_GCB_DEFAULT_REGION": str(gcb_region),
        "POLICY_GCB_LIMIT_MIN": str(int(dig(data, "quotas", "cloudbuild", "monthly_limit_min", default=2500))),
        "POLICY_GCB_RESERVE_LINUX_MIN": str(int(dig(data, "quotas", "cloudbuild", "reserve_linux_min", default=60))),
        "POLICY_CCI_DISPATCHER_JSON": json.dumps(cci_dispatcher, separators=(",", ":")),
        "POLICY_CCI_KNOWN_WORKFLOWS": " ".join(str(x) for x in cci_workflows),
        "POLICY_GH_LIMIT_MIN": str(int(dig(data, "quotas", "github", "monthly_limit_min", default=2000))),
        "POLICY_GH_RESERVE_LINUX_MIN": str(int(dig(data, "quotas", "github", "reserve_linux_min", default=40))),
        "POLICY_GH_RESERVE_MACOS_MIN": str(int(dig(data, "quotas", "github", "reserve_macos_min", default=200))),
        "POLICY_CCI_LIMIT_CR": str(int(dig(data, "quotas", "circleci", "monthly_limit_credits", default=30000))),
        "POLICY_CCI_RESERVE_LINUX_CR": str(int(dig(data, "quotas", "circleci", "reserve_linux_credits", default=1500))),
        "POLICY_CCI_RESERVE_MACOS_CR": str(int(dig(data, "quotas", "circleci", "reserve_macos_credits", default=1000))),
    }
    for k, v in exports.items():
        print(f"{k}={shlex.quote(v)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
