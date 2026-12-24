# Repository guidance

Telemetry Forge Agent maintains a downstream Fluent Bit source tree in
`source/`; it is not an upstream submodule. Read the more specific instructions
in [workflow AGENTS.md](.github/workflows/AGENTS.md) and
[testing AGENTS.md](testing/AGENTS.md) when working in those directories.

## Skills

- Before changing code under `source/`, read
  [source/AGENTS.md](source/AGENTS.md) and the Fluent Bit skill at
  [source/skills/fluent-bit/SKILL.md](source/skills/fluent-bit/SKILL.md), then
  follow the skill's reading order for the task. The skill is copied from
  upstream Fluent Bit; do not edit it here except as part of an upstream sync.
- Shell commands and source paths in the skill are relative to `source/`, not
  to this repository's root. Its companion documents, such as `testing.md`,
  are in `source/skills/fluent-bit/`. Its Windows CI workflow,
  `.github/workflows/call-windows-unit-tests.yaml`, does not exist here: follow
  the Windows rules in this file instead.
- `AGENTS.md` files state the repository rules. When a skill and an
  `AGENTS.md` disagree, the `AGENTS.md` wins.

## Sessions, pull requests and merging

- Every session that will produce a pull request works in its own git
  worktree, branched from freshly fetched `origin/main` (or the requested
  release branch). Never prepare a PR in the shared main checkout or in another
  session's worktree.
- Parallel sessions must not change the same files. If their changes would
  overlap, run them one after another or combine them into one session.
  Sessions that only read may share a checkout.
- Do not merge a PR until both of these hold for its current head SHA:
  - The Cubic review has been posted and its findings have been handled:
    fixed, or answered with a reason.
  - Every CI check has finished and passed. Pending, cancelled or failed checks
    block the merge.
- A new push resets that gate: wait for Cubic and CI again on the new head.
  Do not use auto-merge to skip the Cubic wait, because auto-merge only waits
  for required checks.

## Upgrading upstream Fluent Bit

### Scope and preparation

- Confirm the requested release series and discover its latest published
  upstream release from `fluent/fluent-bit`; do not assume `master` or the
  latest major release is the intended target.
- Read [source/oss_version.txt](source/oss_version.txt) for the current upstream
  baseline. The Agent's date-based version is separate: preserve it unless a
  version change is requested. Use [update-version.sh](scripts/update-version.sh)
  for Agent version changes.
- Inspect the worktree and existing backports before starting. Preserve other
  work; use a branch from freshly fetched `origin/main`, or the requested
  release branch. Never commit to `main` or rewrite published history.
- Inspect the upstream tag range and release notes. Keep a record of applied,
  already-present, adapted, skipped and failed changes, with reasons.

### Which series each branch follows

- [upstream-tracking.json](upstream-tracking.json) records the upstream series
  (`major.minor`) that each branch follows. It is read from `main` for all
  branches, and changing it is a reviewed PR. The version a branch has now is
  in its `source/oss_version.txt`.
- Patch releases in a branch's series are synced. Newer series are only
  reported, in one issue, and are never synced without a decision.
- LTS branches stay on their series. A fix from a newer series is a backport,
  recorded with an `Upstream-Ref:` line (see below). Only `main` moves to a
  newer series, by hand (see below).
- Only tags matching `vX.Y.Z` count as releases, compared numerically. Prereleases
  and four-part tags such as `v4.2.3.1` are ignored.

### Sync scripts and their side effects

- [upstream_sync.py](scripts/upstream_sync.py) holds the logic. Its subcommands
  are `check` (the release a branch should move to, and newer series), `merge`,
  `verify`, `areas`, `diff`, `candidates` (fixes in later series to consider
  backporting), `pr-body` and `issue-body`. Run each with `--help`.
- [sync-upstream.sh](scripts/sync-upstream.sh) does a whole sync locally. It
  creates the branch `sync/upstream-<branch>-<version>` in a new worktree,
  pushes nothing and needs no GitHub login. It does not fetch: run
  `git fetch origin` first, because it reads `origin/<branch>`. If the branch or
  worktree exists it stops and changes nothing.
- [review-upstream-sync.sh](scripts/review-upstream-sync.sh) is an optional
  local Claude Code review of a sync worktree. It uses your own login, can only
  read and search files, posts nothing and writes `review.md`. The review is
  advisory and cannot approve a PR.
