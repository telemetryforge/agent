# BATS tests

To run tests use the [`run-bats.sh`](./run-bats.sh) script in this directory.
It is intended to verify the basic set up as well as ensuring we pass appropriate variables.

There are scripts to run local integration tests as well:

- `run-container-integration-tests.sh`
- `run-k8s-integration-tests.sh`
- `run-package-functional-tests.sh`
- `run-package-integration-tests.sh`

These are split into [functional tests](./tests/functional/) you can easily run directly with the binary and inside the container with no external dependencies required and [integration tests](./tests/integration/) that require more infrastructure or external dependencies to run with.

Functional tests are intended to be standalone and simple, e.g. no additional external dependencies to send to an output or read an input.
They will be run inside containers as well as directly on the target OS potentially.

Integration tests are intended for when we want to verify more complex behaviour, e.g. sending to a specific backend so we can run it up to check.

In each case the intent is to make as many common tests that can be reused across all targets as possible but there are also some target-specific tests (e.g. Windows-only inputs) that can be run just on the specific targets.

Samples have been provided to demonstrate usage.

Tests should support parallel runs so ensure they are idempotent by cleaning up all expected resources both before and after a test.

## Running tests locally

Most test scripts are wrappers around [`run-bats.sh`](./run-bats.sh), and `run-bats.sh` can also be used directly for ad-hoc runs.

### General BATS runner (`run-bats.sh`)

Run everything:

```bash
./run-bats.sh
```

Run specific suites/tags:

```bash
./run-bats.sh --filter-tags integration --recursive ./tests
./run-bats.sh --filter-tags '!k8s,!container' --recursive ./tests
```

Useful environment variables:

- `FLUENT_BIT_BINARY` (default: `/fluent-bit/bin/fluent-bit`)
- `TELEMETRY_FORGE_AGENT_VERSION` (default: `26.7.2`)
- `TELEMETRY_FORGE_AGENT_URL` (default: `https://staging.telemetryforge.io`)

Target selection rule:

- When changing distro target, set **both** `DISTRO` and `BASE_IMAGE` together so package build/download and test container base stay aligned.
- `BASE_IMAGE` must be a compatible `dokken/` image for the selected `DISTRO`.
- Use this mapping rule: `BASE_IMAGE=dokken/${DISTRO//\//-}` (replace `/` with `-`).
- `CONTAINER_RUNTIME` (default: `docker`)
- `BATS_FORMATTER` (default: `tap`)
- `BATS_ARGS` (default: `--timing --verbose-run --print-output-on-failure`)
- `BATS_TEST_TIMEOUT` (default: `300` seconds)
- `BATS_DEBUG` (set to non-zero for shell tracing)
- `BATS_NUMBER_OF_PARALLEL_JOBS` and `BATS_PARALLEL_BINARY_NAME` (parallel execution tuning)
- `DETIK_CLIENT_NAME` (default: `kubectl`)
- `HELPERS_ROOT` (override helper function location)

Notes:

- Any CLI arguments passed to `run-bats.sh` are forwarded directly to `bats`.
- If no arguments are provided, it runs recursively under `./tests`.

### Per-plugin regression tests (`tests/integration/plugins`)

Smoke tests that verify every plugin enabled by default fundamentally works
with the binary under test (`FLUENT_BIT_BINARY`):

- `registration.bats`: every expected plugin is registered in the binary.
- `inputs.bats`, `outputs.bats`, `filters.bats`, `processors.bats`: one test
  per plugin. Records/metrics flow end to end where a plugin can run locally
  (including single-instance loopback pipelines for network plugins);
  plugins needing external services validate configuration via `--dry-run`.
  The dedup processor also has a test for duplicates, ignored fields and
  state kept across a restart.
- `upgrade-5.1.5.bats`: targeted regressions for functionality touched by
  the upstream v4.2.8 to v5.1.5 sync, tagged `upgrade` in addition to
  `plugins`.
- `downstream-features.bats`: downstream features that an upstream sync must
  not lose, tagged `downstream` in addition to `plugins`. See below.

Run them against a locally built binary:

```bash
FLUENT_BIT_BINARY=../../source/build/bin/fluent-bit \
./run-bats.sh --filter-tags plugins --recursive ./tests
```

To run only the upgrade tests, use `--filter-tags upgrade` instead, and
`--filter-tags downstream` for the downstream feature tests.
These tests only need the binary and `curl`; they bind ports in the
42000-62000 range on localhost. Some downstream tests are skipped when a tool
is missing, so check the skips before taking a run as full coverage: the two
Telemetry Forge registration tests need `timeout` (on macOS it comes with
coreutils), and the `llm_tag` test needs `python3` for its mock model API.

#### Downstream feature tests (`downstream-features.bats`)

These tests pin what we add to or remove from upstream Fluent Bit, so a sync
that silently loses one of them fails. Each test fails against a plain
upstream binary.

- Branding: `--version`, the startup banner and the engine log line name the
  agent and not upstream Fluent Bit, and `--help` lists the `FLB_ENTERPRISE`
  build flag.
