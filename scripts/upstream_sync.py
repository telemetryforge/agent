#!/usr/bin/env python3
"""Track chosen upstream Fluent Bit release series for each branch.

Subcommands:
  check   Report the release each branch should move to, and newer series.
  merge   Merge an upstream release into a branch as a new commit object.
  verify  Check that the newest sync in a history is complete.
  areas   List the upstream changes of a sync by area, with their tests.
  diff    Write the upstream diff of the files that we also modified.
  candidates   List upstream fixes in later series to consider backporting to a branch.
  pr-body      Write the description of a sync pull request.
  issue-body   Write the issue about newer series and decide how to update it.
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
import unicodedata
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


# The answers of the release API in this run, by URL
_published = {}


def is_published(tag, api):
    """True for a published, non-draft, non-prerelease release; False on 404. Asked once per run."""
    url = f"{api.rstrip('/')}/releases/tags/{tag}"
    if url not in _published:
        _published[url] = lookup_release(tag, url)
    return _published[url]


def lookup_release(tag, url):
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
        if exc.code in (403, 429):
            raise SyncError(f"release lookup for {tag} failed: HTTP {exc.code}; the GitHub API rate limit "
                            "was probably hit. Set GH_TOKEN to a GitHub token to raise it")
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


# merge-tree --write-tree, which the merge needs, came with git 2.38
GIT_MIN = (2, 38)
# The branch that HEAD of a temporary repository names. No merge label uses it, so HEAD stays
# unborn and no tree's .gitattributes applies to the merge, whatever init.defaultBranch says.
UNUSED_BRANCH = "upstream-sync/unborn"
_git_checked = []


def require_git():
    """Fail clearly, once per run, when git is older than GIT_MIN."""
    if _git_checked:
        return
    out = git_call([], ["version"]).stdout.decode("utf-8", "replace").strip()
    m = re.match(r"git version ([0-9]+)\.([0-9]+)", out)
    if not m or tuple(int(x) for x in m.groups()) < GIT_MIN:
        raise SyncError("git %d.%d or later is required for merge-tree --write-tree; this is %s"
                        % (GIT_MIN + (out or "an unknown git",)))
    _git_checked.append(True)


class TempRepo:
    """A temporary bare repository that reads the caller's objects through alternates.

    Fetches, wrapper commits and merge results stay here; only the objects of the
    final tree are copied to the caller.
    """

    def __init__(self, repo):
        require_git()
        self.repo = repo
        self.dir = tempfile.mkdtemp(prefix="upstream-sync-")
        try:
            self.git_dir = os.path.join(self.dir, "repo.git")
            self.env = {k: v for k, v in os.environ.items() if k not in LOCAL_GIT_ENV}
            self.env.update(WRAP_IDENT)
            # Neither the system's nor the user's attributes apply to the merge
            self.env["GIT_ATTR_NOSYSTEM"] = "1"
            fmt = caller_git(repo, ["rev-parse", "--show-object-format"]).decode().strip()
            objects = caller_git(
                repo, ["rev-parse", "--path-format=absolute", "--git-path", "objects"]
            ).decode().strip()
            git_call([], ["init", "-q", "--bare", f"--object-format={fmt}",
                          f"--initial-branch={UNUSED_BRANCH}", self.git_dir], env=self.env)
            for key, value in (("core.hooksPath", os.devnull), ("gc.auto", "0"),
                               ("maintenance.auto", "false"), ("core.attributesFile", os.devnull)):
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

    # Where we chose another file type, such as our symlink against upstream's file, keep ours.
    # When only upstream changed the type, the merge takes it for a file we did not change, and
    # reports a conflict for a file whose content we changed.
    kept_type = []
    for path, entry in ours.items():
        if path in theirs and entry[0][:3] != theirs[path][0][:3]:
            old = base.get(path)
            if old is None or old[0][:3] != entry[0][:3]:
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
        areas = sync_areas(tmp, args.upstream, parent, merged["tree"], baseline, args.version)
        todo = todo_lines(merged["conflicts"]) + untested_lines(areas)
        tree = build_sync_tree(tmp, parent, merged["tree"], todo, tracking_data)
        commit = create_sync_commit(tmp, tree, parent, baseline, args.version)

    report = {
        "commit": commit,
        "parent": parent,
        "from": baseline,
        "to": args.version,
        "conflicts": [dict(c, path=path_text(c["path"])) for c in merged["conflicts"]],
        "kept_deleted": [path_text(p) for p in merged["kept_deleted"]],
        "kept_type": [path_text(p) for p in merged["kept_type"]],
        "untested": areas["untested"],
    }
    write_json(args.output, "merge.json", report)
    print(commit)


def write_json(directory, name, data):
    try:
        os.makedirs(directory, exist_ok=True)
        with open(os.path.join(directory, name), "wb") as f:
            # Undecodable path bytes appear as \udcXX escapes instead of invalid UTF-8
            f.write(json.dumps(data, indent=2, ensure_ascii=False).encode("utf-8", "backslashreplace"))
            f.write(b"\n")
    except OSError as exc:
        raise SyncError(f"cannot write {directory}/{name}: {exc}")


# ---------------------------------------------------------------------------
# verify

MARKER_RE = re.compile(rb"(?m)^(<<<<<<<|>>>>>>>)( |$)")


def find_sync_commit(repo, head):
    """Return (commit, from_tag or None, to_tag) of the newest sync commit in the first-parent history of head."""
    out = caller_git(repo, [
        "log", "--no-show-signature", "--first-parent", "-z", "--basic-regexp", "--grep=^Upstream-To:",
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
        if not start:
            # Every path of such a history would count as changed by the base branch
            raise SyncError(f"{tip} was merged into the sync branch but has no common history with "
                            f"{parent}, the branch before the sync, so its changes cannot be told "
                            "apart from the sync; remove that merge")
        out = tmp.git(["diff-tree", "-r", "-z", "--no-renames", "--name-only",
                       start, tip, "--", "source"])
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
        # (nor the old mode, when upstream changed the mode alone of an entry that was as upstream's)
        if unmodified(path) and now and (
                (new[1] != base[path][1] and now[1] == base[path][1]) or
                (old == base[path] and new != base[path] and now == base[path])):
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


# ---------------------------------------------------------------------------
# areas
#
# The upstream changes of a sync, grouped into areas: one per plugin, and one per core
# file or module. An area needs a test unless an upstream test changed in the same range
# or an agent test uses it. Paths are bytes relative to source/ as in merge.

NO_TEST_DIRS = {
    ".github": "upstream CI",
    "benchmarks": "benchmarks",
    "dockerfiles": "packaging",
    "documentation": "documentation",
    "examples": "documentation",
    "lib": "vendored libraries",
    "packaging": "packaging",
    "tests": "upstream tests",
}
MARKDOWN = "Markdown files"
NOT_OURS = "not in our tree"
PLUGIN_PREFIXES = ("in_", "out_", "filter_", "processor_", "custom_")
PLUGIN_OPTIONS = b"cmake/plugins_options.cmake"
OPTION_RE = re.compile(rb'DEFINE_OPTION\(\s*(FLB_[A-Za-z0-9_]+)\s+"[^"]*"\s+([^\s)]+)\s*\)')
OFF_VALUES = {"OFF", "NO", "FALSE", "N", "0"}
TEST_SOURCES = (".c", ".py", ".sh", ".bats")
NOT_AGENT_TESTS = (b"lib", b"helpers")
# The option and the configuration sections of each kind of plugin
KIND_FLAGS = {"in_": "-i", "out_": "-o", "filter_": "-F"}
YAML_SECTIONS = {b"inputs": "in_", b"outputs": "out_", b"filters": "filter_",
                 b"processors": "processor_", b"customs": "custom_"}
CLASSIC_SECTIONS = {b"input": "in_", b"output": "out_", b"filter": "filter_", b"custom": "custom_"}
YAML_KEY_RE = re.compile(rb"^([ \t]*)(-[ \t]+)?([A-Za-z_][\w.-]*):[ \t]*(?:#.*)?$")
YAML_NAME_RE = re.compile(rb"^[ \t]*(?:-[ \t]+)?(?i:name):[ \t]*[\"']?([\w-]+)[\"']?[ \t]*(?:#.*)?$")
CLASSIC_SECTION_RE = re.compile(rb"^[ \t]*\[([A-Za-z_]+)\][ \t]*$")
CLASSIC_NAME_RE = re.compile(rb"^[ \t]*(?i:name)[ \t]+([\w-]+)[ \t]*$")
PLATFORM_SETUPS = (b"cmake/windows-setup.cmake", b"cmake/macos-setup.cmake")
PLATFORM_ON_RE = re.compile(rb"(?m)^\s*set\(\s*(FLB_[A-Za-z0-9_]+)\s+(?i:yes|on|true|1)\s*\)")
CONFIG_MAP_RE = re.compile(rb'FLB_CONFIG_MAP_[A-Z_]+,\s*"([^"]+)"')


def area_of(path):
    """Return (kind, name) of a path: kind is "plugin", "core" or "none" (name is then the group)."""
    text = os.fsdecode(path)
    parts = text.split("/")
    if text.lower().endswith(".md"):
        return "none", MARKDOWN
    if len(parts) > 1 and parts[0] in NO_TEST_DIRS:
        return "none", parts[0]
    if parts[0] == "plugins" and len(parts) > 2:
        return "plugin", parts[1]
    for prefix in (["src"], ["include", "fluent-bit"]):
        rest = parts[len(prefix):]
        if parts[:len(prefix)] == prefix and rest:
            if len(rest) > 1:
                return "core", rest[0]
            name = rest[0][len("flb_"):] if rest[0].startswith("flb_") else rest[0]
            return "core", name.rsplit(".", 1)[0] if "." in name[1:] else name
    # Anything else, such as cmake/ or a top-level file, is grouped by its top-level name
    return "core", parts[0]


def fetch_range(tmp, upstream, from_tag, to_tag):
    """Fetch the upstream history from_tag..to_tag into the temporary repository only.

    Both tags must have been fetched with fetch_tags. Returns the revisions, one per
    line for `--stdin`, that select exactly the commits of that range.
    """
    to_ref = f"{UPSTREAM_REFS}{to_tag}"
    refspec = f"+refs/tags/{to_tag}:{to_ref}"
    fetch = ["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules"]
    tmp.git(fetch + [f"--shallow-exclude=refs/tags/{from_tag}", upstream, refspec])
    # One more generation, so that the oldest commits of the range can be compared with their parents
    tmp.git(fetch + ["--deepen=1", upstream, refspec])
    # The history below from_tag is cut off, so the commits at the cut are excluded explicitly
    revs = [to_ref, f"^{UPSTREAM_REFS}{from_tag}"]
    try:
        with open(os.path.join(tmp.git_dir, "shallow"), encoding="ascii") as f:
            revs += ["^" + line.strip() for line in f if line.strip()]
    except FileNotFoundError:
        pass
    except OSError as exc:
        raise SyncError(f"cannot read the shallow commits of the temporary repository: {exc}")
    return "".join(rev + "\n" for rev in revs).encode()


def range_changes(tmp, revs):
    """Return (commit, [paths]) for each non-merge commit selected by revs."""
    out = tmp.git(["log", "--no-show-signature", "--no-merges", "--no-renames", "--name-only",
                   "-z", "--format=%x01%H", "--stdin"], input=revs)
    changes = []
    for record in out.split(b"\x01")[1:]:
        fields = record.split(b"\0")
        paths = fields[1:]
        if paths and paths[0].startswith(b"\n"):
            paths[0] = paths[0][1:]
        changes.append((fields[0].decode(), [p for p in paths if p]))
    return changes


def plugin_options(tmp, tree):
    """Map each FLB_ option defined in cmake/plugins_options.cmake of tree to its default.

    An option that a platform setup file turns on, such as in_winevtlog in
    windows-setup.cmake, is ON: the packages of that platform build the plugin.
    """
    def read(path):
        entry = tree.get(path)
        return tmp.blob(entry[1]) if entry and is_file(entry[0]) else b""

    options = {}
    for m in OPTION_RE.finditer(read(PLUGIN_OPTIONS)):
        options.setdefault(m.group(1).decode(), m.group(2).decode())
    for path in PLATFORM_SETUPS:
        for m in PLATFORM_ON_RE.finditer(read(path)):
            options[m.group(1).decode()] = "ON"
    return options


def new_options(tmp, base_tree, their_tree):
    """Map each upstream path to the config map option names in its added lines."""
    out = tmp.git(["diff-tree", "-r", "-z", "--no-renames", "--name-only", "-G", "FLB_CONFIG_MAP_",
                   base_tree, their_tree])
    found = {}
    for path in (p for p in out.split(b"\0") if p):
        diff = tmp.git(["diff", "-U0", "--no-renames", "--no-color", "--no-ext-diff", "--no-textconv",
                        base_tree, their_tree, "--", ":(literal)" + os.fsdecode(path)])
        names = []
        for line in diff.split(b"\n"):
            if line.startswith(b"+") and not line.startswith(b"+++"):
                names += [m.group(1).decode("utf-8", "replace") for m in CONFIG_MAP_RE.finditer(line)]
        if names:
            found[path] = names
    return found


def subtree(tmp, commit, parts):
    """Return the files below a directory of commit as path -> (mode, oid), or {} if it has none."""
    oid = f"{commit}^{{tree}}"
    for part in parts:
        entry = tmp.ls_tree(oid, recursive=False).get(part)
        if entry is None or entry[0] != b"040000":
            return {}
        oid = entry[1].decode()
    return tmp.ls_tree(oid)


def read_blobs(tmp, oids):
    """Return the contents of the given blobs, in order."""
    if not oids:
        return []
    out = tmp.git(["cat-file", "--batch"], input=b"".join(oid + b"\n" for oid in oids))
    contents, pos = [], 0
    for oid in oids:
        end = out.index(b"\n", pos)
        header = out[pos:end].split(b" ")
        if len(header) != 3 or header[1] != b"blob":
            raise SyncError(f"cannot read blob {oid.decode()}: {out[pos:end].decode('utf-8', 'replace')}")
        size = int(header[2])
        contents.append(out[end + 1:end + 1 + size])
        pos = end + 1 + size + 1
    return contents


def name_pattern(name, longer):
    """Match name between non-alphanumeric characters, unless it is the start of a longer known name."""
    tails = sorted((n[len(name):] for n in longer), key=len, reverse=True)
    exclude = b"(?!(?:" + b"|".join(re.escape(t) for t in tails) + b")(?![A-Za-z0-9]))" if tails else b""
    return rb"(?<![A-Za-z0-9])" + re.escape(name) + exclude + rb"(?![A-Za-z0-9])"


def is_test_source(path):
    """True for a test source file under tests/ that is neither test data nor vendored code."""
    parts = path.split(b"/")
    return (parts[0] == b"tests" and b"data" not in parts[:-1]
            and parts[1:2] != [b"lib"] and parts[1:3] != [b"integration", b"vendor"]
            and os.fsdecode(parts[-1]).endswith(TEST_SOURCES))


def names_area(path, name, tree_areas):
    """True when a path has the area name as a directory, as its file name without the
    extension and an flb_ prefix, or as one or more whole leading or trailing _-separated
    parts of that name. The parts do not count when the file name is itself another area
    of the merged tree (tree_areas): out_azure_kusto.c is not a test of out_azure."""
    parts = os.fsdecode(path).split("/")
    if name in parts[:-1]:
        return True
    stem = parts[-1].rsplit(".", 1)[0]
    if stem.startswith("flb_"):
        stem = stem[len("flb_"):]
    if stem == name:
        return True
    if stem in tree_areas:
        return False
    words = stem.split("_")
    return any(name in ("_".join(words[:k]), "_".join(words[-k:])) for k in range(1, len(words) + 1))


def named_plugins(data):
    """Return the (kind prefix, short name) pairs that a test configures by name.

    A YAML name: line counts inside an inputs, outputs, filters, processors or customs
    section, and a classic Name line inside an [INPUT], [OUTPUT], [FILTER] or [CUSTOM]
    section. A name whose section cannot be determined counts for no kind.
    """
    found = set()
    stack = []      # (indent, key) of the open YAML blocks
    classic = None  # kind of the current classic section
    for line in data.split(b"\n"):
        line = line.rstrip(b"\r")
        m = CLASSIC_SECTION_RE.match(line)
        if m:
            classic = CLASSIC_SECTIONS.get(m.group(1).lower())
            continue
        m = CLASSIC_NAME_RE.match(line)
        if m:
            if classic:
                found.add((classic, m.group(1)))
            continue
        if not line.strip():
            continue
        body = line.lstrip(b" \t")
        indent = len(line) - len(body)
        item = body.startswith(b"- ") or body.startswith(b"-\t")
        # A list item may sit at the indent of its key; any other line closes blocks at its indent
        while stack and (stack[-1][0] > indent or (stack[-1][0] == indent and not item)):
            stack.pop()
        m = YAML_NAME_RE.match(line)
        if m:
            kind = yaml_section([k for _, k in stack])
            if kind:
                found.add((kind, m.group(1)))
            # A processor can be a filter plugin of the same short name
            if kind == "processor_":
                found.add(("filter_", m.group(1)))
            continue
        m = YAML_KEY_RE.match(line)
        if m:
            key_indent = indent + (len(m.group(2)) if m.group(2) else 0)
            stack.append((key_indent, m.group(3).lower()))
    return found


def yaml_section(keys):
    """Return the plugin kind of a name: line below the given YAML keys, or None.

    Only a real pipeline section counts: inputs, outputs, filters or customs at the top or
    directly under pipeline, holding the name itself, or processors (optionally below logs,
    metrics or traces) of an input or output. A route target such as inputs > routes > to >
    outputs is not one.
    """
    keys = [k for k in keys if k != b"pipeline"] if keys[:1] == [b"pipeline"] else list(keys)
    if len(keys) == 1 and keys[0] in YAML_SECTIONS and keys[0] != b"processors":
        return YAML_SECTIONS[keys[0]]
    if (len(keys) in (2, 3) and keys[0] in (b"inputs", b"outputs") and keys[1] == b"processors"
            and all(k in (b"logs", b"metrics", b"traces") for k in keys[2:])):
        return YAML_SECTIONS[b"processors"]
    return None


def agent_matcher(kind, name, known):
    """Return a function (contents, named plugins) -> True when an agent test covers the area."""
    raw = os.fsencode(name)
    if kind != "plugin":
        word = re.compile(rb"\b" + re.escape(raw) + rb"\b")
        return lambda data, found: word.search(data) is not None
    longer = [os.fsencode(n) for n in known if n.startswith(name + "_")]
    prefix = next((p for p in PLUGIN_PREFIXES if name.startswith(p)), None)
    short = raw[len(prefix):] if prefix else raw
    pattern = name_pattern(raw, longer)
    flag = KIND_FLAGS.get(prefix)
    if flag:
        pattern += b"|(?<!\\S)" + flag.encode() + rb"[ \t]+[\"']?" + re.escape(short) + rb"(?![\w-])"
    regex = re.compile(pattern)
    return lambda data, found: regex.search(data) is not None or (prefix, short) in found


def version_lines_only(tmp, base, theirs):
    """True when two root CMakeLists.txt entries differ only in their FLB_VERSION_ lines."""
    if not base or not theirs or not is_file(base[0]) or not is_file(theirs[0]) or base[1] == theirs[1]:
        return False

    def strip(entry):
        return VERSION_LINE_RE.sub(lambda m: b"FLB_VERSION_" + m.group(1), tmp.blob(entry[1]))
    return strip(base) == strip(theirs)


def sync_areas(tmp, upstream, parent, merged_tree, from_tag, to_tag):
    """Group the upstream changes from_tag..to_tag into areas and find their tests.

    parent is the branch commit before the sync and merged_tree the merged source/ tree.
    Both tags must have been fetched with fetch_tags; the history between them is fetched
    into the temporary repository. Returns a dict with repository-relative paths.
    """
    changes = range_changes(tmp, fetch_range(tmp, upstream, from_tag, to_tag))
    base_tree = tmp.oid(f"{UPSTREAM_REFS}{from_tag}^{{tree}}")
    their_tree = tmp.oid(f"{UPSTREAM_REFS}{to_tag}^{{tree}}")
    merged, theirs = tmp.ls_tree(merged_tree), tmp.ls_tree(their_tree)
    options = plugin_options(tmp, merged)
    version_only = version_lines_only(tmp, tmp.ls_tree(base_tree, recursive=False).get(CMAKELISTS),
                                      tmp.ls_tree(their_tree, recursive=False).get(CMAKELISTS))

    # Upstream changes to files in neither our tree nor the merged one, such as files we
    # deleted, do not reach us. A file we renamed is not one of them: the merge applies
    # the upstream change to our copy.
    our_tree = source_tree(tmp, parent)
    ours = tmp.ls_tree(our_tree)
    our_renames = {}

    def renamed_by_us():
        if "map" not in our_renames:
            our_renames["map"] = tmp.renames(base_tree, our_tree)
        return our_renames["map"]

    absent = {p for _, paths in changes for p in paths if p not in merged and p not in ours}
    if absent:
        absent -= set(renamed_by_us())

    groups = {}
    test_paths = set()
    for commit, paths in changes:
        for path in paths:
            kind, name = area_of(path)
            reason = NO_TEST_DIRS.get(name, "documentation") if kind == "none" else None
            if path in absent:
                kind, name = "none", NOT_OURS
                reason = "not in our tree before or after the merge, such as files we deleted"
            elif kind == "plugin":
                # Only an explicit OFF means we do not build it; a missing option or a
                # default such as ${VAR} may still be on
                option = "FLB_" + name.upper()
                state = options.get(option)
                if state is not None and state.upper() in OFF_VALUES:
                    kind, reason = "none", f"plugin not built: {option} is {state}"
            elif path == CMAKELISTS and version_only:
                kind, reason = "none", "upstream changed only the version lines"
            group = groups.setdefault((kind, name), {"commits": set(), "files": set(), "reason": reason})
            group["commits"].add(commit)
            group["files"].add(path)
            if is_test_source(path) and path in merged:
                test_paths.add(path)

    # Agent tests, and tests in source/tests that upstream does not have
    tests = [("testing/bats/" + os.fsdecode(p), e[1])
             for p, e in sorted(subtree(tmp, parent, [b"testing", b"bats"]).items())
             if is_file(e[0]) and p.split(b"/", 1)[0] not in NOT_AGENT_TESTS]
    tests += [(path_text(p), e[1]) for p, e in sorted(merged.items())
              if p.startswith(b"tests/") and p not in theirs and is_file(e[0])]
    contents = read_blobs(tmp, [oid for _, oid in tests])
    named = [named_plugins(data) for data in contents]

    known = {name for kind, name in map(area_of, set(merged) | set(theirs)) if kind != "none"}
    # Every plugin and core area that the merged tree defines
    tree_areas = {area_of(p)[1] for p in merged
                  if p.startswith((b"plugins/", b"src/", b"include/fluent-bit/")) and area_of(p)[0] != "none"}
    added_options = new_options(tmp, base_tree, their_tree)
    areas, no_test = [], []
    for (kind, name), group in sorted(groups.items(), key=lambda item: item[0][1]):
        files = sorted(group["files"])
        entry = {"name": name, "commits": len(group["commits"]), "files": [path_text(p) for p in files]}
        if kind == "none":
            no_test.append(dict(entry, reason=group["reason"]))
            continue
        covers = agent_matcher(kind, name, known)
        upstream_tests = [path_text(p) for p in sorted(test_paths) if names_area(p, name, tree_areas)]
        agent_tests = [path for (path, _), data, found in zip(tests, contents, named) if covers(data, found)]
        options_added = []
        for p in files:
            options_added += [o for o in added_options.get(p, []) if o not in options_added]
        areas.append(dict(entry, kind=kind, new_options=options_added, upstream_tests=upstream_tests,
                          agent_tests=agent_tests, untested=not upstream_tests and not agent_tests))

    return {
        "parent": parent,
        "from": from_tag,
        "to": to_tag,
        "upstream_commits": len(changes),
        "areas": areas,
        "no_test_needed": no_test,
        "untested": [a["name"] for a in areas if a["untested"]],
        "removed": removed_by_upstream(tmp, ours, merged, base_tree, their_tree, renamed_by_us),
    }


def removed_by_upstream(tmp, ours, merged, base_tree, their_tree, renamed_by_us):
    """Files of ours that the merge removed because upstream deleted them (not renamed to a merged path).

    renamed_by_us returns the map of base paths to the paths we renamed them to.
    """
    gone = sorted(p for p in ours if p not in merged)
    if not gone:
        return []
    base = tmp.ls_tree(base_tree)
    their_renames = tmp.renames(base_tree, their_tree)
    our_sources = None
    removed = []
    for path in gone:
        origin = path
        if path not in base:
            if our_sources is None:
                our_sources = {new: old for old, new in renamed_by_us().items()}
            origin = our_sources.get(path, path)
        if their_renames.get(origin) in merged:
            continue
        removed.append(path_text(path))
    return removed


def untested_lines(areas):
    return [f"untested: {a['name']} ({a['commits']} upstream commit{'' if a['commits'] == 1 else 's'})"
            .encode("utf-8", "surrogateescape") for a in areas["areas"] if a["untested"]]


def render_report(data):
    """Return report.md for an areas.json dict."""
    def code(text):
        return "`" + text.replace("`", "'") + "`"

    def items(values, empty="None."):
        return [f"- {v}" for v in values] if values else [empty]

    areas, untested = data["areas"], data["untested"]
    lines = [f"# Upstream sync report: {data['from']} to {data['to']}", "", "## Summary", ""]
    lines += [
        f"- Upstream range: {code(data['from'] + '..' + data['to'])}, "
        f"{data['upstream_commits']} commits (merge commits not counted)",
        f"- Branch before the sync: {code(data['parent'])}",
    ]
    if data.get("commit"):
        lines.append(f"- Sync commit: {code(data['commit'])}")
    lines += [
        f"- Conflicts: {len(data['conflicts'])}",
        f"- Kept deleted: {len(data['kept_deleted'])}",
        f"- Removed by upstream: {len(data['removed'])}",
        f"- Areas: {len(areas)}, untested: {len(untested)}",
        f"- Groups that need no test: {len(data['no_test_needed'])}",
        "",
        "Untested areas are listed in upstream-sync-todo.txt. An area is covered when an upstream test",
        "changed in the range or an agent test uses it, matched by name only: check that the tests",
        "are good enough.",
        "",
        "## Conflicts",
        "",
    ]
    lines += items([f"{code(c['path'])} ({c['kind']})" for c in data["conflicts"]])
    lines += ["", "## Kept deleted", "", "Files we deleted that upstream changed or added.", ""]
    lines += items([code(p) for p in data["kept_deleted"]])
    if data["kept_type"]:
        lines += ["", "## Kept our file type", ""] + items([code(p) for p in data["kept_type"]])
    if data["removed"]:
        lines += ["", "## Removed by upstream", "", "Files of ours that upstream deleted.", ""]
        lines += items([code(p) for p in data["removed"]])
    lines += ["", "## Areas", ""]
    if not areas:
        lines.append("None.")
    for area in sorted(areas, key=lambda a: (not a["untested"], a["name"])):
        status = "untested" if area["untested"] else "covered"
        lines += [
            f"### {area['name']} ({area['kind']}, {status})",
            "",
            f"- Upstream commits: {area['commits']}",
            "- New or changed options: " + (", ".join(code(o) for o in area["new_options"]) or "none"),
            "- Upstream tests: " + (", ".join(code(p) for p in area["upstream_tests"]) or "none"),
            "- Agent tests: " + (", ".join(code(p) for p in area["agent_tests"]) or "none"),
            "- Files: " + ", ".join(code(p) for p in area["files"]),
            "",
        ]
    if lines[-1] != "":
        lines.append("")
    lines += ["## No test needed", ""]
    lines += items([f"{group['name']}: {group['reason']} ({group['commits']} commits, "
                    f"{len(group['files'])} files)" for group in data["no_test_needed"]])
    return "\n".join(lines) + "\n"


def cmd_areas(args):
    proc = git_call(["-C", args.repo], ["rev-parse", "--verify", "--quiet", "--end-of-options",
                                        f"{args.commit}^{{commit}}"], ok=(0, 1))
    if proc.returncode != 0:
        raise SyncError(f"cannot find commit {args.commit}")
    commit = proc.stdout.decode().strip()
    found = find_sync_commit(args.repo, commit)
    if found is None or found[0] != commit:
        raise SyncError(f"{args.commit} is not a sync commit "
                        "(feat: update to upstream V, with an Upstream-To trailer)")
    _, from_tag, to_tag = found
    parent = sync_parent(args.repo, commit)
    if from_tag is None:
        from_tag = read_baseline_at(args.repo, parent)
    if parse_version(from_tag) is None:
        raise SyncError(f"sync commit {commit}: Upstream-From '{from_tag}' is not a vX.Y.Z release")

    with TempRepo(args.repo) as tmp:
        fetch_tags(tmp, args.upstream, [from_tag, to_tag])
        # Repeat the merge for its lists; the areas use the source tree of the sync commit
        merged = merge_source(tmp, parent, "ours", from_tag, to_tag)
        data = sync_areas(tmp, args.upstream, parent, source_tree(tmp, commit), from_tag, to_tag)
    data = dict(
        data,
        commit=commit,
        conflicts=[dict(c, path=path_text(c["path"])) for c in merged["conflicts"]],
        kept_deleted=[path_text(p) for p in merged["kept_deleted"]],
        kept_type=[path_text(p) for p in merged["kept_type"]],
    )
    write_json(args.output, "areas.json", data)
    try:
        with open(os.path.join(args.output, "report.md"), "wb") as f:
            f.write(render_report(data).encode("utf-8", "backslashreplace"))
    except OSError as exc:
        raise SyncError(f"cannot write {args.output}/report.md: {exc}")
    for line in untested_lines(data):
        sys.stdout.buffer.write(line + b"\n")
    sys.stdout.flush()


# ---------------------------------------------------------------------------
# diff
#
# The input of a review: what upstream changed between the two tags in the files that
# our branch before the sync had already changed from the upstream baseline.


def diff_chunk():
    """Paths per git call: 200, lowered in tests through UPSTREAM_SYNC_DIFF_CHUNK."""
    value = os.environ.get("UPSTREAM_SYNC_DIFF_CHUNK", "200")
    if not re.fullmatch(r"[0-9]+", value) or int(value) < 1:
        raise SyncError(f"UPSTREAM_SYNC_DIFF_CHUNK must be a positive number, not {value!r}")
    return int(value)


def modified_upstream_paths(base, theirs, ours):
    """Paths that upstream changed between the tags and that we had changed before the sync."""
    paths = []
    for path in sorted(set(base) | set(theirs)):
        # Whole entries, so that a change of the mode alone counts
        if base.get(path) != theirs.get(path) and ours.get(path) != base.get(path):
            paths.append(path)
    return paths


def cmd_diff(args):
    proc = git_call(["-C", args.repo], ["rev-parse", "--verify", "--quiet", "--end-of-options",
                                        f"{args.head}^{{commit}}"], ok=(0, 1))
    if proc.returncode != 0:
        raise SyncError(f"cannot find {args.head}")
    found = find_sync_commit(args.repo, proc.stdout.decode().strip())
    if found is None:
        raise SyncError(f"no sync commit (feat: update to upstream V, with an Upstream-To trailer) "
                        f"in the history of {args.head}")
    commit, from_tag, to_tag = found
    parent = sync_parent(args.repo, commit)
    if from_tag is None:
        from_tag = read_baseline_at(args.repo, parent)
    if parse_version(from_tag) is None:
        raise SyncError(f"sync commit {commit}: Upstream-From '{from_tag}' is not a vX.Y.Z release")
    chunk = diff_chunk()

    with TempRepo(args.repo) as tmp:
        fetch_tags(tmp, args.upstream, [from_tag, to_tag])
        base_tree = tmp.oid(f"{UPSTREAM_REFS}{from_tag}^{{tree}}")
        their_tree = tmp.oid(f"{UPSTREAM_REFS}{to_tag}^{{tree}}")
        paths = modified_upstream_paths(tmp.ls_tree(base_tree), tmp.ls_tree(their_tree),
                                        tmp.ls_tree(source_tree(tmp, parent)))
        # In chunks, so that the command line stays short; git diff has no pathspec file
        chunks = []
        for i in range(0, len(paths), chunk):
            chunks.append(git_call(
                [f"--git-dir={tmp.git_dir}", "--literal-pathspecs", "-c", "core.quotepath=false"],
                ["diff", "--no-renames", "--no-color", "--no-ext-diff", "--no-textconv",
                 base_tree, their_tree, "--", *(os.fsdecode(p) for p in paths[i:i + chunk])],
                env=tmp.env,
            ).stdout)
        diff = b"".join(chunks)
    try:
        os.makedirs(args.output, exist_ok=True)
        with open(os.path.join(args.output, "upstream.diff"), "wb") as f:
            f.write(diff)
    except OSError as exc:
        raise SyncError(f"cannot write {args.output}/upstream.diff: {exc}")
    print(commit)


# ---------------------------------------------------------------------------
# Text for GitHub: the pull request body, the issue about newer series and its candidates
#
# Everything that comes from upstream or from a path is untrusted: in Markdown it must not
# mention people, reference or close issues, or inject HTML, and it is cut to a short length.

UPSTREAM_WEB = "https://github.com/fluent/fluent-bit"
GITHUB_URL_RE = re.compile(r"^https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?$")
PR_LIST_LIMIT = 50
ISSUE_CANDIDATE_LIMIT = 30
SUBJECT_LIMIT = 120
PATH_LIMIT = 200
ISSUE_TITLE = "Newer upstream Fluent Bit releases"
ISSUE_RECORD = "<!-- upstream-sync-issue series:"
# The record of the listed series, on the first line of the issue body
ISSUE_RECORD_RE = re.compile(r"\A<!-- upstream-sync-issue series:((?: [0-9]+\.[0-9]+)*) -->(?:\n|\Z)")
# A candidate must change something under one of these top-level directories of upstream
CODE_DIRS = (b"plugins", b"src", b"include", b"lib", b"cmake")
CANDIDATE_RE = re.compile(
    r"CVE-|overflow|use-after-free|use after free|double free|out-of-bounds|leak|crash|null pointer", re.I
)
UPSTREAM_REF_RE = re.compile(r"^Upstream-Ref:(.*)$", re.M | re.I)
HEX_RE = re.compile(r"(?<![0-9A-Za-z])[0-9a-fA-F]{7,40}(?![0-9A-Za-z])")
# Text that GitHub would turn into a mention, a reference or a link to another issue
GITHUB_TOKEN_RE = re.compile(
    r"https?://[^\s<>]+"
    r"|(?<![A-Za-z0-9])@[A-Za-z0-9][A-Za-z0-9_-]*(?:/[A-Za-z0-9_.-]+)?"
    r"|(?:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+"
    r"|(?<![A-Za-z0-9])GH-[0-9]+",
    re.I,
)
MARKDOWN_SPECIAL_RE = re.compile(r"([\\*_\[\]|~#])")


def one_line(text, limit):
    """Text on one line without control or format characters and without backticks, cut to limit."""
    out = []
    for ch in text:
        category = unicodedata.category(ch)
        if ch in "\n\r\t":
            out.append({"\n": "\\n", "\r": "\\r", "\t": "\\t"}[ch])
        elif category[0] == "C" or category in ("Zl", "Zp"):
            out.append("?")
        else:
            out.append(ch)
    text = "".join(out).replace("`", "'")
    if len(text) > limit:
        text = text[:limit - 3] + "..."
    return text


def md_code(text, limit=PATH_LIMIT):
    """An untrusted value, such as a path, as a code span: shown as it is, with nothing active."""
    return "`" + (one_line(text, limit) or " ") + "`"


def md_text(text, limit=SUBJECT_LIMIT):
    """Untrusted prose, such as a commit subject: mentions, references and links become code spans,
    HTML and Markdown are escaped."""
    text = " ".join(one_line(text, limit).replace("\\n", " ").split())
    out, pos = [], 0

    def escape(part):
        part = part.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
        return MARKDOWN_SPECIAL_RE.sub(r"\\\1", part)

    for m in GITHUB_TOKEN_RE.finditer(text):
        out.append(escape(text[pos:m.start()]))
        out.append("`" + m.group(0) + "`")
        pos = m.end()
    out.append(escape(text[pos:]))
    return "".join(out)


def upstream_web(upstream):
    m = GITHUB_URL_RE.match(upstream)
    return f"https://github.com/{m.group(1)}" if m else UPSTREAM_WEB


def require_tag(value, what):
    if not isinstance(value, str) or parse_version(value) is None:
        raise SyncError(f"{what} is not a vX.Y.Z release: {value!r}")
    return value


def read_json_file(path, what):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError) as exc:
        raise SyncError(f"cannot read {what} {path}: {exc}")


def check_shallow(repo):
    if caller_git(repo, ["rev-parse", "--is-shallow-repository"]).strip() == b"true":
        raise SyncError(f"{repo} is a shallow clone, so Upstream-Ref lines in the missing history "
                        "cannot be read; fetch the full history (git fetch --unshallow)")


def recorded_upstream_refs(repo, ref):
    """The abbreviated or full upstream SHAs in Upstream-Ref lines of the history of ref, lower case."""
    out = caller_git(repo, ["log", "--no-show-signature", "--format=%B%x00", "--end-of-options", ref])
    refs = set()
    for m in UPSTREAM_REF_RE.finditer(out.decode("utf-8", "replace")):
        refs.update(h.lower() for h in HEX_RE.findall(m.group(1)))
    return refs


def fetch_commits(tmp, upstream, tags):
    """Fetch the history of upstream tags into the temporary repository: commits and trees, no file contents."""
    for key, value in (("remote.upstream.url", upstream), ("remote.upstream.promisor", "true"),
                       ("remote.upstream.partialclonefilter", "blob:none"),
                       ("core.repositoryformatversion", "1"), ("extensions.partialClone", "upstream")):
        tmp.git(["config", key, value])
    refspecs = sorted({f"+refs/tags/{tag}:{UPSTREAM_REFS}{tag}" for tag in tags})
    tmp.git(["fetch", "--quiet", "--filter=blob:none", "--no-tags", "--no-write-fetch-head",
             "--no-recurse-submodules", "upstream", *refspecs])


def log_messages(tmp, revs):
    """(sha, subject, message, commit time) of each non-merge commit selected by revs, newest first."""
    out = tmp.git(["log", "--no-show-signature", "--no-merges", "-z", "--format=%H%x1f%ct%x1f%s%x1f%B",
                   "--stdin"], input="".join(rev + "\n" for rev in revs).encode())
    commits = []
    for record in out.decode("utf-8", "replace").split("\0"):
        fields = record.lstrip("\n").split("\x1f", 3)
        if len(fields) == 4:
            sha, when, subject, message = fields
            commits.append((sha, subject, message, int(when)))
    return commits


def find_candidates(tmp, own_tag, later_tags, recorded):
    """Upstream commits in later_tags but not in own_tag that mention a keyword and change code.

    Returns (sha, subject, commit time), newest first. Left out: commits that change nothing
    under CODE_DIRS, commits named in an Upstream-Ref (recorded) and any commit with the
    subject of one, commits whose subject is already a commit of the branch's own series
    since the series split, and repeated subjects.
    """
    tips = [f"{UPSTREAM_REFS}{tag}" for tag in later_tags]
    own = f"{UPSTREAM_REFS}{own_tag}"
    revs = tips + ["^" + own]
    seen = {c[1].strip() for c in log_messages(tmp, [own] + ["^" + t for t in tips])}
    lengths = sorted({len(r) for r in recorded})
    commits = log_messages(tmp, revs)
    seen.update(c[1].strip() for c in commits if any(c[0][:n] in recorded for n in lengths))
    code = {sha for sha, paths in range_changes(tmp, "".join(r + "\n" for r in revs).encode())
            if any(p.split(b"/", 1)[0] in CODE_DIRS for p in paths)}
    candidates = []
    for sha, subject, message, when in commits:
        if sha not in code or not CANDIDATE_RE.search(message) or subject.strip() in seen:
            continue
        seen.add(subject.strip())
        candidates.append((sha, subject, when))
    return candidates


def series_plan(releases, series, floor):
    """Return (own_tag, [newest tag of each later series]) for a series."""
    own = [v for v in releases if v[:2] == series]
    later = {}
    for v in releases:
        if v[:2] > series:
            later[v[:2]] = max(later.get(v[:2], v), v)
    own_tag = tag_name(max(own)) if own else floor
    return own_tag, [tag_name(later[s]) for s in sorted(later)]


def resolve_ref(repo, ref):
    proc = git_call(["-C", repo], ["rev-parse", "--verify", "--quiet", "--end-of-options",
                                   f"{ref}^{{commit}}"], ok=(0, 1))
    if proc.returncode != 0:
        raise SyncError(f"cannot find {ref}; fetch it first")
    return proc.stdout.decode().strip()


def cmd_candidates(args):
    commit = resolve_ref(args.repo, args.branch)
    check_shallow(args.repo)
    baseline = read_baseline_at(args.repo, commit)
    version = parse_version(baseline)
    if version is None:
        raise SyncError(f"baseline '{baseline}' of {args.branch} is not a vX.Y.Z release")
    own_tag, later = series_plan(list_upstream_releases(args.upstream), version[:2], baseline)
    if not later:
        return 0
    recorded = recorded_upstream_refs(args.repo, commit)
    with TempRepo(args.repo) as tmp:
        fetch_commits(tmp, args.upstream, [own_tag] + later)
        candidates = find_candidates(tmp, own_tag, later, recorded)
    for sha, subject, _ in candidates:
        print(sha, one_line(subject, 1000))
    return 0


def cmd_pr_body(args):
    data = read_json_file(args.merge, "merge output")
    try:
        from_tag = require_tag(data["from"], "from")
        to_tag = require_tag(data["to"], "to")
        commit = data["commit"]
        lists = [(data["conflicts"], "conflicts"), (data["kept_deleted"], "kept_deleted"),
                 (data["kept_type"], "kept_type")]
        untested = data["untested"]
    except (KeyError, TypeError) as exc:
        raise SyncError(f"{args.merge} is not the output of merge: {exc}")
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", commit):
        raise SyncError(f"{args.merge}: commit is not a SHA")
    if not all(isinstance(items, list) for items, _ in lists) or not isinstance(untested, list):
        raise SyncError(f"{args.merge} is not the output of merge")
    if args.report_url and not re.fullmatch(r"https://[^\s<>()\[\]`]+", args.report_url):
        raise SyncError(f"--report-url must be an https URL: {args.report_url!r}")
    print(render_pr_body(args.branch, from_tag, to_tag, commit, data, upstream_web(args.upstream),
                         args.report_url), end="")
    return 0


def render_pr_body(branch, from_tag, to_tag, commit, data, web, report_url):
    old, new = parse_version(from_tag)[:2], parse_version(to_tag)[:2]
    lines = [f"This updates {md_code(branch)} from upstream Fluent Bit {from_tag} to {to_tag}."]
    if old == new:
        lines += ["", f"{to_tag} is a patch release of the {'%d.%d' % new} series, which this branch follows. "
                  "We chose that series for its stability, and take its patch releases after review."]
    else:
        lines += ["", f"This also moves {md_code(branch)} from the {'%d.%d' % old} series to the "
                  f"{'%d.%d' % new} series, as recorded in `upstream-tracking.json`. "
                  "Moving to a newer series is a deliberate decision, made after review and testing."]
    lines += [
        "",
        f"- Upstream changes: {web}/compare/{from_tag}...{to_tag}",
        f"- Release notes: {web}/releases/tag/{to_tag} (releases in between: {web}/releases)",
    ]
    if report_url:
        lines.append(f"- Full report: {report_url}")
    else:
        lines.append(f"- Full report: run this from a checkout of `main`: `python3 scripts/upstream_sync.py areas "
                     f"--commit {commit} --output DIR` to write it to DIR/report.md")
    lines += [
        "",
        f"The sync commit {commit} merges the release into the branch. Files that we have not "
        "changed take the upstream version, and our changes are kept.",
    ]

    budget = [PR_LIST_LIMIT]

    def section(title, intro, items):
        if not items:
            return []
        shown = items[:budget[0]]
        budget[0] -= len(shown)
        out = ["", f"## {title} ({len(items)})", "", intro, ""] + shown
        if len(items) > len(shown):
            out += ["", f"{len(items) - len(shown)} more are listed in the full report."]
        return out

    def conflict(c):
        if not isinstance(c, dict):
            return f"- {md_code(str(c))}"
        if c.get("markers"):
            how = "conflict markers in the file"
        else:
            how = f"our version kept, {md_text(str(c.get('kind', '')), 60)} conflict"
        return f"- {md_code(str(c.get('path', '')))} ({how})"

    lines += section("Unresolved conflicts", "Each of these files needs a decision. A file with conflict "
                     "markers has both versions in it; the others keep our version.",
                     [conflict(c) for c in data["conflicts"]])
    lines += section("Files we deleted that upstream changed", "These stay deleted. Upstream changed "
                     "or added them in this range.", [f"- {md_code(str(p))}" for p in data["kept_deleted"]])
    lines += section("Files where we kept our file type", "Upstream has a different file type at "
                     "these paths, such as a file where we have a symbolic link.",
                     [f"- {md_code(str(p))}" for p in data["kept_type"]])
    count = len(data["untested"])
    lines += ["", "## Untested areas", ""]
    if count:
        lines.append(f"{count} {'area' if count == 1 else 'areas'} changed upstream without an upstream "
                     "test or an agent test that uses them. Each is a line in `upstream-sync-todo.txt` "
                     "and is described in the full report.")
    else:
        lines.append("None: every changed area has an upstream test or an agent test.")
    lines += [
        "",
        "## Before this is merged",
        "",
        "- Each line of `upstream-sync-todo.txt` is dealt with: by resolving the conflict, by adding a "
        "test, or by recording why none is needed. The line is removed and the decision explained in "
        "the commit message. The file is deleted when it is empty.",
        "- The sync check passes: `python3 scripts/upstream_sync.py verify --repo <worktree of this branch>`, "
        "run from a checkout of `main`, where the sync scripts are. Where this branch has the "
        "`PR - Upstream sync complete` workflow, that check also runs it on this PR.",
        "- The PR is marked ready for review once that is done.",
    ]
    return "\n".join(lines) + "\n"


def parse_check(data):
    """Validate the output of check and return its entries."""
    if not isinstance(data, list):
        raise SyncError("the check output must be a list")
    for entry in data:
        if not isinstance(entry, dict) or not isinstance(entry.get("branch"), str) \
                or not isinstance(entry.get("newer_series"), list):
            raise SyncError("the check output has an entry without branch or newer_series")
        parse_series(str(entry.get("series")))
        require_tag(entry.get("baseline"), f"{entry['branch']}: baseline")
        if entry.get("target") is not None:
            require_tag(entry["target"], f"{entry['branch']}: target")
        for version in entry["newer_series"]:
            require_tag(version, f"{entry['branch']}: newer series")
    return data


def find_issue(issues):
    """The issue with the exact title: the open one with the lowest number, else the newest closed one."""
    if not isinstance(issues, list):
        raise SyncError("the issue list must be a list")
    matching = [i for i in issues if isinstance(i, dict) and i.get("title") == ISSUE_TITLE
                and isinstance(i.get("number"), int)]
    open_issues = sorted((i for i in matching if i.get("state") == "OPEN"), key=lambda i: i["number"])
    if open_issues:
        return open_issues[0]
    closed = sorted(matching, key=lambda i: i["number"])
    return closed[-1] if closed else None


def series_of(version):
    return "%d.%d" % parse_version(version)[:2]


def issue_record(body):
    """The series that an issue body records on its first line."""
    m = ISSUE_RECORD_RE.match((body or "").replace("\r\n", "\n"))
    return set(m.group(1).split()) if m else set()


def render_issue_body(entries, candidates, web, remote):
    series = sorted({series_of(v) for e in entries for v in e["newer_series"]}, key=parse_series)
    lines = [
        f"{ISSUE_RECORD} {' '.join(series)} -->",
        "",
        "Upstream Fluent Bit has released versions in series newer than the series that some of our "
        "branches follow. Each branch follows a series that we chose for its stability, so these "
        "releases are not applied automatically. Moving to a newer series is a deliberate decision, "
        "made after review and testing.",
        "",
        "This issue is updated in place when the releases or the candidates below change. When it is "
        "closed, it is reopened only for a new series, not for a patch release of a series listed here.",
        "",
        "## Newer series",
        "",
        "| Branch | Series | Upstream version now | Newer series (newest release of each) |",
        "|---|---|---|---|",
    ]
    for e in entries:
        links = ", ".join(f"[{v}]({web}/releases/tag/{v})" for v in e["newer_series"]) or "none"
        lines.append(f"| {md_code(e['branch'], 80)} | {e['series']} | {e['baseline']} | {links} |")
    lines += ["", "## Starting an upgrade", ""]
    main = [e for e in entries if e["branch"] == "main" and e["newer_series"]]
    if main:
        lines += [
            "Only `main` moves to a newer series. To start, run this in a checkout of this repository "
            "and follow what it prints. It creates a sync branch in a new worktree and pushes nothing:",
            "",
            "```sh",
            f"scripts/sync-upstream.sh --branch main --version {main[0]['newer_series'][-1]}",
            "```",
        ]
    elif any(e["branch"] == "main" for e in entries):
        lines.append("Only `main` moves to a newer series, and it already follows the newest one.")
    else:
        lines += [
            "Only `main` moves to a newer series. To start, run this in a checkout of this repository, "
            "with the version to move to, and follow what it prints:",
            "",
            "```sh",
            "scripts/sync-upstream.sh --branch main --version vX.Y.Z",
            "```",
        ]
    lines += [
        "",
        "LTS branches stay on their series for their whole lifetime. Fixes from newer series reach "
        "them as backports, each recorded with an `Upstream-Ref:` line in its commit message.",
        "",
        "## Upstream fixes to consider backporting",
        "",
        "Upstream commits in newer series, newest first, with the branches each is listed for. "
        "The list is not complete: it only has commits whose message contains one of the words "
        "`CVE-`, `overflow`, `use-after-free`, `use after free`, `double free`, `out-of-bounds`, "
        "`leak`, `crash` or `null pointer` and that change `plugins`, `src`, `include`, `lib` or "
        "`cmake`, and it leaves out commits that a branch records in an `Upstream-Ref:` line or "
        "whose subject is already in the branch's own series. Each needs a review to decide "
        "whether it applies.",
        "",
    ]
    branches = [e for e in entries if e["newer_series"]]
    shown, listed_for, when = set(), {}, {}
    for e in branches:
        found = candidates[e["branch"]]
        shown.update(sha for sha, _, _ in found[:ISSUE_CANDIDATE_LIMIT])
        for sha, subject, time in found:
            listed_for.setdefault(sha, []).append(e["branch"])
            when[sha] = (time, subject)
    if not shown:
        lines.append("None.")
    for sha in sorted(shown, key=lambda s: (-when[s][0], s)):
        names = ", ".join(md_code(b, 80) for b in listed_for[sha])
        lines.append(f"- [`{sha[:10]}`]({web}/commit/{sha}) {md_text(when[sha][1])} ({names})")
    lines += ["", "| Branch | Candidates | Not shown above | To list them all |", "|---|---|---|---|"]
    for e in branches:
        found = candidates[e["branch"]]
        hidden = sum(1 for sha, _, _ in found if sha not in shown)
        ref = one_line(f"{remote}/{e['branch']}", 100).replace("|", "\\|")
        lines.append(f"| {md_code(e['branch'], 80)} | {len(found)} | {hidden} | "
                     f"`python3 scripts/upstream_sync.py candidates --branch {ref}` |")
    return "\n".join(lines) + "\n"


def normalised(body):
    return "\n".join(line.rstrip() for line in (body or "").replace("\r\n", "\n").strip().split("\n"))


def cmd_issue_body(args):
    entries = parse_check(read_json_file(args.check, "check output"))
    issue = find_issue(read_json_file(args.issues, "issue list"))
    wanted = [e for e in entries if e["newer_series"]]
    if not wanted:
        print("none")
        return 0

    candidates = {}
    check_shallow(args.repo)
    for e in wanted:
        e["_commit"] = resolve_ref(args.repo, f"{args.remote}/{e['branch']}")
    with TempRepo(args.repo) as tmp:
        tags = set()
        for e in wanted:
            tags.add(e["target"] or e["baseline"])
            tags.update(e["newer_series"])
        fetch_commits(tmp, args.upstream, tags)
        for e in wanted:
            recorded = recorded_upstream_refs(args.repo, e["_commit"])
            candidates[e["branch"]] = find_candidates(tmp, e["target"] or e["baseline"], e["newer_series"],
                                                      recorded)
    body = render_issue_body(entries, candidates, upstream_web(args.upstream), args.remote)
    try:
        os.makedirs(args.output, exist_ok=True)
        with open(os.path.join(args.output, "issue.md"), "w", encoding="utf-8") as f:
            f.write(body)
    except OSError as exc:
        raise SyncError(f"cannot write {args.output}/issue.md: {exc}")

    if issue is None:
        print("create")
        return 0
    action = "unchanged" if normalised(issue.get("body")) == normalised(body) else "edit"
    series = {series_of(v) for e in entries for v in e["newer_series"]}
    reopen = issue.get("state") != "OPEN" and not series <= issue_record(issue.get("body"))
    print(f"{action} {issue['number']}" + (" reopen" if reopen else ""))
    return 0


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

    areas = sub.add_parser(
        "areas",
        help="list the upstream changes of a sync commit by area and their tests; writes areas.json "
        "and report.md, and prints one 'untested:' line per area without a test",
    )
    common(areas)
    areas.add_argument("--commit", required=True, help="sync commit created by merge")
    areas.add_argument("--output", required=True, help="directory for areas.json and report.md")
    areas.set_defaults(func=cmd_areas)

    diff = sub.add_parser(
        "diff",
        help="write upstream.diff, the upstream changes between the two tags of the newest sync in the "
        "history of --head, limited to files that our branch before the sync had changed from the "
        "upstream baseline (paths relative to source/); prints the sync commit",
    )
    common(diff)
    diff.add_argument("--head", default="HEAD", help="commit to read (default: HEAD)")
    diff.add_argument("--output", required=True, help="directory for upstream.diff")
    diff.set_defaults(func=cmd_diff)

    candidates = sub.add_parser(
        "candidates",
        help="print '<sha> <subject>' for each upstream commit in a later series than the one of --branch "
        "whose message has a keyword (CVE-, overflow, leak, crash, ...), that changes plugins, src, include, "
        "lib or cmake, and that no Upstream-Ref line of the branch names; newest first",
    )
    common(candidates)
    candidates.add_argument("--branch", required=True, help="ref of the branch, such as origin/release/26.4-lts")
    candidates.set_defaults(func=cmd_candidates)

    pr_body = sub.add_parser("pr-body", help="print the description of the PR of a sync")
    common(pr_body)
    pr_body.add_argument("--merge", required=True, help="merge.json written by merge")
    pr_body.add_argument("--branch", required=True, help="base branch of the PR")
    pr_body.add_argument("--report-url", help="https link to the full report")
    pr_body.set_defaults(func=cmd_pr_body)

    issue_body = sub.add_parser(
        "issue-body",
        help="write OUTPUT/issue.md about newer series and print what to do with the issue: "
        "'none', 'create', or 'edit N' or 'unchanged N', followed by ' reopen' when a closed issue "
        "lacks a listed series",
    )
    common(issue_body)
    issue_body.add_argument("--check", required=True, help="output of check, for all branches")
    issue_body.add_argument("--issues", required=True,
                            help="JSON list of the issues, each with number, title, state and body")
    issue_body.add_argument("--output", required=True, help="directory for issue.md")
    issue_body.add_argument("--remote", default="origin")
    issue_body.set_defaults(func=cmd_issue_body)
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
