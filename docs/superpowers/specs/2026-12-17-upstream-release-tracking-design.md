# Upstream release tracking design

Issue: <https://github.com/telemetryforge/agent/issues/62>

## Intent

Each supported branch follows an upstream Fluent Bit release series that we have explicitly chosen as stable. We do not follow the latest upstream release: its timing can be driven by other concerns, such as a conference date, while enterprise customers need stability and security.

Automation should make staying current within a chosen series routine, and make moving to another series a deliberate, well-supported decision.

## Goals

- Open a PR automatically when upstream publishes a patch release in a branch's chosen series.
- Report newer minor and major releases in one issue, without opening a PR.
- Let us start an upgrade of `main` to a version we pick, including a new minor or major.
- Never report a sync as complete when upstream changes are missing.
- Run the whole sync locally with the same scripts. CI is a convenience, not a requirement.
- Test every changed area that existing agent tests and new upstream tests do not cover.
- Use AI to review a sync and highlight risk: Cubic on the PR, and Claude locally.
- Document the curated release policy for users and the process for maintainers.
- Cover the scripts with tests.

## Non-goals

- Merging sync PRs automatically.
- AI writing code, resolving conflicts or approving changes.
- Creating backport PRs automatically. The automation only lists candidates.
- Changing the agent's own version or release schedule. Monthly LTS releases have [their own design](2026-12-17-lts-release-schedule-design.md).
- Calling a paid model API from CI.
- Creating `release/26.10-lts` and adding it to the existing release and LTS update workflows. That is separate work, which the tracking of 26.10 depends on.

## What would make this a failure

- A PR that looks complete but has silently lost upstream or downstream changes.
- Automation overwriting commits someone has pushed to a sync branch.
- A stream of repeated issues, comments or PRs that people learn to ignore.

## Current state (17 Dec 2026)

| Branch | Baseline | Latest in series | Trial merge result |
|---|---|---|---|
| `main` | v5.1.5 | v5.1.5 | Nothing to do |
| `release/26.4-lts` | v4.1.0 | v4.1.2 | 3 content conflicts, 1 of them only the version number |
| `release/25.10-lts` | v4.0.13 | v4.0.14 | 1 content conflict, only the version number |

`release/26.12` also exists, on v4.2.8, the latest 4.2 release. v26.12.4 was released from that line on 17 Dec 2026. 26.10 remains the LTS and is not replaced by 26.12 (17 Dec 2026). The README lists it as active on `main`, but there is no `v26.10.*` tag or 26.10 branch yet, and `main` has moved from 4.2 to 5.1. 26.10 follows upstream 4.2 (17 Dec 2026), on a new `release/26.10-lts` branch created from `release/26.12`. `release/26.12` itself is a regular release line and is not tracked.

The newest upstream release is v5.2.2. A trial merge of it into `main` gave 27 content conflicts out of 108 in total. With the rules below, a prototype left 27 conflicts for v5.2.2, 2 for v4.1.2 and none for v4.0.14. These trials only tested the text merge, not a build.

- `scripts/sync-upstream-patches.sh` updates `source/oss_version.txt` and exits successfully even when patches failed. It can miss renames and deletions. PRs #277 and #427 needed manual reconciliation.
- `scripts/create-sync-pr.sh` can force-push and writes a long PR description.
- On `main`, 586 files are modified relative to v5.1.5, but 329 of them differ only in file mode. Git merges those without conflicts.
- The weekly `cron-lts-update-branches.yaml` run, which copies `.github/` and `scripts/` from `main` to the LTS branches, has been failing. Its script was changed on 17 Dec 2026 and has not had a scheduled run since.
- Upstream publishes many `wasm-browser-*` prereleases, which must be ignored.
- The upstream 4.0 and 4.1 series appear to have ended at v4.0.14 and v4.1.2, so later fixes for the LTS branches will mostly be backports.

## Approaches considered

1. **Three-way merge, AI reviews only (chosen, 17 Dec 2026).** The reviews are by Cubic and local Claude runs, not a model API in CI. Handles renames and deletions, and allows the result to be checked against upstream. Conflicts are still resolved by hand.
2. **Three-way merge, AI also resolves conflicts.** Saves more work, but plausible wrong fixes in C code are hard to spot and the AI would need write access. It can be added later.
3. **Harden the patch script, AI reviews only.** The smallest change, and it keeps one commit per upstream change. It still struggles with renames and deletions, and those commits are squashed on `main` anyway.

