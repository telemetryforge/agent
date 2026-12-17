#!/usr/bin/env python3
"""Track chosen upstream Fluent Bit release series for each branch.

Subcommands:
  check   Report the release each branch should move to, and newer series.
  merge   Merge an upstream release into a branch as a new commit object.
  verify  Check that the newest sync in a history is complete.
"""

import argparse
import http.client
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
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
    return read_baseline_at(repo, f"{remote}/{branch}")


def read_baseline_at(repo, ref):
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


def check_branch(branch, series_text, baseline_text, releases, api, version_arg, newer=True):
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

    later = sorted({v[:2] for v in releases if v[:2] > series}) if newer else []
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


# ---------------------------------------------------------------------------
# merge
#
# Paths inside the merge are bytes relative to source/, so that any file name
# survives unchanged. They are decoded with surrogateescape only for merge.json.

# Variables that would point git at another repository than the one we name
LOCAL_GIT_ENV = (
    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_CONFIG", "GIT_DIR",
    "GIT_GRAFT_FILE", "GIT_IMPLICIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_NAMESPACE",
    "GIT_NO_REPLACE_OBJECTS", "GIT_OBJECT_DIRECTORY", "GIT_PREFIX", "GIT_QUARANTINE_PATH",
    "GIT_REPLACE_REF_BASE", "GIT_SHALLOW_FILE", "GIT_WORK_TREE",
)
# Fixed identity and date for the throwaway commits that wrap the three trees
WRAP_IDENT = {
    "GIT_AUTHOR_NAME": "upstream-sync", "GIT_AUTHOR_EMAIL": "upstream-sync@localhost",
    "GIT_AUTHOR_DATE": "1000000000 +0000",
    "GIT_COMMITTER_NAME": "upstream-sync", "GIT_COMMITTER_EMAIL": "upstream-sync@localhost",
    "GIT_COMMITTER_DATE": "1000000000 +0000",
}
VERSION_LINE_RE = re.compile(rb"set\(\s*FLB_VERSION_(MAJOR|MINOR|PATCH)\s+[0-9]+\s*\)")
CMAKELISTS = b"CMakeLists.txt"
OSS_VERSION = b"oss_version.txt"
TODO_FILE = b"upstream-sync-todo.txt"
TRACKING_FILE = b"upstream-tracking.json"
UPSTREAM_REFS = "refs/sync/upstream/"


def git_call(prefix, args, env=None, input=None, ok=(0,)):
    """Run git, returning the CompletedProcess with bytes output. Other exit codes raise SyncError."""
    try:
        proc = subprocess.run(["git", *prefix, *args], input=input, capture_output=True, env=env)
    except OSError as exc:
        raise SyncError(f"cannot run git: {exc}")
    if proc.returncode not in ok:
        message = proc.stderr.decode("utf-8", "replace").strip()
        raise SyncError(f"git {' '.join(args)} failed: {message}")
    return proc


def caller_git(repo, args, input=None, ok=(0,)):
    return git_call(["-C", repo], args, input=input, ok=ok).stdout


