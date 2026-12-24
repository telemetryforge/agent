# Special Dockerfile to build all targets, the only difference is
# the packages in the base image.
# Set this to the base image to use in each case, so if we want to build for rockylinux/8
# we would set BASE_BUILDER=rockylinux-8-base.
ARG BASE_BUILDER
# Lookup the name to use below but should follow the '<distro>-base' convention with slashes replaced.
# Use buildkit to skip unused base images: DOCKER_BUILDKIT=1

# Used to differentiate in CI from main/PR builds
ARG CACHE_ID=main

# Multiarch support
FROM multiarch/qemu-user-static:x86_64-aarch64 AS multiarch-aarch64

# rockylinux/8 base image
FROM rockylinux/rockylinux:8 AS rockylinux-8-base

# Add for the YAML development libraries
RUN sed -i 's/enabled=0/enabled=1/g' /etc/yum.repos.d/Rocky-PowerTools.repo

ARG CACHE_ID
# hadolint ignore=DL3032,DL3033
RUN --mount=type=cache,target=/var/cache/yum,sharing=locked,id=rockylinux-8-${CACHE_ID} yum -y update && \
    yum install -y epel-release && \
    yum install -y rpm-build curl ca-certificates gcc gcc-c++ cmake make bash \
    wget unzip systemd-devel wget flex bison \
    cyrus-sasl-lib cyrus-sasl-devel openssl openssl-libs openssl-devel libyaml-devel libgit2_1.7-devel pkgconf-pkg-config
# Split into a separate layer to cache above
RUN yum clean all

# rockylinux/8.arm64v8 base image
# hadolint ignore=DL3029
FROM --platform=arm64 rockylinux/rockylinux:8 AS rockylinux-8.arm64v8-base

COPY --from=multiarch-aarch64 /usr/bin/qemu-aarch64-static /usr/bin/qemu-aarch64-static

# Add for the YAML development libraries
RUN sed -i 's/enabled=0/enabled=1/g' /etc/yum.repos.d/Rocky-PowerTools.repo

ARG CACHE_ID
# hadolint ignore=DL3032,DL3033
RUN --mount=type=cache,target=/var/cache/yum,sharing=locked,id=rockylinux-8-arm64-${CACHE_ID} yum -y update && \
    yum install -y epel-release && \
    yum install -y rpm-build curl ca-certificates gcc gcc-c++ cmake make bash \
    wget unzip systemd-devel wget flex bison \
    cyrus-sasl-lib cyrus-sasl-devel openssl openssl-libs openssl-devel libyaml-devel libgit2_1.7-devel pkgconf-pkg-config
# Split into a separate layer to cache above
RUN yum clean all

# Need larger page size
ARG FLB_JEMALLOC_OPTIONS="--with-lg-page=16 --with-lg-quantum=3"
ENV FLB_JEMALLOC_OPTIONS=$FLB_JEMALLOC_OPTIONS

FROM rockylinux/rockylinux:9 AS rockylinux-9-base

# Add for the YAML development libraries
RUN sed -i 's/enabled=0/enabled=1/g' /etc/yum.repos.d/rocky-devel.repo

ARG CACHE_ID
# hadolint ignore=DL3032,DL3033
RUN --mount=type=cache,target=/var/cache/yum,sharing=locked,id=rockylinux-9-${CACHE_ID} yum -y update && \
    yum install -y epel-release && \
    yum install -y --allowerasing rpm-build curl ca-certificates gcc gcc-c++ cmake make bash \
    wget unzip systemd-devel wget flex bison \
    cyrus-sasl-lib cyrus-sasl-devel openssl openssl-libs openssl-devel libyaml-devel libgit2-devel pkgconf-pkg-config
# Split into a separate layer to cache above
RUN yum clean all

# hadolint ignore=DL3029
FROM --platform=arm64 rockylinux/rockylinux:9 AS rockylinux-9.arm64v8-base

COPY --from=multiarch-aarch64 /usr/bin/qemu-aarch64-static /usr/bin/qemu-aarch64-static

# Add for the YAML development libraries
RUN sed -i 's/enabled=0/enabled=1/g' /etc/yum.repos.d/rocky-devel.repo

