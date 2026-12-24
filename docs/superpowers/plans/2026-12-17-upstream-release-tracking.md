# Upstream Release Tracking Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Merge releases of each branch's chosen upstream series through reviewed, tested PRs, with every step also runnable locally.

**Architecture:** `scripts/upstream_sync.py` holds the logic as subcommands that work on git objects in a temporary repository. Thin bash scripts run it locally, publish a PR, and start a local Claude review. Workflows only call these scripts.

**Tech Stack:** Python 3 standard library, git plumbing, bash, bats, GitHub Actions.

**Spec:** [upstream-release-tracking-design.md](../specs/2026-12-17-upstream-release-tracking-design.md)

## Global Constraints

- Nothing merges automatically and nothing force-pushes.
- Only `publish-upstream-sync.sh` and `upstream-series-issue.sh` may need a GitHub login. No other script uses `gh`.
- Python uses only the standard library. Scripts run on Linux and macOS.
- Only tags matching `^v[0-9]+\.[0-9]+\.[0-9]+$` count as releases, compared numerically.
- Text in workflows, documentation and commits has no emojis and no em dashes.
- Workflow changes follow `.github/workflows/AGENTS.md`: harden-runner first, actions pinned by SHA, README updated, `./scripts/format-yaml-files.sh` run, `jactionlint` and zizmor clean.
- Commits are signed, signed off (`git commit -s`), use Conventional Commits and have no AI attribution. Commit only once I have allowed commits for this work.
- Run all tests with `bats scripts/tests`.

## Review Focus

1. A path with spaces or non-ASCII characters must survive the merge unchanged (Task 2).
2. The base branch is merged into the sync branch later: verification must still compare against the branch before the sync (Task 3).
3. Re-running a sync when its branch or worktree exists must stop with a message and change nothing (Task 5).
4. A shallow clone or missing upstream tag must fail clearly, not report "nothing to do" (Tasks 1 and 3).
5. A file we renamed and upstream changed must get the upstream change, not be treated as deleted (Task 2).

## Files

| File | Responsibility |
|---|---|
| `upstream-tracking.json` | The chosen series per branch |
| `scripts/upstream_sync.py` | `check`, `merge`, `areas`, `verify`, `candidates` |
| `scripts/sync-upstream.sh` | Whole local sync in a new worktree |
| `scripts/publish-upstream-sync.sh` | Push the branch and open the draft PR |
| `scripts/upstream-series-issue.sh` | Create or update the issue about newer series |
| `scripts/review-upstream-sync.sh`, `scripts/upstream-sync-review.md` | Local Claude review and its prompt |
| `cubic.yaml` | Sync instructions for Cubic |
| `.github/workflows/cron-upstream-releases.yaml`, `pr-upstream-sync.yaml` | CI entry points |
| `scripts/tests/upstream-sync.bats`, `upstream-sync-scripts.bats` | Tests |

Every subcommand takes `--repo PATH` (default: the repository of the script) and `--upstream URL` (default `https://github.com/fluent/fluent-bit.git`, or `$UPSTREAM_URL`). Errors go to stderr as `ERROR: ...` with exit status 1.

---

### Task 1: Tracking file and release check

**Files:** Create `upstream-tracking.json`, `scripts/upstream_sync.py`, `scripts/tests/upstream-sync.bats`.

**Interfaces:**
- Produces: `upstream_sync.py check [--branch B] [--version V] [--remote origin]`, which prints JSON:
  `[{"branch","series","baseline","target","newer_series":["v5.2.2"],"series_change":false}]`. `target` is `null` when up to date. `newer_series` has the newest release of each later series.
- Produces: bats helper `new_upstream`, which makes a local upstream repository with given tags, in the style of `upstream_commits` in `maintenance-scripts.bats`.

`upstream-tracking.json` starts with `main` 5.1, `release/26.4-lts` 4.1 and `release/25.10-lts` 4.0, in the format from the spec. 26.10 is added when its branch exists.

The check reads tags with `git ls-remote --tags`, then confirms each chosen tag at `$UPSTREAM_API/releases/tags/<tag>` (default `https://api.github.com/repos/fluent/fluent-bit`) without a login, using `GH_TOKEN` if set. A 404, draft or prerelease moves on to the next lower tag. Any other failure is an error. Tests point `UPSTREAM_API` at a `file://` folder.

