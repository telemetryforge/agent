# Agent Instructions for CI/CD Workflows

This file captures the rules, conventions, and important context for AI agents (and human contributors) working on the GitHub Actions workflows in this repository.

## Workflow Filename Conventions

Every workflow file must use the appropriate prefix based on when it runs:

| Prefix | Rule | Examples |
|---|---|---|
| `pr-` | Workflow triggers **on pull requests** (`pull_request` event), and may also have a manual `workflow_dispatch` trigger (`pr-lint.yaml`, `pr-lint-packages.yaml`) | `pr-container-build.yaml`, `pr-package-build.yaml`, `pr-lint.yaml`, `pr-lint-packages.yaml`, `pr-dependency-review.yml` |
| `release-` | Workflow triggers **on version tag pushes** (`v*` tags), and may also have a manual `workflow_dispatch` trigger (`release-update-version.yaml`), or only a manual trigger for release maintenance (`release-regenerate-checksums.yaml`) | `release-build.yaml`, `release-update-version.yaml`, `release-regenerate-checksums.yaml` |
| `cron-` | Workflow is primarily **scheduled automation/maintenance** | `cron-auto-release.yaml`, `cron-lts-update-branches.yaml`, `cron-update-docs-workflow-pin.yaml` |
| `call-` | **Reusable workflow** called by other workflows via `uses:` | `call-build-containers.yaml`, `call-test-packages.yaml` |
| _(no prefix)_ | **General purpose**: mixed triggers (PR + branch + tag), scheduled, or manual | `build.yaml`, `unit-tests.yaml` |

When adding a new workflow file:
1. Determine what triggers it and apply the correct prefix.
2. If a workflow changes triggers (e.g. gains a `push` trigger alongside `pull_request`), rename it to drop the `pr-` prefix. A manual `workflow_dispatch` trigger alone does not need a rename.
3. Always update `README.md` in this directory when adding, removing, or renaming a workflow.

## Main CI/CD Workflows

The main build pipeline is split into four files based on trigger context:

| File | Trigger | Purpose |
|---|---|---|
| `pr-container-build.yaml` | `pull_request` (path-filtered) | PR validation for container build and container tests |
| `pr-package-build.yaml` | `pull_request` | PR validation for package build and package tests (label-gated) |
| `build.yaml` | `push` to `main`/`release/**`, `workflow_dispatch` | Builds and tests multi-arch images and packages, then signs the packages and uploads them to GCS staging, on every branch commit |
| `release-build.yaml` | `push` tags `v*` | Full release: GitHub release, SBOMs, image promotion, docs update |