ARG CACHE_ID
# hadolint ignore=DL3032,DL3033
RUN --mount=type=cache,target=/var/cache/yum,sharing=locked,id=rockylinux-9-arm64-${CACHE_ID} yum -y update && \
    yum install -y epel-release && \
    yum install -y --allowerasing rpm-build curl ca-certificates gcc gcc-c++ cmake make bash \
    wget unzip systemd-devel wget flex bison \
    cyrus-sasl-lib cyrus-sasl-devel openssl openssl-libs openssl-devel libyaml-devel libgit2-devel pkgconf-pkg-config
# Split into a separate layer to cache above
RUN yum clean all

# Need larger page size
ARG FLB_JEMALLOC_OPTIONS="--with-lg-page=16 --with-lg-quantum=3"
ENV FLB_JEMALLOC_OPTIONS=$FLB_JEMALLOC_OPTIONS

FROM rockylinux/rockylinux:10 AS rockylinux-10-base

# Add for the YAML development libraries
RUN sed -i 's/enabled=0/enabled=1/g' /etc/yum.repos.d/rocky-devel.repo

ARG CACHE_ID
# hadolint ignore=DL3032,DL3033
RUN --mount=type=cache,target=/var/cache/yum,sharing=locked,id=rockylinux-10-${CACHE_ID} yum -y update && \
    yum install -y epel-release && \
    yum install -y --allowerasing rpm-build curl ca-certificates gcc gcc-c++ cmake make bash \
    wget unzip systemd-devel wget flex bison \
    cyrus-sasl-lib cyrus-sasl-devel openssl openssl-libs openssl-devel libyaml-devel libgit2-devel pkgconf-pkg-config
# Split into a separate layer to cache above
RUN yum clean all

# hadolint ignore=DL3029
FROM --platform=arm64 rockylinux/rockylinux:10 AS rockylinux-10.arm64v8-base

COPY --from=multiarch-aarch64 /usr/bin/qemu-aarch64-static /usr/bin/qemu-aarch64-static

# Add for the YAML development libraries
RUN sed -i 's/enabled=0/enabled=1/g' /etc/yum.repos.d/rocky-devel.repo

ARG CACHE_ID
# hadolint ignore=DL3032,DL3033
RUN --mount=type=cache,target=/var/cache/yum,sharing=locked,id=rockylinux-10-arm64-${CACHE_ID} yum -y update && \
    yum install -y epel-release && \
    yum install -y --allowerasing rpm-build curl ca-certificates gcc gcc-c++ cmake make bash \
    wget unzip systemd-devel wget flex bison \
    cyrus-sasl-lib cyrus-sasl-devel openssl openssl-libs openssl-devel libyaml-devel libgit2-devel pkgconf-pkg-config
# Split into a separate layer to cache above
RUN yum clean all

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
# Only the script, so the libgit2 build stays cached while the source changes
COPY packaging/build-static-git2.sh ./packaging/build-static-git2.sh
RUN /bin/bash packaging/build-static-git2.sh
ENV PKG_CONFIG_PATH=/usr/local/lib64/pkgconfig:/usr/local/lib/pkgconfig

# The commit being built, the Git history is not available here
ARG FLB_GIT_HASH
ENV FLB_GIT_HASH=$FLB_GIT_HASH
COPY . ./

WORKDIR /source/fluent-bit/build/
# CMake configuration variables
ARG CMAKE_INSTALL_PREFIX=/opt/telemetryforge-agent/
ARG CMAKE_INSTALL_SYSCONFDIR=/etc/

RUN cmake -DCMAKE_INSTALL_PREFIX="$CMAKE_INSTALL_PREFIX" \
    -DCMAKE_INSTALL_SYSCONFDIR="$CMAKE_INSTALL_SYSCONFDIR" \
    -DFLB_NIGHTLY_BUILD="$FLB_NIGHTLY_BUILD" \
    -DFLB_GIT_HASH="$FLB_GIT_HASH" \
    -DFLB_JEMALLOC_OPTIONS="$FLB_JEMALLOC_OPTIONS" \
    -DLIBSSH2_USE_STATIC_LIBS=On \
    -DTELEMETRY_FORGE_AGENT_DISTRO="$TELEMETRY_FORGE_AGENT_DISTRO" \
    -DTELEMETRY_FORGE_AGENT_PACKAGE_TYPE="$TELEMETRY_FORGE_AGENT_PACKAGE_TYPE" \
    ../

VOLUME [ "/output" ]
CMD [ "/bin/bash", "-c", "make --no-print-directory -j 4 && cpack3 -G RPM && cp *.rpm /output/" ]