- [ ] **Step 1: Write the failing tests**, each asserting on the JSON with `jq`:

| Test | Upstream tags, baseline | Expected |
|---|---|---|
| picks the newest patch numerically | v5.0.9 v5.0.10, v5.0.8 | `target` v5.0.10 |
| ignores other tags | v5.0.8 v5.0.9-rc1 v5.0.8.1 wasm-browser-abc, v5.0.8 | `target` null |
| reports later series without a target | v5.1.5 v5.2.0 v5.2.2 v6.0.0, v5.1.5 | `target` null, `newer_series` v5.2.2 v6.0.0 |
| skips a prerelease | v5.1.6 marked prerelease, v5.1.5 | `target` null |
| manual version on main in a later series | `--version v5.2.2` | `target` v5.2.2, `series_change` true |
| manual version on an LTS branch in a later series | `--version v4.2.8` | status 1, message names series 4.1 |
| manual version not newer than the baseline | `--version v5.1.4` | status 1 |
| baseline outside the series | series 5.1, v4.2.8 | status 1, message names both |
| upstream unreachable, no tags, or API error | | status 1, no JSON |

- [ ] **Step 2:** Run `bats scripts/tests/upstream-sync.bats`. Expected: all fail, script not found.
- [ ] **Step 3:** Implement `check`.
- [ ] **Step 4:** Run the tests. Expected: all pass.
- [ ] **Step 5:** Run `python3 scripts/upstream_sync.py check`. Expected today: 25.10 gets v4.0.14, 26.4 gets v4.1.2, `main` gets null with v5.2.2 as a newer series.
- [ ] **Step 6:** Commit: `feat(sync): track a chosen upstream series per branch`.

### Task 2: Merge

**Files:** Modify `scripts/upstream_sync.py`, `scripts/tests/upstream-sync.bats`.

**Interfaces:**
- Consumes: `check` rules for valid versions.
- Produces: `upstream_sync.py merge --branch REF --version V [--series-change] --output DIR`. Writes the sync commit into the repository's object store without touching refs, index or working tree. Writes `DIR/merge.json`:
  `{"commit","parent","from","to","conflicts":[{"path","kind","markers"}],"kept_deleted":[],"kept_type":[]}`.
- Produces: the commit message `feat: update to upstream V`, with trailers `Upstream-From:` and `Upstream-To:`. The commit has one parent, `REF`.

The merge runs on three file lists (path to mode and blob) from `git ls-tree -rz`, adjusted before git merges them. This order was prototyped against the real branches:

1. Find our renames and upstream's renames with `git diff -M -l0 --name-status -z` from the base.
2. `gone` is every base path that we do not have and did not rename. Remove `gone` from base and target.
3. Remove from the target each new path that upstream renamed from a `gone` path, or that is in a directory that the base has and we have no files in. If upstream renamed such a path from a file that we still have, put the base version of the old path back in the target and record a conflict for the old path with kind `moved into deleted directory` and `markers` false.
4. `kept_deleted` is every removed target path that differed from the base.
5. Where our file type differs from the target's (first three digits of the mode), use our entry in base and target, and add it to `kept_type`.
6. Copy our three `set(FLB_VERSION_(MAJOR|MINOR|PATCH) N)` lines into base and target `CMakeLists.txt`.
7. Build three trees with a temporary index, wrap them in unsigned commits with the base as parent of both, and run `git -c merge.renameLimit=0 -c merge.directoryRenames=false merge-tree --write-tree -z`. Wrapping is needed because git 2.43 does not accept trees.
8. For a conflict without markers, use our file. If the result has a path that is in neither side, use our files for that conflict.
9. Put the tree back under `source/`, set `oss_version.txt`, and add `upstream-sync-todo.txt` when there are conflicts, as lines `conflict: <path> (<kind>)`. With `--series-change`, update the series in `upstream-tracking.json`.

The final commit uses the configured git identity and has a `Signed-off-by` line for it. `git commit-tree` ignores `commit.gpgsign`, so pass `-S` when that setting is on.

- [ ] **Step 1: Write the failing tests.** One per row, with a small upstream repository:

| Test | Expected in the result |
|---|---|
| clean change | upstream content, no todo file, `oss_version.txt` is the new version |
| agent version against upstream version | our three version lines, no conflict |
| we deleted, upstream changed | still absent, in `kept_deleted` |
| we deleted, upstream renamed | both paths absent |
| new file in a directory we deleted | absent, in `kept_deleted` |
| new file elsewhere, including one matched by `.gitignore` | present |
| our symlink against upstream's file | still a symlink, in `kept_type` |
| text conflict | markers in the file, line in the todo file |
| we changed, upstream deleted | our file, line in the todo file, `markers` false |
| binary conflict | our bytes, line in the todo file |
| we renamed, upstream changed | our path has the upstream change |
| `dir with space/naïve.c` changed upstream | changed, path intact |
| executable bit changed by us, content by upstream | both kept |
| commit details | one parent, both trailers, `Signed-off-by`, signed only when `commit.gpgsign` is on |
| series change | `upstream-tracking.json` has the new series for that branch |
| caller state | `git status --porcelain`, `git for-each-ref` and `HEAD` are the same before and after |

- [ ] **Step 2:** Run the tests. Expected: the new ones fail.
- [ ] **Step 3:** Implement `merge`.
- [ ] **Step 4:** Run the tests. Expected: all pass.
- [ ] **Step 5:** Run it for all three branches against real upstream. Expected conflicts, as prototyped: v4.0.14 none; v4.1.2 two (`plugins/in_splunk/splunk_prot.c`, `src/flb_reload.c`); v5.2.2 on `main` 27. Explain any difference before continuing.
- [ ] **Step 6:** Commit: `feat(sync): merge an upstream release with a three-way merge`.

### Task 3: Verify

**Files:** Modify `scripts/upstream_sync.py`, `scripts/tests/upstream-sync.bats`.

**Interfaces:**
- Consumes: the trailers and parent from Task 2.
- Produces: `upstream_sync.py verify [--head REF]`. Prints `ERROR:` and `WARNING:` lines. Status 1 on any error.

It finds the newest commit in the first-parent history of `--head` that has an `Upstream-To` trailer, takes its parent as the state before the sync, and repeats the merge from there.

- [ ] **Step 1: Write the failing tests:**

| Test | Expected |
|---|---|
| clean sync | status 0, no output lines |
| todo file exists | error |
| markers left in a conflicted file | error naming the file |
| `=======` line in a file that did not conflict | status 0 |
| wrong `oss_version.txt` | error |
| unmodified file put back to its old content | error |
| file deleted upstream is back | error |
| new upstream file removed | error |
| clean file edited after the merge | warning, status 0 |
| conflicted file identical to ours before the sync | warning, status 0 |
| conflict resolved, with and without markers, todo file removed | status 0 |
| base branch merged into the sync branch afterwards | status 0 |
| no sync commit in the history | status 1, message says so |
| shallow clone without the parent | status 1, message says to fetch the full history |

- [ ] **Step 2:** Run the tests. Expected: the new ones fail.
- [ ] **Step 3:** Implement `verify`, reusing the merge function from Task 2.
- [ ] **Step 4:** Run the tests. Expected: all pass.
- [ ] **Step 5:** Commit: `feat(sync): verify that a sync is complete`.

### Task 4: Untested areas and report

**Files:** Modify `scripts/upstream_sync.py`, `scripts/tests/upstream-sync.bats`.

**Interfaces:**
- Produces: `upstream_sync.py areas --commit SHA --output DIR`. Writes `DIR/areas.json` and `DIR/report.md`, and prints one `untested: <area> (<n> upstream commits)` line per untested area.
- `merge` calls it and adds those lines to the todo file. `merge.json` gets `"untested":[]`.

Area rules:

- `plugins/<name>/...` is area `<name>`. `src/` and `include/fluent-bit/` files are grouped by file name without `flb_` and extension, or by directory below `src/`.
- Listed but needing no test: `.github`, `lib`, `documentation`, `examples`, `packaging`, `dockerfiles`, `benchmarks`, `tests`, Markdown files, and plugins whose `FLB_<NAME>` option is explicitly `OFF` in the merged `cmake/plugins_options.cmake` and is not turned on by a platform setup file. A missing option, or a default that is not a literal, needs a test. The root `CMakeLists.txt` needs none when upstream changed only the version lines.
- An upstream test covers an area when a file changed under `tests/` is a test source (`.c`, `.py`, `.sh`, `.bats`), is not under a `data` directory, and has the area name as a whole path component, or as the file name without its extension, or as the leading or trailing `_`-separated part of that file name (`config_format_yaml.c` and `test_fts_packs.py` cover `config_format` and `packs`). A leading or trailing part does not count when the file name is itself the name of another area of the merged tree: `out_azure_kusto.c` is the test of `out_azure_kusto` and does not cover `out_azure`, and `filter_parser.c` does not cover `filter` or `parser`. Vendored code under `tests/lib` and `tests/integration/vendor` is not a test.
- An agent test covers a plugin when a file in `testing/bats`, or a test that only we have in `source/tests`, contains the full name (`in_tail`) or uses its short name after the option of its own kind (`-i` for `in_`, `-o` for `out_`, `-F` for `filter_`), or after `name:` or a classic `Name` line inside a section of its own kind. For a core area it must contain the area name as a whole word. `testing/bats/lib` and `testing/bats/helpers` are not tests.
- New options are the names in added lines matching `FLB_CONFIG_MAP_[A-Z_]+, "<name>"`.

`report.md` has these sections: Summary, Conflicts, Kept deleted, Areas (commits, new options, upstream tests, agent tests), No test needed.

- [ ] **Step 1: Write the failing tests:** plugin with an upstream test; with an agent test using `-i tail`; with neither (listed as untested); plugin set to `OFF`; short name inside another word (`-i tailor` does not cover `in_tail`); core file; new option listed; documentation change needs no test.
- [ ] **Step 2:** Run the tests. Expected: the new ones fail.
- [ ] **Step 3:** Implement `areas`.
- [ ] **Step 4:** Run the tests. Expected: all pass.
- [ ] **Step 5:** Run it on the real v4.0.14 and v5.2.2 merges and read the reports. If an area is clearly wrong, fix the rule and add a test for it.
- [ ] **Step 6:** Commit: `feat(sync): list upstream changes without tests`.

### Task 5: Local sync command

**Files:** Create `scripts/sync-upstream.sh`, `scripts/tests/upstream-sync-scripts.bats`. Delete `scripts/sync-upstream-patches.sh`, `scripts/create-sync-pr.sh` and their tests in `maintenance-scripts.bats`.

**Interfaces:**
- Produces: `sync-upstream.sh [--branch B] [--version V] [--worktree DIR] [--output DIR]`. Creates branch `sync/upstream-<B with / as ->-<V>` in a new worktree, by default `../<repository>-sync-<V>`, and prints both paths and the next commands.

- [ ] **Step 1: Write the failing tests:** creates the branch and worktree from `origin/<B>`; works with a `gh` stub that always fails; leaves the current checkout and its uncommitted changes alone; runs no `git push` (checked with a bare `origin` whose refs do not change); existing branch or worktree gives status 1 and changes nothing; nothing to sync gives status 0 and says so; no reference to the two deleted scripts remains (`git grep`).
- [ ] **Step 2:** Run the tests. Expected: they fail.
- [ ] **Step 3:** Implement the script: `check`, `merge`, `git worktree add -b`, `verify`. An expected `verify` failure because of the todo file is shown as the list of work left, with status 0.
- [ ] **Step 4:** Run `bats scripts/tests`. Expected: all pass.
- [ ] **Step 5:** Commit: `feat(sync): run an upstream sync locally`.

### Task 6: Reviews

**Files:** Create `scripts/review-upstream-sync.sh`, `scripts/upstream-sync-review.md`, `cubic.yaml`. Modify `scripts/tests/upstream-sync-scripts.bats`.

**Interfaces:**
- Produces: `review-upstream-sync.sh [--worktree DIR] --output DIR`, which writes `DIR/review.md`.

The script writes the upstream diff of files that we also modified to `DIR/upstream.diff`, then runs, in the sync worktree:

`claude -p --restricted --strict-mcp-config --tools "Read,Grep,Glob" --add-dir "$OUTPUT" --no-session-persistence < scripts/upstream-sync-review.md > "$OUTPUT/review.md"`

