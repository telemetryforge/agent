ARG BASE_BUILDER=docker.io/dokken/centos-7

FROM bats/bats:1.12.0 AS bats

ARG BASE_BUILDER
FROM ${BASE_BUILDER} AS test

COPY --from=bats /opt/bats /opt/bats
RUN /opt/bats/install.sh /usr/local

# Make sure we set the SHELL to allow next step to work on all targets (ubuntu in particular)
SHELL ["/bin/bash", "-c"]

# Install git for testing the git config plugin
RUN if ! command -v git &>/dev/null; then \
        if command -v yum &>/dev/null; then \
            yum install -y git; \
        elif command -v microdnf &>/dev/null; then \
            microdnf install -y git; \
        elif command -v dnf &>/dev/null; then \
            dnf install -y git; \
        elif command -v tdnf &>/dev/null; then \
            tdnf install -y git; \
        elif command -v apk &>/dev/null; then \
            apk add --no-cache git; \
        elif command -v zypper &>/dev/null; then \
            zypper install -y git; \
        elif command -v apt-get &>/dev/null; then \
            apt-get update && apt-get install -y git; \
        else \
            echo "ERROR: unable to install git"; \
            exit 1; \
        fi \
    fi

# The tests need ps (for BATS timeouts) and find, which minimal images such as the SUSE ones lack
RUN missing=""; \
    command -v ps &>/dev/null || missing+=" ps"; \
    command -v find &>/dev/null || missing+=" find"; \
    if [ -n "$missing" ]; then \
        if command -v tdnf &>/dev/null; then \
            tdnf install -y procps-ng findutils; \
        elif command -v zypper &>/dev/null; then \
            zypper install -y procps findutils; \
        elif command -v microdnf &>/dev/null; then \
            microdnf install -y procps-ng findutils; \
        elif command -v dnf &>/dev/null; then \
            dnf install -y procps-ng findutils; \
        elif command -v yum &>/dev/null; then \
            yum install -y procps-ng findutils; \
        elif command -v apt-get &>/dev/null; then \
            apt-get update && apt-get install -y procps findutils; \
        else \
            echo "ERROR: unable to install$missing"; \
            exit 1; \
        fi \
    fi

COPY testing/ /testing/

# Put packages to install here
VOLUME [ "/downloads" ]
ENV DOWNLOADS_DIR=/downloads

WORKDIR /testing
ENTRYPOINT [ "/testing/bats-entrypoint.sh" ]
CMD [ "--filter-tags", "functional", "--recursive", "/testing/bats/tests" ]
