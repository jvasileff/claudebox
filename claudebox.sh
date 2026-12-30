# claudebox.sh — shell functions for running Claude Code, Codex, pi, and
# Antigravity CLI in a sandbox
# Source this file from your shell config, e.g.:
#   source /path/to/claudebox/claudebox.sh

# Container engine: first found, in order of preference.
_claudebox_engine() {
    local -a _engines=(podman docker nerdctl.lima nerdctl)
    for _e in "${_engines[@]}"; do
        if command -v "$_e" >/dev/null 2>&1; then
            echo "$_e"
            return 0
        fi
    done
    echo "claudebox: no container engine found (tried ${_engines[*]})" >&2
    return 1
}

# User-namespace flags for the engine, one per line; none for most.
# Rootless podman maps the host user to container root, so bind mounts
# show up root-owned and coder (uid 1000) can't write them, and what
# coder writes to a volume lands under a subordinate uid. Map the host
# user to coder instead. Docker passes host uids through unchanged, and
# podman machine on macOS does its own mapping. Every container that
# mounts a state volume must use the same mapping, or one can't read
# what another wrote.
_claudebox_userns_args() {
    if [[ $1 == podman && $(uname -s) == Linux ]]; then
        echo --userns=keep-id:uid=1000,gid=1000
    fi
}

# Per-project volume name: prefix + project basename + hash of its real path.
_claudebox_vol() {
    local _prefix=$1 _real _sha _base
    # Both tools print SHA-1, so the name doesn't depend on which is found.
    # Never go on without a hash: projects with the same basename would
    # share a volume.
    if command -v shasum >/dev/null 2>&1; then
        _sha=shasum
    elif command -v sha1sum >/dev/null 2>&1; then
        _sha=sha1sum
    else
        echo "claudebox: shasum or sha1sum is required" >&2
        return 1
    fi
    _real=$(cd -P "$(pwd)" && pwd)
    # Engines accept only these characters in names. LC_ALL=C keeps the
    # ranges ASCII. The hash is of the unmodified path, so directories
    # whose replaced names match still get distinct volumes.
    _base=$(printf '%s' "$(basename "$_real")" | LC_ALL=C tr -c 'a-zA-Z0-9_.-' '-')
    echo "${_prefix}-${_base}-$(echo -n "$_real" | "$_sha" | cut -c1-8)"
}

