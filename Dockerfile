# syntax=docker/dockerfile:1
# COPY --link (used by the agent stages) needs syntax 1.4+.

# ======================================================================
# Stage: sqlite3_builder
# Builds sqlite3 with the compile-time options Debian's package omits.
# ======================================================================
FROM debian:trixie-slim AS sqlite3_builder

RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
        gcc make wget ca-certificates \
        libreadline-dev zlib1g-dev \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

ARG SQLITE_VERSION=3530000
ARG SQLITE_YEAR=2026

RUN wget https://www.sqlite.org/${SQLITE_YEAR}/sqlite-autoconf-${SQLITE_VERSION}.tar.gz && \
    tar xzf sqlite-autoconf-${SQLITE_VERSION}.tar.gz && \
    cd sqlite-autoconf-${SQLITE_VERSION} && \
    CFLAGS="-O2 \
            -DSQLITE_ENABLE_API_ARMOR \
            -DSQLITE_ENABLE_COLUMN_METADATA \
            -DSQLITE_ENABLE_FTS5 \
            -DSQLITE_ENABLE_GEOPOLY \
            -DSQLITE_ENABLE_MEMORY_MANAGEMENT \
            -DSQLITE_ENABLE_PREUPDATE_HOOK \
            -DSQLITE_ENABLE_SESSION \
            -DSQLITE_ENABLE_STAT4 \
            -DSQLITE_ENABLE_UNLOCK_NOTIFY \
            -DSQLITE_ENABLE_UPDATE_DELETE_LIMIT \
            -DSQLITE_USE_URI \
            -DSQLITE_SECURE_DELETE \
            -DSQLITE_LIKE_DOESNT_MATCH_BLOBS \
            -DSQLITE_SOUNDEX \
            -DSQLITE_MAX_VARIABLE_NUMBER=250000" \
    ./configure --prefix=/usr/local && \
    make -j$(nproc) && \
    make install

# ======================================================================
# Stage: issues_builder
# Builds https://github.com/jvasileff/issues, which publishes tags but no
# release binaries. Rust comes from rustup rather than apt: issues-cli
# declares rust-version 1.95, well ahead of trixie's rustc packages.
# ======================================================================
FROM debian:trixie-slim AS issues_builder

RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
        gcc libc6-dev curl ca-certificates \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

ARG ISSUES_VERSION=v0.1.1

RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y \
    && . "$HOME/.cargo/env" \
    && cargo install --git https://github.com/jvasileff/issues \
        --tag ${ISSUES_VERSION} --locked --root /opt/issues issues-cli

# ======================================================================
# Stage: toolchain
# OS packages and language toolchains. Rebuilt monthly (CACHE_BUSTER).
# ======================================================================
FROM debian:trixie-slim AS toolchain

ARG CACHE_BUSTER=2026-07

# -- Install runtime dependencies -------------------------------------
# sudo:               scoped privilege escalation for firewall setup only
# iptables:           firewall setup
# zip, unzip:         required by sdkman to unpack SDK archives
# dnsutils:           dig/nslookup for DNS debugging
# curl, ca-certificates, git, vim, tmux, lsof: dev tools
# gcc, zlib1g-dev:    required by GraalVM native-image
# gh, jq, fzf:        GitHub CLI, JSON processor, fuzzy finder
# less, procps:       pager and process tools (ps, top)
# gnupg2:             GPG for git signing and package verification
# libreadline8t64:    for sqlite3
# ripgrep bubblewrap socat: required for claude code sandbox
# build-essential:    make, g++, headers for building native deps
# git-delta:          nicer git diff output (delta)
# tini:               PID 1 for the sandbox stage (reaps orphaned processes)
# moreutils:          sponge, ts, and other pipe utilities
# cmake, ninja-build:  CMake and Ninja build tools
# pkgconf:            pkg-config, used by CMake find_package lookups
# gdb, ccache:        native debugger and compiler cache
# Packages that are recommended, but not included due to --no-install-recommends:
# psmisc:             killall, pstree, fuser (recommended by procps)
# xxd:                hex dumps (recommended by vim)
# fakeroot:           build tarballs as a fake root (recommended by dpkg-dev)
# gpgv, gnupg-utils:  signature verification and gpg helpers (recommended by gnupg)
RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
        sudo iptables iproute2 zip unzip curl ca-certificates \
        man git vim hx tmux lsof dnsutils bash-completion zsh \
        gcc zlib1g-dev gh jq fzf less procps gnupg2 musl-tools age \
        openssh-client iputils-ping rsync file wget \
        ripgrep fd-find bat tree just bc gawk \
        build-essential git-delta moreutils \
        cmake ninja-build pkgconf gdb ccache \
        psmisc xxd fakeroot gpgv gnupg-utils \
        tzdata locales \
        libreadline8t64 \
        bubblewrap socat \
        nix shellcheck tini \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* \
    && sed -i 's/^# *\(en_US.UTF-8\)/\1/' /etc/locale.gen \
    && locale-gen

