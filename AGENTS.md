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

### Sync helpers and their side effects

- [sync-upstream-patches.sh](scripts/sync-upstream-patches.sh) generates and
  applies upstream patches. [create-sync-pr.sh](scripts/create-sync-pr.sh)
  publishes an already prepared change; it does not perform the upgrade.
- Read both scripts before using them. The sync script defaults to per-patch
  commits, stages the entire source tree, and can discard source changes on
  failure. Even `--dry-run` recreates a shared directory under `/tmp` and
  performs cleanup. It is not a read-only preview.
- `--single-commit` without `--auto-commit` suppresses automatic commits, but
  does not remove destructive cleanup. Do not execute the script's destructive
  paths without explicit approval. Prefer inspecting the upstream range and
  applying reviewed patches individually in an isolated task workspace.
- The PR helper pushes, can fall back to force-with-lease, and produces a
  verbose description. Do not invoke it unmodified when those effects are
  unauthorized. Use explicit non-force `git push` and `gh pr create` commands
  instead when publication is requested.
- Commit, push and PR creation each require explicit permission. Commit only
  the relevant paths, use Conventional Commits, sign commits and sign off with
  `git commit -s`. Do not include attribution footers. PR descriptions should
  concisely explain what changed and why, without verification logs.

### Applying and recording changes

- Preserve downstream branding, custom plugins, hardening, package naming and
  build settings. Do not replace `source/` wholesale with an upstream checkout.
- Review packaging, version and workflow changes individually; do not blindly
  import upstream versions of downstream configuration. Include relevant tests.
  The sync script's filename-based categories are advisory, not proof of scope.
- Keep vendored libraries under `source/lib` aligned with the selected upstream
  baseline. Do not patch dependency internals to resolve review findings; track
  them for an upstream dependency update.
- For every additional backport, record its full upstream commit SHA, commit
  URL, associated PR or issue when available, why it is needed, and any local
  adaptation. Use an `Upstream-Ref:` commit-body line when committing a backport.
  Distinguish upstream fixes from downstream-only changes.
- Update `source/oss_version.txt` only after accounting for the selected range.
  A script's success exit status or version-file update is not proof that every
  patch applied. Inspect failed/skipped patches and the resulting diff.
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