## Design

### Tracking file

`upstream-tracking.json` in the repository root, read from `main` for all branches. The workflow reads it from the ref it runs on: that is `main` for a scheduled run, and a manual run started from another ref uses that ref's file and scripts, which is how a change to them is tried out:

```json
{
  "branches": {
    "main": { "series": "5.1" },
    "release/26.10-lts": { "series": "4.2" },
    "release/26.4-lts": { "series": "4.1" },
    "release/25.10-lts": { "series": "4.0" }
  }
}
```

- A series is always `major.minor`.
- The version a branch currently has stays in that branch's `source/oss_version.txt`.
- The tracking file is the record of which series we have chosen. Changing it is a reviewed PR.
- A listed branch must exist, so the `release/26.10-lts` entry is added once that branch has been created.
- If a branch's baseline is not in its series, the check fails with a clear message.

### Finding releases

A script compares each branch with the published upstream releases:

- Only published, non-draft, non-prerelease releases whose tag is `vX.Y.Z` count. Four-part tags such as `v4.2.3.1` are ignored by the automatic check.
- Versions are compared numerically, so v5.0.10 is newer than v5.0.9.
- For each branch it reports the newest patch release in the series, if newer than the baseline, and the newest release of any later series.
- A failed or empty upstream response is an error, never "nothing to do".

### Merging

`scripts/upstream_sync.py merge` merges one release into one branch:

- The merge base is the upstream tag named in the branch's `source/oss_version.txt`, "ours" is the branch's `source/` tree, and "theirs" is the target tag.
- It works in a temporary repository and builds the result as git objects. It does not change the caller's working tree, index or branches. Its output is a commit and a report.
- Building the commit directly also means ignored files are included, so `add-ignored-files.sh` is not needed for a sync.

Rules, applied in this order:

| Case | Result |
|---|---|
| Agent version lines in `CMakeLists.txt` | Ours are kept |
| File we deleted and upstream changed or renamed | Stays deleted, listed in the report |
| New upstream file in a directory we deleted entirely | Stays deleted, listed in the report |
| File we kept, which upstream moved into a directory we deleted entirely | Ours is kept at its old path, listed as unresolved |
| Other new upstream file | Added |
| File type that we chose differs, such as our `README.md` symlink | Ours is kept, listed in the report |
| File type that only upstream changed | Taken for a file we did not change; a conflict, listed as unresolved, for a file whose content we changed |
| Text conflict | Conflict markers are left in the file, listed as unresolved |
| File we changed and upstream deleted or renamed, binary conflict, or any other conflict | Ours is kept, listed as unresolved |

If anything needs a decision, the commit includes `upstream-sync-todo.txt` in the repository root, with one item per line. It lists unresolved conflicts and untested areas (see Testing the upstream changes). Whoever deals with an item, including by deciding to keep ours, removes its line and explains why in the commit message, and deletes the file when it is empty. This makes every decision visible in the PR history, including for conflicts that leave no markers.

The commit also updates `source/oss_version.txt`. This does not claim that the sync is finished: the verification below blocks the PR until it is.

### Verification

`scripts/upstream_sync.py verify` runs in the merge job and again on every push to a sync PR, so it also covers manual conflict resolution. It compares the result with the old baseline, the target release and the branch before the sync.

It fails when:

- `upstream-sync-todo.txt` still exists;
- a file that the merge reports as conflicted still contains conflict markers;
- `source/oss_version.txt` does not name the target version;
- a file we had not modified still has its old baseline content although upstream changed it;
- a file that upstream deleted, and we had not modified, is still present;
- a new upstream file that the rules would add is missing.

It repeats the merge and warns, without failing, when:

- a file that merged cleanly differs from the merge result, because a later commit may have dropped an upstream or downstream change;
- a conflicted file is identical to our version before the sync, because the upstream change may have been dropped.

`verify` cannot judge a manual resolution: a conflicted file without markers that differs from our old version passes, even if the resolution dropped part of upstream's change. That is left to the reviews, which get the list of conflicts and the upstream diff for the files that the branch had also modified. That diff does not cover every conflict: a file that upstream moved into a directory we deleted, for example, is only in the list.

### Testing the upstream changes

The aim is to lower the risk of taking the upstream changes, so tests are part of the sync PR.