# -- Create unprivileged user -----------------------------------------
RUN groupadd -g 1000 coder \
    && useradd -m -u 1000 -g coder -s /bin/bash coder

# Provide a default shell for Claude to use, so it doesn't pick zsh
ENV SHELL=/bin/bash

# -- Install nvm (Node version manager, for project use) --------------
RUN su - coder -c "curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/master/install.sh | PROFILE=/dev/null bash"

# -- Install Node.js LTS via nvm --------------------------------------
RUN su - coder -c ". ~/.nvm/nvm.sh && nvm install --lts && nvm alias default node"

# -- Install sdkman ---------------------------------------------------
RUN su - coder -c "curl -fsSL 'https://get.sdkman.io?rcupdate=false' | bash"

# -- Install SDKs (last java install becomes the default) -------------
RUN su - coder -c ". ~/.sdkman/bin/sdkman-init.sh && \
    sdk install java \$(sdk list java | grep -oE '[^ |]+-amzn' | grep '^8\.' | sort -V | tail -1) && \
    sdk install java \$(sdk list java | grep -oE '[^ |]+-amzn' | grep '^11\.' | sort -V | tail -1) && \
    sdk install java \$(sdk list java | grep -oE '[^ |]+-graalce' | grep '^17\.' | sort -V | tail -1) && \
    sdk install java \$(sdk list java | grep -oE '[^ |]+-graalce' | grep '^21\.' | sort -V | tail -1) && \
    sdk install java \$(sdk list java | grep -oE '[^ |]+-graalce' | grep '^25\.' | sort -V | tail -1) && \
    sdk install gradle && \
    sdk install maven && \
    sdk install jextract && \
    sdk install jbang && \
    sdk install ant && \
    sdk flush"

# -- Install uv (Python package/version manager) ----------------------
RUN su - coder -c "curl -LsSf https://astral.sh/uv/install.sh | sh"

# -- Install Python via uv (pre-bake to avoid on-demand download) -----
RUN su - coder -c "uv python install"

# -- Python wrapper scripts (shim pip/pip3/python/python3 → uv) -------
RUN mkdir -p /home/coder/.local/bin
COPY --chown=coder:coder --chmod=755 shims/pip    /home/coder/.local/bin/pip
COPY --chown=coder:coder --chmod=755 shims/python /home/coder/.local/bin/python
COPY --chown=coder:coder --chmod=755 home/claudebox-memory-init /home/coder/.local/bin/claudebox-memory-init
RUN ln -s pip /home/coder/.local/bin/pip3 \
    && ln -s python /home/coder/.local/bin/python3

