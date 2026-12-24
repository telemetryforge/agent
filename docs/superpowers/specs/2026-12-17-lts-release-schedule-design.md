# Monthly LTS release schedule design

Related: [upstream release tracking](2026-12-17-upstream-release-tracking-design.md). This is separate work with its own PR.

## Intent

Every LTS branch gets a published release at least once a month without anyone having to remember it, ideally at a weekend. We can release at any other time for a security or critical fix.

## Current state (17 Dec 2026)

- `cron-auto-release.yaml` tags 25.10 on the 1st and 26.4 on the 15th of each month, on whatever weekday that is. `main` is tagged every Monday.
- The README promises "Weekly security patches and CVE fixes" for LTS, which is not what we do.
- A tag has not meant a release. `v25.10.25` to `v25.10.31` and `v26.4.5` to `v26.4.11` have no published release. The last published 25.10 release is v25.10.24, from 20 April 2026. 26.4 published nothing between v26.4.4 on 28 April and v26.4.12 on 17 December.
- The runs for v25.10.31 and v26.4.11 failed in the Windows package build. The run for v26.4.12 failed in the SBOM step although its release was published.
- The latest branch builds of both LTS branches failed on 17 December: 25.10 in the s390x Debian image, and 26.4 when uploading the suse/15 package.
- No scheduled runs of `cron-auto-release.yaml` are listed between 1 August and 15 November 2026. I have not found out why.
- A release needs the job `All tests complete`, so any one of 40 to 50 jobs can block it. In the six most recent failed branch builds, a single job failed each time: the s390x image (three), suse/15 (two) and the centos/6 package test (one).
- One failed package or image platform also stops the tests of all the others, because the test jobs need the whole build job to succeed. A failed s390x image means that a release has no container images at all.
- The release workflow does not run the container or package tests, so the branch build is the only test evidence for a release.
- Cron syntax cannot express "first Saturday of the month", and GitHub does not guarantee that a scheduled run starts on time or at all.

## Goals

- At least one published release per LTS branch per calendar month.
- Normally on the first weekend of the month.
- A missed trigger or failed build is noticed and retried, not lost until the next month.
- Ad hoc releases stay possible at any time, including without a passing build.
- A failure in a less important target does not block a release, and the release says what is missing.

## Non-goals

- Changing the weekly releases of `main`.
- Automatic releases of `release/26.12`, which is a regular release line.

## Approaches considered

1. **Check whether a release is due, with more than one trigger (proposed).** The workflow decides from published releases, not from the date it was started. It can be triggered many times without releasing twice, so no single trigger has to be reliable. Two triggers close together must not both release: the check and the tag creation of a branch run in one concurrency group per branch, without cancelling, so the second run sees the first run's tag or its running build and waits.
2. **External scheduler that tags directly.** Reliable timing, but it moves release logic and write access out of this repository, and a failed build still goes unnoticed.
3. **Only change the GitHub cron lines.** The smallest change, but it depends on the trigger that we cannot rely on.

## Design

### What must pass before a release

Decided on 17 Dec 2026: loosen the gate, but do not remove it. Without any gate, a scheduled release could ship an agent that does not start.

`build-config.json` gets a list of essential targets:

- container images: `amd64` and `arm64`, named as in the build matrix;
- packages: `almalinux/8`, `almalinux/9`, `almalinux/10`, `debian/bookworm`, `debian/trixie`, `ubuntu/22.04` and `ubuntu/24.04`.

The container tests and the package tests of essential targets must pass too. Today `All tests complete` does not include `test-packages`, so the gate has to be changed to include the package tests of essential targets and to fail when one of them fails. The container tests are not run per platform: they run on the runner's platform, so `arm64` is essential for the build only until they are. Everything else is optional: s390x images, the other packages, Windows and macOS.

- A failed optional target shows as failed but does not fail the build, skip the tests of other targets or stop the release. The image manifest is made from the platforms that were built.
- This applies to branch builds and releases, including those of `main`. Pull requests still need every job to pass.
- A branch without the list treats every target as essential, as today.
- The release notes list every target that was expected but is missing.
- Signing, the nightly build check and the commit check are never optional.

### Releasing without a passing build

The manual release workflow gets two inputs: `force`, off by default, and `commit`, the branch head by default. With `force`, it tags that commit without looking for a passing build. The commit must be on the branch. Scheduled releases never use `force`.


### When a release is due

A script checks each LTS branch. A release is due when all of these are true:

- the branch has no published GitHub release in the current calendar month (UTC);
- it is the first Saturday of the month or later;
- no release build for the branch is running.

An ad hoc release earlier in the month counts as that month's release. A release with no new commits is still made, because it picks up updated base images, as it does today.

The LTS branches are those in `upstream-tracking.json` other than `main`, so there is one list for syncs and releases.

### Triggers

- **Primary:** Google Cloud Scheduler starts the workflow on Saturdays and Sundays. It is defined in the `infra` repository, with a token limited to the Actions permission of this repository. (by hand: creating the token)
- **Backup:** the GitHub schedule runs the same check daily.
- **Manual:** the same workflow, for any branch at any time. A manual release does not have to be due.

If the weekend is missed or the build fails, the daily check releases as soon as it can.

### Making sure it was published

- After tagging, a later check confirms that the release was published and that its workflow run succeeded.
- If the newest branch build or the release run failed, its failed jobs are retried once before anything else is decided.
- If that fails too, or no commit on the branch has passed its tests, one issue per branch is opened or updated with the reason and a link to the run. It is closed when the release is published.
- A new tag is only created after a failed release if there is a newer commit that passed its tests. This avoids a series of tags without releases.
- A published release whose run has a failed job also gets an issue, including when only an optional target failed.

### Ad hoc releases

`AGENTS.md` and the workflow README describe how to release a security or critical fix straight away: merge the fix, wait for the branch build to pass, then start the workflow for that branch. If the build cannot pass in time, use `force`. `dry-run` stays on by default.

### Documentation

`README.md` changes:

- "Weekly security patches and CVE fixes" becomes "Monthly LTS releases, with extra releases at any time for security and critical fixes".
- The release schedule table gets a row for LTS updates: at least monthly.

The workflow README and `AGENTS.md` describe the new schedule instead of the 1st and the 15th.

## Testing

Bats tests with a stubbed `gh` and fixed dates cover:

- before and after the first Saturday, including months that start on a Saturday or Sunday;
- already released this month, an ad hoc release earlier in the month, and a tag with no release;
- a running build, a failed build retried once, and a second failure opening one issue;
- no commit that passed its tests;
- an optional target failing, an essential target failing, and a branch without the list;
- `force` with a commit on the branch, and with one that is not;
- two triggers close together releasing only once;
- an API failure, which must be an error and not "nothing due".

## Rollout

1. Find out why the LTS release builds failed. An essential target that fails must be fixed first, because a schedule does not help if the build cannot publish.
2. Make optional targets non-blocking, add the list to each branch, and add `force`.
3. Add the check and its tests, with dry runs only.
4. Publish one 25.10 release manually to prove that the path works. (by hand)
5. Turn on the GitHub schedule and remove the 1st and 15th entries.
6. Add the Cloud Scheduler trigger in `infra`.
7. Add 26.10 when `release/26.10-lts` exists.

## Left to the builder

- The exact times, and how the scheduler authenticates, as long as its token is limited to the Actions permission of this repository.
- Script structure and the wording of the issues.