class TempRepo:
    """A temporary bare repository that reads the caller's objects through alternates.

    Fetches, wrapper commits and merge results stay here; only the objects of the
    final tree are copied to the caller.
    """

    def __init__(self, repo):
        self.repo = repo
        self.dir = tempfile.mkdtemp(prefix="upstream-sync-")
        try:
            self.git_dir = os.path.join(self.dir, "repo.git")
            self.env = {k: v for k, v in os.environ.items() if k not in LOCAL_GIT_ENV}
            self.env.update(WRAP_IDENT)
            fmt = caller_git(repo, ["rev-parse", "--show-object-format"]).decode().strip()
            objects = caller_git(
                repo, ["rev-parse", "--path-format=absolute", "--git-path", "objects"]
            ).decode().strip()
            git_call([], ["init", "-q", "--bare", f"--object-format={fmt}", self.git_dir], env=self.env)
            for key, value in (("core.hooksPath", os.devnull), ("gc.auto", "0"),
                               ("maintenance.auto", "false")):
                self.git(["config", key, value])
            with open(os.path.join(self.git_dir, "objects", "info", "alternates"), "w") as f:
                f.write(objects + "\n")
        except BaseException:
            shutil.rmtree(self.dir, ignore_errors=True)
            raise

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        shutil.rmtree(self.dir, ignore_errors=True)

    def git(self, args, input=None, index=None, ok=(0,)):
        env = self.env
        if index:
            env = dict(env, GIT_INDEX_FILE=index)
        return git_call([f"--git-dir={self.git_dir}"], args, env=env, input=input, ok=ok).stdout

    def oid(self, rev):
        return self.git(["rev-parse", "--verify", "--end-of-options", rev]).decode().strip()

    def blob(self, oid):
        return self.git(["cat-file", "blob", oid.decode() if isinstance(oid, bytes) else oid])

    def hash_blob(self, data):
        return self.git(["hash-object", "-w", "--stdin"], input=data).strip()

    def ls_tree(self, tree, recursive=True):
        """Map each path to (mode, oid), both bytes."""
        entries = {}
        args = ["ls-tree", "-z"] + (["-r"] if recursive else []) + [tree]
        for record in self.git(args).split(b"\0"):
            if record:
                meta, path = record.split(b"\t", 1)
                mode, _, oid = meta.split(b" ")
                entries[path] = (mode, oid)
        return entries

    def root_entry(self, commit, name):
        """Return (mode, type, oid) of a top-level entry of commit, or None if it has none."""
        out = self.git(["ls-tree", "-z", "--end-of-options", f"{commit}^{{tree}}"])
        for record in out.split(b"\0"):
            if record:
                meta, path = record.split(b"\t", 1)
                if path == name:
                    return tuple(meta.split(b" "))
        return None

    def renames(self, old_tree, new_tree):
        """Map each renamed path of old_tree to its name in new_tree."""
        out = self.git(["diff-tree", "-r", "-M", "-l0", "--diff-filter=R", "--name-status",
                        "-z", old_tree, new_tree])
        fields = out.split(b"\0")
        return {fields[i + 1]: fields[i + 2] for i in range(0, len(fields) - 2, 3)}

    def write_tree(self, entries):
        """Write a tree from a path -> (mode, oid) map using a temporary index."""
        index = os.path.join(self.dir, "index")
        data = b"".join(mode + b" " + oid + b"\t" + path + b"\0" for path, (mode, oid) in entries.items())
        try:
            self.git(["update-index", "-z", "--index-info"], input=data, index=index)
            return self.git(["write-tree"], index=index).decode().strip()
        finally:
            if os.path.exists(index):
                os.remove(index)

    def commit(self, tree, message, parents=()):
        args = ["commit-tree", tree]
        for parent in parents:
            args += ["-p", parent]
        return self.git(args + ["-m", message]).decode().strip()


def fetch_tags(tmp, upstream, tags):
    """Fetch the commits of upstream tags into the temporary repository only."""
    refspecs = [f"+refs/tags/{tag}:{UPSTREAM_REFS}{tag}" for tag in tags]
    tmp.git(["fetch", "--quiet", "--depth=1", "--no-tags", "--no-write-fetch-head",
             "--no-recurse-submodules", upstream, *refspecs])


def ancestors(path):
    parts = path.split(b"/")[:-1]
    return [b"/".join(parts[:i]) for i in range(1, len(parts) + 1)]


def directories(paths):
    return {d for p in paths for d in ancestors(p)}


def is_file(mode):
    return mode.startswith(b"100")


def copy_version_lines(tmp, ours, sides):
    """Put our set(FLB_VERSION_...) lines into the CMakeLists.txt of each side."""
    entry = ours.get(CMAKELISTS)
    if not entry or not is_file(entry[0]):
        return
    lines = {m.group(1): m.group(0) for m in VERSION_LINE_RE.finditer(tmp.blob(entry[1]))}
    if not lines:
        return
    for side in sides:
        entry = side.get(CMAKELISTS)
        if not entry or not is_file(entry[0]):
            continue
        data = tmp.blob(entry[1])
        new = VERSION_LINE_RE.sub(lambda m: lines.get(m.group(1), m.group(0)), data)
        if new != data:
            side[CMAKELISTS] = (entry[0], tmp.hash_blob(new))