# -- Install Go -------------------------------------------------------
RUN GOVERSION=$(curl -fsSL https://go.dev/VERSION?m=text | head -1) && \
    GOARCH=$(dpkg --print-architecture) && \
    curl -fsSL "https://go.dev/dl/${GOVERSION}.linux-${GOARCH}.tar.gz" | tar -C /usr/local -xz

# -- Install Rust via rustup ------------------------------------------
RUN su - coder -c "curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y"

# configure nix for single-user use
RUN echo "experimental-features = nix-command flakes" >> /etc/nix/nix.conf
RUN echo "build-users-group =" >> /etc/nix/nix.conf
# nix can't sandbox in this container; it silently builds unsandboxed anyway
RUN echo "sandbox = false" >> /etc/nix/nix.conf
RUN chown -R coder:coder /nix

# -- Shell environment (nvm, sdkman) for all shell types --------------
# BASH_ENV is sourced by bash for every non-interactive script.
# .zshenv is sourced by zsh for every invocation (interactive or not).
# The guard variable in dot.shell_env prevents double-init; shells that
# inherit it get nvm and sdk stubs that load the real functions on use.
COPY --chown=coder:coder home/dot.shell_env /home/coder/.shell_env
COPY --chown=coder:coder home/dot.zshenv /home/coder/.zshenv
RUN cat >> /home/coder/.bashrc <<'EOF'

if [ -f /etc/bash_completion ]; then
    . /etc/bash_completion
fi

if [ -f "$HOME/.shell_env" ]; then
    . "$HOME/.shell_env"
fi
EOF

RUN cat >> /home/coder/.profile <<'EOF'

if [ -f "$HOME/.shell_env" ]; then
    . "$HOME/.shell_env"
fi
EOF

ENV BASH_ENV=/home/coder/.shell_env

# -- Convenience symlinks ---------------------------------------------
# Debian installs fd/bat as fdfind/batcat; symlink to canonical names so
# Claude Code (which knows them as fd and bat) can invoke them directly
RUN ln -s /usr/bin/fdfind /usr/local/bin/fd \
    && ln -s /usr/bin/batcat /usr/local/bin/bat

ENV LANG=en_US.UTF-8
ENV LC_ALL=en_US.UTF-8

ENV UV_SYSTEM_PYTHON=1

# ======================================================================
# Stage: claude_agent
# Installs Claude Code, staged under /out for base to COPY --link in.
# One stage per AI tool: a release of one never rebuilds the others
# (CI's cache-to mode=max keeps the stages cached). /out carries full
# paths because --link creates missing parent dirs as root:root.
# ======================================================================
FROM toolchain AS claude_agent

# -- Install Claude Code (native installer) ---------------------------
# The installer accepts stable|latest|X.Y.Z as its target argument.
ARG CLAUDE_VERSION=latest
RUN su - coder -c "curl -fsSL https://claude.ai/install.sh | bash -s -- ${CLAUDE_VERSION}"

# -- Strip build-time identity from the installer's ~/.claude.json ----
# The native installer records installMethod/autoUpdates here (which
# `claude update` relies on), but also bakes a machineID/userID/
# firstStartTime generated at build time. Those are per-machine
# identifiers that must not be shared across every container spawned
# from the image, so drop them; claude regenerates fresh ones on first
# run. (Same clean-slate reasoning as the ~/.claude wipe in base.)
RUN su - coder -c 'if [ -f ~/.claude.json ]; then \
        jq "del(.machineID, .userID, .firstStartTime)" ~/.claude.json | sponge ~/.claude.json; \
    fi'

# -- Stage the installed files ----------------------------------------
# ~/.claude is omitted on purpose (base rebuilds it from /etc/skel);
# the existence test tolerates paths future installers may drop.
RUN set -eu; \
    mkdir -p /out; \
    for p in /home/coder/.local/share/claude \
             /home/coder/.local/state/claude \
             /home/coder/.local/bin/claude \
             /home/coder/.claude.json; do \
        if [ -e "$p" ] || [ -L "$p" ]; then cp -a --parents "$p" /out/; fi; \
    done

# ======================================================================
# Stage: codex_agent
# Installs the OpenAI Codex CLI. Same pattern as claude_agent. Codex
# must stay at npm's standard global prefix, or `codex update` refuses
# to run. npm's ~200M download cache (~/.npm) is not staged.
# ======================================================================
FROM toolchain AS codex_agent

# -- Approve the install scripts npm would otherwise skip -------------
COPY --chown=coder:coder home/dot.npmrc /home/coder/.npmrc

ARG CODEX_VERSION=latest
RUN su - coder -c ". ~/.nvm/nvm.sh && npm i -g @openai/codex@${CODEX_VERSION}"

# -- Stage the installed files ----------------------------------------
# The prefix embeds the node version, so ask npm for it; tail -1 drops
# login-shell noise.
RUN prefix="$(su - coder -c '. ~/.nvm/nvm.sh && npm prefix -g' | tail -1)" \
    && mkdir -p /out \
    && cp -a --parents \
        "$prefix/lib/node_modules/@openai" \
        "$prefix/bin/codex" \
        /out/

# ======================================================================
# Stage: pi_agent
# Installs https://github.com/earendil-works/pi. Same pattern as the
# stages above; pi and codex share the npm prefix but own disjoint
# scopes, so their copies cannot conflict.
# ======================================================================
FROM toolchain AS pi_agent

# -- Approve the install scripts npm would otherwise skip -------------
# (The packages it lists are pi dependencies.)
COPY --chown=coder:coder home/dot.npmrc /home/coder/.npmrc

# Only these two carry a bin: pi-coding-agent provides `pi` and pi-ai
# provides `pi-ai`. pi-agent-core and pi-tui are libraries and arrive as
# dependencies of pi-coding-agent, so listing them here would add
# nothing.
ARG PI_VERSIONS="pi-ai pi-coding-agent"
RUN su - coder -c ". ~/.nvm/nvm.sh && npm i -g $(printf '@earendil-works/%s ' $PI_VERSIONS)"

# -- Stage the installed files ----------------------------------------
RUN prefix="$(su - coder -c '. ~/.nvm/nvm.sh && npm prefix -g' | tail -1)" \
    && mkdir -p /out \
    && cp -a --parents \
        "$prefix/lib/node_modules/@earendil-works" \
        "$prefix/bin/pi" \
        "$prefix/bin/pi-ai" \
        /out/

# ======================================================================
# Stage: agy_agent
# Installs Google Antigravity CLI (`agy`). It is a single native binary,
# not an npm package. Same pattern as the stages above: stage only /out so
# base can COPY --link it in, and a release of agy leaves the other agent
# stages cached.
# ======================================================================
FROM toolchain AS agy_agent

# CI resolves version, URL, and sha512 from the release manifest; the URL
# carries a build id, so version alone is not enough. Local builds leave
# these empty and fetch the manifest for their architecture.
ARG AGY_VERSION=
ARG AGY_URL=
ARG AGY_SHA512=

RUN set -eu; \
    arch=$(dpkg --print-architecture); \
    case "$arch" in amd64|arm64) ;; *) echo "unsupported arch: $arch" >&2; exit 1 ;; esac; \
    if [ -n "${AGY_VERSION:-}" ] || [ -n "${AGY_URL:-}" ] || [ -n "${AGY_SHA512:-}" ]; then \
        [ -n "${AGY_VERSION:-}" ] && [ -n "${AGY_URL:-}" ] && [ -n "${AGY_SHA512:-}" ] \
            || { echo "AGY_VERSION, AGY_URL, and AGY_SHA512 must be set together" >&2; exit 1; }; \
        version=$AGY_VERSION; url=$AGY_URL; sha512=$AGY_SHA512; \
    else \
        manifest=$(curl -fsSL "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_${arch}.json"); \
        version=$(printf '%s' "$manifest" | jq -r '.version // empty'); \
        url=$(printf '%s' "$manifest" | jq -r '.url // empty'); \
        sha512=$(printf '%s' "$manifest" | jq -r '.sha512 // empty'); \
    fi; \
    [ -n "$version" ] && [ -n "$url" ] && [ -n "$sha512" ] \
        || { echo "missing agy release metadata" >&2; exit 1; }; \
    printf '%s' "$sha512" | grep -Eq '^[0-9a-f]{128}$' \
        || { echo "invalid agy sha512: $sha512" >&2; exit 1; }; \
    echo "Installing agy ${version}"; \
    tmp=$(mktemp -d); \
    trap 'rm -rf "$tmp"' EXIT; \
    curl -fsSL -o "$tmp/cli.tar.gz" "$url"; \
    actual=$(sha512sum "$tmp/cli.tar.gz" | cut -d' ' -f1); \
    [ "$actual" = "$sha512" ] \
        || { echo "agy checksum mismatch: expected $sha512, got $actual" >&2; exit 1; }; \
    tar -xzf "$tmp/cli.tar.gz" -C "$tmp" antigravity; \
    mkdir -p /out /home/coder/.local/bin; \
    install -o coder -g coder -m 0755 "$tmp/antigravity" /home/coder/.local/bin/agy; \
    cp -a --parents /home/coder/.local/bin/agy /out/; \
    rm -rf "$tmp"

