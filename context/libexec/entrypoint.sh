#!/bin/bash
set -euo pipefail

/usr/local/libexec/container-init.sh

# container-init.sh seeded ~/.gitconfig from the carrier/legacy identity
# variables; strip them so they do not outrank repo-local .git/config or
# confuse tools inspecting the session environment.
if [ -z "${DEVCONTAINER:-}" ]; then
    unset AIBOX_GIT_AUTHOR_NAME AIBOX_GIT_AUTHOR_EMAIL \
          AIBOX_GIT_COMMITTER_NAME AIBOX_GIT_COMMITTER_EMAIL \
          GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL \
          GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
fi

# Podman puts --cap-add capabilities in the ambient set of a non-root
# USER, so coder would otherwise hold NET_ADMIN and could rewrite the
# firewall with plain iptables. Clear the inheritable and ambient sets
# before handing off (Docker/runc leaves them empty already), and set
# no_new_privs now that container-init.sh has finished so sudo cannot
# elevate to root anywhere in the session process tree.
exec setpriv --no-new-privs --inh-caps=-all --ambient-caps=-all -- "$@"