_claudebox_run() {
    local _prefix=$1 _state_dir=$2; shift 2
    local _real _vol _tz _engine
    local _git_name _git_email _git_author_name _git_author_email _git_committer_name _git_committer_email
    local -a _env_args=() _userns_args=()
    _engine=$(_claudebox_engine) || return 1
    _userns_args=($(_claudebox_userns_args "$_engine"))
    _real=$(cd -P "$(pwd)" && pwd)
    _vol=$(_claudebox_vol "$_prefix") || return 1
    _git_name=$(git -C "$_real" config --global --includes user.name 2>/dev/null || true)
    _git_email=$(git -C "$_real" config --global --includes user.email 2>/dev/null || true)
    _git_author_name=$(git -C "$_real" config --global --includes author.name 2>/dev/null || true)
    _git_author_email=$(git -C "$_real" config --global --includes author.email 2>/dev/null || true)
    _git_committer_name=$(git -C "$_real" config --global --includes committer.name 2>/dev/null || true)
    _git_committer_email=$(git -C "$_real" config --global --includes committer.email 2>/dev/null || true)
    : "${_git_author_name:=$_git_name}" "${_git_author_email:=$_git_email}"
    : "${_git_committer_name:=$_git_name}" "${_git_committer_email:=$_git_email}"
    _tz=$(readlink /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||')
    [[ -n "$_git_author_name" ]]     && _env_args+=(-e "AIBOX_GIT_AUTHOR_NAME=$_git_author_name")
    [[ -n "$_git_author_email" ]]    && _env_args+=(-e "AIBOX_GIT_AUTHOR_EMAIL=$_git_author_email")
    [[ -n "$_git_committer_name" ]]  && _env_args+=(-e "AIBOX_GIT_COMMITTER_NAME=$_git_committer_name")
    [[ -n "$_git_committer_email" ]] && _env_args+=(-e "AIBOX_GIT_COMMITTER_EMAIL=$_git_committer_email")
    [[ -n "$_tz" ]]                  && _env_args+=(-e "TZ=$_tz")
    # Firewall holes (HOST[:PORT] list, comma or space separated) — see README.
    [[ -n "${FIREWALL_ALLOWED_DEST:-}" ]] \
        && _env_args+=(-e "FIREWALL_ALLOWED_DEST=$FIREWALL_ALLOWED_DEST")
    echo "Pulling latest image..." >&2
    "$_engine" pull --quiet ghcr.io/jvasileff/claudebox:latest 2>/dev/null || true
    # :z on the state volume: on an SELinux host the engine resets every
    # file in it to the shared label at start. A file copied in with a
    # container's private label (cp -a, mv from /tmp) is unreadable to
    # the next container otherwise.
    # ping_group_range="1000 1000" enables unprivileged ICMP echo sockets
    # for coder (GID 1000); wider ranges like "0 2147483647" or "0 1000"
    # fail kernel gid_map validation under rootless podman --userns=keep-id.
    "$_engine" run -it --rm \
        --name "$_vol" \
        --cap-drop=ALL \
        --cap-add=NET_ADMIN \
        --cap-add=NET_RAW \
        --cap-add=SETUID \
        --cap-add=SETGID \
        --cap-add=AUDIT_WRITE \
        --sysctl="net.ipv4.ping_group_range=1000 1000" \
        "${_env_args[@]}" \
        "${_userns_args[@]}" \
        -v "$_vol:/home/coder/$_state_dir:z" \
        -v "$_real:/workspaces/project" \
        ghcr.io/jvasileff/claudebox:latest "$@"
}

cbox() {
    if [[ $# -eq 0 ]]; then
        set -- bash -c 'echo "Updating..." && claude update && exec claude --dangerously-skip-permissions'
    fi
    _claudebox_run claudebox .claude "$@"
}

# Copy Claude credentials into the current project's volume so a fresh
# project needs no /login. Default source: the macOS keychain, falling
# back to ~/.claude/.credentials.json. `--file PATH` or `-` (stdin;
# paste, Enter, ctrl-d) supply credentials explicitly, and --print dumps
# the host credentials to stdout — the two compose for remote machines,
# where the keychain is unavailable:
#   cbox-sync-auth --print | ssh worker 'cd ~/proj && cbox-sync-auth -'
cbox-sync-auth() {
    local _engine _vol _creds="" _print="" _src=""
    local -a _userns_args=()
    while [[ $# -gt 0 ]]; do
        case $1 in
            --print) _print=1; shift ;;
            --file)
                [[ $# -ge 2 ]] || { echo "cbox-sync-auth: --file requires a path" >&2; return 2; }
                _src=$2; shift 2 ;;
            -) _src=-; shift ;;
            *) echo "usage: cbox-sync-auth [--print] [--file PATH | -]" >&2; return 2 ;;
        esac
    done
    if [[ $_src == - ]]; then
        [[ -t 0 ]] && echo "Paste credentials JSON, then press Enter and ctrl-d:" >&2
        _creds=$(cat)
    elif [[ -n $_src ]]; then
        _creds=$(cat "$_src") || return 1
    else
        # || true: a missing keychain item must reach the file fallback
        # below even if the calling shell has set -e.
        if command -v security >/dev/null 2>&1; then
            _creds=$(security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null) || true
        fi
        [[ -z $_creds && -r "$HOME/.claude/.credentials.json" ]] \
            && _creds=$(cat "$HOME/.claude/.credentials.json")
    fi
    if [[ -z $_creds ]]; then
        echo "cbox-sync-auth: no credentials found (no keychain item or ~/.claude/.credentials.json)" >&2
        return 1
    fi
    if [[ -n $_print ]]; then
        printf '%s\n' "$_creds"
        return 0
    fi
    _engine=$(_claudebox_engine) || return 1
    _vol=$(_claudebox_vol claudebox) || return 1
    "$_engine" pull --quiet ghcr.io/jvasileff/claudebox:sync-auth 2>/dev/null || true
    _userns_args=($(_claudebox_userns_args "$_engine"))
    printf '%s' "$_creds" | "$_engine" run -i --rm --network=none \
        "${_userns_args[@]}" \
        -v "$_vol:/home/coder/.claude:z" \
        ghcr.io/jvasileff/claudebox:sync-auth
}

codexbox() {
    if [[ $# -eq 0 ]]; then
        set -- bash -c 'echo "Updating..." && npm update -g @openai/codex && exec codex --yolo --disable apps'
    fi
    _claudebox_run codexbox .codex "$@"
}

pibox() {
    if [[ $# -eq 0 ]]; then
        set -- pi
    fi
    _claudebox_run pibox .pi/agent "$@"
}

agybox() {
    if [[ $# -eq 0 ]]; then
        # Deliberately unlike cbox/codexbox, a failed update must not block
        # the session: the image already contains a working pinned version.
        set -- bash -c 'echo "Updating..." && { agy update || echo "Update failed; using installed version" >&2; } && exec agy --dangerously-skip-permissions'
    fi
    _claudebox_run agybox .gemini "$@"
}

# Run the unsandboxed base image. Options before `--` go to the container
# engine (e.g. volume mounts); anything after `--` is the command run in
# the container:
#   cboxbase -v ~/data:/data -- bash -lc 'echo hi'
cboxbase() {
    local _engine
    _engine=$(_claudebox_engine) || return 1
    local -a opts=() _userns_args=()
    _userns_args=($(_claudebox_userns_args "$_engine"))
    while [[ $# -gt 0 && $1 != -- ]]; do opts+=("$1"); shift; done
    [[ $1 == -- ]] && shift
    echo "Pulling latest image..." >&2
    "$_engine" pull --quiet ghcr.io/jvasileff/claudebox:base 2>/dev/null || true
    "$_engine" run --rm -it "${_userns_args[@]}" "${opts[@]}" ghcr.io/jvasileff/claudebox:base "$@"
}
