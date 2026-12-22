#!/usr/bin/env python3
"""Stdlib-only helper for Google Cloud Build integration in ci-router.

Subcommands:
  mint-token     Exchange a GCP Service Account JSON key (via GCP_SA_KEY_JSON env)
                 for a short-lived OAuth2 access token using openssl RS256 signing.
  sum-minutes    Sum current-month billable minutes from a Cloud Build v1 builds JSON response.
  build-payload  Convert a cloudbuild.yaml / cloudbuild.json file into a Cloud Build v1
                 Build JSON payload (injecting storageSource, substitutions, and
                 CLOUD_LOGGING_ONLY default).
"""
from __future__ import annotations

import base64
import datetime as dt
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

UA = os.environ.get("CI_ROUTER_USER_AGENT", "CI-Router/1.0")


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def cmd_mint_token(args: list[str]) -> int:
    sa_raw = os.environ.get("GCP_SA_KEY_JSON", "").strip()
    if args and args[0] == "--sa-key-file" and len(args) >= 2:
        sa_raw = Path(args[1]).read_text(encoding="utf-8").strip()
    if not sa_raw:
        print("ERROR: GCP_SA_KEY_JSON is empty", file=sys.stderr)
        return 1
    try:
        sa = json.loads(sa_raw)
    except json.JSONDecodeError as exc:
        print(f"ERROR: Invalid GCP SA JSON: {exc}", file=sys.stderr)
        return 1

    client_email = sa.get("client_email", "")
    private_key = sa.get("private_key", "")
    token_uri = os.environ.get("GCP_OAUTH_TOKEN_URL") or sa.get(
        "token_uri", "https://oauth2.googleapis.com/token"
    )
    if not client_email or not private_key:
        print("ERROR: GCP SA JSON missing client_email or private_key", file=sys.stderr)
        return 1

    now = int(dt.datetime.now(dt.timezone.utc).timestamp())
    header = {"alg": "RS256", "typ": "JWT"}
    if sa.get("private_key_id"):
        header["kid"] = sa["private_key_id"]
    claims = {
        "iss": client_email,
        "scope": "https://www.googleapis.com/auth/cloud-platform",
        "aud": token_uri,
        "iat": now,
        "exp": now + 3600,
    }
    signing_input = (
        f"{_b64url(json.dumps(header, separators=(',', ':')).encode())}."
        f"{_b64url(json.dumps(claims, separators=(',', ':')).encode())}"
    )

    fd, key_path = tempfile.mkstemp(prefix="gcb-key-", suffix=".pem")
    try:
        os.chmod(key_path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(private_key)
        proc = subprocess.run(
            ["openssl", "dgst", "-sha256", "-sign", key_path],
            input=signing_input.encode("ascii"),
            capture_output=True,
            check=False,
        )
        if proc.returncode != 0:
            print(
                f"ERROR: openssl signing failed: {proc.stderr.decode(errors='replace')}",
                file=sys.stderr,
            )
            return 1
        signature = _b64url(proc.stdout)
    finally:
        try:
            os.unlink(key_path)
        except OSError:
            pass

    assertion = f"{signing_input}.{signature}"
    body = urllib.parse.urlencode(
        {
            "grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
            "assertion": assertion,
        }
    ).encode("ascii")

    req = urllib.request.Request(
        token_uri,
        data=body,
        headers={
            "Content-Type": "application/x-www-form-urlencoded",
            "User-Agent": UA,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        err_body = exc.read().decode(errors="replace")[:300]
        print(f"ERROR: OAuth token exchange HTTP {exc.code}: {err_body}", file=sys.stderr)
        return 1
    except Exception as exc:
        print(f"ERROR: OAuth token exchange failed: {exc}", file=sys.stderr)
        return 1

    tok = payload.get("access_token", "")
    if not tok:
        print("ERROR: OAuth response missing access_token", file=sys.stderr)
        return 1
    print(tok)
    return 0


def _parse_rfc3339(ts: str) -> dt.datetime | None:
    if not ts:
        return None
    cleaned = re.sub(r"\.\d+", "", ts.strip())
    if cleaned.endswith("Z"):
        cleaned = cleaned[:-1]
    try:
        return dt.datetime.strptime(cleaned, "%Y-%m-%dT%H:%M:%S").replace(
            tzinfo=dt.timezone.utc
        )
    except ValueError:
        return None


def cmd_sum_minutes(args: list[str]) -> int:
    month_prefix = ""
    month_start = ""
    json_file = ""
    i = 0
    while i < len(args):
        if args[i] == "--month-prefix" and i + 1 < len(args):
            month_prefix = args[i + 1]
            i += 2
        elif args[i] == "--month-start" and i + 1 < len(args):
            month_start = args[i + 1]
            i += 2
        elif args[i] == "--file" and i + 1 < len(args):
            json_file = args[i + 1]
            i += 2
        else:
            i += 1

    raw = Path(json_file).read_text(encoding="utf-8") if json_file else sys.stdin.read()
    try:
        data = json.loads(raw or "{}")
    except json.JSONDecodeError:
        print("0 0 ")
        return 0

    builds = data.get("builds") or []
    total_min = 0
    has_older = 0
    for b in builds:
        ctime = str(b.get("createTime") or "")
        if month_start and ctime and ctime < month_start:
            has_older = 1
            continue
        if month_prefix and not ctime.startswith(month_prefix):
            continue
        t_start = _parse_rfc3339(str(b.get("startTime") or ctime))
        t_end = _parse_rfc3339(str(b.get("finishTime") or ""))
        if not t_start or not t_end:
            continue
        sec = (t_end - t_start).total_seconds()
        if sec > 0:
            total_min += max(1, int(math.ceil(sec / 60.0)))

    next_tok = str(data.get("nextPageToken") or "").strip()
    print(f"{total_min} {has_older} {next_tok}")
    return 0


def _strip_yaml_comment(line: str) -> str:
    in_sq = False
    in_dq = False
    esc = False
    for idx, ch in enumerate(line):
        if esc:
            esc = False
            continue
        if ch == "\\" and in_dq:
            esc = True
            continue
        if ch == "'" and not in_dq:
            in_sq = not in_sq
        elif ch == '"' and not in_sq:
            in_dq = not in_dq
        elif ch == "#" and not in_sq and not in_dq:
            if idx == 0 or line[idx - 1].isspace():
                return line[:idx].rstrip()
    return line.rstrip()


def _parse_yaml_scalar(raw: str) -> Any:
    s = raw.strip()
    if s == "" or s in ("null", "~"):
        return None
    if s == "true":
        return True
    if s == "false":
        return False
    if (s.startswith('"') and s.endswith('"')) or (s.startswith("[") and s.endswith("]")) or (
        s.startswith("{") and s.endswith("}")
    ):
        try:
            return json.loads(s)
        except json.JSONDecodeError:
            pass
    if s.startswith("'") and s.endswith("'") and len(s) >= 2:
        return s[1:-1].replace("''", "'")
    if re.fullmatch(r"-?[0-9]+", s):
        return int(s)
    if re.fullmatch(r"-?[0-9]+\.[0-9]+", s):
        return float(s)
    return s


def _parse_yaml_subset(text: str) -> Any:
    """Zero-dependency parser for the Cloud Build YAML subset (maps, lists, block scalars)."""
    raw_lines = text.splitlines()
    tokens: list[tuple[int, str, int]] = []
    for lineno, raw in enumerate(raw_lines):
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        tokens.append((indent, raw[indent:], lineno))

    def parse_block(idx: int, min_indent: int) -> tuple[Any, int]:
        if idx >= len(tokens):
            return None, idx
        indent, content, _ = tokens[idx]
        if indent < min_indent:
            return None, idx
        if content == "-" or content.startswith("- "):
            return parse_seq(idx, indent)
        return parse_map(idx, indent)

    def read_block_scalar(start_lineno: int, parent_indent: int, style: str) -> tuple[str, int]:
        lines_out: list[str] = []
        block_indent: int | None = None
        ln = start_lineno + 1
        while ln < len(raw_lines):
            r = raw_lines[ln]
            if not r.strip():
                lines_out.append("")
                ln += 1
                continue
            ind = len(r) - len(r.lstrip(" "))
            if ind <= parent_indent:
                break
            if block_indent is None:
                block_indent = ind
            lines_out.append(r[block_indent:] if len(r) >= block_indent else r.lstrip(" "))
            ln += 1
        while lines_out and lines_out[-1] == "":
            lines_out.pop()
        joined = ("\n".join(lines_out) + ("\n" if lines_out and not style.endswith("-") else ""))
        return joined, ln

    def advance_past_lineno(idx: int, target_lineno: int) -> int:
        while idx < len(tokens) and tokens[idx][2] < target_lineno:
            idx += 1
        return idx

    def parse_seq(idx: int, seq_indent: int) -> tuple[list[Any], int]:
        items: list[Any] = []
        while idx < len(tokens):
            indent, content, lineno = tokens[idx]
            if indent < seq_indent or not (content == "-" or content.startswith("- ")):
                break
            if indent > seq_indent:
                break
            rest = _strip_yaml_comment(content[1:].lstrip(" "))
            if not rest:
                idx += 1
                val, idx = parse_block(idx, seq_indent + 1)
                items.append(val)
                continue
            if rest in ("|", "|-", ">", ">-"):
                txt, next_ln = read_block_scalar(lineno, seq_indent, rest)
                items.append(txt)
                idx = advance_past_lineno(idx + 1, next_ln)
                continue
            # Inline mapping starting on the `- key: val` line
            m = re.match(r"^([A-Za-z0-9_.-]+):(?:\s+(.*))?$", rest)
            if m:
                key, val_s = m.group(1), (m.group(2) or "").strip()
                item_indent = seq_indent + 2
                obj: dict[str, Any] = {}
                if val_s in ("|", "|-", ">", ">-"):
                    txt, next_ln = read_block_scalar(lineno, item_indent, val_s)
                    obj[key] = txt
                    idx = advance_past_lineno(idx + 1, next_ln)
                elif val_s == "":
                    idx += 1
                    sub, idx = parse_block(idx, item_indent + 1)
                    obj[key] = sub
                else:
                    obj[key] = _parse_yaml_scalar(val_s)
                    idx += 1
                if idx < len(tokens) and tokens[idx][0] >= item_indent and not (
                    tokens[idx][1] == "-" or tokens[idx][1].startswith("- ")
                ):
                    extra, idx = parse_map(idx, tokens[idx][0])
                    obj.update(extra)
                items.append(obj)
            else:
                items.append(_parse_yaml_scalar(rest))
                idx += 1
        return items, idx

    def parse_map(idx: int, map_indent: int) -> tuple[dict[str, Any], int]:
        obj: dict[str, Any] = {}
        while idx < len(tokens):
            indent, content, lineno = tokens[idx]
            if indent != map_indent:
                break
            if content == "-" or content.startswith("- "):
                break
            cleaned = _strip_yaml_comment(content)
            m = re.match(r"^([A-Za-z0-9_.-]+):(?:\s+(.*))?$", cleaned)
            if not m:
                raise ValueError(f"Unsupported YAML line {lineno + 1}: {content}")
            key, val_s = m.group(1), (m.group(2) or "").strip()
            if val_s in ("|", "|-", ">", ">-"):
                txt, next_ln = read_block_scalar(lineno, map_indent, val_s)
                obj[key] = txt
                idx = advance_past_lineno(idx + 1, next_ln)
            elif val_s == "":
                idx += 1
                sub, idx = parse_block(idx, map_indent + 1)
                obj[key] = sub
            else:
                obj[key] = _parse_yaml_scalar(val_s)
                idx += 1
        return obj, idx

    result, _ = parse_block(0, 0)
    return result


def load_cloudbuild_config(path: Path) -> dict[str, Any]:
    text = path.read_text(encoding="utf-8")
    if path.suffix.lower() == ".json" or text.lstrip().startswith("{"):
        data = json.loads(text)
        if not isinstance(data, dict):
            raise ValueError("Cloud Build config root must be a mapping/object")
        return data

    # 1. Try PyYAML if available
    try:
        import yaml  # type: ignore[import-not-found]

        data = yaml.safe_load(text)
        if isinstance(data, dict):
            return data
    except ModuleNotFoundError:
        pass

    # 2. Try Ruby stdlib YAML if available
    if shutil.which("ruby"):
        proc = subprocess.run(
            ["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_file(ARGV[0]))", str(path)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout.strip():
            data = json.loads(proc.stdout)
            if isinstance(data, dict):
                return data

    # 3. Built-in zero-dependency Cloud Build YAML subset parser
    data = _parse_yaml_subset(text)
    if not isinstance(data, dict):
        raise ValueError("Cloud Build YAML root must be a mapping")
    return data


def cmd_build_payload(args: list[str]) -> int:
    config_path = ""
    bucket = ""
    obj_name = ""
    subs_raw = ""
    subs_json = ""
    default_short_sha = ""
    machine_type = ""
    timeout_s = ""
    service_account = ""

    i = 0
    while i < len(args):
        k = args[i]
        v = args[i + 1] if i + 1 < len(args) else ""
        if k == "--config":
            config_path = v
            i += 2
        elif k == "--bucket":
            bucket = v
            i += 2
        elif k == "--object":
            obj_name = v
            i += 2
        elif k == "--substitutions":
            subs_raw = v
            i += 2
        elif k == "--substitutions-json":
            subs_json = v
            i += 2
        elif k == "--default-short-sha":
            default_short_sha = v
            i += 2
        elif k == "--machine-type":
            machine_type = v
            i += 2
        elif k == "--timeout":
            timeout_s = v
            i += 2
        elif k == "--service-account":
            service_account = v
            i += 2
        else:
            i += 1

    if not config_path or not Path(config_path).is_file():
        print(f"ERROR: Cloud Build config file not found: {config_path}", file=sys.stderr)
        return 1

    raw_text = Path(config_path).read_text(encoding="utf-8")
    cfg = load_cloudbuild_config(Path(config_path))
    if not isinstance(cfg.get("steps"), list) or len(cfg["steps"]) == 0:
        print("ERROR: Cloud Build config must contain a non-empty 'steps' list", file=sys.stderr)
        return 1

    if bucket and obj_name:
        cfg["source"] = {"storageSource": {"bucket": bucket, "object": obj_name}}

    subs: dict[str, str] = {}
    if isinstance(cfg.get("substitutions"), dict):
        for sk, sv in cfg["substitutions"].items():
            subs[str(sk)] = "" if sv is None else str(sv)

    # Only auto-inject _SHORT_SHA when the config actually declares or references it;
    # Cloud Build rejects unused user substitutions unless ALLOW_LOOSE is set.
    if default_short_sha and "_SHORT_SHA" in raw_text:
        subs["_SHORT_SHA"] = default_short_sha

    if subs_json and subs_json.strip() not in ("", "{}"):
        extra = json.loads(subs_json)
        if not isinstance(extra, dict):
            print("ERROR: --substitutions-json must be a JSON object", file=sys.stderr)
            return 1
        for sk, sv in extra.items():
            subs[str(sk)] = "" if sv is None else str(sv)

    if subs_raw:
        for pair in subs_raw.split(","):
            pair = pair.strip()
            if not pair:
                continue
            if "=" not in pair:
                print(f"ERROR: Invalid substitution pair '{pair}' (expected KEY=VAL)", file=sys.stderr)
                return 1
            sk, sv = pair.split("=", 1)
            subs[sk.strip()] = sv.strip()

    if subs:
        cfg["substitutions"] = subs

    opts = cfg.get("options") if isinstance(cfg.get("options"), dict) else {}
    if "logging" not in opts:
        # Required when running with Compute SA or custom SA without explicit logsBucket
        opts["logging"] = "CLOUD_LOGGING_ONLY"
    if machine_type and "machineType" not in opts:
        opts["machineType"] = machine_type
    cfg["options"] = opts

    if timeout_s and "timeout" not in cfg:
        cfg["timeout"] = f"{timeout_s}s" if timeout_s.isdigit() else timeout_s
    if service_account and "serviceAccount" not in cfg:
        cfg["serviceAccount"] = service_account

    print(json.dumps(cfg, separators=(",", ":")))
    return 0


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: cloudbuild-helper.py <mint-token|sum-minutes|build-payload> [args...]", file=sys.stderr)
        return 2
    sub = sys.argv[1]
    rest = sys.argv[2:]
    if sub == "mint-token":
        return cmd_mint_token(rest)
    if sub == "sum-minutes":
        return cmd_sum_minutes(rest)
    if sub == "build-payload":
        return cmd_build_payload(rest)
    print(f"ERROR: Unknown subcommand: {sub}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