# ======================================================================
# Stage: base
# Adds AI coding tools and daily OS security patches. Published as
# ghcr.io/.../claudebox:base — fully usable, without the sandbox setup.
#
# The AI tools come prebuilt from the agent stages above. Version ARGs
# live there, defaulting to latest; CI passes exact versions so
# unchanged tools stay cache hits.
# ======================================================================
FROM toolchain AS base

# -- Install the tools built in the stages above ----------------------
COPY --from=sqlite3_builder /usr/local /usr/local
RUN ldconfig
COPY --from=issues_builder /opt/issues/bin/issues /usr/local/bin/issues

# -- Keep .npmrc: `npm update -g` honors it at runtime ---------------
COPY --chown=coder:coder home/dot.npmrc /home/coder/.npmrc

# -- Install the agents built above -----------------------------------
COPY --link --from=claude_agent /out/ /
COPY --link --from=codex_agent  /out/ /
COPY --link --from=pi_agent     /out/ /
COPY --link --from=agy_agent    /out/ /

ENV CLAUDE_CONFIG_DIR=/home/coder/.claude
# Also set in managed-settings.json env, but baked here too so it is in the
# process environment from startup, ahead of any settings load.
ENV CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY=1
# The sandbox has no OS keyring/D-Bus, so keep Antigravity CLI tokens in a file
# inside the ~/.gemini volume. The image is immutable, so disable the
# background self-updater; agybox runs `agy update` on launch instead.
ENV AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true
ENV AGY_CLI_DISABLE_AUTO_UPDATE=true

