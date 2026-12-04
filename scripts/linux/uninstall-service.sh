#!/bin/bash
# Stops the twbs systemd service and removes it. Every release has this
# script in its root folder.
#
#   sudo /opt/twbs/uninstall-service.sh
#
# The folder, with its data/ and log/, stays where it is, and so does the
# system user twbs, which owns data/ and log/ (userdel twbs removes it).

set -euo pipefail

unit=/etc/systemd/system/twbs.service

[ "$(id -u)" -eq 0 ] || { echo "uninstall-service.sh: run it as root (sudo $0)" >&2; exit 1; }

if [ -e "$unit" ]; then
    systemctl disable --now --quiet twbs
    rm -f "$unit"
    systemctl daemon-reload
    echo "Stopped and removed the twbs service"
else
    echo "There is no twbs service ($unit doesn't exist)"
fi
