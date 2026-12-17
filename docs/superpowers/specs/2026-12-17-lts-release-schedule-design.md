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
- Cron syntax cannot express "first Saturday of the month", and GitHub does not guarantee that a scheduled run starts on time or at all.

## Goals

- At least one published release per LTS branch per calendar month.
- Normally on the first weekend of the month.
- A missed trigger or failed build is noticed and retried, not lost until the next month.
- Ad hoc releases stay possible at any time.

## Non-goals

- Changing the weekly releases of `main`.
- Automatic releases of `release/26.12`, which is a regular release line.

## Approaches considered

1. **Check whether a release is due, with more than one trigger (proposed).** The workflow decides from published releases, not from the date it was started. It can be triggered many times without releasing twice, so no single trigger has to be reliable.
2. **External scheduler that tags directly.** Reliable timing, but it moves release logic and write access out of this repository, and a failed build still goes unnoticed.
3. **Only change the GitHub cron lines.** The smallest change, but it depends on the trigger that we cannot rely on.

## Design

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
- If the release is missing, the failed jobs of that run are retried once.
- If that fails too, or no commit on the branch has passed its tests, one issue per branch is opened or updated with the reason and a link to the run. It is closed when the release is published.
- A new tag is only created after a failed release if there is a newer commit that passed its tests. This avoids a series of tags without releases.
- A published release whose run failed also gets an issue, because later steps may be missing.

### Ad hoc releases

`AGENTS.md` and the workflow README describe how to release a security or critical fix straight away: merge the fix, wait for the branch build to pass, then start the workflow for that branch. `dry-run` stays on by default.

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
- two triggers close together releasing only once;
- an API failure, which must be an error and not "nothing due".

## Rollout

1. Find out why the LTS release builds failed, and fix that first. A schedule does not help if the build cannot publish.
2. Add the check and its tests, with dry runs only.
3. Publish one 25.10 release manually to prove that the path works. (by hand)
4. Turn on the GitHub schedule and remove the 1st and 15th entries.
5. Add the Cloud Scheduler trigger in `infra`.
6. Add 26.10 when `release/26.10-lts` exists.

## Left to the builder

- The exact times, and how the scheduler authenticates, as long as its token is limited to the Actions permission of this repository.
- Script structure and the wording of the issues.
