#!/usr/bin/env python3
"""Track chosen upstream Fluent Bit release series for each branch.

Subcommands:
  check   Report the release each branch should move to, and newer series.
"""

import argparse
import http.client
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_UPSTREAM = "https://github.com/fluent/fluent-bit.git"
DEFAULT_API = "https://api.github.com/repos/fluent/fluent-bit"
TAG_RE = re.compile(r"^v([0-9]+)\.([0-9]+)\.([0-9]+)$")
SERIES_RE = re.compile(r"^([0-9]+)\.([0-9]+)$")


class SyncError(Exception):
    """A failure reported as 'ERROR: ...' with exit status 1."""


def parse_version(tag):
    """Return (major, minor, patch) for a vX.Y.Z tag, or None."""
    m = TAG_RE.match(tag)
    return tuple(int(x) for x in m.groups()) if m else None


def parse_series(series):
    m = SERIES_RE.match(series)
    if not m:
        raise SyncError(f"series '{series}' is not major.minor")
    return tuple(int(x) for x in m.groups())


def run_git(args, cwd=None):
    proc = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise SyncError(f"git {' '.join(args)} failed: {proc.stderr.strip()}")
    return proc.stdout


def load_tracking(repo):
    path = os.path.join(repo, "upstream-tracking.json")
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError) as exc:
        raise SyncError(f"cannot read {path}: {exc}")
    branches = data.get("branches") if isinstance(data, dict) else None
    if not isinstance(branches, dict):
        raise SyncError(f"{path} must be an object with a 'branches' object")
    for name, entry in branches.items():
        series = entry.get("series") if isinstance(entry, dict) else None
        if not isinstance(series, str) or not SERIES_RE.match(series):
            raise SyncError(f"{path}: branch {name} needs a 'series' of the form major.minor")
    return branches


def read_baseline(repo, remote, branch):
    ref = f"{remote}/{branch}"
    proc = subprocess.run(
        ["git", "show", f"{ref}:source/oss_version.txt"],
        cwd=repo, capture_output=True, text=True,
    )
    if proc.returncode != 0:
        raise SyncError(f"cannot read source/oss_version.txt at {ref}: {proc.stderr.strip()}")
    return proc.stdout.strip()


def list_upstream_releases(upstream):
    """Return the vX.Y.Z tags of the upstream repository as sorted version tuples."""
    out = run_git(["ls-remote", "--tags", upstream])
    versions = set()
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) != 2:
            continue
        ref = parts[1]
        if ref.endswith("^{}"):
            ref = ref[:-3]
        if not ref.startswith("refs/tags/"):
            continue
        version = parse_version(ref[len("refs/tags/"):])
        if version:
            versions.add(version)
    if not versions:
        raise SyncError(f"no release tags found at {upstream}")
    return sorted(versions)


def tag_name(version):
    return "v%d.%d.%d" % version


def is_published(tag, api):
    """True for a published, non-draft, non-prerelease release; False on 404."""
    url = f"{api.rstrip('/')}/releases/tags/{tag}"
    request = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json"})
    token = os.environ.get("GH_TOKEN")
    parsed = urllib.parse.urlparse(url)
    if token and parsed.scheme == "https" and parsed.hostname == "api.github.com":
        request.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(request, timeout=30) as resp:
            data = json.load(resp)
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return False
        raise SyncError(f"release lookup for {tag} failed: HTTP {exc.code}")
    except urllib.error.URLError as exc:
        if isinstance(exc.reason, FileNotFoundError):
            return False
        raise SyncError(f"release lookup for {tag} failed: {exc.reason}")
    except (OSError, ValueError, http.client.HTTPException) as exc:
        raise SyncError(f"release lookup for {tag} failed: {exc}")
    if not isinstance(data, dict):
        raise SyncError(f"release lookup for {tag} returned unexpected data")
    return not data.get("draft") and not data.get("prerelease")


def newest_published(versions, api):
    """Return the newest version of an ascending list that is published, or None."""
    for version in reversed(versions):
        if is_published(tag_name(version), api):
            return version
    return None


def check_branch(branch, series_text, baseline_text, releases, api, version_arg):
    series = parse_series(series_text)
    baseline = parse_version(baseline_text)
    if baseline is None:
        raise SyncError(f"{branch}: baseline '{baseline_text}' is not a vX.Y.Z release")
    if baseline[:2] != series:
        raise SyncError(
            f"{branch}: baseline {baseline_text} is not in the chosen series {series_text}"
        )

    # A 404 only means "not published" if the API works, so the baseline must resolve first
    if not is_published(baseline_text, api):
        raise SyncError(
            f"{branch}: baseline {baseline_text} is not a published release at {api}; "
            "check UPSTREAM_API and the baseline"
        )

    series_change = False
    if version_arg is not None:
        target = parse_version(version_arg)
        if target is None:
            raise SyncError(f"version '{version_arg}' is not a vX.Y.Z release")
        if target <= baseline:
            raise SyncError(f"{version_arg} is not newer than baseline {baseline_text} of {branch}")
        if target[:2] != series:
            if branch != "main":
                raise SyncError(
                    f"{version_arg} is outside series {series_text} chosen for {branch}; "
                    "only main may move to another series"
                )
            series_change = True
        if target not in releases:
            raise SyncError(f"{version_arg} is not an upstream release tag")
        if not is_published(version_arg, api):
            raise SyncError(f"{version_arg} is not a published stable release")
    else:
        candidates = [v for v in releases if v[:2] == series and v > baseline]
        target = newest_published(candidates, api)

    later = sorted({v[:2] for v in releases if v[:2] > series})
    newer_series = []
    for later_series in later:
        newest = newest_published([v for v in releases if v[:2] == later_series], api)
        if newest:
            newer_series.append(tag_name(newest))

    return {
        "branch": branch,
        "series": series_text,
        "baseline": baseline_text,
        "target": tag_name(target) if target else None,
        "newer_series": newer_series,
        "series_change": series_change,
    }


def cmd_check(args):
    tracking = load_tracking(args.repo)
    if args.branch:
        branches = [args.branch]
    elif args.version:
        branches = ["main"]
    else:
        branches = list(tracking)
    if args.version and not args.branch:
        args.branch = "main"
    for branch in branches:
        if branch not in tracking:
            raise SyncError(f"branch {branch} is not in upstream-tracking.json")
    releases = list_upstream_releases(args.upstream)
    api = os.environ.get("UPSTREAM_API", DEFAULT_API)
    results = []
    for branch in branches:
        baseline = read_baseline(args.repo, args.remote, branch)
        results.append(
            check_branch(branch, tracking[branch]["series"], baseline, releases, api, args.version)
        )
    print(json.dumps(results, indent=2))


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    def common(p):
        p.add_argument("--repo", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        p.add_argument("--upstream", default=os.environ.get("UPSTREAM_URL", DEFAULT_UPSTREAM))

    check = sub.add_parser("check", help="find the release each branch should move to")
    common(check)
    check.add_argument("--branch", help="check one branch (default: all tracked branches)")
    check.add_argument("--version", help="manual target version for one branch (main if --branch is absent)")
    check.add_argument("--remote", default="origin")
    check.set_defaults(func=cmd_check)
    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    try:
        args.func(args)
    except SyncError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
