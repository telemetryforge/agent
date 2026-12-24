# Build openSUSE Leap RPMs for amd64 and arm64.
ARG BASE_BUILDER
# Lookup the name to use below but should follow the '<distro>-base' convention with slashes replaced.
# Use buildkit to skip unused base images: DOCKER_BUILDKIT=1

# Multiarch support
FROM multiarch/qemu-user-static:x86_64-aarch64 AS multiarch-aarch64

# opensuse/leap base image
FROM registry.opensuse.org/opensuse/leap:16.1 AS opensuse-16.1-base

# hadolint ignore=DL3037,DL3033
RUN zypper up -y && \
    zypper install -y --no-recommends \
        rpm-build \
        curl ca-certificates wget unzip flex bison \
        gcc gcc-c++ \
        cmake-full \
        make \
        bash \
        systemd-devel \
        cyrus-sasl-devel \
        libopenssl-3-devel \
        libyaml-devel && \
    zypper clean -a && rm -rf /var/cache/zypp/*

# opensuse/leap.arm64v8 base image
# hadolint ignore=DL3037,DL3029
FROM --platform=linux/arm64 registry.opensuse.org/opensuse/leap:16.1 AS opensuse-16.1.arm64v8-base

COPY --from=multiarch-aarch64 /usr/bin/qemu-aarch64-static /usr/bin/qemu-aarch64-static

# hadolint ignore=DL3033,DL3037
RUN zypper up -y && \
    zypper install -y --no-recommends \
        rpm-build \
        curl ca-certificates wget unzip flex bison \
        gcc gcc-c++ \
        cmake-full \
        make \
        bash \
        systemd-devel \
        cyrus-sasl-devel \
        libopenssl-3-devel \
        libyaml-devel && \
    zypper clean -a && rm -rf /var/cache/zypp/*

# Need larger page size
ARG FLB_JEMALLOC_OPTIONS="--with-lg-page=16 --with-lg-quantum=3"
ENV FLB_JEMALLOC_OPTIONS=$FLB_JEMALLOC_OPTIONS

# Common build for all distributions now
# hadolint ignore=DL3006
FROM $BASE_BUILDER AS builder

ARG TELEMETRY_FORGE_AGENT_DISTRO
ENV TELEMETRY_FORGE_AGENT_DISTRO=$TELEMETRY_FORGE_AGENT_DISTRO
ARG TELEMETRY_FORGE_AGENT_PACKAGE_TYPE
ENV TELEMETRY_FORGE_AGENT_PACKAGE_TYPE=$TELEMETRY_FORGE_AGENT_PACKAGE_TYPE

ARG FLB_NIGHTLY_BUILD
ENV FLB_NIGHTLY_BUILD=$FLB_NIGHTLY_BUILD

# Docker context must be the base of the repo
WORKDIR /source/fluent-bit/
# Link libgit2 and libssh2 statically, as for the other RPM targets
COPY packaging/build-static-git2.sh ./packaging/build-static-git2.sh
RUN /bin/bash packaging/build-static-git2.sh
ENV PKG_CONFIG_PATH=/usr/local/lib64/pkgconfig:/usr/local/lib/pkgconfig

# The commit being built, the Git history is not available here. Declared
# after the dependency build so that a new commit does not rebuild it.
ARG FLB_GIT_HASH
ENV FLB_GIT_HASH=$FLB_GIT_HASH

COPY . ./

WORKDIR /source/fluent-bit/build/
# CMake configuration variables
ARG CMAKE_INSTALL_PREFIX=/opt/telemetryforge-agent/
ARG CMAKE_INSTALL_SYSCONFDIR=/etc/
ARG SYSTEMD_UNITDIR=/usr/lib/systemd/system

RUN cmake -DCMAKE_INSTALL_PREFIX="$CMAKE_INSTALL_PREFIX" \
    -DCMAKE_INSTALL_SYSCONFDIR="$CMAKE_INSTALL_SYSCONFDIR" \
    -DSYSTEMD_UNITDIR="$SYSTEMD_UNITDIR" \
    -DFLB_NIGHTLY_BUILD="$FLB_NIGHTLY_BUILD" \
    -DFLB_GIT_HASH="$FLB_GIT_HASH" \
    -DFLB_JEMALLOC_OPTIONS="$FLB_JEMALLOC_OPTIONS" \
    -DTELEMETRY_FORGE_AGENT_DISTRO="$TELEMETRY_FORGE_AGENT_DISTRO" \
    -DTELEMETRY_FORGE_AGENT_PACKAGE_TYPE="$TELEMETRY_FORGE_AGENT_PACKAGE_TYPE" \
    -DLIBSSH2_USE_STATIC_LIBS=On \
    ../

VOLUME [ "/output" ]
CMD [ "/bin/bash", "-c", "make --no-print-directory -j 4 && cpack -G RPM && cp *.rpm /output/" ]
