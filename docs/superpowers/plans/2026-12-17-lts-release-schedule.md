# Monthly LTS Release Schedule Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Publish a release of every LTS branch at least once a month, without relying on a single trigger.

**Architecture:** A script decides per LTS branch whether to release, wait, retry or report, from published releases and workflow runs. A new workflow runs it daily and from Google Cloud Scheduler, and starts the existing `cron-auto-release.yaml` when a release is due.

**Tech Stack:** bash, jq, `gh`, bats, GitHub Actions, Terraform for Google Cloud.

**Spec:** [lts-release-schedule-design.md](../specs/2026-12-17-lts-release-schedule-design.md)

## Global Constraints

- "Released this month" means a published GitHub release of the branch's series in the current UTC calendar month. A tag alone does not count.
- A release is due from the first Saturday of the month (UTC).
- `dry-run` is on by default for every manual run.
- The weekly release of `main` does not change.
- The LTS branches are the entries of `upstream-tracking.json` other than `main`. If that file is not merged yet, create it as Task 1 of the [sync plan](2026-12-17-upstream-release-tracking.md) describes.
- The workflow, text and commit rules are those of the sync plan.

## Review Focus

1. Saturday and Sunday triggers, or a daily run at the same time, must not release twice (Tasks 2 and 3).
2. Old tags without a release, such as v25.10.31, must not block a new release or be retried (Task 2).
3. Release v25.10.1 must not be confused with v25.1.x or v25.10.10 (Task 2).
4. More than one page of releases must not hide this month's release (Task 2).
5. One branch failing must not stop the others from being released (Task 3).

---

### Task 1: Find out why LTS releases fail

No code until the causes are known. Use superpowers:systematic-debugging.

Known so far: v25.10.31 and v26.4.11 failed in "Build hardened Fluent Bit packages" for Windows. v26.4.12 failed in the SBOM step after publishing. On 17 December, 25.10 failed in the s390x Debian image and 26.4 when uploading the suse/15 package.

- [ ] **Step 1:** Check the open PRs and other worktrees for fixes already in progress, such as `fix/lts-25.10-container-platforms`. Do not duplicate them.
- [ ] **Step 2:** Read the logs of each failure and record the cause and whether current branch code still has it.
- [ ] **Step 3:** Report the causes to me, with a proposed fix for each. Fixes get their own PRs.
- [ ] **Step 4:** Done when "Branch Build and Test" has passed on the head of both LTS branches.

### Task 2: Decide what each branch needs

**Files:** Create `scripts/lts-release-action.sh`, `scripts/tests/lts-release.bats`.

**Interfaces:**
- Produces: `lts-release-action.sh BRANCH`, with optional `NOW` (ISO date). Uses `scripts/get-last-good-run.sh`. Prints one JSON object:
  `{"branch","tag_prefix","action","reason","run_id"}`, where `action` is `none`, `wait`, `release`, `retry` or `report`.

`tag_prefix` comes from the branch name: `release/26.4-lts` gives `v26.4`. The rules, first match wins:

| Condition | Action |
|---|---|
| A `cron-auto-release.yaml` run is queued or running, or a `release-build.yaml` run for a tag of the series | `wait` |
| Released this month and that tag's run succeeded | `none` |
| Released this month and that tag's run failed | `report` |
| Before the first Saturday | `none` |
| The newest tag has no release, and its `release-build.yaml` run failed on its first attempt, less than 30 days ago | `retry` |
| No commit has passed its tests | `report` |
| The newest tag has no release and is on the last commit that passed | `report` |
| Anything else | `release` |

- [ ] **Step 1: Write the failing tests** with a `gh` stub that serves JSON files: one per row, plus: 1 August 2026 (a Saturday) is due; 1 November 2026 (a Sunday) is not due and 7 November is; an ad hoc release on the 2nd gives `none` for the rest of the month; a draft release does not count; a release only on the second page counts; v25.1.5 and v25.10.1 are separate series; v25.10.31 with no `release-build.yaml` run gives `release` when a newer commit passed; an API failure gives status 1 and no JSON.
- [ ] **Step 2:** Run `bats scripts/tests/lts-release.bats`. Expected: all fail.
- [ ] **Step 3:** Implement the script. Distinguish "no commit passed" from an API failure by checking API access first, because `get-last-good-run.sh` exits with 1 for both.
- [ ] **Step 4:** Run the tests. Expected: all pass.
- [ ] **Step 5:** Run it for both LTS branches. 26.4 published v26.4.12 this month but its run failed, so expect `report`. Compare 25.10 with the state found in Task 1.
- [ ] **Step 6:** Commit: `feat(release): decide when an LTS release is due`.

