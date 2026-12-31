#!/usr/bin/env python3
"""Fast, zero-dependency GitHub Actions cross-repo quota & billing-lockout auditor.

Uses per-thread HTTP/HTTPS keep-alive connections and bounded concurrency with
early short-circuiting:
  1. Check current repo's latest failed runs for billing lockout annotations (~0.3s).
  2. Discover all non-archived private repos owned by the account (paginated, pushed desc)
     and fetch completed runs for the current UTC month in parallel.
  3. Scan recent failed runs across ALL private repos for account-wide billing lockout
     annotations BEFORE auditing all job durations (~1-2s when locked out).
  4. Audit non-self-hosted job durations across private repos, short-circuiting once
     accumulated Linux-equivalent minutes reach `limit_min`.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime
import http.client
import json
import math
import os
import re
import ssl
import sys
import threading
import urllib.parse
import urllib.request
from typing import Any

LOCKOUT_RE = re.compile(
    r"spending limit|actions budget|budget.*preventing|payments have failed|account.*billing|billing.*limit",
    re.IGNORECASE,
)


def _parse_iso(ts: str | None) -> float | None:
    if not ts:
        return None
    try:
        if ts.endswith("Z"):
            ts = ts[:-1] + "+00:00"
        return datetime.datetime.fromisoformat(ts).timestamp()
    except ValueError:
        return None


def _compute_jobs_minutes(jobs: list[dict[str, Any]]) -> int:
    total = 0.0
    for job in jobs:
        if job.get("status") != "completed":
            continue
        labels = [str(x).lower() for x in (job.get("labels") or [])]
        if any(lbl == "self-hosted" for lbl in labels):
            continue
        t0 = _parse_iso(job.get("started_at"))
        t1 = _parse_iso(job.get("completed_at"))
        if t0 is None or t1 is None:
            continue
        sec = int(t1 - t0)
        if sec <= 0:
            continue
        raw_min = (sec + 59) // 60
        if any(lbl.startswith("macos") for lbl in labels):
            mult = 10.0
        elif any(lbl.startswith("windows") for lbl in labels):
            mult = 2.0
        elif any(lbl == "ubuntu-slim" for lbl in labels):
            mult = 0.3334
        else:
            mult = 1.0
        total += raw_min * mult
    return int(math.ceil(total)) if total > 0 else 0


def _zero_step_failed_hosted_job_ids(jobs: list[dict[str, Any]]) -> list[int]:
    ids: list[int] = []
    for job in jobs:
        if job.get("conclusion") != "failure":
            continue
        steps = job.get("steps") or []
        if len(steps) != 0:
            continue
        labels = [str(x).lower() for x in (job.get("labels") or [])]
        if any(lbl == "self-hosted" for lbl in labels):
            continue
        jid = job.get("id")
        if isinstance(jid, int):
            ids.append(jid)
    return ids


class GitHubClient:
    """Thread-safe HTTP/HTTPS client with per-thread keep-alive pooling."""

    def __init__(self, api_base: str, token: str, user_agent: str, timeout: float = 15.0) -> None:
        parsed = urllib.parse.urlparse(api_base.rstrip("/"))
        self.scheme = parsed.scheme or "https"
        self.host = parsed.hostname or "api.github.com"
        self.port = parsed.port or (443 if self.scheme == "https" else 80)
        self.base_path = parsed.path.rstrip("/")
        self.api_base = api_base.rstrip("/")
        self.timeout = timeout
        self.headers = {
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": user_agent,
            "Connection": "keep-alive",
        }
        # Fall back to urllib if a proxy applies to this host.
        proxies = urllib.request.getproxies()
        proxy_url = proxies.get(self.scheme) or proxies.get("all")
        self.use_urllib = bool(proxy_url) and not urllib.request.proxy_bypass(self.host)
        self._ssl_ctx = ssl.create_default_context() if self.scheme == "https" else None
        self._tls = threading.local()

    def _get_conn(self) -> http.client.HTTPConnection:
        conn: http.client.HTTPConnection | None = getattr(self._tls, "conn", None)
        if conn is None:
            if self.scheme == "https":
                conn = http.client.HTTPSConnection(
                    self.host, self.port, timeout=self.timeout, context=self._ssl_ctx
                )
            else:
                conn = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
            self._tls.conn = conn
        return conn

    def _reset_conn(self) -> None:
        conn: http.client.HTTPConnection | None = getattr(self._tls, "conn", None)
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass
            self._tls.conn = None

    def get_json(self, path: str) -> tuple[int, Any]:
        if self.use_urllib:
            req = urllib.request.Request(f"{self.api_base}{path}", headers=self.headers)
            try:
                with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                    raw = resp.read()
                    return resp.status, json.loads(raw.decode("utf-8")) if raw else None
            except urllib.error.HTTPError as exc:
                return exc.code, None
            except Exception:
                return 0, None

        full_path = f"{self.base_path}{path}"
        for attempt in range(2):
            try:
                conn = self._get_conn()
                conn.request("GET", full_path, headers=self.headers)
                resp = conn.getresponse()
                raw = resp.read()
                status = resp.status
                if status == 200:
                    return 200, json.loads(raw.decode("utf-8")) if raw else None
                return status, None
            except Exception:
                self._reset_conn()
                if attempt == 1:
                    return 0, None
        return 0, None


def _check_jobs_lockout(client: GitHubClient, repo: str, jobs: list[dict[str, Any]]) -> bool:
    for jid in _zero_step_failed_hosted_job_ids(jobs):
        code, anns = client.get_json(f"/repos/{repo}/check-runs/{jid}/annotations")
        if code == 200 and isinstance(anns, list):
            for ann in anns:
                text = f"{ann.get('message') or ''} {ann.get('title') or ''}"
                if LOCKOUT_RE.search(text):
                    return True
    return False


def cmd_check_lockout(args: argparse.Namespace, client: GitHubClient) -> int:
    code, data = client.get_json(
        f"/repos/{args.repo}/actions/runs?created=%3E%3D{args.month_start}&status=completed&per_page=10"
    )
    if code != 200 or not isinstance(data, dict):
        print("0")
        return 0
    checked = 0
    for run in data.get("workflow_runs") or []:
        if run.get("conclusion") != "failure":
            continue
        rid = run.get("id")
        if not rid:
            continue
        checked += 1
        jcode, jdata = client.get_json(f"/repos/{args.repo}/actions/runs/{rid}/jobs?per_page=100")
        if jcode == 200 and isinstance(jdata, dict):
            if _check_jobs_lockout(client, args.repo, jdata.get("jobs") or []):
                print("1")
                return 0
        if checked >= 3:
            break
    print("0")
    return 0


def _fetch_repo_completed_runs(
    client: GitHubClient, repo: str, month_start: str, max_pages: int = 5
) -> list[dict[str, Any]]:
    runs: list[dict[str, Any]] = []
    for page in range(1, max_pages + 1):
        code, data = client.get_json(
            f"/repos/{repo}/actions/runs?created=%3E%3D{month_start}&per_page=100&page={page}"
        )
        if code != 200 or not isinstance(data, dict):
            break
        batch = data.get("workflow_runs") or []
        if not batch:
            break
        for r in batch:
            if r.get("status") == "completed" and r.get("id") is not None:
                conclusion = r.get("conclusion") or ""
                # Skipped runs never execute hosted jobs (0 billed minutes, 0 lockout annotations).
                if conclusion == "skipped":
                    continue
                runs.append(
                    {
                        "repo": repo,
                        "id": r["id"],
                        "conclusion": conclusion,
                        "updated_at": r.get("updated_at") or r.get("created_at") or "",
                    }
                )
        if len(batch) < 100:
            break
    return runs


def _audit_runs_parallel(
    client: GitHubClient,
    runs: list[dict[str, Any]],
    limit_min: int,
    check_lockout: bool,
    max_workers: int,
    allow_short_circuit: bool = True,
) -> tuple[int, bool]:
    if not runs:
        return 0, False

    stop_ev = threading.Event()
    lockout_found = False
    audited_jobs_cache: dict[tuple[str, int], int] = {}
    cache_lock = threading.Lock()

    # Phase A: Check newest failed runs FIRST across all repos for instant lockout detection.
    if check_lockout:
        per_repo_fail: dict[str, int] = {}
        fail_candidates: list[dict[str, Any]] = []
        for r in sorted(runs, key=lambda x: x["updated_at"], reverse=True):
            if r["conclusion"] != "failure":
                continue
            cnt = per_repo_fail.get(r["repo"], 0)
            if cnt >= 5:
                continue
            per_repo_fail[r["repo"]] = cnt + 1
            fail_candidates.append(r)

        def inspect_fail(run: dict[str, Any]) -> tuple[int, bool]:
            if allow_short_circuit and stop_ev.is_set():
                return 0, False
            repo, rid = run["repo"], run["id"]
            jcode, jdata = client.get_json(f"/repos/{repo}/actions/runs/{rid}/jobs?per_page=100")
            if jcode != 200 or not isinstance(jdata, dict):
                return 0, False
            jobs = jdata.get("jobs") or []
            mins = _compute_jobs_minutes(jobs)
            with cache_lock:
                audited_jobs_cache[(repo, rid)] = mins
            if _check_jobs_lockout(client, repo, jobs):
                if allow_short_circuit:
                    stop_ev.set()
                return mins, True
            return mins, False

        if fail_candidates:
            with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as ex:
                for _, is_lock in ex.map(inspect_fail, fail_candidates):
                    if is_lock:
                        lockout_found = True

        if lockout_found and allow_short_circuit:
            return sum(audited_jobs_cache.values()), True

    # Phase B: Audit remaining runs' job durations in parallel, short-circuiting at limit_min.
    total_min = sum(audited_jobs_cache.values())
    if allow_short_circuit and limit_min > 0 and total_min >= limit_min:
        return total_min, lockout_found

    remaining = [r for r in runs if (r["repo"], r["id"]) not in audited_jobs_cache]
    total_lock = threading.Lock()

    def audit_one(run: dict[str, Any]) -> int:
        nonlocal total_min
        if allow_short_circuit and stop_ev.is_set():
            return 0
        repo, rid = run["repo"], run["id"]
        jcode, jdata = client.get_json(f"/repos/{repo}/actions/runs/{rid}/jobs?per_page=100")
        if jcode != 200 or not isinstance(jdata, dict):
            return 0
        mins = _compute_jobs_minutes(jdata.get("jobs") or [])
        if mins > 0:
            with total_lock:
                total_min += mins
                if allow_short_circuit and limit_min > 0 and total_min >= limit_min:
                    stop_ev.set()
        return mins

    if remaining:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as ex:
            # Submit in waves so short-circuit stops pending submissions promptly.
            futs = [ex.submit(audit_one, r) for r in remaining]
            for fut in concurrent.futures.as_completed(futs):
                try:
                    fut.result()
                except Exception:
                    pass
                if allow_short_circuit and stop_ev.is_set():
                    for pending in futs:
                        pending.cancel()
                    break

    return total_min, lockout_found


def cmd_single_repo(args: argparse.Namespace, client: GitHubClient) -> int:
    runs = _fetch_repo_completed_runs(client, args.repo, args.month_start)
    total_min, lockout = _audit_runs_parallel(
        client,
        runs,
        limit_min=args.limit_min,
        check_lockout=True,
        max_workers=args.workers,
        allow_short_circuit=not args.no_short_circuit,
    )
    print(f"{total_min} {1 if lockout else 0}")
    return 0


def cmd_cross_repo(args: argparse.Namespace, client: GitHubClient) -> int:
    # Phase 0: Fast path on current repo's latest failed runs (~0.3s if current repo already locked out).
    if args.repo and not args.no_short_circuit:
        code, data = client.get_json(
            f"/repos/{args.repo}/actions/runs?created=%3E%3D{args.month_start}&status=completed&per_page=10"
        )
        if code == 200 and isinstance(data, dict):
            checked = 0
            for run in data.get("workflow_runs") or []:
                if run.get("conclusion") != "failure":
                    continue
                rid = run.get("id")
                if not rid:
                    continue
                checked += 1
                jcode, jdata = client.get_json(f"/repos/{args.repo}/actions/runs/{rid}/jobs?per_page=100")
                if jcode == 200 and isinstance(jdata, dict):
                    if _check_jobs_lockout(client, args.repo, jdata.get("jobs") or []):
                        print(f"{args.limit_min} 1 1")
                        return 0
                if checked >= 3:
                    break

    # Phase 1: Discover all non-archived private repos owned by `owner`.
    repos: list[str] = []
    seen_lc: set[str] = set()
    fetched_ok = False
    owner_lc = (args.owner or "").lower()

    for page in range(1, 6):
        code, data = client.get_json(
            f"/user/repos?visibility=private&affiliation=owner&sort=pushed&direction=desc&per_page=100&page={page}"
        )
        if code != 200 or not isinstance(data, list):
            break
        fetched_ok = True
        for item in data:
            if not isinstance(item, dict):
                continue
            if item.get("archived", False):
                continue
            if not item.get("private", True):
                continue
            item_owner = ((item.get("owner") or {}).get("login") or "").lower()
            if owner_lc and item_owner and item_owner != owner_lc:
                continue
            fn = item.get("full_name") or ""
            if fn and fn.lower() not in seen_lc:
                seen_lc.add(fn.lower())
                repos.append(fn)
        if len(data) < 100:
            break

    if not fetched_ok or not repos:
        return 1

    if args.repo and args.repo.lower() not in seen_lc:
        seen_lc.add(args.repo.lower())
        repos.insert(0, args.repo)

    # Fetch this month's completed runs across all private repos in parallel.
    all_runs: list[dict[str, Any]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as ex:
        for repo_runs in ex.map(
            lambda r: _fetch_repo_completed_runs(client, r, args.month_start), repos
        ):
            all_runs.extend(repo_runs)

    total_min, lockout = _audit_runs_parallel(
        client,
        all_runs,
        limit_min=args.limit_min,
        check_lockout=True,
        max_workers=args.workers,
        allow_short_circuit=not args.no_short_circuit,
    )
    print(f"{total_min} {1 if lockout else 0} {len(repos)}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="GitHub Actions monthly quota & lockout auditor")
    sub = ap.add_subparsers(dest="cmd", required=True)

    for name in ("check-lockout", "single-repo", "cross-repo"):
        p = sub.add_parser(name)
        p.add_argument("--api-base", default=os.environ.get("GITHUB_API_URL", "https://api.github.com"))
        p.add_argument("--user-agent", default=os.environ.get("CI_ROUTER_USER_AGENT", "CI-Router/1.0"))
        p.add_argument("--month-start", required=True)
        p.add_argument("--repo", default="")
        p.add_argument("--owner", default="")
        p.add_argument("--limit-min", type=int, default=2000)
        p.add_argument("--workers", type=int, default=16)
        p.add_argument("--no-short-circuit", action="store_true")

    args = ap.parse_args()
    token = os.environ.get("GH_AUDIT_TOKEN", "")
    if not token:
        return 1

    client = GitHubClient(args.api_base, token, args.user_agent)
    if args.cmd == "check-lockout":
        return cmd_check_lockout(args, client)
    if args.cmd == "single-repo":
        return cmd_single_repo(args, client)
    if args.cmd == "cross-repo":
        return cmd_cross_repo(args, client)
    return 2


if __name__ == "__main__":
    sys.exit(main())
