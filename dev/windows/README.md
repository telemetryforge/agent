# Windows development VM

A Windows Server 2025 VM for building and testing the agent the way CI does. Use
it to check any change that could affect Windows, including shared sources,
headers, CMake files and upstream syncs.

The dependency, configure, build and test commands are read from
[`call-build-windows-packages.yaml`](../../.github/workflows/call-build-windows-packages.yaml)
each time Vagrant runs, so a change to that workflow applies here too.

## Requirements

- [Vagrant](https://developer.hashicorp.com/vagrant) and VirtualBox on an x86-64 host
- 8 GB of free memory, 4 CPUs and about 60 GB of disk

The first `vagrant up` installs Visual Studio Build Tools 2026 unattended, which
accepts Microsoft's licence terms. The Windows box is an evaluation copy.

## Use

Run these from this directory:

```bash
# Create the VM and install the tools (first run only)
vagrant up

# Build the EXE, MSI and ZIP packages from this checkout into ./out
vagrant provision --provision-with build

# Run the Windows tests that CI runs. This needs a completed build.
vagrant provision --provision-with test

# Stop the VM, or delete it
vagrant halt
vagrant destroy
```

The checkout is shared read-only and copied to `C:\agent`, so uncommitted changes
are included and the build never edits your files. Later builds are incremental.
For a clean build, delete `C:\agent\source\build` first:

```bash
vagrant winrm -c "Remove-Item -Recurse -Force C:\agent\source\build"
```

Set `AGENT_WINDOWS_MEMORY` (in MB) and `AGENT_WINDOWS_CPUS` before `vagrant up` to
change the VM size.

## Differences from CI

- Build Tools are the current stable release, so the MSVC version can differ from
  the runner's.
- Git, NSIS and vcpkg packages are the latest at the time of installation.
