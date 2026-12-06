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
# whatever UID the launcher maps in can write (podman copies these perms into
# a new volume).
RUN mkdir -m 1777 /cache

# Claude Code goes last so a refresh only rebuilds this layer.
ARG CLAUDE_CODE_VERSION=latest
ARG CACHEBUST=0
RUN : "$CACHEBUST" \
    && npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && npm cache clean --force

# The launcher supplies user (--userns=keep-id), HOME, workdir and mounts.
ENTRYPOINT ["claude"]