# -- Default config templates -----------------------------------------
# Canonical defaults live in /etc/skel (inherited by the sandbox stage,
# which seeds them into $HOME at runtime because it mounts ~/.claude as a
# volume that would shadow anything baked there). Here in base nothing
# shadows $HOME, so bake our files straight in so the image is usable as
# is. Only our own files are copied (not all of /etc/skel) so the
# toolchain's customized ~/.bashrc and ~/.profile stay intact; cp -a
# preserves modes.
#
# ~/.claude is wiped before baking so its config comes solely from
# /etc/skel — the same clean slate the sandbox gets. (claude_agent
# ships no ~/.claude; the wipe guards against future artifacts.) Safe
# because the claude launcher lives in ~/.local/bin, not ~/.claude.
# dot.claude.claude.json seeds ~/.claude/.claude.json with
# hasCompletedOnboarding (suppresses the first-run theme/onboarding
# wizard) and pre-accepts the folder-trust dialog for the fixed
# /workspaces/project workspace. It lands in CLAUDE_CONFIG_DIR because
# this Claude version redirects .claude.json there; claude
# read-modify-writes the rest of its state onto it on first launch.
COPY --chown=coder:coder             home/dot.gitconfig             /etc/skel/.gitconfig
COPY --chown=coder:coder             home/dot.claude.claude.json    /etc/skel/.claude/.claude.json
COPY --chown=coder:coder             home/dot.claude.settings.json  /etc/skel/.claude/settings.json
# Pre-trust the fixed /workspaces/project workspace for Antigravity CLI;
# without it the trust prompt appears even with --dangerously-skip-permissions.
COPY --chown=coder:coder             home/dot.gemini.antigravity-cli.settings.json /etc/skel/.gemini/antigravity-cli/settings.json
# Statusline script: baked to a non-volume path so it is always fresh from the
# image (no runtime sync); statusLine.command in settings.json points here.
COPY --chmod=0755                    libexec/claude-statusline.sh   /usr/local/libexec/claude-statusline.sh
# Enforced policy at the system managed-settings path — highest precedence,
# above the ~/.claude volume, so it is always fresh and can never go stale on an
# existing volume. Per-volume defaults belong in ~/.claude/settings.json instead.
#
# The policy text in etc/agents/AGENTS.md is tool-neutral and feeds all four
# agents, from one source, at two baked paths:
#
#   /etc/claude-code/CLAUDE.md  the Linux path Claude Code reads org-wide
#                               instructions from. It loads ahead of the user
#                               and project CLAUDE.md, and claudeMdExcludes
#                               cannot suppress it.
#   /etc/agents/AGENTS.md       codex, pi, and Antigravity CLI read no global
#                               instructions file under /etc, so container-init
#                               points ~/.codex/AGENTS.md, ~/.pi/agent/AGENTS.md,
#                               and ~/.gemini/AGENTS.md at this one.
#
# Same reasoning as the settings above: both are baked outside the volumes, so
# editing them means rebuilding the image rather than reaching into a running
# container.
RUN mkdir -p /etc/claude-code /etc/agents && chmod 755 /etc/claude-code /etc/agents
COPY --chmod=0644                    etc/claude-code/managed-settings.json  /etc/claude-code/managed-settings.json
COPY --chmod=0644                    etc/agents/AGENTS.md                   /etc/claude-code/CLAUDE.md
COPY --chmod=0644                    etc/agents/AGENTS.md                   /etc/agents/AGENTS.md
RUN su - coder -c "cp -a /etc/skel/.gitconfig ~/.gitconfig \
    && rm -rf ~/.claude && mkdir -p ~/.claude \
    && cp -a /etc/skel/.claude/. ~/.claude/ \
    && rm -rf ~/.gemini && mkdir -p ~/.gemini \
    && cp -a /etc/skel/.gemini/. ~/.gemini/"

