#!/bin/bash
set -euo pipefail

# -- This script runs as coder ----------------------------------------
# Under the image entrypoint, if any step fails, the container dies -
# there is no state where Claude Code runs without a working firewall.
#
# Exception: a dev container runs this from postStartCommand instead, and
# keeps running if it fails.
#
# Exception: in Codespaces, the firewall is skipped entirely because the
# standard ruleset blocks Codespaces' internal communication, causing
# the container to hang. A Codespaces-specific ruleset may be possible
# (see TODO.md).

# -- Logging helpers (color on tty, plain text otherwise) -------------
_log() {
    local color="$1" label="$2"; shift 2
    if [ -t 2 ]; then
        echo -e "\033[${color}m${label}:\033[0m $*" >&2
    else
        echo "${label}: $*" >&2
    fi
}
log_info()  { _log "1;32" "INFO"    "$@"; }
log_warn()  { _log "1;33" "WARNING" "$@"; }
log_error() { _log "1;31" "ERROR"   "$@"; }

# -- Detect Codespaces ------------------------------------------------
is_codespaces() {
    [ "${CODESPACES:-}" = "true" ]
}

# -- Firewall setup ---------------------------------------------------
if is_codespaces; then
    log_warn "Codespaces detected — skipping firewall (network access will be unrestricted)"
else
    sudo /usr/local/libexec/init-firewall.sh
fi