### Task 3: Act on the decision

**Files:** Create `scripts/lts-release-run.sh`, `.github/workflows/cron-lts-release.yaml`. Modify `scripts/tests/lts-release.bats`, `.github/workflows/cron-auto-release.yaml`.

**Interfaces:**
- Consumes: the JSON from Task 2.
- Produces: `lts-release-run.sh [--dry-run]`, which handles every LTS branch and exits with 1 at the end if any of them had an error.

Actions:

- `release`: `gh workflow run cron-auto-release.yaml --ref main -f branch=B -f tag-prefix=P -f dry-run=false`. The existing workflow still finds the commit and creates the tag.
- `retry`: `gh run rerun RUN_ID --failed`.
- `report`: create or update the issue `LTS release of <branch> needs attention`, label `ci`, with the reason and a link to the run. An update with the same reason adds nothing.
- `none`: close that issue if it is open and the month's release succeeded.
- `wait`: only log.

The workflow has `workflow_dispatch` with `dry-run` (default true), and permissions `actions: write`, `contents: read` and `issues: write`. It uses the built-in token, which is allowed to start workflows with `workflow_dispatch`. One concurrency group, without cancelling. After a `release`, the script waits up to two minutes until the started run is listed, so that the next check sees it.

- [ ] **Step 1: Write the failing tests:** the exact `gh` call for each action; dry run makes no write call; an error on the first branch still handles the second and ends with status 1; the same report twice creates one issue and no comment; the issue is closed after a good release; two runs in a row start one release.
- [ ] **Step 2:** Run the tests. Expected: the new ones fail.
- [ ] **Step 3:** Implement the script and the workflow.
- [ ] **Step 4:** Run `bats scripts/tests`, the YAML formatter, `jactionlint` and zizmor. Expected: all pass.
- [ ] **Step 5:** Commit: `feat(release): release LTS branches monthly`.

### Task 4: Documentation

**Files:** Modify `README.md`, `AGENTS.md`, `.github/workflows/README.md`, `.github/workflows/AGENTS.md`.

- [ ] **Step 1:** In `README.md`, replace "Weekly security patches and CVE fixes" with "Monthly LTS releases, with extra releases at any time for security and critical fixes". Add the row `| **LTS Updates** | At least monthly | Fixes and updated base images for each supported LTS version |` to the release schedule.
- [ ] **Step 2:** Describe the due rule, the three triggers, the issue and the ad hoc release steps from the spec in the two workflow documents, replacing the 1st and the 15th. Add the ad hoc steps to `AGENTS.md`.
- [ ] **Step 3:** Run `git grep -niE '1st|15th|weekly security'` on these files. Expected: nothing about LTS releases is left.
- [ ] **Step 4:** Commit: `docs: describe monthly LTS releases`.

### Task 5: Rollout

Each step needs my go-ahead, because it publishes something or changes infrastructure.

- [ ] **Step 1:** Merge Tasks 2 to 4, with the old schedule entries still in place. Run the workflow as a dry run and check each decision.
- [ ] **Step 2:** Publish one 25.10 release manually and confirm that its packages, images and release page are complete. (by hand)
- [ ] **Step 3:** Add the schedule `23 6 * * *` to `cron-lts-release.yaml`. In the same PR, remove the 1st and 15th entries and their steps from `cron-auto-release.yaml`.
- [ ] **Step 4:** In the `infra` repository, in its own session and PR, add a Cloud Scheduler job for `0 6 * * 6,0` UTC that starts `cron-lts-release.yaml` on `main` with `dry-run` set to false. The token is fine-grained, limited to this repository and the Actions permission, and must not end up in Terraform state or in the job definition in plain text. (by hand: creating the token)
- [ ] **Step 5:** After the first weekend of the next month, check that each LTS branch has a published release.
- [ ] **Step 6:** Nothing is needed here for 26.10 beyond adding it to `upstream-tracking.json`. Its first tag, `v26.10.1`, must be created by hand, because `get-next-release-tag.sh` needs an existing tag of the series.