def parse_merge_tree(out):
    """Split `merge-tree --write-tree -z` output into tree, conflicted paths and messages."""
    fields = out.split(b"\0")
    tree = fields[0].decode()
    conflicted = []
    i = 1
    while i < len(fields) and fields[i]:
        path = fields[i].split(b"\t", 1)[1]
        if path not in conflicted:
            conflicted.append(path)
        i += 1
    i += 1
    messages = []
    while i < len(fields) and fields[i]:
        count = int(fields[i])
        paths = fields[i + 1:i + 1 + count]
        kind = fields[i + 1 + count].decode("utf-8", "replace")
        messages.append((paths, kind))
        i += count + 3
    return tree, conflicted, messages


def has_markers(tmp, entry):
    if not entry or not is_file(entry[0]):
        return False
    data = tmp.blob(entry[1])
    return re.search(rb"(?m)^<<<<<<< ", data) is not None and re.search(rb"(?m)^>>>>>>> ", data) is not None


def merge_source(tmp, parent, label, from_tag, to_tag):
    """Merge upstream from_tag..to_tag into the source/ tree of parent.

    Both tags must have been fetched with fetch_tags. Returns a dict with the merged
    source tree ('tree', oss_version.txt already set to to_tag) and the lists
    'conflicts' ({path, kind, markers}), 'kept_deleted' and 'kept_type', with
    paths as bytes relative to source/. Writes objects to the temporary repository only.
    """
    base_tree = tmp.oid(f"{UPSTREAM_REFS}{from_tag}^{{tree}}")
    their_tree = tmp.oid(f"{UPSTREAM_REFS}{to_tag}^{{tree}}")
    entry = tmp.root_entry(parent, b"source")
    if entry is None or entry[1] != b"tree":
        raise SyncError(f"{parent} has no source/ directory")
    our_tree = entry[2].decode()
    base, theirs, ours = tmp.ls_tree(base_tree), tmp.ls_tree(their_tree), tmp.ls_tree(our_tree)
    our_renames = tmp.renames(base_tree, our_tree)
    their_renames = tmp.renames(base_tree, their_tree)

    # Files we deleted (not renamed) stay deleted, and so does upstream's version of them
    gone = {p for p in base if p not in ours and p not in our_renames}
    base_dirs, our_dirs = directories(base), directories(ours)
    drop = set(gone)
    rename_sources = {new: old for old, new in their_renames.items()}
    restore = []
    for path in theirs:
        if path not in base and any(d in base_dirs and d not in our_dirs for d in ancestors(path)):
            drop.add(path)
            old = rename_sources.get(path)
            if old is not None and old not in gone:
                restore.append(old)
    drop.update(new for old, new in their_renames.items() if old in gone)
    kept_deleted = sorted(p for p in drop if p in theirs and theirs[p] != base.get(p))
    for path in drop:
        base.pop(path, None)
        theirs.pop(path, None)
    # Upstream moved a file we still have into a directory we deleted: give the target
    # the base version back, so that ours stays where it is, and ask for a decision
    moved_into_deleted = []
    for old in restore:
        theirs[old] = base[old]
        moved_into_deleted.append(our_renames.get(old, old))

    # Where the file type differs, such as our symlink against upstream's file, keep ours
    kept_type = []
    for path, entry in ours.items():
        if path in theirs and entry[0][:3] != theirs[path][0][:3]:
            base[path] = theirs[path] = entry
            kept_type.append(path)
    kept_type.sort()

    copy_version_lines(tmp, ours, (base, theirs))

    base_commit = tmp.commit(tmp.write_tree(base), "base " + from_tag)
    their_commit = tmp.commit(tmp.write_tree(theirs), to_tag, [base_commit])
    our_commit = tmp.commit(our_tree, label, [base_commit])
    # Refs named after the branch and the release become the conflict marker labels
    tmp.git(["update-ref", f"refs/heads/{label}", our_commit])
    tmp.git(["update-ref", f"refs/heads/{to_tag}", their_commit])
    out = tmp.git(["-c", "merge.renameLimit=0", "-c", "merge.directoryRenames=false",
                   "-c", "merge.conflictStyle=merge",
                   "merge-tree", "--write-tree", "-z", label, to_tag],
                  ok=(0, 1))
    tree, conflicted, messages = parse_merge_tree(out)
    result = tmp.ls_tree(tree)

    kinds = {}
    for paths, kind in messages:
        if kind.startswith("CONFLICT (") and kind.endswith(")"):
            for path in paths:
                kinds.setdefault(path, []).append(kind[len("CONFLICT ("):-1])

    def use_ours(path):
        if path in ours:
            for d in ancestors(path):
                result.pop(d, None)
            prefix = path + b"/"
            for other in [p for p in result if p.startswith(prefix)]:
                del result[other]
            result[path] = ours[path]
        else:
            result.pop(path, None)

    # A path in neither side, such as file~branch, means git moved something aside:
    # drop it and use our files for the paths of that conflict
    odd = {p for p in result if p not in ours and p not in theirs}
    partners = {p: [] for p in odd}
    for paths, kind in messages:
        for path in paths:
            if path in odd:
                partners[path].extend(q for q in paths if q not in odd and q not in partners[path])
    for path in odd:
        result.pop(path, None)
    moved = {q for qs in partners.values() for q in qs}
    for path in moved:
        use_ours(path)

    reported = []
    for path in conflicted:
        for name in (partners[path] or [path]) if path in odd else [path]:
            if name not in reported:
                reported.append(name)

    conflicts = []
    for path in reported:
        path_kinds = kinds.get(path, [])
        others = [k for k in path_kinds if k != "contents"]
        kind = others[0] if others else (path_kinds[0] if path_kinds else "unknown")
        # Only a content merge of text writes markers; our own file may contain look-alikes
        markers = (path not in moved and "contents" in path_kinds and "binary" not in path_kinds
                   and has_markers(tmp, result.get(path)))
        if not markers:
            use_ours(path)
        conflicts.append({"path": path, "kind": kind, "markers": markers})
    for path in moved_into_deleted:
        if path not in reported:
            use_ours(path)
            conflicts.append({"path": path, "kind": "moved into deleted directory", "markers": False})

    mode = ours[OSS_VERSION][0] if OSS_VERSION in ours else b"100644"
    result[OSS_VERSION] = (mode, tmp.hash_blob(to_tag.encode() + b"\n"))
    return {
        "tree": tmp.write_tree(result),
        "conflicts": conflicts,
        "kept_deleted": kept_deleted,
        "kept_type": kept_type,
    }