# -- Daily OS security patches ----------------------------------------
# Kept last: its daily churn must not invalidate the steps above.
ARG AI_CACHE_BUSTER=2026-07-06
RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# -- Convenience sudo (this image only) --------------------------------
# Passwordless sudo for coder, as is conventional for dev images. The
# sandbox stage deletes this drop-in and replaces /etc/sudoers with a
# firewall-only rule.
RUN echo "coder ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/coder \
    && chmod 0440 /etc/sudoers.d/coder \
    && visudo -c

USER coder
WORKDIR /workspaces/project

CMD ["/bin/bash"]

# ======================================================================
# Stage: sync-auth
# Single-purpose helper behind the cbox-sync-auth shell function: reads
# Claude credentials JSON on stdin, validates it, and installs it into
# the ~/.claude volume. Published as ghcr.io/.../claudebox:sync-auth.
# Needs no network — cbox-sync-auth runs it with --network=none.
# ======================================================================
FROM base AS sync-auth

USER root

# ~/.claude is a volume mount point here, so clear the config baked into
# base: when the engine creates a brand-new volume it copies the mount
# point's image content in, and a volume created by this image must
# receive only the credentials file — seeding the defaults stays the job
# of container-init on the project's first real run. Pre-create as
# coder:coder so the engine honors ownership for new volumes.
RUN rm -rf /home/coder/.claude \
    && mkdir -p /home/coder/.claude \
    && chown coder:coder /home/coder/.claude

COPY libexec/sync-auth.py /usr/local/libexec/sync-auth.py

USER coder

# uv resolves the pre-baked interpreter; forbid network lookups outright
# since the container runs with --network=none anyway.
ENV UV_OFFLINE=1

ENTRYPOINT ["/home/coder/.local/bin/uv", "run", "--no-project", "python", "/usr/local/libexec/sync-auth.py"]

# ======================================================================
# Stage: sandbox
# Firewall, privilege hardening, and container init. Published as
# ghcr.io/.../claudebox:latest.
# ======================================================================
FROM base AS sandbox