# -- Seed default config from /etc/skel -------------------------------
# Copy any missing skel file into $HOME, preserving modes (so a skel
# file that needs an exec bit keeps it). Use cp -p, never cp -a: -a also
# copies this container's private SELinux label into the volume, and
# the next container is denied access to the file.
#
# This is volume-agnostic: it does not need to know which paths are
# volume mounts — whatever a fresh mount leaves empty gets seeded, while
# existing files are left untouched so user edits are never overwritten.
#
# Exception: in a dev container, VS Code injects its own .gitconfig (host
# credentials, signing config, etc), so never install our default there.
seeded_settings=
while IFS= read -r -d '' src; do
    rel=${src#/etc/skel/}
    dest="$HOME/$rel"
    if [ "$rel" = ".gitconfig" ] && [ -n "${DEVCONTAINER:-}" ]; then
        continue
    fi
    [ -e "$dest" ] && continue
    mkdir -p "$(dirname "$dest")"
    cp -p "$src" "$dest"
    [ "$rel" = ".claude/settings.json" ] && seeded_settings=1
done < <(find /etc/skel -type f -print0)

# -- Seed git identity into ~/.gitconfig ------------------------------
# claudebox.sh passes host git identity in AIBOX_GIT_* carrier variables
# (falling back to GIT_AUTHOR_* / GIT_COMMITTER_* for older launch scripts),
# and entrypoint.sh unsets all eight before starting the session. Populate
# ~/.gitconfig so `git config user.name` and `git config user.email` succeed
# (agents check them and balk or guess `--author` when they exit 1) while
# letting repo-local .git/config override global defaults. Write committer.*
# only when it differs from author: in git, a global author.* or committer.*
# key outranks repo-local user.*. Run git from $HOME so a malformed
# /workspaces/project/.git/config cannot abort container startup. Skip under
# DEVCONTAINER, where VS Code injects the host .gitconfig.
_seed_gitconfig() {
    env -u GIT_DIR -u GIT_WORK_TREE git -C "$HOME" config --file "$HOME/.gitconfig" "$@"
}
if [ -z "${DEVCONTAINER:-}" ]; then
    git_author_name=${AIBOX_GIT_AUTHOR_NAME:-${GIT_AUTHOR_NAME:-}}
    git_author_email=${AIBOX_GIT_AUTHOR_EMAIL:-${GIT_AUTHOR_EMAIL:-}}
    git_committer_name=${AIBOX_GIT_COMMITTER_NAME:-${GIT_COMMITTER_NAME:-}}
    git_committer_email=${AIBOX_GIT_COMMITTER_EMAIL:-${GIT_COMMITTER_EMAIL:-}}
    git_user_name=${git_author_name:-$git_committer_name}
    git_user_email=${git_author_email:-$git_committer_email}

    if [ -n "$git_user_name" ] && ! _seed_gitconfig --get user.name >/dev/null 2>&1; then
        _seed_gitconfig user.name "$git_user_name"
    fi
    if [ -n "$git_user_email" ] && ! _seed_gitconfig --get user.email >/dev/null 2>&1; then
        _seed_gitconfig user.email "$git_user_email"
    fi
    if [ -n "$git_author_name" ] && [ -n "$git_committer_name" ] \
            && [ "$git_author_name" != "$git_committer_name" ] \
            && ! _seed_gitconfig --get committer.name >/dev/null 2>&1; then
        _seed_gitconfig committer.name "$git_committer_name"
    fi
    if [ -n "$git_author_email" ] && [ -n "$git_committer_email" ] \
            && [ "$git_author_email" != "$git_committer_email" ] \
            && ! _seed_gitconfig --get committer.email >/dev/null 2>&1; then
        _seed_gitconfig committer.email "$git_committer_email"
    fi
fi

# -- Reconcile settings.json with updated skel defaults ---------------
# The seed loop only fills MISSING files, so an existing volume never picks up
# changed or added skel defaults. Three-way merge the live file against the
# current defaults, using a baseline (the skel defaults as of the last sync,
# stored in the volume): adopt new/changed defaults where the user has not
# diverged, always keep genuine user edits. Fail closed — on any invalid JSON
# or jq error, leave the user's file untouched.
SKEL_SETTINGS=/etc/skel/.claude/settings.json
LIVE_SETTINGS="$HOME/.claude/settings.json"
BASELINE="$HOME/.claude/.settings-baseline.json"
# shellcheck disable=SC2016  # jq program: $b/$n/$c/$k are jq vars, not shell
M3='
def m3($b; $n; $c):
  reduce ([$b, $n, $c] | add | keys_unsorted[]) as $k ({};
    if ($b[$k]|type) == "object" and ($n[$k]|type) == "object" and ($c[$k]|type) == "object"
    then .[$k] = m3($b[$k]; $n[$k]; $c[$k])
    elif (($c|has($k)) == ($b|has($k))) and $c[$k] == $b[$k]
    then if ($n|has($k)) then .[$k] = $n[$k] else . end
    else if ($c|has($k)) then .[$k] = $c[$k] else . end
    end);
m3(($b[0] // {}); ($n[0] // {}); ($c[0] // {}))
'
# A settings.json the seed loop just copied is already the current defaults,
# so record that as the baseline and there is nothing to merge. Without this
# the merge would run against an empty baseline on every start of a container
# whose ~/.claude is not a volume (codexbox mounts only ~/.codex) and report
# a reconcile that changed nothing.
if [ -n "$seeded_settings" ] && [ ! -f "$BASELINE" ]; then
    cp "$SKEL_SETTINGS" "$BASELINE"
fi
if [ -f "$SKEL_SETTINGS" ] && [ -f "$LIVE_SETTINGS" ]; then
    base_tmp=$(mktemp "$HOME/.claude/.settings-base.XXXXXX")
    if [ -f "$BASELINE" ]; then
        cp "$BASELINE" "$base_tmp"
    else
        echo '{}' > "$base_tmp"          # first run: no baseline yet
    fi
    # Skip unless the defaults actually changed since the last sync.
    if ! cmp -s "$SKEL_SETTINGS" "$base_tmp"; then
        merged_tmp=$(mktemp "$HOME/.claude/.settings-merge.XXXXXX")
        if jq -n --slurpfile b "$base_tmp" --slurpfile n "$SKEL_SETTINGS" \
                --slurpfile c "$LIVE_SETTINGS" "$M3" > "$merged_tmp" 2>/dev/null \
           && [ -s "$merged_tmp" ]; then
            mv "$merged_tmp" "$LIVE_SETTINGS"   # atomic (same dir); merged first,
            cp "$SKEL_SETTINGS" "$BASELINE"     # then advance the baseline
            log_info "settings.json reconciled with updated defaults"
        else
            log_warn "settings merge failed; leaving settings.json untouched"
            rm -f "$merged_tmp"
        fi
    fi
    rm -f "$base_tmp"
fi

# -- Java version selection -------------------------------------------
JAVA_VERSION_FILE="/workspaces/project/.java-version"
if [ -f "$JAVA_VERSION_FILE" ]; then
    JAVA_MAJOR=$(tr -d '[:space:]' < "$JAVA_VERSION_FILE")
    # Read the installed versions from disk rather than parsing `sdk list`,
    # whose output format changes and which needs the network. Repointing
    # "current" is what `sdk default` does; JAVA_HOME and PATH go through it.
    JAVA_DIR="$HOME/.sdkman/candidates/java"
    BEST=$(find "$JAVA_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
        | awk -v prefix="$JAVA_MAJOR." 'index($0, prefix) == 1' | sort -V | tail -1)
    if [ -n "$BEST" ]; then
        ln -sfn "$BEST" "$JAVA_DIR/current"
    else
        log_warn "Java $JAVA_MAJOR requested in .java-version but not installed; using image default"
    fi
fi

# -- Managed policy for codex, pi, and Antigravity CLI -----------------
# Claude Code reads /etc/claude-code/CLAUDE.md straight from the image, but
# codex reads its global instructions only from $CODEX_HOME/AGENTS.md, pi
# only from <agent-dir>/AGENTS.md, and Antigravity CLI from ~/.gemini/AGENTS.md;
# none consult anything under /etc. Link those global instructions files to
# the baked copy, so the text stays in the image (fresh on every rebuild) and
# the volumes hold only the links.
POLICY=/etc/agents/AGENTS.md
for AGENTS_LINK in "$HOME/.codex/AGENTS.md" "$HOME/.pi/agent/AGENTS.md" "$HOME/.gemini/AGENTS.md"; do
    if [ -L "$AGENTS_LINK" ]; then
        case "$(readlink "$AGENTS_LINK")" in
            /etc/*) ln -sfn "$POLICY" "$AGENTS_LINK" ;;  # ours: repoint, the baked path may have moved
            *)      log_warn "$AGENTS_LINK links outside /etc; leaving it alone" ;;
        esac
    elif [ -e "$AGENTS_LINK" ]; then
        log_warn "$AGENTS_LINK exists and is not a symlink; leaving it alone"
    else
        mkdir -p "$(dirname "$AGENTS_LINK")"
        ln -s "$POLICY" "$AGENTS_LINK"
    fi
done

# -- Memory sync symlink (Claude only) ---------------------------------
# Skip when ~/.claude is not a volume mount (e.g. when running codex)
if mountpoint -q "$HOME/.claude" 2>/dev/null; then
    MEMORY_SYNC="/workspaces/project/.claude/memory-sync"
    MEMORY_DIR="/home/coder/.claude/projects/-workspaces-project/memory"

    if [ -d "$MEMORY_SYNC" ]; then
        if [ -L "$MEMORY_DIR" ]; then
            : # already set up
        elif [ -d "$MEMORY_DIR" ] && [ -n "$(ls -A "$MEMORY_DIR")" ]; then
            log_warn "both $MEMORY_DIR and $MEMORY_SYNC exist; skipping symlink"
            log_warn "  run claudebox-memory-init to resolve"
        else
            mkdir -p "$(dirname "$MEMORY_DIR")"
            [ -d "$MEMORY_DIR" ] && rmdir "$MEMORY_DIR"
            ln -s "$MEMORY_SYNC" "$MEMORY_DIR"
            log_info "memory sync enabled via symlink"
        fi
    else
        log_info "memory sync not configured; run claudebox-memory-init to enable"
    fi
fi

# -- Antigravity CLI config symlink ------------------------------------
# agy writes plugin-secrets.json and credential-user-scope under
# ~/.config/antigravity, outside the ~/.gemini volume. Link that
# directory into the volume instead of setting XDG_CONFIG_HOME (which
# would also move git, uv, and fish configs for commands agy runs).
if mountpoint -q "$HOME/.gemini" 2>/dev/null; then
    AGY_CONFIG_LINK="$HOME/.config/antigravity"
    AGY_CONFIG_DIR="$HOME/.gemini/.config-antigravity"
    if [ -L "$AGY_CONFIG_LINK" ]; then
        if [ "$(readlink "$AGY_CONFIG_LINK")" = "$AGY_CONFIG_DIR" ]; then
            [ -d "$AGY_CONFIG_DIR" ] || mkdir -m 0700 "$AGY_CONFIG_DIR"
        else
            log_warn "$AGY_CONFIG_LINK links elsewhere; leaving it alone"
        fi
    elif [ -e "$AGY_CONFIG_LINK" ]; then
        log_warn "$AGY_CONFIG_LINK exists and is not a symlink; leaving it alone"
    else
        mkdir -p "$HOME/.config"
        [ -d "$AGY_CONFIG_DIR" ] || mkdir -m 0700 "$AGY_CONFIG_DIR"
        ln -s "$AGY_CONFIG_DIR" "$AGY_CONFIG_LINK"
    fi
fi