- Disabled plugins: every plugin that upstream enables by default and we
  switch off is rejected with `invalid <type> plugin '<name>'`. The lists are
  the registered plugin names, so update them when the defaults in
  `source/cmake/plugins_options.cmake` change, together with the `-D...=Off`
  list in `.github/workflows/call-build-windows-packages.yaml`. The private
  Calyptia plugins cannot be probed that way, so the test checks that their
  names are not in the binary at all. The lists hold for the Linux and macOS
  builds. No bats job runs on Windows today, so the lists are not checked
  there.
- Our own plugins: the `telemetryforge` input and custom plugins send their
  registration to a second agent instance standing in for the API, and
  `llm_tag` retags records from the answers of a mock model API. The session
  store and the files the tests write stay in the test's temporary directory;
  the log of an agent started with `startFluentBit` is in `${TMPDIR:-/tmp}`.

Other downstream checks are not repeated here: the exact version, Git commit
and build metadata (`tests/functional/common/simple.bats` and
`verify-environment.bats`), build features we disable or require
(`tests/functional/common/verify-hardening-config.bats`), package and
service naming (`tests/functional/linux`), the `git_config` plugins
(`tests/functional/plugins/git_config`) and the processors
(`processors.bats`).

#### Upgrade tests (`upgrade-<version>.bats`)

Every upstream sync adds tests for the areas it changes, in
`tests/integration/plugins/upgrade-<version>.bats`, where `<version>` is the
upstream release the sync moves to. Use [`upgrade-5.1.5.bats`](./tests/integration/plugins/upgrade-5.1.5.bats)
as the example. The file has the tags `integration,plugins,upgrade`.
C-level behaviour goes in the internal or runtime tests instead.

- Each test names the upstream change it covers (PR, issue or commit) in a
  comment above it, and its name starts with `upgrade:`.
- A test for behaviour that must not change also runs against the agent from
  before the sync, and must pass on both.
- A test for a fix or a new feature must fail on the agent from before the
  sync, where that can be run.
- Tests that upstream added or changed in the same range are kept and must run
  in our builds. Record any that cannot run, with the reason, in the commit
  message that deals with its area (the one that removes the area's todo line,
  if it has one) and in the PR. The sync report does not list them.
- Downstream features (branding, disabled plugins, hardening defaults and our
  own plugins) always need a passing test, whatever upstream changed.