def todo_lines(conflicts):
    return [b"conflict: source/" + c["path"] + b" (" + c["kind"].encode() + b")" for c in conflicts]


def update_tracking(data, branch, series):
    """Return the tracking file with the series of branch changed, keeping its layout."""
    try:
        tracking = json.loads(data)
        tracking["branches"][branch]["series"]
    except (ValueError, TypeError, KeyError) as exc:
        raise SyncError(f"cannot update the series of {branch} in upstream-tracking.json: {exc}")
    tracking["branches"][branch]["series"] = series
    pattern = re.compile(
        rb'("' + re.escape(json.dumps(branch).encode()[1:-1]) + rb'"\s*:\s*\{[^{}]*?"series"\s*:\s*")[0-9.]*(")'
    )
    new, count = pattern.subn(lambda m: m.group(1) + series.encode() + m.group(2), data)
    if count == 1 and json.loads(new) == tracking:
        return new
    return (json.dumps(tracking, indent=2) + "\n").encode()


def build_sync_tree(tmp, parent, source_tree, todo, tracking=None):
    """Return the root tree of parent with source/ replaced, the todo file and tracking file set."""
    entries = {}
    for record in tmp.git(["ls-tree", "-z", f"{parent}^{{tree}}"]).split(b"\0"):
        if record:
            meta, name = record.split(b"\t", 1)
            entries[name] = meta
    entries[b"source"] = b"040000 tree " + source_tree.encode()
    if todo:
        entries[TODO_FILE] = b"100644 blob " + tmp.hash_blob(b"".join(line + b"\n" for line in todo))
    if tracking is not None:
        entries[TRACKING_FILE] = b"100644 blob " + tmp.hash_blob(tracking)
    data = b"".join(meta + b"\t" + name + b"\0" for name, meta in entries.items())
    return tmp.git(["mktree", "-z"], input=data).decode().strip()


