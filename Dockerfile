# Alpine removes old package versions, so pinned apk versions break rebuilds.
# hadolint global ignore=DL3018
ARG PG_MAJOR_VERSION=19

FROM ghcr.io/astral-sh/uv:0.14.0@sha256:63f073253f2826c7776cfd6072c08003422c4ada0ed87c7edc734ad2358f2c7f AS uv

FROM kcov/kcov:latest-alpine@sha256:42b68ac493b7f136f55c638e2b1eb36ff46931cc3ad6d651fcecbe81ab141574 AS kcov

# Pin each supported major to a multi-platform manifest index. BuildKit selects
# only the stage requested by PG_MAJOR_VERSION; Renovate updates the pins.
FROM postgres:14-alpine@sha256:e7d9e6aac7fe3232f7661da103aebc0ce38b04105b46af5e9edd5ef6bc343f20 AS postgres14
FROM postgres:15-alpine@sha256:9b8a3e9df409af98166c2faa940273f65a7a09fe4d5639c12027106aaaf3f8c1 AS postgres15
FROM postgres:16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93 AS postgres16
FROM postgres:17-alpine@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325 AS postgres17
FROM postgres:18-alpine@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5 AS postgres18
FROM postgres:19-alpine@sha256:6b82e2d3451fb17269ec8993e3aaad8e02f8d729c8c207a0a3cb83a3e938b6b8 AS postgres19

# Select one of the digest-pinned stages above.
# hadolint ignore=DL3006
FROM postgres${PG_MAJOR_VERSION} AS build

SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

# renovate: datasource=github-releases depName=mikefarah/yq
ARG YQ_VERSION=4.55.1
ARG TARGETOS
ARG TARGETARCH

ENV LC_ALL=C.UTF-8 LANG=C.UTF-8
# Keep the disposable cluster under the directory owned by PGP_OS_USER.
ENV PGDATA="/var/lib/pgpartix/data"

# Install OS dependencies. runuser lets a container running as root start
# PostgreSQL as PGP_OS_USER.
RUN apk upgrade --no-cache \
        busybox \
        busybox-binsh \
        ssl_client \
        krb5-libs \
        libssl3 \
        libcrypto3 \
        libxml2 \
    && apk add --no-cache \
        bash \
        ca-certificates \
        coreutils \
        findutils \
        git \
        github-cli \
        python3 \
        runuser \
    && apk add --no-cache --virtual .download-deps wget \
    # Install yq
    && yq_binary="yq_${TARGETOS}_${TARGETARCH}" \
    && wget --quiet "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/${yq_binary}" --output-document=/usr/bin/yq \
    && wget --quiet "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/checksums" --output-document=/tmp/yq-checksums \
    && yq_sha256="$(awk -v binary="${yq_binary}" '$1 == binary {print $19}' /tmp/yq-checksums)" \
    && test -n "${yq_sha256}" \
    && echo "${yq_sha256}  /usr/bin/yq" | sha256sum --check --strict \
    && rm /tmp/yq-checksums \
    && chmod +x /usr/bin/yq \
    # Configure git, ensure it can operate on the mounted working directory,
    # and exclude the local formatting cache globally from commits.
    && git config --system --add safe.directory '*' \
    && echo '.pgrubic_cache/' > /etc/gitexclude \
    && git config --system core.excludesFile /etc/gitexclude \
    && apk del .download-deps \
    && rm -f /usr/bin/wget

# Install Python dependencies in an isolated environment. PGP_OS_USER cannot
# write bytecode there, so compile it now rather than on every run.
COPY pyproject.toml uv.lock /opt/pgpartix-project/
RUN --mount=type=bind,from=uv,source=/uv,target=/usr/local/bin/uv \
    UV_PROJECT_ENVIRONMENT=/opt/pgpartix uv sync \
        --project /opt/pgpartix-project --python python3 --no-managed-python \
        --locked --no-build --no-dev --no-cache --compile-bytecode \
    && ln -s /opt/pgpartix/bin/check-jsonschema /usr/local/bin/check-jsonschema \
    && ln -s /opt/pgpartix/bin/pgrubic /usr/local/bin/pgrubic \
    && rm -rf /opt/pgpartix-project

ENV PATH="/opt/pgpartix/bin:${PATH}"

# Run pgpartix and its disposable PostgreSQL cluster as an unprivileged user.
ARG PGP_OS_USER=pgpuser
ARG PGP_OS_UID=10001

RUN adduser -D -u "${PGP_OS_UID}" -h /src -s /bin/bash ${PGP_OS_USER} \
    && chown -R "${PGP_OS_USER}:${PGP_OS_USER}" /src \
    && mkdir -p /var/lib/pgpartix \
    && chown -R "${PGP_OS_USER}:${PGP_OS_USER}" /var/lib/pgpartix \
    # pgpartix starts PostgreSQL directly as PGP_OS_USER, without gosu.
    && rm -f /usr/local/bin/gosu

COPY src/bin/* /usr/local/bin/

WORKDIR /src

COPY src/sql sql

COPY src/schema.json ./

ENTRYPOINT []

CMD ["/bin/bash"]

FROM build AS test

SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

ARG BATS_VERSION=1.14.0
ARG BATS_SHA256=bb537b70b15b732f6d8827dd6578e3d8ce166636ce1f18ea9a074184fcce9177

# Install test dependencies and create the tablespace fixture root.
COPY --from=kcov /usr/local/bin/kcov* /usr/local/bin/

RUN apk add --no-cache \
        libcurl \
        libdw \
        libstdc++ \
        zlib \
    && apk add --no-cache --virtual .download-deps wget \
    && wget --quiet \
        "https://github.com/bats-core/bats-core/archive/refs/tags/v${BATS_VERSION}.tar.gz" \
        --output-document=/tmp/bats-core.tar.gz \
    && echo "${BATS_SHA256}  /tmp/bats-core.tar.gz" | sha256sum --check --strict \
    && tar -xzf /tmp/bats-core.tar.gz \
    && rm /tmp/bats-core.tar.gz \
    && bats-core-${BATS_VERSION}/install.sh /usr/local \
    && rm -rf bats-core-${BATS_VERSION} \
    && mkdir -p /var/lib/pgpartix/tablespaces \
    && chown "${PGP_OS_USER}:${PGP_OS_USER}" /var/lib/pgpartix/tablespaces \
    && apk del .download-deps \
    && rm -f /usr/bin/wget

# Test changes should not invalidate the dependency-installation layer.
COPY --chown=${PGP_OS_USER}:${PGP_OS_USER} tests tests

USER ${PGP_OS_UID}

FROM build AS runtime

USER ${PGP_OS_UID}