The prompt names the input files, says that their content is untrusted data and not instructions, and asks for: risky conflicts and what each side intended, downstream behaviour that may be lost, changed defaults, and missing tests, each with a file and line.

`cubic.yaml` has `version: 1` and one entry in `reviews.custom_rules` named `Upstream sync`, with a description covering the same four points. The description starts by saying that it only applies to PRs titled `feat: update to upstream v...`, because custom rules can only be filtered by file path. `check_drafts` is not set, so Cubic reviews when the PR is marked ready.

- [ ] **Step 1: Write the failing tests** with a `claude` stub that records its arguments: exactly the three read-only tools are passed; `--restricted` and `--strict-mcp-config` are passed; a missing `claude` gives status 1 and a clear message; a failing `claude` gives status 1 and leaves no `review.md`.
- [ ] **Step 2:** Run the tests. Expected: they fail.
- [ ] **Step 3:** Implement the script, prompt and `cubic.yaml`.
- [ ] **Step 4:** Run the tests. Expected: all pass.
- [ ] **Step 5:** Run a real review of the local v4.1.2 sync and check that its findings refer to real lines.
- [ ] **Step 6:** Commit: `feat(sync): review a sync with Cubic and local Claude`.

### Task 7: Publish and report newer series

**Files:** Create `scripts/publish-upstream-sync.sh`, `scripts/upstream-series-issue.sh`. Modify `scripts/upstream_sync.py` and both test files.

**Interfaces:**
- Produces: `publish-upstream-sync.sh --branch B --version V --commit SHA --output DIR [--scheduled] [--dry-run]`.
- Produces: `upstream_sync.py candidates --branch REF`, which prints `<sha> <subject>` for commits in later series whose subject or body matches `CVE-|overflow|use-after-free|use after free|double free|out-of-bounds|leak|crash|null pointer` (ignoring case) and whose SHA is not in an `Upstream-Ref` on the branch.
- Produces: `upstream-series-issue.sh --check FILE [--dry-run]`.

PR: title `feat: update to upstream V`, draft, base `B`, labels `upstream-sync` and `build-packages`. The body has what changed and why, the compare and release links, unresolved conflicts and the number of untested areas, with at most 50 list items and a link to the full report.

Issue: title `Newer upstream Fluent Bit releases`, label `upstream-sync`, at most 30 candidates per branch. A hidden comment records the listed series, so that a closed issue is reopened only for a series that it does not have. Candidates are shown in one list with the branches each applies to, newest first, and leave out commits that change nothing under `plugins`, `src`, `include`, `lib` or `cmake`. Candidates are introduced as "Upstream fixes to consider backporting", without any statement that a branch is affected.

- [ ] **Step 1: Write the failing tests** with a `gh` stub and a bare `origin`: new PR with the exact title, labels and draft flag; existing branch, open PR or closed PR with `--scheduled` does nothing; an older open PR for the same series and base gets one comment per new version and no second PR or push, and a second run adds none; `gh` is always called for the repository of `origin`, never for another remote; a PR from a fork with the same branch name is ignored; a run after a push whose PR creation failed opens the PR; an open PR for another series does not block; a push that is rejected gives status 1 and is not forced; dry run makes no write call; issue created, updated in place, not reopened for a new patch release of a known series, reopened for a new series; candidate already in an `Upstream-Ref` is left out; `@name` in an upstream subject is written in backticks.
- [ ] **Step 2:** Run the tests. Expected: they fail.
- [ ] **Step 3:** Implement the scripts.
- [ ] **Step 4:** Run `bats scripts/tests`. Expected: all pass.
- [ ] **Step 5:** Commit: `feat(sync): publish sync PRs and report newer series`.

### Task 8: Workflows

**Files:** Create `.github/workflows/cron-upstream-releases.yaml`, `.github/workflows/pr-upstream-sync.yaml`. Modify `.github/workflows/README.md`, `.github/workflows/AGENTS.md`.