def create_sync_commit(tmp, tree, parent, from_tag, to_tag):
    """Copy the objects of tree to the caller and commit it there on top of parent."""
    pack = tmp.git(["pack-objects", "--revs", "--local", "--stdout", "-q"],
                   input=f"{tree}\n^{parent}\n".encode())
    caller_git(tmp.repo, ["index-pack", "--stdin"], input=pack)
    ident = caller_git(tmp.repo, ["var", "GIT_COMMITTER_IDENT"]).strip().rsplit(b" ", 2)[0]
    message = (
        f"feat: update to upstream {to_tag}\n\n"
        f"Upstream-From: {from_tag}\nUpstream-To: {to_tag}\n"
    ).encode() + b"Signed-off-by: " + ident + b"\n"
    args = ["commit-tree", tree, "-p", parent]
    sign = caller_git(tmp.repo, ["config", "--type=bool", "--get", "commit.gpgsign"], ok=(0, 1))
    if sign.strip() == b"true":
        args.append("-S")
    return caller_git(tmp.repo, args, input=message).decode().strip()


def path_text(path):
    return "source/" + path.decode("utf-8", "surrogateescape")


def cmd_merge(args):
    tracking = load_tracking(args.repo)
    if args.branch not in tracking:
        raise SyncError(f"branch {args.branch} is not in upstream-tracking.json")
    ref = f"{args.remote}/{args.branch}"
    proc = git_call(["-C", args.repo], ["rev-parse", "--verify", "--quiet", "--end-of-options",
                                        f"{ref}^{{commit}}"], ok=(0, 1))
    if proc.returncode != 0:
        raise SyncError(f"cannot find {ref}; fetch it first")
    parent = proc.stdout.decode().strip()
    baseline = read_baseline_at(args.repo, parent)
    series = tracking[args.branch]["series"]
    releases = list_upstream_releases(args.upstream)
    api = os.environ.get("UPSTREAM_API", DEFAULT_API)
    result = check_branch(args.branch, series, baseline, releases, api, args.version, newer=False)
    if result["series_change"] and not args.series_change:
        raise SyncError(
            f"{args.version} is outside series {series} of {args.branch}; "
            "pass --series-change to move the branch to its series"
        )
    if args.series_change and not result["series_change"]:
        raise SyncError(f"--series-change given, but {args.version} is in series {series} of {args.branch}")

    with TempRepo(args.repo) as tmp:
        fetch_tags(tmp, args.upstream, [baseline, args.version])
        merged = merge_source(tmp, parent, args.branch, baseline, args.version)
        tracking_data = None
        if args.series_change:
            new_series = "%d.%d" % parse_version(args.version)[:2]
            entry = tmp.root_entry(parent, TRACKING_FILE)
            if entry is not None:
                if entry[1] != b"blob":
                    raise SyncError(f"upstream-tracking.json in {ref} is not a file")
                tracking_data = update_tracking(tmp.blob(entry[2]), args.branch, new_series)
            else:
                # The branch predates the tracking file: add the one the series was checked against
                tracking_data = update_tracking(
                    json.dumps({"branches": tracking}, indent=2).encode() + b"\n", args.branch, new_series
                )
        tree = build_sync_tree(tmp, parent, merged["tree"], todo_lines(merged["conflicts"]), tracking_data)
        commit = create_sync_commit(tmp, tree, parent, baseline, args.version)

    report = {
        "commit": commit,
        "parent": parent,
        "from": baseline,
        "to": args.version,
        "conflicts": [dict(c, path=path_text(c["path"])) for c in merged["conflicts"]],
        "kept_deleted": [path_text(p) for p in merged["kept_deleted"]],
        "kept_type": [path_text(p) for p in merged["kept_type"]],
    }
    try:
        os.makedirs(args.output, exist_ok=True)
        with open(os.path.join(args.output, "merge.json"), "wb") as f:
            # Undecodable path bytes appear as \udcXX escapes instead of invalid UTF-8
            f.write(json.dumps(report, indent=2, ensure_ascii=False).encode("utf-8", "backslashreplace"))
            f.write(b"\n")
    except OSError as exc:
        raise SyncError(f"cannot write {args.output}/merge.json: {exc}")
    print(commit)


# ---------------------------------------------------------------------------
# verify

MARKER_RE = re.compile(rb"(?m)^(<<<<<<<|>>>>>>>)( |$)")


def find_sync_commit(repo, head):
    """Return (commit, from_tag or None, to_tag) of the newest sync commit in the first-parent history of head."""
    out = caller_git(repo, [
        "log", "--no-show-signature", "--first-parent", "-z", "--grep=^Upstream-To:",
        "--format=%H%x1f%s%x1f%(trailers:key=Upstream-To,valueonly,separator=%x1e)"
        "%x1f%(trailers:key=Upstream-From,valueonly,separator=%x1e)",
        "--end-of-options", head,
    ])
    for record in out.decode("utf-8", "replace").split("\0"):
        fields = record.strip("\n").split("\x1f")
        if len(fields) != 4:
            continue
        commit, subject, to_tag, from_tag = (f.strip() for f in fields)
        if parse_version(to_tag) and subject == f"feat: update to upstream {to_tag}":
            return commit, (from_tag or None), to_tag
    return None


