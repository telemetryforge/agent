# GitHub Actions CI/CD Documentation

This directory contains the GitHub Actions workflows and reusable actions for the Agent project. The CI/CD pipeline automates building, testing, packaging, and releasing the agent across multiple platforms.

[![Coverage Status](https://coveralls.io/repos/github/telemetryforge/agent/badge.svg)](https://coveralls.io/github/telemetryforge/agent)

## Table of Contents

- [GitHub Actions CI/CD Documentation](#github-actions-cicd-documentation)
  - [Table of Contents](#table-of-contents)
  - [Overview](#overview)
  - [Workflows](#workflows)
    - [Filename Conventions](#filename-conventions)
    - [PR Container Build and Test](#pr-container-build-and-test)
    - [PR Package Build and Test](#pr-package-build-and-test)
    - [PR Comment Build](#pr-comment-build)
    - [Branch Build and Test](#branch-build-and-test)
    - [Release](#release)
    - [Unit Tests](#unit-tests)
    - [Integration Tests](#integration-tests)
    - [Lint PRs](#lint-prs)
    - [Lint Package PRs](#lint-package-prs)
    - [Dependency Review](#dependency-review)
    - [Scorecard Security](#scorecard-security)
    - [Auto Release](#auto-release)
    - [Update Docs Workflow Pin](#update-docs-workflow-pin)
    - [Update Version on Release](#update-version-on-release)
    - [Regenerate Release Checksums](#regenerate-release-checksums)
    - [LTS Branch Updates](#lts-branch-updates)
    - [Upstream Release Sync](#upstream-release-sync)
    - [PR Upstream Sync Check](#pr-upstream-sync-check)
  - [Reusable Workflows](#reusable-workflows)
    - [Get Build Metadata](#get-build-metadata)
    - [Get Image Base Names](#get-image-base-names)
    - [Build Containers](#build-containers)
    - [Build Container Manifest And Sign](#build-container-manifest-and-sign)
    - [Build Single Architecture Container](#build-single-architecture-container)
    - [Build Linux Packages](#build-linux-packages)
    - [Build Windows Packages](#build-windows-packages)
    - [Build macOS Packages](#build-macos-packages)
    - [Test Containers](#test-containers)
    - [Test Containers on Kubernetes](#test-containers-on-kubernetes)
    - [Test Packages](#test-packages)
    - [Publish Release Images](#publish-release-images)
  - [Composite Actions](#composite-actions)
    - [Sign Packages](#sign-packages)
    - [Get Package Name](#get-package-name)
  - [Workflow Diagrams](#workflow-diagrams)
    - [Main Build and Release Flow](#main-build-and-release-flow)
    - [Container Build Flow](#container-build-flow)
    - [Package Build and Test Flow](#package-build-and-test-flow)
    - [Auto Release Flow](#auto-release-flow)
    - [Test Container Flow](#test-container-flow)
    - [Version Update Flow](#version-update-flow)
    - [Upstream Release Sync Flow](#upstream-release-sync-flow)
  - [Configuration Files](#configuration-files)
    - [build-config.json](#build-configjson)
    - [Environment Variables](#environment-variables)
  - [Runner Labels](#runner-labels)
  - [Secrets](#secrets)
  - [Best Practices](#best-practices)
  - [Troubleshooting](#troubleshooting)
    - [Build Failures](#build-failures)
    - [Test Failures](#test-failures)
    - [Release Issues](#release-issues)
  - [Contributing](#contributing)
  - [Support](#support)

## Overview

The CI/CD pipeline is designed to:

1. **Build** - Create container images and packages for multiple platforms (Linux, Windows, macOS)
2. **Test** - Run unit tests, integration tests, and functional tests
3. **Lint** - Validate code quality, Dockerfiles, shell scripts, and GitHub Actions
4. **Package** - Generate distribution packages (DEB, RPM, MSI, PKG)
5. **Release** - Publish releases with signed artifacts and container images
6. **Automate** - Automatically create releases on a schedule

## Workflows

### Filename Conventions

Workflow filenames use a prefix to indicate when they run:

| Prefix | When it runs | Example |
|---|---|---|
| `pr-` | Pull requests, and some also by hand (`workflow_dispatch`) | `pr-container-build.yaml`, `pr-package-build.yaml`, `pr-lint.yaml` |
| `release-` | Version tag pushes (`v*`), and some also by hand (`workflow_dispatch`) | `release-build.yaml`, `release-update-version.yaml` |
| `cron-` | Scheduled automation and maintenance workflows | `cron-auto-release.yaml`, `cron-lts-update-branches.yaml` |
| `call-` | Reusable workflows (called by other workflows) | `call-build-containers.yaml` |
| _(none)_ | General purpose / mixed triggers | `build.yaml`, `unit-tests.yaml` |

The main CI/CD pipeline is split across four workflow files based on trigger context, so that each only runs what is necessary:

| Workflow | File | Trigger |
|---|---|---|
| PR Container Build and Test | [`pr-container-build.yaml`](./pr-container-build.yaml) | Pull requests that change container inputs (path-filtered) |
| PR Package Build and Test | [`pr-package-build.yaml`](./pr-package-build.yaml) | Pull requests |
| Branch Build and Test | [`build.yaml`](./build.yaml) | Push to `main`/`release/**`, manual dispatch |
| Release | [`release-build.yaml`](./release-build.yaml) | Push of version tags (`v*`) |

### PR Container Build And Test

**File:** [`.github/workflows/pr-container-build.yaml`](./pr-container-build.yaml)

**Triggers:**

- Pull requests (opened, synchronize, reopened) with path filters
- Paths include (see the `paths` list in the workflow for all of them): `source/**`, `testing/**`, `config/**`, `patches/**`, `Dockerfile.*`, `build-config.json`, `cosign.pub`, `licenses/**`, `scripts/setup-code.sh`, `scripts/get-container-platforms.sh`, and the nested reusable workflow files used by this workflow

**Purpose:** Builds and tests container images for PR validation.

**Jobs:**

1. **get-meta** - Extracts metadata including version, build type, and target platforms
2. **build-image** - Builds container images (UBI and Debian-based) for AMD64 PR validation
3. **test-containers** - Runs container tests including BATS and Kubernetes tests
4. **tests-complete** - Reports the `PR - All container tests complete` check, which fails when a job it needs fails, including `get-meta`

**Key Features:**

- Container images (AMD64 only, UBI and Debian variants) are built only for PRs that change a path in the filter. Other PRs do not run this workflow, and `/build container=...` in a PR comment builds them on request
- Path-scoped triggering avoids runs for unrelated repository changes
- Uses the full PR linux target matrix from `build-config.json`
- Concurrency group cancels previous runs on new commits

### PR Package Build And Test

**File:** [`.github/workflows/pr-package-build.yaml`](./pr-package-build.yaml)

**Triggers:**

- Pull requests (opened, synchronize, reopened, labeled)

**Purpose:** Builds and tests packages for PRs when package labels are present.

**Jobs:**

1. **get-meta** - Extracts metadata including version, build type, and target platforms
2. **build-linux** - Builds Linux packages, only with the `build-packages` or `build-linux` label
3. **build-windows** - Builds Windows packages, only with the `build-packages` or `build-windows` label
4. **build-macos** - Builds macOS packages, only with the `build-packages` or `build-macos` label
5. **test-packages** - Tests Linux packages on target distributions (runs when Linux package build runs)
6. **tests-complete** - Reports the `PR - Package tests complete` check, which fails when a job it needs fails, including `get-meta`. The label-gated jobs may be skipped

**Key Features:**

- Package builds are opt-in via PR labels (`build-packages`, `build-linux`, `build-windows`, `build-macos`)
- Uses the full PR linux target matrix from `build-config.json`
- Concurrency group cancels previous runs on new commits

### PR Comment Build

**File:** [`.github/workflows/pr-comment-build.yaml`](./pr-comment-build.yaml)

**Triggers:**

- Issue comments on pull requests

**Purpose:** Allows people with write access to trigger targeted builds from a PR comment using `/build` directives without waiting for full CI.

**Jobs:**

1. **pr-build-comment** - Parses the first line of the comment with `scripts/ci-parse-build-comment.sh` (from the default branch, never from the PR), checks that the author has write access and gets the branch the PR targets
2. **get-metadata** - Extracts metadata (version, date, linux targets) for the PR merge ref
3. **pr-build-containers** - Builds requested container architectures (`amd64`, `arm64`, `s390x`, or `all`)
4. **pr-build-windows** - Builds Windows packages when requested
5. **pr-build-macos** - Builds macOS packages when requested
6. **pr-build-linux** - Builds Linux packages for requested distro targets (or full target set with `linux=all`). For explicit `linux=...` comments, `ubuntu/24.04` is always included if linux targets are built as it is required for integration tests.
7. **test-packages** - Runs Linux package tests for the selected Linux build matrix (including required `ubuntu/24.04` for explicit `linux=...` comments). It passes the PR's target branch as `base-ref`, so that a PR to `release/25.10-lts` tests the 25.10 install path
8. **pr-build-comment-response** - Posts a summary comment with per-job status and links, or a reply saying nothing was built when the comment has an unknown container platform

**Comment Syntax Examples:**

- `/build container=arm64`
- `/build container=arm64,s390x`
- `/build container=all`
- `/build linux=ubuntu/24.04,centos/9`
- `/build linux=centos/9`
- `/build linux=all`
- `/build container=amd64 linux=all windows`

Keywords and container platforms are case-insensitive, so `/build container=AMD64` works. An unknown container platform builds nothing and gets an error reply. Run `scripts/ci-parse-build-comment.sh` with the comment in `BODY` to check how a comment is parsed.

### Branch Build and Test

**File:** [`.github/workflows/build.yaml`](./build.yaml)

**Triggers:**

- Push to `main` and `release/**` branches
- Manual workflow dispatch

**Purpose:** Full build and staging upload on every commit to main or release branches. Signs packages and uploads artefacts to GCS staging bucket. Every job checks out the commit that triggered the run (`github.sha`), so a later push to the branch cannot change what is built or tested.

**Jobs:**

1. **get-meta** - Extracts metadata including version, build type, and target platforms
2. **build-image** - Builds multi-architecture container images (UBI and Debian-based)
3. **build-linux** - Builds Linux packages for all release targets
4. **build-windows** - Builds Windows packages
5. **build-macos** - Builds macOS packages
6. **test-containers** - Runs container tests including BATS and Kubernetes tests
7. **test-packages** - Tests Linux packages on target distributions
8. **staging-upload** - Signs packages (via `sign-packages` action) and uploads to GCS staging. It runs when at least one package build succeeded, so a failed package build does not stop the upload of the others. A signing failure stops the upload, so no unsigned package reaches staging
9. **tests-complete** - Reports the `All tests complete` job, which fails when a job it needs fails. It needs `get-meta`, the build jobs and `test-containers`, but not `test-packages` yet ([#73](https://github.com/telemetryforge/agent/issues/73)). `cron-auto-release.yaml` looks for this job by name to find the last good commit

### Release

**File:** [`.github/workflows/release-build.yaml`](./release-build.yaml)

**Triggers:**

- Push of version tags (`v*`)

**Purpose:** Full release build: creates a signed GitHub release with artefacts, SBOMs, container tarballs, and promotes images. Updates documentation.

**Jobs:**

1. **get-meta** - Extracts metadata including version, build type, and target platforms
2. **build-image** - Builds multi-architecture container images (UBI and Debian-based)
3. **build-linux** - Builds Linux packages for all release targets
4. **build-windows** - Builds Windows packages
5. **build-macos** - Builds macOS packages
6. **copy-common-images** - Promotes release images to standard locations
7. **release** - Creates GitHub release with signed artefacts, SBOMs, and uploads to GCS
   - Runs even when a build job failed, so the release has whatever was built, but not when `get-meta` failed or the run was cancelled
   - A signing failure stops the release, so no unsigned package is published
   - The schema files come from `scripts/ci-generate-schema.sh`, which only adds them to the output once all of them were generated. A failure there does not stop the release
   - The release text comes from `scripts/ci-release-body.sh`, which lists the images only when the image build succeeded
   - Stops before publishing if a package was built as a nightly or does not report the release commit (only a warning for LTS branches that cannot report it), see `scripts/check-release-packages.sh`
8. **update-docs** - Updates documentation with new version mappings and security scans. Runs after `copy-common-images` and `release`, as it scans the promoted image and the latest GitHub release. A failed Red Hat catalog submission does not block it, but a failed release skips it and a failed image promotion makes it fail

**Outputs:**

- Container images pushed to `ghcr.io/telemetryforge/agent`
- Linux packages (DEB, RPM)
- Windows packages (EXE, MSI, ZIP)
- GitHub release with all artefacts and SBOMs

### Unit Tests

**File:** [`.github/workflows/unit-tests.yaml`](./unit-tests.yaml)

The address sanitiser build compresses debug sections in test executables to
reduce runner disk usage while retaining debugging information.

**Triggers:**

- Push to `main` and `release/**`
- Pull requests to `main` and `release/**` when `source/**` or the unit test workflow file changes

**Purpose:** Runs comprehensive unit tests with sanitizers and generates code coverage reports.

**Jobs:**

1. **linux-unit-tests** - Runs unit tests with different sanitizers (address, undefined, memory, thread)

**Key Features:**

- Default unit-test configurations: address sanitizer + undefined sanitizer, and coverage
- Optional sanitizer configurations (memory, thread) are present in the workflow and can be re-enabled
- Code coverage reporting using gcovr
- Coverage reports in multiple formats (HTML, XML, JSON)
- Runs on GitHub-hosted runners unless `vars.LINUX_AMD_RUNNER` is set
- 15-minute timeout for test execution
- Parallel test execution with ctest

**Outputs:**

- Coverage reports (HTML, XML, JSON)
- Test results

### Integration Tests

**File:** [`.github/workflows/pr-integration-tests.yaml`](./pr-integration-tests.yaml)

**Triggers:**

- Pull requests to `main` and `release/**` (except `release/*-lts`) when `source/**`, the workflow file or its script changes

**Purpose:** Runs a selection of the pytest suite in `source/tests/integration`, which comes from upstream, against a build of the agent.

**Jobs:**

1. **integration-tests** - Builds the agent and runs each group of tests twice, the second time with strict Valgrind:
   - HTTP inputs: the selection that upstream runs in `input-http-pause-tests.yaml`
   - Plugins: the test harness, the Kubernetes filter, the plugins that only exist in this repository, and other behaviour we have fixed here

**Key Features:**

- Upstream does not run the whole suite in CI and neither does this workflow: some scenarios need plugins that we do not build or are not reliable
- Add tests for our own plugins under `source/tests/integration/scenarios` and list the scenario in `scripts/run-integration-tests.sh`
- Agent and Valgrind logs are uploaded when a test fails
- Run the same tests locally with `./scripts/run-integration-tests.sh`, and set `FLUENT_BIT_BINARY` to use an existing build

### Lint PRs

**File:** [`.github/workflows/pr-lint.yaml`](./pr-lint.yaml)

**Triggers:**

- Pull requests (opened, edited, synchronize, reopened)
- Manual workflow dispatch

**Purpose:** Validates code quality and style across multiple dimensions.

**Jobs:**

1. **hadolint-pr** - Lints Dockerfiles using Hadolint
2. **release-scripts-pr** - Tests the release scripts with BATS (`scripts/tests`)
3. **shellcheck-pr** - Lints shell scripts using Shellcheck
4. **actionlint-pr** - Lints GitHub Actions workflows using Actionlint, with ShellCheck on the `run:` steps
5. **workflow-file-format-pr** - Verifies workflow files are formatted
6. **prchecker-lint** - Validates PR title format (conventional commits)
7. **actions-pin-sha** - Checks workflow action pinning to SHAs
8. **zizmor-lint** - Runs zizmor security linting for workflows and fails on any finding, using the pinned zizmor version and the repository `zizmor.yml` configuration

**Key Features:**

- Dockerfile linting with Hadolint
- Shell script linting with Shellcheck (excludes vendored code)
- GitHub Actions workflow validation
- Conventional commit enforcement for PR titles
- Skips validation for Dependabot PRs

### Lint Package PRs

**File:** [`.github/workflows/pr-lint-packages.yaml`](./pr-lint-packages.yaml)

**Triggers:**

- Pull requests affecting packaging files
- Manual workflow dispatch

**Purpose:** Validates Debian package quality using Lintian.

**Jobs:**

1. **build-packages-for-ubuntu** - Builds test packages for Ubuntu 24.04
2. **lintian-pr** - Runs Lintian checks on generated DEB packages

**Key Features:**

- Builds Ubuntu packages for testing
- Runs Lintian with custom configuration
- Lists package contents and control files
- Validates package dependencies

### Dependency Review

**File:** [`.github/workflows/pr-dependency-review.yml`](./pr-dependency-review.yml)

**Triggers:**

- Pull requests

**Purpose:** Blocks pull requests that introduce high-severity vulnerable dependencies.

**Jobs:**

1. **dependency-review** - Runs GitHub dependency review with PR summary comments

### Scorecard Security

**File:** [`.github/workflows/scorecards.yml`](./scorecards.yml)

**Triggers:**

- Push to `main`
- Weekly schedule (Tuesday 07:30 UTC)
- Branch protection rule events

**Purpose:** Runs OpenSSF Scorecard analysis and uploads SARIF results to GitHub code scanning.

**Jobs:**

1. **analysis** - Executes Scorecard checks, uploads SARIF artifact, and publishes code scanning results

### Auto Release

**File:** [`.github/workflows/cron-auto-release.yaml`](./cron-auto-release.yaml)

**Triggers:**

- Schedule: 1st day of month at 14:00 UTC (25.10 LTS releases)
- Schedule: 15th day of month at 14:00 UTC (26.4 LTS releases)
- Schedule: Mondays at 10:00 UTC (latest releases)
- Manual workflow dispatch

**Purpose:** Automatically creates release tags based on the last successful build.

**Jobs:**

1. **find-last-good** - Finds the last successful build commit and works out its tag with `scripts/get-next-release-tag.sh`
2. **create-tag** - Creates and pushes a new version tag

**Key Features:**

- Automatic tag creation based on schedule
- Different versioning for LTS (25.10.x) and mainline (vYY.M.W)
- Finds last successful "Branch Build and Test" workflow run
- Fails if that commit of `main` was already released, unless run by hand with `allow-repeat`. An LTS commit is always released again, to pick up dependency updates such as newer base images. It only gets a warning, which says so when the branch has newer commits, because then none of them has passed its tests
- Fails if the tag already exists
- Uses PAT to trigger downstream workflows
- Dry-run support for testing (manual runs only; a dry run creates the tag locally but does not push it)
- Manual runs take `branch`, `tag-prefix`, `dry-run` and `allow-repeat` inputs

**Tag Formats:**

- LTS: `v25.10.x` or `v26.4.x` (incremental patch version)
- Mainline: `vYY.M.W` (year.month.week), for the Monday of the week, or the next free number if that tag exists

### Update Docs Workflow Pin

**File:** [`.github/workflows/cron-update-docs-workflow-pin.yaml`](./cron-update-docs-workflow-pin.yaml)

**Triggers:**

- Weekly schedule (Monday 06:00 UTC)
- Manual workflow dispatch

**Purpose:** Keeps the pinned reusable workflow SHA in `release-build.yaml` up to date with the latest commit on `telemetryforge/documentation` `main` branch, while still using immutable SHA pinning.

**Jobs:**

1. **update-docs-workflow-pin** - Resolves latest SHA, updates the pinned `uses:` reference if needed, and opens a PR against the branch the workflow ran on

**Key Features:**

- Strict SHA pinning maintained in `release-build.yaml`
- Automatic upstream main-branch SHA resolution via GitHub API
- No-op safe updates (no PR when there is no file diff)
- `dry-run` option for manual runs: it shows the diff and needs no credentials, as it does not push or open a PR
- The PR targets the branch the run is on, so a run on an LTS branch opens its PR against that branch
- Pin resolution/update logic is implemented in `scripts/update-docs-workflow-pin.sh` for local verification

**Local verification:**

- `./scripts/update-docs-workflow-pin.sh`

### Update Version on Release

**File:** [`.github/workflows/release-update-version.yaml`](./release-update-version.yaml)

**Triggers:**

- Push of version tags (`v*`)
- Manual workflow dispatch

**Purpose:** Updates version numbers in the codebase after a release.

**Jobs:**

1. **update-version** - Updates version to next expected version and creates PR

**Key Features:**

- Automatic version increment for LTS releases
- Date-based versioning for mainline
- Creates PR with version updates
- Auto-merge enabled for version PRs
- Supports dry-run mode

**Version Logic:**

- LTS tags (`v25.10.x`, `v26.4.x`): Increments patch version
- Mainline: works out the tag of the next release, a week ahead, with `scripts/get-next-release-tag.sh` (`vYY.M.W`), the same scheme as `cron-auto-release.yaml`

### Regenerate Release Checksums

**File:** [`.github/workflows/release-regenerate-checksums.yaml`](./release-regenerate-checksums.yaml)

**Triggers:**

- Manual workflow dispatch only, with the versions to regenerate (e.g. `26.12.3 26.11.5`)

**Purpose:** Replaces the checksums of published releases with ones that match their packages. Releases before #443 was fixed wrote the checksums before the packages were signed, so they do not match.

**Jobs:**

1. **regenerate-checksums** - Runs `scripts/regenerate-release-checksums.sh` for each version

**Key Features:**

- Runs only from `main`, one run at a time
- Downloads the packages of each release from the release bucket and never changes them, and also downloads the published checksum files to report and back up the wrong ones
- Generates, signs and checks the checksums with `scripts/sign-packages.sh` (`CHECKSUMS_ONLY=true`), then uploads only the `.sha256`, `.sha256.gpg` and `.sha256.asc` files
- Keeps the old checksum files in `VERSION/checksums-before-regeneration/` and never overwrites them there, so a later run only adds the ones an earlier run missed
- `dry-run` (the default) reports which published checksums are wrong, needs no signing key and uploads nothing

### LTS Branch Updates

**File:** [`.github/workflows/cron-lts-update-branches.yaml`](./cron-lts-update-branches.yaml)

**Triggers:**

- Weekly schedule (Sunday 00:00 UTC)
- Manual workflow dispatch

**Purpose:** Automatically propagates `.github/` workflow and action changes from `main` into LTS release branches by opening a PR against each branch.

**Jobs:**

1. **lts-branch-updates** - Opens a PR against each LTS branch with changes from `main`

**Key Features:**

- Targets all active LTS branches (e.g. `release/25.10-lts`)
- Copies `scripts/` as well, except `setup-code.sh`, using `scripts/update-lts-from-main.sh`
- Removes workflows and scripts that `main` has removed or renamed
- Dry-run support for testing
- Scheduled updates reduce churn from frequent dependency and workflow-action updates

### Upstream Release Sync

**File:** [`.github/workflows/cron-upstream-releases.yaml`](./cron-upstream-releases.yaml)

**Triggers:**

- Manual workflow dispatch. A daily schedule is added when the upstream sync is rolled out

**Inputs:**

- `branch` - A branch tracked in `upstream-tracking.json`. Empty, the default, means every tracked branch
- `version` - The upstream release to sync to, `vX.Y.Z`. Only allowed with `branch`. Empty means the newest release of the series of each branch, as `upstream_sync.py check` reports it. Only `main` may move to a later series, so a series change is only started by hand, for `main` with a version
- `dry-run` - Produce the reports without creating a PR or updating the issue. Default: `true`

**Purpose:** Merges the newest upstream Fluent Bit release of the series that each tracked branch follows and opens a draft PR for review, one per branch. Also keeps the one issue about newer upstream series up to date.

**Jobs:**

1. **branches** - Runs `scripts/ci-upstream-sync.sh branches`, which reads `upstream-tracking.json` at the checked-out commit, checks the inputs and every branch name, and outputs the matrix of branches, each with an artifact name without a slash (`upstream-sync-release-26.4-lts` for `release/26.4-lts`). Then `scripts/ci-upstream-sync.sh check-all` checks every tracked branch for the issue and uploads `check-all.json` as the `upstream-sync-check` artifact; a failure there is only a warning. Has `contents: read` and no secrets
2. **merge** - One job per branch of the matrix, without fail-fast. Runs `scripts/ci-upstream-sync.sh merge`: checks the branch, merges the release into the branch as a commit object, writes its report and runs `verify` on it. Uploads the artifact of the branch: the check result, `merge.json`, `areas.json`, `report.md`, `verify.txt`, `result.json` and `sync.bundle`, a git bundle of the sync commit that needs its parent. Has `contents: read` and no secrets, because it processes upstream content. Writes the check result, the report and the result of `verify` to the job summary
3. **publish** - Skipped for a dry run. One job per branch of the matrix, without fail-fast, also when the merge of another branch failed. Gets the CI token as `cron-lts-update-branches.yaml` does, checks `result.json` of the artifact of its branch with `scripts/ci-upstream-sync.sh result`, checks the bundle with `receive`, then runs `scripts/publish-upstream-sync.sh --scheduled`
4. **issue** - Runs once, after the branches. For a run that is not a dry run, gets the CI token, checks `check-all.json` with `validate-check` and runs `scripts/upstream-series-issue.sh`. Fails the run when the check of all branches failed

**Key Features:**

- The same scripts run locally: `scripts/sync-upstream.sh` does the whole sync in a new worktree
- The publish job uses nothing from the artifact as a command or path. It only takes the commit of the bundle, after checking that the bundle has one head, a commit titled `feat: update to upstream <version>` whose only parent is the tip of the branch on origin now
- Without a newer release for a branch, its jobs end successfully; the issue is still updated
- PRs are drafts on `sync/upstream-<branch with / as ->-<version>`, labelled `upstream-sync` and `build-packages`. An existing PR for the version, open or closed, or an older open sync PR of the same series, means no new PR. A branch of that name without a PR that is not this sync unchanged fails the publish job of that branch, so that it is not left without a PR unnoticed
- `result` accepts only the branch of the matrix entry with either a `vX.Y.Z` version and a full commit SHA, or both empty when there is nothing to sync. `receive` accepts only a commit whose changes are all under `source/` or to `upstream-sync-todo.txt` or `upstream-tracking.json`, in any combination. `validate-check` checks the check result, which must have every tracked branch once, before the issue is updated
- Each branch is checked and synced on its own. When the check of all branches fails, the issue is not updated and the run fails at its end, after the reports are uploaded and the PRs are published
- One concurrency group without cancelling a running run. GitHub keeps only one pending run per group, so when several runs are dispatched quickly, a pending one in the middle can be cancelled

### PR Upstream Sync Check

**File:** [`.github/workflows/pr-upstream-sync.yaml`](./pr-upstream-sync.yaml)

**Triggers:**

- Pull requests (opened, synchronize, reopened)

**Purpose:** Checks that an upstream sync PR is complete: no conflict markers or todo file are left, and the merged upstream changes are all there.

**Jobs:**

1. **upstream-sync-complete** - Reports the `PR - Upstream sync complete` check. For a PR whose branch starts with `sync/upstream-` it runs `scripts/ci-upstream-sync.sh verify-pr`, which runs `upstream_sync.py verify` on the head of the PR. Every other PR passes at once

**Key Features:**

- Meant as a required check on each tracked branch, so the job always runs and decides in its steps: a workflow `paths` or `branches` filter would leave the required check pending
- It goes by the branch name (`sync/upstream-`), so it is a convention check for the automated flow
- The checking script comes from the base branch, checked out separately, so a sync PR cannot change the script it is checked with. It can still change the workflow file itself, which review must catch
- Checks out the head commit of the PR with its full history, not the merge commit that `pull_request` uses by default
- Uses `pull_request` with a read-only token and no secrets, so PRs from forks get the same check safely

## Reusable Workflows

### Get Build Metadata

**File:** [`.github/workflows/call-get-metadata.yaml`](./call-get-metadata.yaml)

**Purpose:** Extracts build metadata (version, date, linux targets, OSS version) required for builds. Handles differences between PR builds, staging builds, and releases.

**Inputs:**

- `ref` - The commit, SHA, or branch to use in this repository. Default: `main`
- `get-version-from-tag` - If true, extract version from git tag (for releases); if false, from Dockerfile (for PRs/staging). Default: `false`
- `tag` - The release tag to take the version from, e.g. `refs/tags/v26.12.4`. Default: `ref`. Releases pass the commit being released as `ref`, so that the OSS version and targets come from that commit even if the tag moves
- `use-full-linux-targets` - If true, use `.linux_targets` from build-config.json (for PR builds); if false, use `.release.linux_targets` (for staging/releases). Default: `true`

**Jobs:**

1. **get-metadata** - Extracts metadata from repository files

**Outputs:**

- `date` - Nightly build date/timestamp (always generated as `YYYY-MM-DD-HH_MM_SS` format)
- `linux-targets` - JSON array of Linux build targets (full set for PRs, reduced set for staging/releases)
- `version` - The build version (from Dockerfile or git tag)
- `oss-version` - The OSS (Fluent Bit) version from source/oss_version.txt
- `ubi-image-base` - Canonical UBI image base (`ghcr.io/telemetryforge/agent/ubi`)
- `debian-image-base` - Canonical Debian image base (`ghcr.io/telemetryforge/agent/debian`)

### Get Image Base Names

**File:** [`.github/workflows/call-get-image-base-names.yaml`](./call-get-image-base-names.yaml)

**Purpose:** Provides canonical UBI and Debian image base names as reusable outputs.

**Inputs:**

- None

**Jobs:**

1. **get-image-bases** - Exposes canonical image base names for downstream workflows

**Outputs:**

- `ubi-image-base` - Canonical UBI image base (`ghcr.io/telemetryforge/agent/ubi`)
- `debian-image-base` - Canonical Debian image base (`ghcr.io/telemetryforge/agent/debian`)

**Usage Examples:**

PR builds (full targets, version from Dockerfile):
```yaml
get-metadata:
  uses: ./.github/workflows/call-get-metadata.yaml
  with:
    ref: ${{ github.ref }}
    get-version-from-tag: false
    use-full-linux-targets: true
```

Staging builds (release targets, version from Dockerfile), as `build.yaml` passes the commit of the run:
```yaml
get-metadata:
  uses: ./.github/workflows/call-get-metadata.yaml
  with:
    ref: ${{ github.sha }}
    get-version-from-tag: false
    use-full-linux-targets: false
```

Release builds (release targets, version from the tag name, and the OSS version from the commit being released, which the docs PR uses):
```yaml
get-metadata:
  uses: ./.github/workflows/call-get-metadata.yaml
  with:
    ref: ${{ github.sha }}
    tag: ${{ github.ref }}
    get-version-from-tag: true
    use-full-linux-targets: false
```

### Build Containers

**File:** [`.github/workflows/call-build-containers.yaml`](./call-build-containers.yaml)

**Purpose:** Builds multi-architecture container images with signing.

**Inputs:**

- `version` - Version to build
- `ref` - Git reference to checkout
- `dockerhub-username` - Docker Hub username for pulls
- `platforms` - JSON platform list (for example `["amd64"]` in PR builds). Leave it blank to build every platform in `container_platforms` of `build-config.json`. A requested platform that is not in that list is left out, and the build fails if none is left, including for `[]`
- `nightly-build-info` - Nightly build metadata string

**Secrets:**

- `cosign_private_key` - Cosign signing key
- `cosign_private_key_password` - Cosign key password
- `dockerhub-token` - Docker Hub token

**Jobs:**

1. **resolve-image-bases** - Resolves canonical UBI and Debian image base names via `call-get-image-base-names.yaml`
2. **resolve-platforms** - Runs `scripts/get-container-platforms.sh` on the commit being built to pick the platforms
3. **build-ubi-single-arch-container-images** - Matrix-calls single-arch builds for UBI across selected platforms
4. **build-debian-single-arch-container-images** - Matrix-calls single-arch builds for Debian across selected platforms
5. **build-ubi-container-image-manifest-and-sign** - Invokes reusable manifest+sign workflow for UBI image
6. **build-debian-container-image-manifest-and-sign** - Invokes reusable manifest+sign workflow for Debian image

**Outputs:**

- `version` - Resolved container image version tag from `docker/metadata-action` (event-aware and tag-prefix safe)

**Key Features:**

- Multi-architecture support (AMD64, ARM64, s390x)
- Canonical image base names sourced from metadata outputs
- Separate UBI and Debian build chains so each manifest/sign job depends only on its own image digests
- Explicit per-image manifest/sign calls (no matrix in orchestration layer)
- Image signing with Cosign (key-based and OIDC)
- Digest-based manifest creation
- Test image for BATS tests (AMD64 only)

### Build Container Manifest And Sign

**File:** [`.github/workflows/call-build-container-manifest-and-sign.yaml`](./call-build-container-manifest-and-sign.yaml)

**Purpose:** Reusable per-image manifest creation and signing workflow.

**Inputs:**

- `image-base` - Full image base name (`ghcr.io/telemetryforge/agent/ubi` or `ghcr.io/telemetryforge/agent/debian`)

**Secrets:**

- `cosign_private_key` - Cosign signing key
- `cosign_private_key_password` - Cosign key password

**Jobs:**

1. **build-container-images-manifest** - Creates and publishes multi-arch image manifest and resolves metadata version
2. **build-container-images-sign** - Signs the published image manifest (key and OIDC)

**Outputs:**

- `version` - Resolved container image version tag from `docker/metadata-action`

### Build Single Architecture Container

**File:** [`.github/workflows/call-build-container-single-arch.yaml`](./call-build-container-single-arch.yaml)

**Purpose:** Reusable per-platform container build used by `call-build-containers.yaml`.

**Inputs:**

- `version` - Version to build
- `ref` - Git reference to checkout
- `image-base` - Target base image name
- `definition` - Dockerfile to use
- `platform` - Target architecture (`amd64`, `arm64`, or `s390x`)
- `dockerhub-username` - Docker Hub username for pulls
- `nightly-build-info` - Nightly build metadata string

**Secrets:**

- `dockerhub-token` - Docker Hub token

**Jobs:**

1. **build-single-arch** - Builds and pushes production image digest; builds test image for AMD64

**Outputs:**

- `digest` - Production image digest

### Build Linux Packages

**File:** [`.github/workflows/call-build-linux-packages.yaml`](./call-build-linux-packages.yaml)

**Purpose:** Builds Linux packages (DEB, RPM) for multiple distributions.

**Inputs:**

- `target-matrix` - JSON array of target distributions
- `version` - Version to build
- `ref` - Git reference to checkout
- `nightly-build-info` - Nightly build information
- `run-tests` - Run CentOS 6 package checks (default: true)
- `dockerhub-username` - Docker Hub username

**Secrets:**

- `gpg_private_key` - GPG signing key
- `gpg_private_key_password` - GPG key password
- `dockerhub-token` - Docker Hub token

**Jobs:**

1. **build-packages** - Builds packages for each distribution

**Supported Distributions:**

- AlmaLinux (8, 9, 10)
- Amazon Linux (2023)
- CentOS (6, 7, 8, 9, 10)
- Mariner (2)
- Rocky Linux (8, 9, 10)
- Debian (Buster, Bullseye, Bookworm, Trixie)
- Ubuntu (20.04, 22.04, 24.04)
- openSUSE Leap (16.1)
- SLES (15.7)

**Key Features:**

- Multi-distribution support
- ARM64 and AMD64 builds
- Package dependency listing
- Artifact upload per distribution
- QEMU support for cross-compilation

### Build Windows Packages

**File:** [`.github/workflows/call-build-windows-packages.yaml`](./call-build-windows-packages.yaml)

**Purpose:** Builds Windows packages (EXE, MSI, ZIP).

**Inputs:**

- `version` - Version to build
- `ref` - Git reference to checkout
- `nightly-build-info` - Nightly build information
- `run-tests` - Run Windows event log tests (default: true)

**Jobs:**

1. **call-build-windows-package** - Builds Windows packages

**Key Features:**

- Windows Server 2025 runner
- vcpkg for dependency management
- Static linking
- CMake 3.31.6
- Windows event log runtime regression tests, except for tagged builds
- NSIS for installer creation
- Multiple package formats (EXE, MSI, ZIP)

**Dependencies:**

- OpenSSL (via vcpkg)
- libyaml (via vcpkg)
- libgit2 (via vcpkg)
- WinFlexBison

### Build macOS Packages

**File:** [`.github/workflows/call-build-macos-packages.yaml`](./call-build-macos-packages.yaml)

**Purpose:** Builds macOS packages (PKG) for Apple Silicon. The Intel package is disabled in the build matrix.

**Inputs:**

- `version` - Version to build
- `ref` - Git reference to checkout
- `nightly-build-info` - Nightly build information
- `run-tests` - Reserved for package build tests (default: true; currently unused)

**Jobs:**

1. **call-build-macos-package** - Builds macOS packages

**Platforms:**

- macOS Apple Silicon (macos-15)
- macOS Intel (macos-15-intel) is commented out of the matrix and not built

**Key Features:**

- Homebrew for dependencies
- Static linking (removes dynamic libraries)
- CMake 3.31.6
- ProductBuild packaging
- Linkage verification
- Configuration validation

**Dependencies:**

- bison, flex, gnu-sed
- libyaml, openssl, libgit2
- cyrus-sasl, rocksdb

### Test Containers

**File:** [`.github/workflows/call-test-containers.yaml`](./call-test-containers.yaml)

**Purpose:** Comprehensive container testing including BATS, Kubernetes, and certification.

**Inputs:**

- `ref` - Repository reference
- `image` - Full image name
- `image-tag` - Image tag to test

**Secrets:**

- `github-token` - GitHub token for registry access

**Jobs:**

1. **get-meta** - Extracts Kubernetes versions for testing
2. **test-bats-container** - Runs BATS functional tests
3. **test-verify-signatures** - Verifies image signatures with Cosign
4. **test-redhat-certification** - Tests UBI images for Red Hat certification
5. **test-kubernetes** - Runs tests on multiple Kubernetes versions
6. **test-complete** - Aggregates test results

**Key Features:**

- BATS functional tests in container
- Container integration tests with Rush parallelism
- Cosign signature verification
- Red Hat Preflight certification checks
- Multi-version Kubernetes testing
- Conditional Red Hat tests (UBI images only)

### Test Containers on Kubernetes

**File:** [`.github/workflows/call-test-containers-k8s.yaml`](./call-test-containers-k8s.yaml)

**Purpose:** Tests container images on Kubernetes clusters.

**Inputs:**

- `ref` - Repository reference
- `image` - Full image name
- `image-tag` - Image tag to test
- `kind-version` - Kubernetes version to test

**Secrets:**

- `github-token` - GitHub token for registry access

**Jobs:**

1. **test-containers** - Runs Kubernetes integration tests

**Key Features:**

- Kind cluster creation
- Helm and kubectl setup
- BATS integration tests
- Rush for parallel execution
- Debug output on failure
- Multi-version Kubernetes support

### Test Packages

**File:** [`.github/workflows/call-test-packages.yaml`](./call-test-packages.yaml)

**Purpose:** Tests Linux packages on target distributions.

**Inputs:**

- `build-matrix` - JSON array of build targets
- `version` - Version to test
- `ref` - Repository reference
- `dockerhub-username` - Docker Hub username
- `base-ref` - Optional. The branch a PR targets, for callers whose run is not for the PR itself (`pr-comment-build.yaml`). With `release/25.10-lts` the tests use the 25.10 install path `/opt/fluentdo-agent`

**Secrets:**

- `github-token` - GitHub token
- `dockerhub-token` - Docker Hub token

**Jobs:**

1. **call-test-packages-get-meta** - Converts build matrix to test matrix
2. **call-test-packages-functional** - Runs functional tests in containers
3. **call-test-packages-integration** - Runs integration tests on actual OS

**Key Features:**

- Automatic test target generation
- Docker image availability verification
- Functional tests using Dokken containers
- Integration tests on Ubuntu and Windows
- BATS test execution
- Package installation verification

**Test Types:**

- Functional: Tests in Dokken containers
- Integration: Tests on actual OS (Ubuntu, Windows)

### Publish Release Images

**File:** [`.github/workflows/call-publish-release-images.yaml`](./call-publish-release-images.yaml)

**Purpose:** Promotes release images to production registries.

**Inputs:**

- `version` - Container tag to promote

**Secrets:**

- `github-token` - GitHub token

**Jobs:**

1. **get-image-bases** - Resolves canonical UBI and Debian image base names via `call-get-image-base-names.yaml`
2. **promote-ghcr-images** - Promotes images to top-level GHCR registries
3. **promote-redhat-catalog-images** - Submits UBI images to Red Hat catalog

**Key Features:**

- UBI image promotion to `ghcr.io/telemetryforge/agent:version`
- Debian image promotion to `ghcr.io/telemetryforge/agent:version-slim`
- Red Hat certification submission
- Skopeo for multi-arch image copying
- Preflight validation before submission

## Composite Actions

### Sign Packages

**File:** [`.github/actions/sign-packages/action.yml`](.github/actions/sign-packages/action.yml)

**Purpose:** Downloads build artefacts, filters development headers/extras, authenticates with GCP, retrieves the GPG key from Secret Manager, and signs all packages, then generates, signs and checks their checksums. Signed packages are left in `./output/` for the calling job to continue with.

Used by the `staging-upload` job in `build.yaml` and the `release` job in `release-build.yaml`.

**Steps performed:**
1. Download `*package*` artifacts into `output/`
2. Filter out header and extra packages (`.rpm`, `.deb` variants)
3. Install signing tools (`rpm`, `debsigs`, `coreutils`)
4. Authenticate with GCP via OIDC
5. Retrieve GPG key and passphrase from GCP Secret Manager
6. Import GPG key
7. Stop if no GPG key was imported, otherwise run `./scripts/sign-packages.sh`, which:
   - signs the RPM and DEB packages first
   - removes the signature again from the RPMs of legacy distributions (CentOS 6, 7 and 8, AlmaLinux 8, Rocky Linux 8) that reject it, in the folders of every architecture, including the `.arm64v8` ones
   - then generates the `.sha256` checksums, signs them and checks them with `sha256sum -c`

### Get Package Name
**File:** [`.github/actions/get-package-name/action.yml`](.github/actions/get-package-name/action.yml)

**Purpose:** Converts distribution names to standardized package artifact names.

**Inputs:**

- `distro` - Distribution name (e.g., `centos/7`, `ubuntu/24.04`)

**Outputs:**

- `package-name` - Formatted package name (e.g., `package-centos-7`, `package-ubuntu-24.04`)

**Usage:**

```yaml
- name: Get package name
  uses: ./.github/actions/get-package-name
  id: get_package_name
  with:
    distro: "ubuntu/24.04"

- name: Use package name
  run: echo "${{ steps.get_package_name.outputs.package-name }}"
```

## Workflow Diagrams

### Main Build and Release Flow

```mermaid
sequenceDiagram
  participant PR as pull_request
  participant Push as push(main/release/**)
  participant Tag as push(v*)
  participant PRContainer as pr-container-build.yaml
  participant PRPackage as pr-package-build.yaml
  participant BranchBuild as build.yaml
  participant RelBuild as release-build.yaml
  participant Registry as GHCR
  participant GCS as GCS Buckets
  participant Docs as External Docs Workflow

  alt PR validation context
    opt PR changes a path in the container filter
      PR->>PRContainer: Trigger container PR pipeline
      PRContainer->>PRContainer: get-meta (full linux targets)
      PRContainer->>PRContainer: build-image (platforms=[amd64], UBI+Debian)
      PRContainer->>Registry: Push PR container images
      PRContainer->>PRContainer: test-containers (UBI+Debian)
      PRContainer->>PRContainer: tests-complete
    end
    PR->>PRPackage: Trigger package PR pipeline
    PRPackage->>PRPackage: get-meta (full linux targets)
    opt PR labels request package builds
      PRPackage->>PRPackage: build-linux / build-windows / build-macos
      PRPackage->>PRPackage: test-packages
    end
    PRPackage->>PRPackage: tests-complete
  else Branch staging context
    Push->>BranchBuild: Trigger branch pipeline
    BranchBuild->>BranchBuild: get-meta (release linux targets)
    BranchBuild->>BranchBuild: build-image (default platforms)
    BranchBuild->>Registry: Push signed multi-arch images
    BranchBuild->>BranchBuild: build-linux + build-windows + build-macos
    BranchBuild->>BranchBuild: test-containers + test-packages
    BranchBuild->>BranchBuild: staging-upload (sign packages)
    BranchBuild->>GCS: Upload staging artifacts
    BranchBuild->>BranchBuild: tests-complete
  else Tagged release context
    Tag->>RelBuild: Trigger release pipeline
    RelBuild->>RelBuild: get-meta (version from tag)
    RelBuild->>RelBuild: build-image + build-linux + build-windows + build-macos
    par Promote images
      RelBuild->>Registry: copy-common-images
    and Create release
      RelBuild->>RelBuild: release job (SBOM, schema, tarballs, signing)
      RelBuild->>GCS: Upload release artifacts
    end
    RelBuild->>Docs: update-docs (after copy-common-images and release)
  end
```

### Container Build Flow

```mermaid
sequenceDiagram
  participant Caller as Calling Workflow
  participant Multi as call-build-containers
  participant Bases as call-get-image-base-names
  participant SingleUBI as call-build-container-single-arch (UBI)
  participant SingleDeb as call-build-container-single-arch (Debian)
  participant PerImage as call-build-container-manifest-and-sign
  participant Registry as GHCR

  Caller->>Multi: with version/ref/platforms/nightly-build-info
  Multi->>Bases: Resolve canonical image base names

  par For each UBI platform
    Multi->>SingleUBI: Invoke single-arch reusable workflow
    SingleUBI->>SingleUBI: Build production image by digest
    alt platform == amd64
      SingleUBI->>SingleUBI: Build amd64 test image
    end
    SingleUBI->>Registry: Push image digest(s)
    SingleUBI-->>Multi: Upload digest artifact
  and For each Debian platform
    Multi->>SingleDeb: Invoke single-arch reusable workflow
    SingleDeb->>SingleDeb: Build production image by digest
    alt platform == amd64
      SingleDeb->>SingleDeb: Build amd64 test image
    end
    SingleDeb->>Registry: Push image digest(s)
    SingleDeb-->>Multi: Upload digest artifact
  end

  Multi->>PerImage: Invoke for UBI image
  PerImage->>PerImage: Build and push UBI manifest
  PerImage->>PerImage: Sign UBI manifest
  Multi->>PerImage: Invoke for Debian image
  PerImage->>PerImage: Build and push Debian manifest
  PerImage->>PerImage: Sign Debian manifest
  PerImage->>Registry: Push manifests and signatures
```

### Package Build and Test Flow

```mermaid
sequenceDiagram
  participant PR as pr-package-build/pr-comment-build
  participant Branch as build.yaml
  participant Release as release-build.yaml
  participant BuildLinux as call-build-linux-packages
  participant TestPkgs as call-test-packages
  participant Artifacts as GitHub Artifacts

  alt PR label or PR comment requests linux packages
    PR->>BuildLinux: Build requested linux targets
    BuildLinux->>Artifacts: Upload package artifacts
    PR->>TestPkgs: Test same linux target matrix
    TestPkgs->>Artifacts: Download artifacts
    TestPkgs->>TestPkgs: Functional + integration tests
  else Branch build context
    Branch->>BuildLinux: Build release linux targets
    BuildLinux->>Artifacts: Upload package artifacts
    Branch->>TestPkgs: Test release linux target matrix
  else Tagged release context
    Release->>BuildLinux: Build release linux targets
    BuildLinux->>Artifacts: Upload package artifacts
    Note over Release,TestPkgs: release-build.yaml does not run package tests
  end
```

### Auto Release Flow

```mermaid
sequenceDiagram
  participant Cron as Scheduled Trigger
  participant Manual as workflow_dispatch
  participant Find as find-last-good
  participant Tag as create-tag
  participant GH as GitHub
  participant Build as Release workflows

  alt Scheduled run
    Cron->>Find: 1st day 14:00 / 15th day 14:00 / Mondays 10:00
    Find->>Find: Select branch and tag prefix from schedule
  else Manual run
    Manual->>Find: branch + tag-prefix + dry-run + allow-repeat
  end

  Find->>GH: Query workflow runs
  Find->>Find: Workflow=Branch Build and Test, Job=All tests complete
  Find->>Find: Find last successful build
  Find->>Find: get-next-release-tag.sh works out the tag
  alt branch is not main
    Find->>Find: Next incremental LTS tag
  else branch is main
    Find->>Find: Date-based mainline tag vYY.M.W
  end
  Find-->>Tag: Provide commit SHA and tag name

  Tag->>GH: Checkout commit
  Tag->>GH: Check if tag exists

  alt Tag does not exist
    Tag->>Tag: Create tag
    opt not a manual dry run
      Tag->>GH: Push tag (PAT)
      GH->>Build: Trigger release workflows
    end
  else Tag exists
    Tag->>Tag: Fail the job
  end
```

### Test Container Flow

```mermaid
sequenceDiagram
    participant Caller as Calling Workflow
  participant Meta as get-meta
  participant BATS as test-bats-container
  participant Sig as test-verify-signatures
  participant RH as test-redhat-certification
  participant K8s as test-kubernetes(matrix)
  participant K8sCall as call-test-containers-k8s
  participant Complete as test-complete

  Caller->>Meta: Read kind_versions from build-config.json

  par BATS and integration tests
    Meta->>BATS: start
    BATS->>BATS: Pull image/test variant
    BATS->>BATS: Run BATS functional+integration tests
  and Signature verification
    Meta->>Sig: start
    Sig->>Sig: Verify Cosign signatures
  and Red Hat certification
    alt image contains '/ubi'
      Meta->>RH: start
      RH->>RH: Run preflight certification checks
    else non-UBI image
      RH->>RH: Skipped
    end
  and Kubernetes matrix tests
    Meta->>K8s: start matrix(kind_versions)
    K8s->>K8sCall: invoke reusable k8s test workflow
    K8sCall->>K8sCall: Create kind cluster + run tests
  end

  BATS-->>Complete: result
  Sig-->>Complete: result
  RH-->>Complete: result
  K8s-->>Complete: result
  Complete->>Complete: Aggregate with alls-green
```

### Version Update Flow

```mermaid
sequenceDiagram
  participant Tag as push(v*)
  participant Manual as workflow_dispatch
    participant Update as update-version
    participant GCP as GCP Secrets
    participant GH as GitHub
    participant PR as Pull Request

  alt Tag-triggered run
    Tag->>Update: Trigger on v* tag
  else Manual run
    Manual->>Update: Trigger with new-tag/base-branch/dry-run
  end

    Update->>Update: Checkout code
  alt Manual run
    Update->>Update: Use provided new-tag and base-branch
  else LTS tag (v25.10.x or v26.4.x)
    Update->>Update: Increment patch version
    Update->>Update: Set base branch release/x.y-lts
  else Mainline tag
    Update->>Update: get-next-release-tag.sh for a week ahead
    Update->>Update: Set base branch main
    end

    Update->>Update: Run update-version.sh
    Update->>Update: Apply version changes

    Update->>GCP: Authenticate
    Update->>GCP: Get GitHub PAT

  opt not dry-run
    Update->>PR: Create PR with changes
    PR->>PR: Add ci, automerge labels
    Update->>GH: Enable auto-merge
    GH->>GH: CI checks pass
    GH->>GH: Auto-merge PR
  end
```

### Upstream Release Sync Flow

```mermaid
sequenceDiagram
  participant Manual as workflow_dispatch
  participant Br as branches
  participant Merge as merge (per branch)
  participant Up as fluent/fluent-bit
  participant Art as Artifacts
  participant Pub as publish (per branch)
  participant Iss as issue
  participant GCP as GCP Secrets
  participant GH as GitHub

  Manual->>Br: branch + version + dry-run
  Br->>Br: branches: check the inputs and the names in upstream-tracking.json, output the matrix
  Br->>Up: check all tracked branches, a warning when it fails
  Br->>Art: upstream-sync-check: check-all.json

  loop Each branch of the matrix, without fail-fast
    Merge->>Up: Fetch release tags, read the release API
    Merge->>Merge: check the branch
    alt A release to sync
      Merge->>Merge: merge, areas, bundle of the sync commit, verify
    else Nothing to sync
      Merge->>Merge: Empty version in result.json
    end
    Merge->>Art: upstream-sync-<branch>: result.json, report, verify.txt, sync.bundle
    Merge->>Merge: Job summary with check result, report and verify

    opt not dry-run
      Pub->>GCP: Get the CI token
      Pub->>Art: Download the artifact of the branch
      Pub->>Pub: result: check result.json
      opt A release to sync
        Pub->>Pub: receive: check the bundle, add its commit
        Pub->>GH: publish-upstream-sync.sh --scheduled: push branch, open draft PR
      end
    end
  end

  opt not dry-run and the check of all branches passed
    Iss->>GCP: Get the CI token
    Iss->>Art: Download check-all.json
    Iss->>Iss: validate-check of check-all.json
    Iss->>GH: upstream-series-issue.sh: create or update the issue
  end
  Iss->>Iss: Fail the run when the check of all branches failed
```

## Configuration Files

### build-config.json

**File:** [`build-config.json`](../build-config.json)

Contains build configuration including:

- `linux_targets` - Full list of Linux distributions for PR builds
- `release.linux_targets` - Reduced list for main/release builds
- `container_platforms` - Container image platforms the branch builds. The LTS branches keep their own copy, as the sync from `main` does not change this file: 25.10 has no `s390x`, as its `debian:bookworm-slim` base is not published for it. Without it, all of `amd64`, `arm64` and `s390x` are built
- `kind_versions` - Kubernetes versions for testing

Example structure:

```json
{
  "linux_targets": [
    "almalinux/8",
    "ubuntu/24.04",
    "debian/bookworm"
  ],
  "release": {
    "linux_targets": [
      "ubuntu/24.04",
      "ubuntu/24.04.arm64v8"
    ]
  },
  "container_platforms": [
    "amd64",
    "arm64",
    "s390x"
  ],
  "kind_versions": [
    "v1.31.12",
    "v1.32.8"
  ]
}
```

### Environment Variables

Common environment variables used across workflows:

- `TELEMETRY_FORGE_AGENT_VERSION` - Version being built
- `TELEMETRY_FORGE_AGENT_IMAGE` - Container image name
- `TELEMETRY_FORGE_AGENT_TAG` - Container image tag
- `FLUENT_BIT_BINARY` - Path to Fluent Bit binary for testing
- `FLB_NIGHTLY_BUILD` - Nightly build information
- `VCPKG_BUILD_TYPE` - vcpkg build type (Windows)
- `KIND_VERSION` - Kubernetes version for testing

## Runner Labels

Runner selection for reusable workflows is centralized inside the reusable workflow definitions via repository variables. Callers do not pass runner-label inputs.

The workflows support different runner types:

- `ubuntu-latest`, `ubuntu-24.04` - Standard GitHub-hosted runners (4 vCPU, 16GB RAM)
- `ubuntu-24.04-arm` - ARM64 GitHub-hosted runners
- `ubuntu-24.04-s390x` - s390x GitHub-hosted runners
- `macos-15` - macOS Apple Silicon
- `macos-15-intel` - macOS Intel (its package build is disabled)
- `windows-2025` - Windows Server 2025

Reusable workflows derive Linux runner labels from these repository variables. GitHub-hosted runners are used when the AMD64 and ARM64 variables are not set. Only set a variable to a label that a runner serves: otherwise its jobs queue for 24 hours and are then cancelled.

- `vars.LINUX_AMD_RUNNER` (default: `ubuntu-24.04`)
- `vars.LINUX_AMD_LARGE_RUNNER` (default: `ubuntu-24.04`, for CentOS 6 package builds)
- `vars.LINUX_AMD_TEST_RUNNER` (default: `vars.LINUX_AMD_RUNNER`, for functional package tests)
- `vars.LINUX_AMD_MEMORY_RUNNER` (default: `vars.LINUX_AMD_RUNNER`, for CentOS 7 package builds)
- `vars.LINUX_ARM_RUNNER` (default: `ubuntu-24.04-arm`)
- `vars.LINUX_S390X_RUNNER` (default: `ubuntu-24.04-s390x`). QEMU is set up only on AMD64 and ARM64 runners that are not Namespace runners, so a native s390x runner builds without emulation

## Secrets

Required secrets for workflows:

- `GITHUB_TOKEN` - Automatically provided by GitHub Actions
- `DOCKERHUB_PUBLIC_READ_TOKEN` - Docker Hub read-only token
- `COSIGN_PRIVATE_KEY` - Cosign signing key
- `COSIGN_PASSWORD` - Cosign key password
- `GITHUB_CI_PAT` - Personal access token for triggering workflows
- `RHEL_AGENT_PUBLISH_API_KEY` - Red Hat API key for certification

## Best Practices

1. **PR Labels** - Use labels to control workflow execution:
   - `build-packages` - Build all packages
   - `build-linux` - Build Linux packages only
   - `build-windows` - Build Windows packages only
   - `build-macos` - Build macOS packages only

2. **Testing** - All changes should pass:
   - Unit tests with sanitizers
   - Linting (Hadolint, Shellcheck, Actionlint)
   - Functional tests (BATS)
   - Integration tests (on target OS)
   - Kubernetes tests (multiple versions)

3. **Releases** - Version tags trigger full release:
   - Build all platforms
   - No tests run in the release build: `cron-auto-release.yaml` tags a commit whose `Branch Build and Test` run passed
   - Create GitHub release
   - Sign container images
   - Generate SBOMs
   - Update documentation

4. **Versioning**:
   - LTS: `v25.10.x`, `v26.4.x` (incremental)
   - Mainline: `vYY.M.W` (year.month.week)

5. **Reusable Workflow Permissions**:
  - Jobs that call reusable workflows should set explicit `permissions` matching the called workflow requirements (for example `packages: write` and `id-token: write` for container build/sign paths).
  - Do not rely on implicit defaults for reusable calls.

## Troubleshooting

### Build Failures

1. Check runner logs for specific errors
2. Verify dependencies are available
3. Check vcpkg cache for Windows builds
4. Verify Docker image availability for Linux builds

### Test Failures

1. Review BATS test output
2. Check Kubernetes cluster logs
3. Verify package installation on target OS
4. Review coverage reports for unit tests

### Release Issues

1. Verify tag format matches `v*`
2. Check all tests passed
3. Verify secrets are configured
4. Check GCP authentication for version updates

## Contributing

When adding new workflows:

1. Use reusable workflows for common patterns
2. Add appropriate documentation
3. Update this README with new workflows
4. Add mermaid diagrams for complex flows
5. Test with dry-run or PR labels first

## Support

For issues or questions:

- GitHub Issues: <https://github.com/telemetryforge/agent/issues>
- Documentation: <https://docs.telemetryforge.io>
- Email: <info@telemetryforge.io>