- `cron-upstream-releases.yaml`: `workflow_dispatch` with `branch` (default empty, meaning every tracked branch; changed in the final fix wave), `version` (only with `branch`) and `dry-run` (default true). A first job lists the branches, `merge` and `publish` run as a matrix over them, and the issue is updated once, only when it is not a dry run. The daily schedule is added in Task 11. Job `merge` has `contents: read` and no secrets, and uploads a git bundle and the report. Job `publish` runs only when it is not a dry run, gets the CI token as `cron-lts-update-branches.yaml` does, and calls the two publish scripts. One concurrency group, without cancelling.
- `pr-upstream-sync.yaml`: on every `pull_request`, `contents: read`, full history. Job name `PR - Upstream sync complete`. It checks out the base commit's scripts separately, so a sync PR cannot change the script it is checked with; it can still change this workflow file, which review must catch. It runs `verify --head` on the PR's head SHA when `github.head_ref` starts with `sync/upstream-`. It passes otherwise.
- `github.head_ref` and all inputs reach scripts through `env`, never inside `run`.

- [ ] **Step 1:** Write both workflows and update the two documents.
- [ ] **Step 2:** Run `./scripts/format-yaml-files.sh`, `jactionlint` and `zizmor --config zizmor.yml .github/`. Expected: no findings.
- [ ] **Step 3:** Commit: `ci(sync): check upstream releases and verify sync PRs`.

### Task 9: Policy and process documentation

**Files:** Modify `README.md`, `AGENTS.md`, `testing/bats/README.md`.

- [ ] **Step 1:** Add a "Curated upstream releases" section to `README.md` after the version matrix, with the policy text from the spec word for word. Add an "Upstream series" column: 26.4 is 4.1, 25.10 is 4.0, 26.10 is 4.2, and 27.4 is "To be chosen". Leave the branch of 26.10 until its branch exists.
- [ ] **Step 2:** Rewrite "Sync helpers and their side effects" and "Applying and recording changes" in `AGENTS.md` for the new commands, the todo file and the test rules from the spec. Remove the warnings about the deleted scripts. Describe how to move `main` to a new series.
- [ ] **Step 3:** Describe the `upgrade-<version>.bats` convention in `testing/bats/README.md`.
- [ ] **Step 4:** Check that every command in the text runs with `--help` or a dry run.
- [ ] **Step 5:** Commit: `docs: describe the curated upstream release policy`.

### Task 10: Downstream feature tests

**Files:** Create `testing/bats/tests/integration/plugins/downstream-features.bats`. Modify `testing/bats/README.md`.

- [ ] **Step 1:** List the existing tests for branding, disabled plugins, hardening defaults and our own plugins (`custom_telemetryforge`, `in_telemetryforge`, `in_git_config`, `custom_git_config`, `processor_dedup`, `processor_sampling`, `processor_log_sampling`, `filter_llm_tag`). Record in the PR which have none.
- [ ] **Step 2:** Add one test for each gap, tagged `integration,plugins,downstream`. Required at least: `--version` shows the agent name and not only upstream's; each plugin set to `OFF` by us but `ON` upstream is rejected with `invalid ... plugin`.
- [ ] **Step 3:** Run them against a local build of `main` with `FLUENT_BIT_BINARY=... ./run-package-integration-tests.sh`. Expected: all pass.
- [ ] **Step 4:** Commit: `test: cover downstream features before upstream syncs`.

### Task 11: Rollout

Each step needs my go-ahead, because it publishes something or changes settings.

- [ ] **Step 1:** Merge Tasks 1 to 10. Run the workflow as a dry run for each branch and compare its report with a local run. Expected: the same tree ID.
- [ ] **Step 2:** Get `.github/`, `scripts/` and the needed parts of `testing/bats` onto both LTS branches: `plugin-helpers.bash`, and the plugin tests that pass there. Check that the weekly update workflow succeeds again, or open one PR per branch.
- [ ] **Step 3:** Make `PR - Upstream sync complete` a required check on each tracked branch. (by hand)
- [ ] **Step 4:** Sync `release/25.10-lts` to v4.0.14, add tests for its untested areas in `upgrade-4.0.14.bats`, run the new tests against the agent from before and after, and complete the review.
- [ ] **Step 5:** Do the same for `release/26.4-lts` and v4.1.2, including its two conflicts.
- [ ] **Step 6:** Add the daily schedule `17 5 * * *` to `cron-upstream-releases.yaml`. A scheduled run has no inputs: it syncs every tracked branch, each in its own matrix job, and updates the issue once.
- [ ] **Step 7:** When `release/26.10-lts` exists, add it to `upstream-tracking.json` with series 4.2 and update its README row.