- [publish-upstream-sync.sh](scripts/publish-upstream-sync.sh) pushes the sync
  branch without force and opens the draft PR.
  [upstream-series-issue.sh](scripts/upstream-series-issue.sh) creates or
  updates the issue about newer series. These two are the only scripts that use
  `gh`. They take the repository from `origin`, refuse `fluent/fluent-bit`, and
  accept `--dry-run`. Run one for real only when asked to publish.
- `merge` builds the result as git objects in a temporary repository. It does
  not change the working tree, index or branches of the caller. Everything the
  other scripts create (branch, worktree, output directory) is new.
- The workflows only call these scripts, and the daily schedule is not enabled
  yet. See [Upstream Release Sync](.github/workflows/README.md#upstream-release-sync)
  and [PR Upstream Sync Check](.github/workflows/README.md#pr-upstream-sync-check).
  The workflow can be started by hand, and is a dry run unless that is turned off.
- Commit, push and PR creation each require explicit permission. Commit only
  the relevant paths, use Conventional Commits, sign commits and sign off with
  `git commit -s`. Do not include attribution footers. PR descriptions should
  concisely explain what changed and why, without verification logs.

### Doing a sync

Two worktrees are involved. Run `sync-upstream.sh` from an up to date worktree
of `main`, made as the rules at the top of this file say. It has the scripts and
`upstream-tracking.json`. The script creates a second worktree, for the sync
branch `sync/upstream-<branch with / as ->-<version>`. That one is based on the
target branch, so on an LTS branch it may not contain the scripts at all. Run
`verify`, the review and publish with the scripts of the first worktree, by
absolute path, against the sync worktree. The script prints these commands in
full at the end of its run, with this run's values.

`check`, `verify`, the review and `sync-upstream.sh` need network access to the
upstream repository (`UPSTREAM_URL`). Only publishing and the issue script need a
GitHub login. Committing and pushing still need the explicit permission that the
rules at the top of this file require.

1. In the first worktree, `git fetch origin` (the script does not fetch, and
   reads `origin/<branch>`), then
   `scripts/sync-upstream.sh [--branch BRANCH] [--version VERSION]`. Without
   `--version` it takes the newest release of the branch's series, or says that
   there is nothing to sync. It prints `Base:` (the commit of `origin/<branch>`
   that it read, with its date, so that a stale fetch shows), `Worktree:`,
   `Output:` (a directory with `merge.json`), `Commit:` and the commands below.
2. The sync commit is titled `feat: update to upstream <version>`, has one parent
   and `Upstream-From:` and `Upstream-To:` trailers, and updates
   `source/oss_version.txt`. Its hash is the `commit` field of `merge.json` in
   the output directory. Do not amend or rewrite it: `verify` finds the sync
   through these trailers and compares the result with its parent.
3. If anything needs a decision, the commit contains `upstream-sync-todo.txt`
   in the repository root, with one line per item: `conflict:` for an
   unresolved conflict and `untested:` for a changed area without a test.
   Conflicted files keep their conflict markers, or keep our version, as the
   report says. Files that the sync kept deleted, or kept in the file type that
   we chose, are listed in `merge.json`, the report and the PR body. Resolve each item in later
   commits on the sync worktree's branch. Remove its line when it is dealt with,
   explain the decision in the commit message (including a decision to keep our
   version or to add no test), and delete the file when it is empty.
4. Check the sync whenever you like:
   `python3 <first worktree>/scripts/upstream_sync.py verify --repo <sync worktree>`.
   It fails while `upstream-sync-todo.txt` exists or conflict markers
   remain, if `source/oss_version.txt` is not the target, and if an upstream
   change to a file we had not modified, a deletion or a new file is missing.
   It only warns when a later commit differs from the merge result, as that
   may have dropped a change. A conflicted file whose real content has lines
   that start with `<<<<<<< ` or `>>>>>>> ` cannot pass `verify`, which cannot
   tell them from conflict markers: say so in the PR, as the check stays red
   while such a line is in the file.
5. Optionally review it with Claude Code, read-only and with your own login:
   `<first worktree>/scripts/review-upstream-sync.sh --worktree <sync worktree> --output <directory outside the worktree>`.
   It writes `review.md` there. The review is a starting point, not a decision.
6. Publish, when asked to. First a dry run, which pushes nothing and changes
   nothing on GitHub, then the same command without `--dry-run`:
   `<first worktree>/scripts/publish-upstream-sync.sh --branch <branch> --version <vX.Y.Z> --commit <commit from merge.json> --output <Output: directory> --dry-run`.
   It pushes exactly the sync commit to a new `sync/upstream-...` branch, without
   force, and opens a draft PR labelled `upstream-sync` and `build-packages`
   that lists the work left. It does not push later commits. It refuses a branch
   of that name on origin that is not this sync unchanged, so do not push the
   branch by hand before publishing. Such a branch without a PR also makes the
   scheduled run fail, until its PR is opened by hand or the branch is deleted.
7. Push later commits, made before or after publishing, with a plain
   `git -C <sync worktree> push origin sync/upstream-<branch>-<version>`, never
   forced. After publishing they go up as a fast-forward. The automation never
   pushes to a sync branch after creating it.
8. When `verify` passes, locally and in the `PR - Upstream sync complete` check
   (it runs on every push to a sync branch, and is not a required check yet),
   mark the PR ready. Cubic reviews it then, using [cubic.yaml](cubic.yaml), and
   its findings are handled as for any other PR.
9. Merge it like any other PR, after the merge gate at the top of this file.
   Squash merging is fine: the baseline is recorded in `source/oss_version.txt`,
   and the `Upstream-From` and `Upstream-To` trailers are only read from the
   history of the sync PR's own head. The squash commit's title gets ` (#N)`,
   so it is not taken for a sync commit later.

A sync PR that the workflow opened is continued the same way, from step 3.
In the first worktree, `git fetch origin sync/upstream-<branch>-<version>`, then
add a worktree for it, made as the rules at the top of this file say:
`git worktree add <directory> -b sync/upstream-<branch>-<version> origin/sync/upstream-<branch>-<version>`.
Resolve the items in that worktree, verify and push as in steps 4 and 7. The
report is an artifact of the workflow run that the PR links; to write it
locally, run
`python3 <first worktree>/scripts/upstream_sync.py areas --repo <sync worktree> --commit <sync commit> --output <directory>`.

If a patch release sync of `main` is merged while a PR that moves `main` to a
new series is open, the series change no longer starts from the baseline of
`main`. Close that PR and run the sync for the new series again with
`scripts/sync-upstream.sh --branch main --version <V>`, carrying over the
resolutions of the closed PR.

### Moving `main` to a new series

Only `main` can move to a newer series, and only by a deliberate decision. Run
`scripts/sync-upstream.sh --branch main --version <V>` with a published stable
release `<V>` in a later series. The script passes `--series-change` to `merge`
and updates the series in `upstream-tracking.json` in the sync commit. LTS
branches only accept versions in their own series. Review that PR with extra
care, since all changes between the two series arrive together. A branch
whose baseline is not in its tracked series fails `check`, so fix the file
or the baseline first.

### Applying and recording changes

- Preserve downstream branding, custom plugins, hardening, package naming and
  build settings. Do not replace `source/` wholesale with an upstream checkout.
  A sync keeps our agent version lines in `CMakeLists.txt`, keeps files we
  deleted deleted and keeps a file type that we chose where upstream's differs
  (such as our `README.md` symlink). Each of these is listed in the report:
  check that the result is intended. When only upstream changed a file's type,
  the sync takes it for a file we did not change, and lists a conflict for a
  file whose content we changed.
- Review packaging, version and workflow changes individually; do not blindly
  import upstream versions of downstream configuration.
- Keep vendored libraries under `source/lib` aligned with the selected upstream
  baseline. Do not patch dependency internals to resolve review findings; track
  them for an upstream dependency update.
- Every changed area needs a test or a recorded reason. Put tests for upstream
  changes in `testing/bats/tests/integration/plugins/upgrade-<version>.bats`
  with the `upgrade` tag, like
  [upgrade-5.1.5.bats](testing/bats/tests/integration/plugins/upgrade-5.1.5.bats),
  and C-level behaviour in the internal or runtime tests. Each test names the
  upstream change it covers. A test for behaviour that must not change also runs
  against the agent from before the sync and must pass on both. A test for a fix
  or a new feature must fail on the agent from before the sync, where that can be
  run. Keep new upstream tests and make them run in our builds. Record any that
  cannot run, with the reason, in the commit message that deals with its area
  (the one that removes the area's todo line, if it has one) and in the PR. Downstream features (branding, disabled plugins,
  hardening defaults and our own plugins) always need a passing test. See
  [testing/bats/README.md](testing/bats/README.md).
- For every additional backport, record its full upstream commit SHA, commit
  URL, associated PR or issue when available, why it is needed, and any local
  adaptation. Use an `Upstream-Ref:` commit-body line when committing a backport.
  Distinguish upstream fixes from downstream-only changes. The `candidates`
  subcommand lists fixes in later series that no `Upstream-Ref:` names.
- `source/oss_version.txt` is updated by the sync commit. Do not edit it by
  hand, and do not take it as proof that the sync is complete: `verify` is.
- [setup-code.sh](scripts/setup-code.sh) applies configured downstream patches
  and rewrites Agent version/branding; it is not an upstream downloader. Check
  [patches-agent.files](patches/patches-agent.files) before running it on a
  maintained source tree to avoid reapplying changes.

### Build and test verification

- Treat [unit-tests.yaml](.github/workflows/unit-tests.yaml) and the reusable
  package workflows as the current source of truth for dependencies, compiler
  options and commands. Start with focused regression tests, then build and run
  all feasible internal/runtime tests for an upstream upgrade.
- Run separate coverage and ASan/UBSan configurations. Match CI's Debug build,
  test switches, shared-library/backtrace settings, sanitizer debug compression
  and coverage coroutine stack size. Record differences from CI rather than
  claiming an incremental local build is an identical clean reproduction.
- CTest on Linux currently uses `source/build` as a working directory even for
  out-of-tree builds. Inspect generated test definitions and isolate test output
  so runs cannot overwrite existing fixtures or another task's files.
- Repeat flaky cases under the relevant configuration. Prefer existing bounded
  waits for expected callback results and synchronized counters over fixed
  sleeps, arbitrary timeout increases or disabling tests. Preserve assertions.
- Always build any change that could affect Windows natively in an isolated local
  Windows VM, with the workflow's vcpkg triplet and features, before reporting it
  as verified. Use the VM defined in [dev/windows](dev/windows/README.md), and
  report a different Visual Studio version: that page lists how the VM can differ
  from the CI runner. This covers shared sources, headers, CMake files and
  upstream syncs, not only Windows-specific code. If no VM is usable, say so and
  ask; do not leave it to CI silently. A focused test build is not proof
  of a production Release build: verify default IPO, package generation and
  post-package tests separately. Report which ZIP/MSI/EXE formats were tested.
- Preserve `run-tests` across Linux, macOS and Windows package workflows.
  Tagged release builds disable it; branch/PR builds retain testing. Linux
  currently gates CentOS 6 checks, Windows gates winevtlog regression tests,
  and macOS accepts the input without consuming it.
- For workflow edits, update the workflow README, run the repository formatter,
  and lint with `jactionlint`. Do not change unrelated action pins.

### Checking upstream before writing fixes

Before writing any patch (test fixes, source bug fixes, or build changes),
check whether upstream has already resolved the issue:

1. Fetch the upstream remote: `git fetch upstream master --no-tags -q`
2. Inspect the commit log for the affected file since the current baseline:
   `git log upstream/master --oneline -- <path>`
3. If a relevant commit exists, read its diff and adopt the upstream approach
   directly (using `git show <sha> -- <path> | patch -p1`). Record the upstream
   SHA in the commit body with an `Upstream-Ref:` line.
4. Only write a downstream-only fix if no upstream resolution exists or the
   upstream approach is incompatible with the downstream tree. Document why.

This avoids reinventing solutions that upstream has already reviewed and
validated, keeps the diff minimal and easier to review, and reduces divergence
at the next sync.

### CI failures, review and handoff

- Inspect checks for the exact PR head SHA and the failed job logs. Distinguish
  configure/build/link failures from test assertions, sanitizer runtime reports
  and coverage-generation failures. Skipped reports are not a coverage threshold
  failure.
- Identify the actual runner from the jobs API, not just a workflow fallback.
  Compare OS, compiler, CMake, linker, flags, parallelism, disk, memory and swap.
  For self-hosted runners, consult the matching configuration in
  `patrick-stephens/homelab`. Collect resource telemetry at failure when needed;
  do not infer disk exhaustion or a linker bug from an unsupported relocation.
- When review handling is requested, read inline threads and review summaries.
  Fix valid findings within scope; explicitly track deferred upstream issues
  with source links. Do not resolve a thread as fixed without verification.
- Finish with the upstream range, each additional fix and its provenance, actual
  build/test results, untested platforms, remaining failures/review findings and
  whether anything was committed or pushed. Keep unresolved diagnostics and
  requested deliverables; clean up only task-owned temporary files.