USER root

# -- Volume mount points -----------------------------------------------
# Pre-create as coder:coder so Docker honors ownership for new volumes.
# Clear the baked ~/.claude and ~/.gemini (installer artifacts + baked
# defaults); only volume data belongs here, and container-init re-seeds the
# defaults from /etc/skel at runtime. Drop the baked ~/.gitconfig too, so
# the runtime seed — which skips it under DEVCONTAINER — governs whether the
# default git config is installed.
RUN rm -rf /home/coder/.claude /home/coder/.gemini /home/coder/.gitconfig \
    && mkdir -p /home/coder/.claude /home/coder/.codex /home/coder/.gemini \
        /home/coder/.pi/agent \
    && chown coder:coder /home/coder/.claude /home/coder/.codex /home/coder/.gemini \
        /home/coder/.pi /home/coder/.pi/agent

# -- Firewall script (must be in place before sudoers references it) --
COPY libexec/init-firewall.sh /usr/local/libexec/init-firewall.sh
RUN chown root:root /usr/local/libexec/init-firewall.sh \
    && chmod 0755 /usr/local/libexec/init-firewall.sh

# -- Configure sudo: coder may only run init-firewall.sh as root ------
# The base image's convenience grant must not survive into the sandbox:
# delete the drop-in (rm without -f: fail the build if it ever moves)
# and replace /etc/sudoers wholesale (it has no @includedir, so nothing
# under /etc/sudoers.d is consulted even if a file slips through).
COPY etc/sudoers /etc/sudoers
RUN rm /etc/sudoers.d/coder \
    && chown root:root /etc/sudoers \
    && chmod 0440 /etc/sudoers \
    && visudo -c

# -- Hardening (build time) -------------------------------------------
# Strip all SUID/SGID bits from every regular file on the system, except
# sudo. sudo retains its SUID bit so coder can escalate only to run the
# firewall script (governed by the tightly-scoped sudoers config above).
# Must run after the daily apt upgrade in the base stage: upgraded
# packages reinstall their SUID bits. Verify immediately after stripping
# so a partial strip or a find error fails the build instead of silently
# producing an image with another privileged binary.
RUN set -eu; \
    if ! find / -xdev -perm /6000 -type f ! -path /usr/bin/sudo \
            -exec chmod a-s {} +; then \
        echo "Failed to strip SUID/SGID bits" >&2; \
        exit 1; \
    fi; \
    unexpected=$(find / -xdev -perm /6000 -type f ! -path /usr/bin/sudo) \
        || { echo "Failed to verify SUID/SGID bits" >&2; exit 1; }; \
    if [ -n "$unexpected" ]; then \
        echo "Unexpected SUID/SGID files after strip:" >&2; \
        printf '%s\n' "$unexpected" >&2; \
        exit 1; \
    fi; \
    sudo_perm=$(find /usr/bin/sudo -type f -perm -4000) \
        || { echo "Failed to check /usr/bin/sudo" >&2; exit 1; }; \
    if [ "$sudo_perm" != /usr/bin/sudo ]; then \
        echo "/usr/bin/sudo lost its SUID bit" >&2; \
        exit 1; \
    fi

# -- Entrypoint and container init ------------------------------------
COPY libexec/container-init.sh /usr/local/libexec/container-init.sh
COPY libexec/entrypoint.sh /usr/local/libexec/entrypoint.sh
RUN chmod +x /usr/local/libexec/container-init.sh /usr/local/libexec/entrypoint.sh

# -- Prefer IPv4 address selection ------------------------------------
# The firewall explicitly blocks IPv6. Prefer IPv4 in getaddrinfo so
# tools do not try unreachable AAAA records first.
RUN printf 'precedence ::ffff:0:0/96  100\n' >> /etc/gai.conf

USER coder

# Use tini as PID 1 to reap orphans. If node (claude) were PID 1, then
# orphans would stay zombies until the pids limit is hit and fork fails.
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/libexec/entrypoint.sh"]
CMD ["/bin/bash"]