For each sync, the report groups the upstream changes into areas: one per plugin, and one per core source file or module. Documentation, upstream CI, vendored libraries and plugins we do not build are listed separately and need no tests by default. For each remaining area it shows:

- the upstream commits, and any new or changed configuration options;
- the upstream tests added or changed in the same range;
- the existing agent tests that use that plugin or area.

An area with neither kind of test is added to `upstream-sync-todo.txt`. Someone then adds a test, or records why none is needed. This matches tests to areas by name, so it finds missing tests but does not prove that an existing test is good enough. The reviewer still judges that.

Rules for the tests:

- They go in `testing/bats/tests/integration/plugins/upgrade-<version>.bats` with the `upgrade` tag, like the existing `upgrade-5.1.5.bats`. C-level behaviour goes in the internal or runtime tests.
- Each test names the upstream change it covers.
- A test for behaviour that must not change is also run against the agent from before the sync, and must pass on both.
- A test for a fix or new feature must fail on the agent from before the sync, where that can be run.
- New upstream tests are kept and must run in our builds. One that we cannot run is listed in the report with the reason.

Downstream features always need a passing test after a sync, whatever upstream changed: branding, disabled plugins, hardening defaults and our own plugins. Gaps in those tests are filled before the first sync.

The LTS branches have fewer tests than `main`, and the weekly update does not copy `testing/`. The helpers and the tests that apply are added to each LTS branch before its first sync.

### Running locally

`scripts/sync-upstream.sh` runs the whole process on a workstation, and CI calls the same scripts:

1. Find the release to take, or use the version given.
2. Merge it and put the result on a new branch in a new git worktree. The current checkout is not touched.
3. Write the report and the list of untested areas.
4. Run the verification. It can be run again at any time while conflicts are being resolved.

It needs only git, standard command line tools and access to the upstream repository on GitHub. It needs no GitHub login, secrets or CI run. It never pushes. Publishing is a separate script that must be started explicitly, and only that one needs a GitHub login.

### Workflows

**`cron-upstream-releases.yaml`** runs daily and by manual dispatch. Manual inputs:

- `branch`: a tracked branch. Empty by default, which means every tracked branch, as in a scheduled run.
- `version`: an upstream release, only together with `branch`. Empty means the normal check.
- `dry-run`: on by default, as in the other maintenance workflows. It produces the report without creating a PR or issue.

A manual version must be newer than the baseline and must be a published stable release. For `main` it can be in any later series, and the PR then also updates the series in `upstream-tracking.json`. LTS branches only accept versions in their own series. The local script follows the same rules.

A missed daily run does no harm, because the next one finds the same release. A run first lists the branches to sync, then checks and merges each branch in its own job, so that every tracked branch gets its PR and one failing branch does not stop the others. Jobs are separated by access:

1. **Check and merge:** read-only, no secrets. Produces the commit as a git bundle, plus the report, per branch.
2. **Publish:** has the existing CI token. Pushes the branch without force and opens the PR, per branch.

The issue about newer series is updated once per run, after the branches.

**`pr-upstream-sync.yaml`** runs on every PR. It runs the verification script when the branch starts with `sync/upstream-`, and passes straight away otherwise. This lets its check be required by branch protection without holding up other PRs. Making it required on each tracked branch is a settings change. (by hand)

### Pull requests

- Branch: `sync/upstream-<base branch>-<version>`, with `/` in the base branch replaced by `-`.
- Title: `feat: update to upstream <version>`.
- Labels: `upstream-sync`, and `build-packages` so that packages are built and tested.
- Always opened as a draft. Someone marks it ready after review.
- The description says what changed and why, links the upstream comparison and release notes, and lists unresolved conflicts. Long lists go in the report, attached to the workflow run.
- If a branch or PR for that version exists, open or closed, the scheduled check does nothing.
- If an older sync PR for the same series is open for the same base branch, a new patch release adds one comment to it and no second PR is opened. An open upgrade to another series does not hold back patch releases.
- The automation never pushes to a sync branch after creating it, so it cannot overwrite manual work.

### Newer release issue

One open issue, labelled `upstream-sync`, lists newer upstream series and is updated in place. If it is closed, it is only reopened when a series appears that it did not list. A new patch release in a series it already lists updates the text without reopening it, so that the issue does not become a stream that people learn to ignore.

It links the release notes and explains how to start the upgrade manually. It also has a section of fixes to consider backporting for each tracked branch:

- Candidates come from upstream commits in later series, matched by keywords such as CVE, overflow, use-after-free, leak and crash, that are not already recorded in the branch by an `Upstream-Ref`.
- The local Claude review can be used to sort the list. The issue itself is produced without AI.
- The repository is public, so the list is worded neutrally and only links public upstream commits. It does not say that a branch is vulnerable or how a problem could be exploited.

### AI review

Both reviews are advisory. They cannot approve a PR.

**Cubic, on the PR.** Cubic already reviews our PRs at no cost, so CI needs no model key. Its findings are fixed or answered before merging, as for every other PR. A `cubic.yaml` in the repository root points it at the parts of a sync that matter: conflicts, files that we have also modified, and changed defaults. Cubic reads that file only from the default branch, and does not review drafts by default, so it reviews a sync PR once it is marked ready.

**Claude, locally.** `scripts/review-upstream-sync.sh` runs the installed Claude Code command on the local sync worktree, with the user's own login. It can be used before anything is pushed.

- It is given the report, the unresolved conflicts, the upstream diff of files that we have also modified, and the list of untested areas.
- It reports risky conflicts and what each side intended, downstream behaviour that may have been lost, upstream changes to defaults or configuration, and missing tests.
- Upstream text is treated as untrusted, so Claude can only read and search files in this run. It cannot edit, run commands or use the network.
- The result is written to a local file. Nothing is posted to GitHub.
- If Claude Code is not installed, the script says so. No other step depends on it.

### Existing scripts

- `upstream_sync.py` and `sync-upstream.sh` replace `sync-upstream-patches.sh` and `create-sync-pr.sh` for release upgrades, and both old scripts are removed with their tests. Individual backports follow the process in `AGENTS.md`.
- The scripts can be run locally with the same result as in CI.

### Documentation

- `README.md`: a short section on the curated release policy, and the upstream series of each version in the support matrix. The 26.10 row points to `release/26.10-lts` once it exists.
- `AGENTS.md`: the upgrade section describes the new scripts and drops the warnings about the old ones.
- `.github/workflows/README.md` and `.github/workflows/AGENTS.md`: the new workflows.

Draft policy text for `README.md`:

> Each Telemetry Forge Agent release is built on an upstream Fluent Bit series that we have chosen for its stability. We do not automatically move to the latest upstream release. Patch releases in the chosen series are picked up automatically and reviewed before we merge them. Moving to a newer series is a deliberate decision, made after review and testing. LTS versions stay on their series for their whole lifetime, and we backport important fixes when upstream no longer releases for that series.

## Testing the tooling

Tests use bats in `scripts/tests`, with small local repositories and stubbed network tools, like the existing ones. They run in the existing `PR - Release script tests` job.

- **Finding releases:** prereleases and other tags are ignored, numeric ordering, no new release, a newer series, an API failure, and a baseline outside its series.
- **Merging:** every row of the rules table, a clean merge, and the caller's working tree left unchanged.
- **Verification:** each failure and the warning, plus correctly resolved conflicts passing, with and without markers.
- **Publishing:** an existing branch, an open older PR, a closed PR, and no force-push.
- **Untested areas:** a plugin with an upstream test, with an agent test, with neither, and one we do not build.
- **Running locally:** works without a GitHub login, leaves the current checkout unchanged and never pushes.
- **Local review:** Claude Code missing, a failed run, and read-only access, using a stub command.

Before the schedule is enabled, I run a dry run for each branch and compare the reports with the trial results above.

## Rollout

1. Scripts, their tests, the tracking file and documentation. From here a sync can be done entirely locally.
2. Workflows with manual runs only. Dry-run every branch and compare with the local result.
3. Get the workflows, scripts and tests onto the LTS branches, because a PR check only runs if it exists on the PR's branch. This needs `cron-lts-update-branches.yaml` to work again, or one direct PR per branch.
4. Make the sync check required on each tracked branch. (by hand)
5. Open the v4.0.14 PR as the first real sync, with its tests.
6. Enable the daily schedule.
7. Add the backport candidates to the issue.

`release/26.10-lts` is added to the tracking file once the branch exists, at any point after step 1.

## Left to the builder

- Script languages and internal structure, within the repository's conventions.
- The report format.
- The time of the daily run, the exact keyword list.
- The wording of the local review prompt.