def sync_parent(repo, commit):
    """Return the first parent of the sync commit, which must be present in the repository."""
    raw = caller_git(repo, ["cat-file", "commit", commit])
    parents = [line[len(b"parent "):].decode() for line in raw.split(b"\n\n", 1)[0].split(b"\n")
               if line.startswith(b"parent ")]
    if not parents:
        raise SyncError(f"sync commit {commit} has no parent")
    proc = git_call(["-C", repo], ["cat-file", "-e", f"{parents[0]}^{{commit}}"], ok=(0, 1, 128))
    if proc.returncode != 0:
        raise SyncError(
            f"the parent {parents[0]} of sync commit {commit} is missing; "
            "fetch the full history (git fetch --unshallow) and run verify again"
        )
    return parents[0]


def base_tips(tmp, sync, head):
    """Return the commits merged into the sync branch after the sync that do not contain it.

    These are tips of the base branch (or of other branches) whose changes must not be
    compared with the repeated merge.
    """
    descendants = set()
    rows = []
    out = tmp.git(["rev-list", "--ancestry-path", "--parents", f"{sync}..{head}"]).decode()
    for line in out.splitlines():
        commit, *parents = line.split()
        descendants.add(commit)
        rows.append(parents)
    tips = []
    for parents in rows:
        for parent in parents:
            if parent != sync and parent not in descendants and parent not in tips:
                tips.append(parent)
    return tips


def base_changed_paths(tmp, parent, tips):
    """Paths under source/ (relative to it) that the merged tips changed since parent."""
    changed = set()
    for tip in tips:
        proc = tmp.git(["merge-base", parent, tip], ok=(0, 1))
        start = proc.decode().strip()
        if start:
            out = tmp.git(["diff-tree", "-r", "-z", "--no-renames", "--name-only",
                           start, tip, "--", "source"])
            paths = out.split(b"\0")
        else:
            out = tmp.git(["ls-tree", "-r", "-z", "--name-only", tip, "source"])
            paths = out.split(b"\0")
        changed.update(p[len(b"source/"):] for p in paths if p.startswith(b"source/"))
    return changed


def source_tree(tmp, commit):
    entry = tmp.root_entry(commit, b"source")
    if entry is None or entry[1] != b"tree":
        raise SyncError(f"{commit} has no source/ directory")
    return entry[2].decode()


def verify_trees(tmp, merged, base, theirs, ours, head, head_root, to_tag, excused):
    """Compare the head with the repeated merge. Returns (errors, warnings) as message lists."""
    errors, warnings = [], []
    result = tmp.ls_tree(merged["tree"])
    conflicted = {c["path"] for c in merged["conflicts"]}

    if head_root.get(TODO_FILE) is not None:
        errors.append(f"{TODO_FILE.decode()} still exists; resolve its items and delete it")

    for conflict in merged["conflicts"]:
        entry = head.get(conflict["path"])
        if conflict["markers"] and entry and is_file(entry[0]) and MARKER_RE.search(tmp.blob(entry[1])):
            errors.append(f"{path_text(conflict['path'])} still contains conflict markers")

    entry = head.get(OSS_VERSION)
    version = tmp.blob(entry[1]).strip() if entry and is_file(entry[0]) else None
    if version != to_tag.encode():
        errors.append(f"{path_text(OSS_VERSION)} does not name {to_tag}")

    def unmodified(path):
        return path in base and path in ours and ours[path][1] == base[path][1]

    for path in sorted(p for p in result if p not in conflicted and p != OSS_VERSION):
        old, new, now = ours.get(path), result[path], head.get(path)
        if old == new:
            continue
        # The base branch cannot bring back the old upstream content, so this is never excused
        if unmodified(path) and new[1] != base[path][1] and now and now[1] == base[path][1]:
            errors.append(f"{path_text(path)} still has its {merged['from']} content; "
                          f"upstream changed it in {to_tag}")
        elif path in excused:
            continue
        elif path not in base and path in theirs and old is None and now is None:
            errors.append(f"{path_text(path)} is a new upstream file in {to_tag} but is missing")
        elif now != new:
            state = "is missing" if now is None else "differs from the merge result"
            warnings.append(f"{path_text(path)} merged cleanly but {state}; "
                            "a later commit may have dropped a change")

    for path in sorted(p for p in base if unmodified(p) and p not in theirs and p not in result):
        if path in head:
            message = f"{path_text(path)} was deleted upstream in {to_tag} but is still present"
            (warnings if path in excused else errors).append(message)

    for conflict in merged["conflicts"]:
        path = conflict["path"]
        if path in excused or path not in ours or path not in head:
            continue
        if head[path] == ours[path]:
            warnings.append(f"{path_text(path)} conflicted and is identical to our version before "
                            "the sync; the upstream change may have been dropped")
    return errors, warnings