`release-regenerate-checksums.yaml` is a manual maintenance workflow outside this pipeline. It runs only from `main` and replaces the wrong checksums of published releases (#443) with signed ones that match their packages, keeping the old files.

`pr-container-build.yaml` intentionally uses a narrow `paths` filter so unrelated file changes (including unrelated workflow edits) do not trigger container CI.
The current filter scope includes core runtime/build inputs such as `source/**`, `testing/**`, `config/**`, `patches/**`, `Dockerfile.*`, `build-config.json`, `licenses/**`, and workflow dependencies.

### PR labels that control optional builds

These labels on a PR enable additional jobs in `pr-package-build.yaml`:

| Label | Effect |
|---|---|
| `build-linux` | Builds Linux packages |
| `build-windows` | Builds Windows packages |
| `build-macos` | Builds macOS packages |
| `build-packages` | Builds all packages (linux + windows + macos) |

## Composite Actions

Composite actions live under `.github/actions/<name>/action.yml` and contain steps that are shared by multiple jobs. They run within the calling job's context (same filesystem, same identity/OIDC).

| Action | Purpose |
|---|---|
| `sign-packages` | Downloads `*package*` artefacts, filters headers/extras, authenticates with GCP, retrieves GPG key from Secret Manager, signs all packages, then generates, signs and checks their checksums. Leaves signed packages in `./output/`. |
| `get-package-name` | Returns the expected package name for a given target. |

### When to use a composite action vs a reusable workflow

- Use a **composite action** when steps share the same filesystem (e.g. signing packages then uploading them in the same job).
- Use a **reusable workflow** (`call-*.yaml`) when the shared work can run as an independent job with its own runner.

### Workflow simplification principle

Each workflow should only contain steps that are relevant for its specific trigger context:
- **`pr-container-build.yaml`**: Container-only PR validation path (no package jobs).
- **`pr-package-build.yaml`**: Label-gated package build/test path for PRs.
- **`build.yaml`**: Multi-arch image build, package builds, container and package tests, package signing and GCS staging upload. The upload runs when at least one package build succeeded, and a signing failure stops it. No container SBOM, no GitHub release, no container tarballs.
- **`release-build.yaml`**: Full release: signing, SBOM, container tarballs, GitHub release, GCS release upload, docs update. It does not run the container or package tests.

Do not add conditions like `if: github.ref_type == 'tag'` or `if: github.event_name != 'pull_request'` inside a workflow to gate steps. Put those steps in the correct workflow file instead.

All reusable workflows are in files prefixed `call-`. They are invoked via `uses: ./.github/workflows/call-*.yaml` from the main workflows. The `call-get-metadata.yaml` workflow is the first job in `pr-container-build.yaml`, `pr-package-build.yaml`, `build.yaml`, and `release-build.yaml`. It outputs version, date, linux targets, and OSS version that downstream jobs depend on.

| File | Purpose |
|---|---|
| `call-get-image-base-names.yaml` | Returns canonical UBI and Debian image base names |
| `call-get-metadata.yaml` | Extracts build metadata (version, date, linux targets, OSS version) and handles differences between PR, staging, and release builds using boolean inputs |
| `call-build-containers.yaml` | Builds multi-arch container images and signs them |
| `call-build-container-single-arch.yaml` | Builds one platform of a container image, called by `call-build-containers.yaml` |
| `call-build-container-manifest-and-sign.yaml` | Builds and signs a multi-arch manifest for a single image base |
| `call-build-linux-packages.yaml` | Builds DEB/RPM packages for all Linux targets |
| `call-build-windows-packages.yaml` | Builds Windows packages (EXE, MSI, ZIP) |
| `call-build-macos-packages.yaml` | Builds macOS packages (PKG) for Apple Silicon; the Intel package is disabled |
| `call-publish-release-images.yaml` | Promotes release images to standard registry locations and submits the UBI image to the Red Hat catalog |
| `call-test-containers.yaml` | Runs BATS, Kubernetes, and Red Hat certification tests |
| `call-test-containers-k8s.yaml` | Kubernetes-specific container tests |
| `call-test-packages.yaml` | Tests Linux packages on target distributions |

### Metadata Workflow Configuration

The `call-get-metadata.yaml` workflow accepts four inputs to control behavior:

- **`ref`**: Git reference (branch, tag, or commit SHA) to checkout. Defaults to `main`. The PR workflows pass `${{ github.ref }}`. `build.yaml` passes `${{ github.sha }}` so that every job builds the commit that triggered the run, and so does `release-build.yaml`, which passes the tag separately as `tag` for the version. The OSS version in the docs PR of a release therefore comes from the commit being released. The build jobs of both `build.yaml` and `release-build.yaml` check out `${{ github.sha }}`, even if the branch or tag moves later.
- **`get-version-from-tag`**: Boolean. If `true`, extracts version by stripping the `v` prefix from the git tag name (for releases). If `false`, reads version from `Dockerfile.ubi` (for PRs and staging). Default: `false`.
- **`tag`**: The release tag to take the version from when `get-version-from-tag` is `true`. Defaults to `ref`. The step fails unless the name is a `vX.Y.Z` tag.
- **`use-full-linux-targets`**: Boolean. If `true`, uses `.linux_targets` from build-config.json (full set for PR builds). If `false`, uses `.release.linux_targets` (reduced set for staging/release builds). Default: `true`.

**Example configurations:**
- **PR builds**: `get-version-from-tag: false`, `use-full-linux-targets: true`
- **Staging builds**: `get-version-from-tag: false`, `use-full-linux-targets: false`
- **Release builds**: `get-version-from-tag: true`, `use-full-linux-targets: false`

## Important Cross-Workflow Dependencies

### Workflow name referenced by cron-auto-release

`cron-auto-release.yaml` looks up the last successful run by **workflow name** to find a good commit to tag. It currently uses:

```yaml
WORKFLOW: "Branch Build and Test"
```

This matches the `name:` field in `build.yaml`. **If you rename the `build.yaml` workflow's `name:` field, you must also update `cron-auto-release.yaml`.**

### `tests-complete` job

The `tests-complete` jobs aggregate the jobs they need with `re-actors/alls-green` and fail when one of those jobs fails. They also need `get-meta`, because a failed metadata job skips every other job. `release-build.yaml` has none.

- `pr-container-build.yaml` reports `PR - All container tests complete` and `pr-package-build.yaml` reports `PR - Package tests complete`. These act as branch-protection status checks; do not rename them unless branch protection rules are updated accordingly.
- `build.yaml` reports `All tests complete`, which `cron-auto-release.yaml` looks up by name (`JOB: "All tests complete"`) to find the last good commit. If you rename it, update `cron-auto-release.yaml` too.

### Upstream sync workflows

`cron-upstream-releases.yaml` and `pr-upstream-sync.yaml` only call scripts: the logic is in `scripts/ci-upstream-sync.sh`, `scripts/upstream_sync.py`, `scripts/publish-upstream-sync.sh` and `scripts/upstream-series-issue.sh`, tested in `scripts/tests/upstream-sync-scripts.bats`. Put new logic there, not in `run:`.

- **Job split in `cron-upstream-releases.yaml`:** the `branches` job lists the branches to sync and checks all of them for the issue. The `merge` and `publish` jobs run as a matrix over those branches, with `fail-fast: false`, and `publish` runs for each branch whose merge finished even when another failed. The `issue` job runs once, after them. `branches` and `merge` keep `contents: read` and get no secrets (only the read-only `GITHUB_TOKEN`, for the release API rate limit).
- **Matrix values are untrusted:** they are branch names from `upstream-tracking.json` at the checked-out commit. `ci-upstream-sync.sh branches` validates them (letters, digits, `.`, `_`, `-` and `/`, valid for git, not starting with `-`) before it outputs them, and the jobs pass them to scripts only through `env:`. Artifact names come from that script too, with `/` replaced, and must stay unique per branch.
- **Untrusted artifacts:** `merge` processes upstream content and hands the sync commit over as a git bundle in the artifact of its branch. `publish` must keep treating that artifact as untrusted: `ci-upstream-sync.sh result` checks `result.json` before its version and commit are used (matrix job outputs cannot carry per-branch values), `receive` checks the bundle before anything uses it, and only its commit is used. Do not run commands or paths taken from the artifact.
- **CI token:** `publish` and `issue` get `GITHUB_CI_PAT` from GCP as `cron-lts-update-branches.yaml` does. In `publish` this happens before its checkout, so that the push and the PR use it. A PR opened with the `GITHUB_TOKEN` would not start the PR workflows.
- **Inputs:** `github.head_ref`, inputs, matrix values and step or job outputs reach scripts through `env:`, never inside `run:`. `version` needs `branch`; `branches` fails otherwise, so a series change is only started by hand for a named branch.
- **Dry run:** the default. `branches` and `merge` still run fully and write the job summaries; `publish` is skipped and `issue` does not update the issue.
- **Artifact checks:** `receive` only accepts a commit whose changed paths are all under `source/` or are `upstream-sync-todo.txt` or `upstream-tracking.json` as regular files, in any combination (what `build_sync_tree` in `upstream_sync.py` writes), with no gitlink and no other type for these entries; extend it if the sync ever writes another path. `validate-check` checks `check-all.json` strictly before the issue script uses it. The PR body comes from `merge.json` through `pr-body`, which escapes its text.
- **Broken branch entries:** each branch is checked and synced in its own job. This holds for entries with a valid name: a branch name that is malformed, or that collides with another once `/` is replaced, fails `branches`, and then no branch is synced. The check of all branches, needed only for the issue, is a warning when it fails: the issue is not updated and the `issue` job fails the run at its end, after the reports are uploaded and the PRs are published.
- **Concurrency:** one group without cancelling a running run. GitHub keeps only one pending run per group, so when several runs are dispatched quickly, a pending one in the middle can be cancelled.
- **Schedule:** none yet. The daily schedule is added when the sync is rolled out; a scheduled run has no inputs, so `branch` is empty, which means every tracked branch, and `dry-run` counts as false.
- **`PR - Upstream sync complete`** is meant as a required check on each tracked branch. Do not rename it unless branch protection is updated. The job must run for every PR and pass for those that are not a sync: a workflow `paths` or `branches` filter would leave the required check pending, so the decision is made in the steps, as now. It goes by the branch name (`sync/upstream-`), so it is a convention check for the automated flow, not a guarantee about a PR's content.
- **Verification from the base branch:** `pr-upstream-sync.yaml` runs the scripts of the base branch (checked out to `base/`) on the head commit of the PR (checked out with full history to `pr/`), so a sync PR cannot change the script it is checked with. It can still change this workflow file itself, which review must catch. It stays on `pull_request` with a read-only token and no secrets; do not move it to `pull_request_target`.
- **Branches:** both workflows and their scripts must exist on a branch before its PRs are checked or synced, so add them to the LTS branches before their first sync.

### `pr-lint-packages.yaml` self-reference

This workflow has a `paths` filter that includes its own filename:
```yaml
- .github/workflows/pr-lint-packages.yaml
```
If the file is renamed, this path must be updated.

## Security Practices

- All third-party actions must be pinned to a **full commit SHA** with a version comment, e.g.:
  ```yaml
  uses: actions/checkout@9c091bb21b7c1c1d1991bb908d89e4e9dddfe3e0 # v7.0.0
  ```
- All workflows use `step-security/harden-runner` as the first step.
- Workflows default to `contents: read` (or `permissions: {}`) at the top level and only elevate specific job permissions when required. Do not use `permissions: read-all`.
- The `zizmor-lint` job in `pr-lint.yaml` fails on any zizmor finding. Fix findings rather than suppress them; when a suppression is justified, use an inline `# zizmor: ignore[<audit>]` comment with the reason, or `zizmor.yml` for a whole audit or file.
- Pass expressions such as `${{ inputs.* }}`, `${{ matrix.* }}` and step outputs to `run:` scripts through `env:` and quote them, rather than expanding them inline.
- Set `persist-credentials: false` on `actions/checkout` unless a later step pushes with the checkout credentials.
- Jobs that call reusable workflows must set explicit caller `permissions` required by the callee chain (including nested reusable calls) instead of relying on implicit defaults.
- Secrets are retrieved from GCP Secret Manager at runtime. Do not hard-code secrets.
- The `STEP_SECURITY_EGRESS_POLICY` environment variable controls network egress policy (default: `audit`).

## Runner Labels

Runner labels for reusable workflows are defined inside those reusable workflows using repository variables. Callers must not pass runner-label inputs.

| Repo variable | Default value | Purpose |
|---|---|---|
| `vars.LINUX_AMD_RUNNER` | `ubuntu-24.04` | Standard AMD64 Linux runner |
| `vars.LINUX_AMD_LARGE_RUNNER` | `ubuntu-24.04` | Large AMD64 Linux runner (CentOS 6 package builds) |
| `vars.LINUX_AMD_TEST_RUNNER` | `vars.LINUX_AMD_RUNNER` | Functional package test runner |
| `vars.LINUX_AMD_MEMORY_RUNNER` | `vars.LINUX_AMD_RUNNER` | Memory-heavy AMD64 package runner (CentOS 7) |
| `vars.LINUX_ARM_RUNNER` | `ubuntu-24.04-arm` | ARM64 Linux runner |
| `vars.LINUX_S390X_RUNNER` | `ubuntu-24.04-s390x` | s390x Linux runner |

`runs-on` cannot read the `env` context, so put the variable and its default in the `runs-on` expression itself:

```yaml
runs-on: ${{ vars.LINUX_AMD_RUNNER || 'ubuntu-24.04' }}
```

For a default that falls back to another variable, chain them:

```yaml
runs-on: ${{ vars.LINUX_AMD_TEST_RUNNER || vars.LINUX_AMD_RUNNER || 'ubuntu-24.04' }}
```

**Note:** Keep runner label selection local to reusable (`call-*`) workflows to avoid caller/reusable propagation issues.

## Build Configuration

`build-config.json` in the repository root controls build targets:

- `.linux_targets`: full set of Linux targets used for PR builds
- `.release.linux_targets`: reduced set used for main/release branch and tag builds
- `.container_platforms`: container image platforms of the branch, read by `scripts/get-container-platforms.sh`. It is optional: without it the branch builds `amd64`, `arm64` and `s390x`. It differs per branch (25.10 has no `s390x`), and the sync from `main` leaves it alone. The `platforms` input of `call-build-containers.yaml` picks from these: a blank input builds all of them, and a request that leaves none of them, including `[]`, fails

## Version Scheme

- **LTS releases**: `v25.10.x` and `v26.4.x` (year.month.patch, e.g. `v25.10.3` or `v26.4.2`). `cron-auto-release.yaml` tags the last good commit on `release/25.10-lts` on the 1st and on `release/26.4-lts` on the 15th of each month
- **Mainline releases**: `vYY.M.W` (two-digit year.month.week, e.g. `v25.6.2`)

## README Maintenance

The `README.md` in this directory (`./README.md`) is the authoritative documentation for all workflows. **Always update it when:**

- Adding, removing, or renaming a workflow file
- Changing a workflow's triggers
- Adding or removing jobs from a workflow
- Changing the filename convention rules in this AGENTS.md file

## Agent Workflow Guidelines

When making changes to workflows or workflow-related files:

- **Never commit changes automatically.** Modify files only and let the user decide when to commit. This ensures the user maintains full control over their repository state and commit history.
- Always update `README.md` when making changes to workflows (per the README Maintenance section above).
- Always run `./scripts/format-yaml-files.sh` after making any changes to YAML workflow files to ensure consistent formatting. This must be done before changes are committed.
- Test workflow changes before committing to ensure they don't introduce breaking changes.
- Never use emojis or emphatic dashes (em-dashes or long hyphens) in workflow files, documentation, or commit messages. Use plain text formatting only.
