# claude-isolated: Claude Code in a throwaway, well-tooled Debian 13 container.
# Build/refresh via the launcher:  claude --isolated-rebuild
FROM docker.io/library/debian:13

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    DISABLE_AUTOUPDATER=1 \
    PIP_BREAK_SYSTEM_PACKAGES=1

RUN apt-get update && apt-get install -y --no-install-recommends \
      # core utilities
      ca-certificates curl wget git openssh-client gnupg less file tree procps psmisc \
      bash-completion tzdata locales man-db vim-tiny nano \
      coreutils findutils grep sed gawk diffutils patch \
      zip unzip xz-utils bzip2 zstd tar rsync \
      jq ripgrep fd-find sqlite3 shellcheck \
      iputils-ping dnsutils netcat-openbsd \
      # C/C++ toolchain
      build-essential clang lld cmake ninja-build pkg-config autoconf automake libtool gdb \
      libssl-dev libffi-dev zlib1g-dev libsqlite3-dev \
      # languages
      python3 python3-pip python3-venv python3-dev pipx \
      golang-go \
      rustc cargo \
    && rm -rf /var/lib/apt/lists/*

# Node.js: latest LTS from nodejs.org (Debian's packaged node is old).
# NODE_MAJOR is the LTS line to track; bump it when a new LTS goes Active.
# The newest patch release of that line is resolved at build time and its
# tarball is verified against the published SHASUMS256.txt.
ARG NODE_MAJOR=26
RUN set -eux; \
    case "$(uname -m)" in x86_64) a=x64 ;; aarch64) a=arm64 ;; *) echo "unsupported arch" >&2; exit 1 ;; esac; \
    base="https://nodejs.org/dist/latest-v${NODE_MAJOR}.x"; \
    cd /tmp; \
    curl -fsSLO "$base/SHASUMS256.txt"; \
    f="$(grep -o "node-v[0-9.]*-linux-${a}\.tar\.xz" SHASUMS256.txt | head -n1)"; \
    curl -fsSLO "$base/$f"; \
    grep " $f\$" SHASUMS256.txt | sha256sum -c -; \
    tar -xJf "$f" -C /usr/local --strip-components=1 --no-same-owner; \
    rm -f "$f" SHASUMS256.txt; \
    node --version; npm --version

# Mount point for the launcher's per-project cache volume. World-writable so
# whatever UID the launcher maps in can write (podman and docker copy these
# perms into a new, empty volume on first mount).
RUN mkdir -m 1777 /cache

# Claude Code goes last so a refresh only rebuilds this layer.
ARG CLAUDE_CODE_VERSION=latest
ARG CACHEBUST=0
RUN : "$CACHEBUST" \
    && npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && npm cache clean --force

# Give the host user's uid/gid a passwd/group entry with the host's names, so
# `id`, `ls -l` and prompts look right in the container. A uid/gid or name that
# Debian already uses (e.g. macOS gid 20 = Debian "dialout", macOS group
# "staff" = Debian gid 50) is renamed out of the way. The launcher passes these;
# leaving them empty (or uid 0) skips this step.
ARG HOST_USER= HOST_UID= HOST_GROUP= HOST_GID= HOST_HOME=
RUN set -eu; \
    [ -n "$HOST_UID" ] && [ "$HOST_UID" != 0 ] || exit 0; \
    g=$(getent group "$HOST_GID" | cut -d: -f1 || true); \
    if [ "$g" != "$HOST_GROUP" ]; then \
      if getent group "$HOST_GROUP" >/dev/null; then groupmod -n "$HOST_GROUP-debian" "$HOST_GROUP"; fi; \
      if [ -n "$g" ]; then groupmod -n "$HOST_GROUP" "$g"; else groupadd -g "$HOST_GID" "$HOST_GROUP"; fi; \
    fi; \
    u=$(getent passwd "$HOST_UID" | cut -d: -f1 || true); \
    if [ -n "$u" ] && [ "$u" != "$HOST_USER" ]; then userdel "$u"; fi; \
    if getent passwd "$HOST_USER" >/dev/null && [ "$u" != "$HOST_USER" ]; then usermod -l "$HOST_USER-debian" "$HOST_USER"; fi; \
    if [ "$u" != "$HOST_USER" ]; then \
      useradd -M -N -u "$HOST_UID" -g "$HOST_GID" -d "$HOST_HOME" -s /bin/bash "$HOST_USER"; \
    fi; \
    id "$HOST_USER"

# The launcher supplies user mapping (per runtime), HOME, workdir and mounts.
# This file must build unchanged on podman (buildah), docker and apple/container
# (both BuildKit), on x86_64 and aarch64.
ENTRYPOINT ["claude"]
