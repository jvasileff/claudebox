#!/bin/bash
set -euo pipefail

/usr/local/libexec/container-init.sh

# Podman puts --cap-add capabilities in the ambient set of a non-root
# USER, so coder would otherwise hold NET_ADMIN and could rewrite the
# firewall with plain iptables. Clear the inheritable and ambient sets
# before handing off (Docker/runc leaves them empty already), and set
# no_new_privs now that container-init.sh has finished so sudo cannot
# elevate to root anywhere in the session process tree.
exec setpriv --no-new-privs --inh-caps=-all --ambient-caps=-all -- "$@"