def cmd_verify(args):
    proc = git_call(["-C", args.repo], ["rev-parse", "--verify", "--quiet", "--end-of-options",
                                        f"{args.head}^{{commit}}"], ok=(0, 1))
    if proc.returncode != 0:
        raise SyncError(f"cannot find {args.head}")
    head = proc.stdout.decode().strip()
    found = find_sync_commit(args.repo, head)
    if found is None:
        message = f"no sync commit (feat: update to upstream V, with an Upstream-To trailer) in the history of {args.head}"
        shallow = caller_git(args.repo, ["rev-parse", "--is-shallow-repository"]).strip()
        if shallow == b"true":
            message += "; the clone is shallow, fetch the full history (git fetch --unshallow)"
        raise SyncError(message)
    sync, from_tag, to_tag = found
    parent = sync_parent(args.repo, sync)
    if from_tag is None:
        from_tag = read_baseline_at(args.repo, parent)
    if parse_version(from_tag) is None:
        raise SyncError(f"sync commit {sync}: Upstream-From '{from_tag}' is not a vX.Y.Z release")

    with TempRepo(args.repo) as tmp:
        fetch_tags(tmp, args.upstream, [from_tag, to_tag])
        merged = merge_source(tmp, parent, "ours", from_tag, to_tag)
        merged["from"] = from_tag
        base = tmp.ls_tree(tmp.oid(f"{UPSTREAM_REFS}{from_tag}^{{tree}}"))
        theirs = tmp.ls_tree(tmp.oid(f"{UPSTREAM_REFS}{to_tag}^{{tree}}"))
        ours = tmp.ls_tree(source_tree(tmp, parent))
        head_source = tmp.root_entry(head, b"source")
        if head_source is None or head_source[1] != b"tree":
            raise SyncError(f"{args.head} has no source/ directory")
        head_files = tmp.ls_tree(head_source[2].decode())
        head_root = tmp.ls_tree(f"{head}^{{tree}}", recursive=False)
        excused = base_changed_paths(tmp, parent, base_tips(tmp, sync, head))
        errors, warnings = verify_trees(tmp, merged, base, theirs, ours, head_files, head_root,
                                        to_tag, excused)
    for message in errors:
        print(f"ERROR: {message}", file=sys.stderr)
    for message in warnings:
        print(f"WARNING: {message}", file=sys.stderr)
    return 1 if errors else 0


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

    merge = sub.add_parser(
        "merge",
        help="merge an upstream release into a branch; writes a commit object and merge.json, "
        "without changing refs, index or working tree",
    )
    common(merge)
    merge.add_argument("--branch", required=True, help="tracked branch, read as <remote>/<branch>")
    merge.add_argument("--version", required=True, help="upstream release to merge, vX.Y.Z")
    merge.add_argument("--series-change", action="store_true",
                       help="allow moving main to the later series of --version")
    merge.add_argument("--remote", default="origin")
    merge.add_argument("--output", required=True, help="directory for merge.json")
    merge.set_defaults(func=cmd_merge)

    verify = sub.add_parser(
        "verify",
        help="check that the newest sync in the history of --head is complete; "
        "prints ERROR: and WARNING: lines, exit status 1 on any error",
    )
    common(verify)
    verify.add_argument("--head", default="HEAD", help="commit to verify (default: HEAD)")
    verify.set_defaults(func=cmd_verify)
    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    try:
        return args.func(args) or 0
    except SyncError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
