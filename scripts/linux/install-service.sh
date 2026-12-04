#!/bin/bash
# Installs a twbs release as a systemd service running as the system user
# twbs, and starts it. Every release has this script in its root folder.
#
# Build the release on Linux: rebar3 as prod release puts ERTS inside, so
# the server needs no Erlang of its own; plain rebar3 release uses the
# erl on systemd's PATH (/usr/bin for a distribution's Erlang). Copy
# _build/<profile>/rel/twbs to a folder such as /opt/twbs (a path without
# spaces), then:
#
#   sudo /opt/twbs/install-service.sh
#
# It
#   - creates the system user twbs (no login, no home folder), unless it
#     exists,
#   - replaces the placeholder cookie in vm.args with a random one,
#   - locks the folder down: root owns it, twbs may read it and write only
#     to data/ and log/, other users get nothing (vm.args holds the
#     cookie),
#   - creates data/api_tokens with a random token for /api, unless it
#     exists,
#   - stops the twbs service if it is running, and checks port 8080 is free,
#   - writes /etc/systemd/system/twbs.service: bin/twbs foreground as twbs,
#     restarted if it dies, started at boot, with the rest of the system
#     read-only to it and what it creates readable by twbs and root only,
#   - starts it and waits for /healthz.
# To update, stop the service, replace bin/, lib/, releases/ and erts-*/
# with the new release's, and run the new install-service.sh: data/ and
# log/ are kept, and the new vm.args gets a new random cookie.
# What it does goes to install.log next to it.

set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
unit=/etc/systemd/system/twbs.service

fail() { echo "install-service.sh: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "run it as root (sudo $0)"
[ -d /run/systemd/system ] || fail "systemd isn't running on this machine"
case "$root" in
    *[[:space:]]*) fail "$root has a space in it; systemd's unit file can't hold it" ;;
esac

exec > >(tee -a "$root/install.log") 2>&1
echo "=== $(date '+%F %T') install-service.sh in $root"

# The release's version, from start_erl.data ("16.2 0.4.0", which has no
# final newline, so read returns 1 though it read the line).
read -r _erts version < "$root/releases/start_erl.data" || [ -n "${version:-}" ] || fail "no version in releases/start_erl.data"
vmargs="$root/releases/$version/vm.args"

random_hex() { od -An -N32 -tx1 /dev/urandom | tr -d ' \n'; }

if ! id twbs > /dev/null 2>&1; then
    useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin twbs
    echo "Created the system user twbs"
fi

# A cookie anyone can read in the repository would let them run code on
# the node.
if grep -q REPLACE_WITH_A_RANDOM_COOKIE "$vmargs"; then
    sed -i "s/REPLACE_WITH_A_RANDOM_COOKIE/$(random_hex)/" "$vmargs"
    echo "Replaced the placeholder cookie with a random one"
fi

# Who may do what in the folder. ACLs go first: a default ACL inherited
# from the parent folder would give new files its permissions, whatever
# the umask. X keeps the execute bit on programs and folders only.
mkdir -p "$root/data" "$root/log"
if command -v setfacl > /dev/null; then setfacl -R -b "$root"; fi
chown -R root:twbs "$root"
chmod -R u=rwX,g=rX,o= "$root"
chown -R twbs:twbs "$root/data" "$root/log"
chmod -R u=rwX,g=rX,o= "$root/data" "$root/log"
echo "Folder locked down: root full, twbs read (write in data/ and log/), others nothing"

# A token for /api, so the API works from the start. It goes to the file
# only, not to the screen or the log.
tokens="$root/data/api_tokens"
if [ ! -e "$tokens" ]; then
    (umask 077; printf '# Bearer tokens for /api, one per line.\n%s\n' "$(random_hex)" > "$tokens")
    echo "Created $tokens with a random API token"
fi
chown twbs:twbs "$tokens"
chmod 600 "$tokens"

if systemctl is-active --quiet twbs; then
    systemctl stop twbs
    echo "Stopped the running twbs service"
fi
if command -v ss > /dev/null && [ -n "$(ss -Hltn 'sport = :8080')" ]; then
    fail "port 8080 is in use; stop what holds it first (ss -ltnp 'sport = :8080' shows it)"
fi

cat > "$unit" <<EOF
# Written by $root/install-service.sh; uninstall-service.sh removes it.
[Unit]
Description=twbs web server
After=network.target

[Service]
Type=simple
User=twbs
Group=twbs
WorkingDirectory=$root
Environment=HOME=$root/data
Environment=ERL_CRASH_DUMP=$root/log/erl_crash.dump
ExecStart=$root/bin/twbs foreground
Restart=on-failure
RestartSec=2
# What it creates (logs, users.dets, uploads) is for twbs and root only.
UMask=0027
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=yes
ReadWritePaths=$root/data $root/log

[Install]
WantedBy=multi-user.target
EOF
echo "Wrote $unit"

systemctl daemon-reload
systemctl enable --quiet twbs
systemctl start twbs

for _ in $(seq 1 30); do
    if curl -sf -m 2 -o /dev/null http://127.0.0.1:8080/healthz; then
        echo "twbs is answering on http://localhost:8080/"
        systemctl --no-pager status twbs | head -n 3
        exit 0
    fi
    sleep 1
done
echo "twbs did not answer on port 8080 within 30 s: see journalctl -u twbs and $root/log/"
exit 1
