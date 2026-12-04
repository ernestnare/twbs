#!/bin/bash
# Checks the twbs systemd service, for CI (see the linux-service job in
# .github/workflows/ci.yml). Run as root: it reads the API token in
# data/api_tokens.
#
#   check-service.sh installed remember
#       the service runs as it should; then it adds a user through the API
#   check-service.sh installed
#       the same checks, and the user added before is still there
#   check-service.sh removed
#       no twbs service left and nothing on port 8080, but data/ kept
#
# Every problem found is listed, then it exits with 1 if there was any.

set -uo pipefail

root=${TWBS_ROOT:-/opt/twbs}
unit=/etc/systemd/system/twbs.service
problems=0

# check DESCRIPTION COMMAND...: the command must succeed. On GitHub
# Actions a failure is also an error annotation, which anyone can read on
# the run's page or through GitHub's API; the job logs need a sign-in.
check() {
    local text=$1
    shift
    if "$@"; then
        echo "ok: $text"
    else
        echo "FAIL: $text"
        problems=$((problems + 1))
        if [ "${GITHUB_ACTIONS:-}" = true ]; then annotate "check-service.sh $step" "$text"; fi
    fi
}

# annotate TITLE MESSAGE: a GitHub Actions error annotation; %, CR and LF
# must be escaped in it.
annotate() {
    local message=${2//'%'/'%25'}
    message=${message//$'\r'/'%0D'}
    message=${message//$'\n'/'%0A'}
    echo "::error title=$1::$message"
}
not() { ! "$@"; }

# The status of a request to the service; 000 when nothing answered.
status() {
    local path=$1 token=${2:-}
    shift 2 2> /dev/null || shift
    if [ -n "$token" ]; then
        curl -s -o /dev/null -w '%{http_code}' -m 10 -H "Authorization: Bearer $token" "$@" "http://127.0.0.1:8080$path"
    else
        curl -s -o /dev/null -w '%{http_code}' -m 10 "$@" "http://127.0.0.1:8080$path"
    fi
}

step="${1:-} ${2:-}"
case "${1:-}" in
installed)
    check "the twbs service is running" systemctl is-active --quiet twbs
    check "the twbs service starts at boot" systemctl is-enabled --quiet twbs
    pid=$(systemctl show -p MainPID --value twbs)
    user=$(ps -o user= -p "$pid" 2> /dev/null | tr -d ' ')
    check "it runs as twbs (found: $user)" [ "$user" = twbs ]
    check "/healthz answers 200" [ "$(status /healthz)" = 200 ]

    vmargs=$(ls "$root"/releases/*/vm.args)
    check "vm.args has a random cookie, not the placeholder" not grep -q REPLACE_WITH_A_RANDOM_COOKIE "$vmargs"
    mode=$(stat -c '%U:%G %a' "$vmargs")
    check "vm.args is root:twbs 640 (found: $mode)" [ "$mode" = 'root:twbs 640' ]
    others=$(find "$root" ! -type l -perm /o=rwx -printf '%m %p\n' | head -n 5)
    check "other users have no access to $root (found: $others)" [ -z "$others" ]
    if command -v getfacl > /dev/null; then
        acls=$(getfacl -R -s -p "$root" 2> /dev/null | grep '^# file:' | head -n 5)
        check "no ACLs in $root (found: $acls)" [ -z "$acls" ]
    fi
    for dir in data log; do
        check "$dir/ belongs to twbs" [ "$(stat -c '%U' "$root/$dir")" = twbs ]
    done
    writable=$(find "$root" -path "$root/data" -prune -o -path "$root/log" -prune -o -user twbs -print | head -n 5)
    check "twbs owns nothing outside data/ and log/ (found: $writable)" [ -z "$writable" ]
    check "twbs can't write to bin/" not sudo -u twbs test -w "$root/bin"

    token=$(grep -v '^#' "$root/data/api_tokens" | grep -m 1 .)
    tokens_mode=$(stat -c '%U %a' "$root/data/api_tokens")
    check "data/api_tokens is twbs 600 (found: $tokens_mode)" [ "$tokens_mode" = 'twbs 600' ]
    check "/api/users without a token: 401" [ "$(status /api/users)" = 401 ]
    check "/api/users with a wrong token: 401" [ "$(status /api/users not-the-token)" = 401 ]
    check "/api/users with the token: 200" [ "$(status /api/users "$token")" = 200 ]

    if [ "${2:-}" = remember ]; then
        created=$(status /api/users "$token" -X POST -H 'Content-Type: application/json' \
            -d '{"name": "Linux CI", "email": "linux-ci@example.com"}')
        check "a user added through the API: 201 (found: $created)" [ "$created" = 201 ]
    else
        users=$(curl -s -m 10 -H "Authorization: Bearer $token" http://127.0.0.1:8080/api/users)
        check "the user added before is still there" grep -q linux-ci@example.com <<< "$users"
    fi
    ;;
removed)
    check "$unit is gone" [ ! -e "$unit" ]
    check "no twbs service is running" not systemctl is-active --quiet twbs
    check "nothing listens on port 8080" [ -z "$(ss -Hltn 'sport = :8080')" ]
    check "data/ is kept" [ -e "$root/data/api_tokens" ]
    ;;
*)
    echo "usage: check-service.sh installed [remember] | removed" >&2
    exit 2
    ;;
esac

[ "$problems" -eq 0 ] || { echo "$problems problem(s)"; exit 1; }
