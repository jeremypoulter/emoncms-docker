#!/bin/bash
# Upgrade test: start the previously published emoncms image with MariaDB, Redis and
# Mosquitto, create a user, a feed with data and an input, then replace only the web
# container with the candidate image on the same volumes and check that the existing
# state still works. ci/smoke-test.sh only covers fresh installs.
#
# usage: ci/upgrade-test.sh <candidate-image> <previous-image> [<fallback-previous-image>...]
# The first previous image that can be pulled is used; the test fails if none can.
# needs: docker compose, curl, jq
set -euo pipefail

candidate=${1:?usage: upgrade-test.sh <candidate-image> <previous-image>...}
shift
[ "$#" -ge 1 ] || { echo "usage: upgrade-test.sh <candidate-image> <previous-image>..." >&2; exit 2; }
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"

export COMPOSE_PROJECT_NAME="emoncms-upgrade-$$"
compose=(docker compose -f docker-compose.yml -f ci/docker-compose.smoke.yml)

username=upgradetest
password='Upgr4de-test-passw0rd'
email=upgrade@example.com

step() { printf '\n==> %s\n' "$*"; }
fail() { printf '::error::upgrade test failed: %s\n' "$*" >&2; exit 1; }

cleanup() {
    status=$?
    if [ "$status" -ne 0 ]; then
        echo "--- container status ---"
        SMOKE_IMAGE=${SMOKE_IMAGE:-unset} "${compose[@]}" ps -a || true
        echo "--- logs ---"
        SMOKE_IMAGE=${SMOKE_IMAGE:-unset} "${compose[@]}" logs --no-color --tail=200 || true
    fi
    SMOKE_IMAGE=${SMOKE_IMAGE:-unset} "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
    exit "$status"
}
trap cleanup EXIT

retry() {
    local timeout=$1 what=$2 deadline
    shift 2
    deadline=$((SECONDS + timeout))
    until "$@"; do
        [ "$SECONDS" -lt "$deadline" ] || fail "timed out after ${timeout}s waiting for: $what"
        sleep 2
    done
}

step "Pick the previous release image"
previous=
for ref in "$@"; do
    if docker pull --quiet "$ref" >/dev/null 2>&1; then previous=$ref; break; fi
    echo "cannot pull $ref"
done
[ -n "$previous" ] || fail "no previous image could be pulled from: $*"
echo "upgrading from $previous to $candidate"

start_web() { # start_web <image>: (re)create only the web container, keeping all volumes
    export SMOKE_IMAGE=$1
    "${compose[@]}" up -d --no-build --pull never --no-deps web
    hostport=$("${compose[@]}" port web 80)
    base="http://127.0.0.1:${hostport##*:}"
    login_page() { curl -fsS --max-time 10 "$base/" -o /tmp/upgrade-index.html; }
    retry 240 "web UI on $base" login_page
}

step "Start the previous release with its dependencies"
export SMOKE_IMAGE=$previous
"${compose[@]}" pull db redis mqtt
"${compose[@]}" up -d --no-build --pull never db redis mqtt
start_web "$previous"

step "Create state with the previous release"
reg=$(curl -fsS --max-time 20 "$base/user/register.json" \
    --data-urlencode "username=$username" --data-urlencode "password=$password" \
    --data-urlencode "email=$email" --data-urlencode "timezone=UTC")
[ "$(jq -r '.success' <<<"$reg")" = true ] || fail "register: $reg"
auth=$(curl -fsS --max-time 20 "$base/user/auth.json" \
    --data-urlencode "username=$username" --data-urlencode "password=$password")
write=$(jq -er '.apikey_write' <<<"$auth") || fail "no write apikey: $auth"
rkey=$(jq -er '.apikey_read' <<<"$auth") || fail "no read apikey: $auth"
api() { local path=$1; shift; curl -fsS --max-time 20 -G "$base/$path" --data-urlencode "apikey=$write" "$@"; }
feedid=$(api feed/create.json --data-urlencode name=upgrade_feed --data-urlencode tag=upgrade \
    --data-urlencode engine=5 --data-urlencode 'options={"interval":10}' | jq -er '.feedid') \
    || fail "feed/create did not return a feedid"
now=$(date +%s)
t=$((now - now % 10))
api feed/insert.json --data-urlencode "id=$feedid" --data-urlencode "time=$t" \
    --data-urlencode value=42.5 | jq -e '. == 42.5' >/dev/null || fail "feed/insert failed"
api input/post --data-urlencode node=upgrade --data-urlencode 'fulljson={"power":321}' \
    | jq -e '.success == true' >/dev/null || fail "input/post failed"

step "Wait for feedwriter to flush the Redis buffer to disk"
buffer_flushed() {
    local key
    key=$("${compose[@]}" exec -T redis redis-cli --scan --pattern "*feed:${feedid}:buffer" | tr -d '\r' | head -n1)
    [ -z "$key" ] || [ "$("${compose[@]}" exec -T redis redis-cli zcard "$key" | tr -d '\r')" = 0 ]
}
retry 180 "feedwriter to flush feed $feedid" buffer_flushed

step "Replace the web container with the candidate image on the same volumes"
"${compose[@]}" stop web
start_web "$candidate"

step "Existing state survived the upgrade"
auth2=$(curl -fsS --max-time 20 "$base/user/auth.json" \
    --data-urlencode "username=$username" --data-urlencode "password=$password")
[ "$(jq -r '.success' <<<"$auth2")" = true ] || fail "existing user can no longer log in: $auth2"
[ "$(jq -r '.apikey_write' <<<"$auth2")" = "$write" ] || fail "write apikey changed across the upgrade"
api feed/list.json | jq -e --arg id "$feedid" '.[] | select((.id | tostring) == $id and .name == "upgrade_feed")' >/dev/null \
    || fail "feed $feedid missing after the upgrade"
read_back() {
    curl -fsS --max-time 20 -G "$base/feed/data.json" --data-urlencode "apikey=$rkey" \
        --data-urlencode "id=$feedid" --data-urlencode "start=$((t - 10))000" \
        --data-urlencode "end=$((t + 10))000" --data-urlencode interval=10 \
        | jq -e 'map(select(.[1] == 42.5)) | length > 0' >/dev/null
}
retry 120 "old feed data readable after the upgrade" read_back
api input/list.json | jq -e '.[] | select(.nodeid=="upgrade" and .name=="power")' >/dev/null \
    || fail "input upgrade/power missing after the upgrade"

step "Background services running after the upgrade"
service_up() { "${compose[@]}" exec -T web /command/s6-svstat "/run/service/$1" 2>&1 | grep -q '^up'; }
for svc in apache2 emoncms_mqtt service-runner feedwriter; do
    retry 60 "s6 service $svc up" service_up "$svc"
done

step "New data is accepted after the upgrade"
api input/post --data-urlencode node=upgrade --data-urlencode 'fulljson={"power":654}' \
    | jq -e '.success == true' >/dev/null || fail "input/post failed after the upgrade"
api input/list.json | jq -e '.[] | select(.nodeid=="upgrade" and .name=="power" and .value==654)' >/dev/null \
    || fail "new input value not stored after the upgrade"

echo
echo "Upgrade test passed."