The sync report lists each changed area with its upstream tests and the agent
tests that use it. An area with neither is a line in `upstream-sync-todo.txt`
until a test is added or the reason for none is recorded. The process is in
[AGENTS.md](../../AGENTS.md#upgrading-upstream-fluent-bit).

### Container integration tests (`run-container-integration-tests.sh`)

This script runs integration tests tagged for container scenarios.

Required environment variables:

- `TELEMETRY_FORGE_AGENT_IMAGE`
- `TELEMETRY_FORGE_AGENT_TAG`

Optional environment variables:

- `CONTAINER_RUNTIME` (default: `docker`)

Example:

```bash
TELEMETRY_FORGE_AGENT_IMAGE=ghcr.io/telemetryforge/agent/ubi \
TELEMETRY_FORGE_AGENT_TAG=main \
./run-container-integration-tests.sh
```

### Package functional tests (`run-package-functional-tests.sh`)

This script builds a test container and runs package functional tests.

Useful environment variables:

- `CONTAINER_RUNTIME` (default: `docker`)
- `BASE_IMAGE` (default: `dokken/centos-6`)
- `DISTRO` (default: `centos/6`)
- `FLUENT_BIT_BINARY` (default: `/opt/telemetryforge-agent/bin/fluent-bit`)
- `DOWNLOAD_DIR` (default: `$PWD/downloads`)
- `CLEAN_DOWNLOAD` (set non-empty to wipe `DOWNLOAD_DIR` before test)
- `BUILD_PACKAGE` (set non-empty to build a package locally before testing)
- `TELEMETRY_FORGE_AGENT_VERSION` (default: `26.7.2`)
- `TELEMETRY_FORGE_AGENT_URL` (default: `https://staging.telemetryforge.io`)

Behavior:

- If package files (`.rpm`/`.deb`) already exist in `DOWNLOAD_DIR`, those are used.
- If no package files exist:
    - in CI (`CI` is set), the script fails.
    - locally, it either builds (`BUILD_PACKAGE` set) or downloads packages (`install.sh --download`).

Examples:

```bash
# Use pre-downloaded packages in ./downloads
./run-package-functional-tests.sh

# Build package locally first, then test for Ubuntu 24
DISTRO=ubuntu/24 BASE_IMAGE=dokken/ubuntu-24 BUILD_PACKAGE=1 ./run-package-functional-tests.sh

# Build package locally first, then test for Debian bookworm
DISTRO=debian/bookworm BASE_IMAGE=dokken/debian-bookworm BUILD_PACKAGE=1 ./run-package-functional-tests.sh

# Force package refresh and use podman
CONTAINER_RUNTIME=podman CLEAN_DOWNLOAD=1 DISTRO=almalinux/8 BASE_IMAGE=dokken/almalinux-8 ./run-package-functional-tests.sh
```

### Package integration tests (`run-package-integration-tests.sh`)

This script runs integration tests excluding container and k8s tags.

Useful environment variables:

- `FLUENT_BIT_BINARY` (default: `/opt/telemetryforge-agent/bin/fluent-bit`)

Example:

```bash
FLUENT_BIT_BINARY=/opt/telemetryforge-agent/bin/fluent-bit ./run-package-integration-tests.sh
```

### Kubernetes integration tests (`run-k8s-integration-tests.sh`)

This script creates a KIND cluster, prepares an image, and runs k8s integration tests.
With Docker it loads only the image for the Docker server's platform, which needs Docker 28 or later.

Useful environment variables:

- `CONTAINER_RUNTIME` (default: `docker`)
- `TELEMETRY_FORGE_AGENT_IMAGE` (default: `ghcr.io/telemetryforge/agent/ubi`)
- `TELEMETRY_FORGE_AGENT_TAG` (default: `main`; set to `local` to build locally)
- `KIND_CLUSTER_NAME` (default: `kind`)
- `KIND_VERSION` (default: `v1.34.0`)
- `KIND_NODE_IMAGE` (default: `kindest/node:${KIND_VERSION}`)

CLI arguments:

- Optional: pass any `bats` arguments to run specific tests.
- If no args are provided, it runs `--filter-tags 'integration,k8s' --recursive ./tests`.

Example:

```bash
# Run default k8s integration suite
./run-k8s-integration-tests.sh

# Run a single file through bats args
./run-k8s-integration-tests.sh ./tests/integration/k8s/example.bats
```

### Windows Vagrant end-to-end tests (`tests/integration/windows/vagrant`)

These tests boot a Windows Server 2022 VM (Vagrant + VirtualBox), install the
released Windows MSI silently, then verify a syslog pipeline: syslog input over
plaintext TCP on the VM forwarded via syslog output over TLS to a receiver
container on the host.

They are expensive (multi-GB box and package downloads, VM boot) so they are
skipped unless explicitly enabled.

Prerequisites: `vagrant`, VirtualBox, a container runtime, `curl`, `openssl`.

Useful environment variables:

- `TELEMETRY_FORGE_AGENT_VAGRANT_TESTS` (set to `true` to enable these tests)
- `TELEMETRY_FORGE_AGENT_WINDOWS_VERSION` (MSI version to test; default: latest GitHub release)
- `TELEMETRY_FORGE_AGENT_RELEASE_URL` (default: `https://storage.googleapis.com/fluentdo-agent-release`)
- `TELEMETRY_FORGE_AGENT_IMAGE` (receiver image; default: `ghcr.io/telemetryforge/agent/debian`)
- `TELEMETRY_FORGE_AGENT_TAG` (receiver image tag; default: the MSI version under test)
- `TELEMETRY_FORGE_AGENT_SYSLOG_TLS_PORT` (host port for the TLS receiver; default: `6514`)
- `SKIP_TEARDOWN` (set non-empty to keep the VM and receiver container for debugging)

Example:

```bash
# Test the latest release end to end
TELEMETRY_FORGE_AGENT_VAGRANT_TESTS=true ./run-bats.sh --filter-tags vagrant --recursive ./tests

# Pin a specific version and keep the environment for inspection afterwards
TELEMETRY_FORGE_AGENT_VAGRANT_TESTS=true \
TELEMETRY_FORGE_AGENT_WINDOWS_VERSION=26.11.5 \
SKIP_TEARDOWN=1 \
./run-bats.sh --filter-tags vagrant --recursive ./tests
```

## Tags

We provide common tags for every test case to make it simpler to select (or exclude) tests: <https://bats-core.readthedocs.io/en/stable/writing-tests.html#tagging-tests>.

The currently supported tags are:

- `k8s`
- `container`
- `linux`
- `macos`
- `windows`
- `functional`
- `integration`
- `plugins` (per-plugin regression tests; see the plugins section above)
- `upgrade` (targeted upstream-upgrade regression tests)
- `downstream` (downstream features an upstream sync must keep; see the plugins section above)
- `vagrant` (opt-in VM-based end-to-end tests; see the Windows Vagrant section above)

Please ensure to correctly tag either the whole file or specific tests as required, e.g.

```bash
# bats file_tags=integration,k8s
```

We can then select multiple or single tags as well as exclude by tag too using `--filter-tags`.

## Helper functions and libraries

Common and useful functions can be found in the `helpers/test-helpers.bash` file which can be loaded as required at the start of every `.bats` test file.

Additionally we provide some useful helper libraries under the `lib` directory which can be loaded like so:

```bash
#!/usr/bin/env bash
load "$HELPERS_ROOT/test-helpers.bash"

ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"
```

To update the helper libraries there is an [`update-bats-versions.sh`](./../../scripts/update-bats-versions.sh) script provided.

Ensure to honour the `SKIP_TEARDOWN` parameter being set as well so local runs can be easily debugged by skipping teardown.

```bash
function teardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
    else
        helm uninstall --namespace "$NAMESPACE" "$HELM_RELEASE_NAME" || true
        kubectl delete namespace "$NAMESPACE" || true
    fi
}
```
