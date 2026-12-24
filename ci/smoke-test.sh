#!/bin/bash
# Smoke test for a built emoncms image: start it with MariaDB, Redis and Mosquitto
# (the repo's docker-compose.yml) and check that EmonCMS boots and basic functions work.
#
# usage: ci/smoke-test.sh <image>
# needs: docker compose, curl, jq
set -euo pipefail

image=${1:?usage: smoke-test.sh <image>}
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"

export SMOKE_IMAGE=$image
# unique per invocation so concurrent or interrupted runs never share or remove each other's state
export COMPOSE_PROJECT_NAME="emoncms-smoke-$$"
compose=(docker compose -f docker-compose.yml -f ci/docker-compose.smoke.yml)

username=smoketest
password='Sm0ke-test-passw0rd'
email=smoke@example.com
jar=$(mktemp)

step() { printf '\n==> %s\n' "$*"; }
fail() { printf '::error::smoke test failed: %s\n' "$*" >&2; exit 1; }

cleanup() {
    status=$?
    if [ "$status" -ne 0 ]; then
        echo "--- container status ---"
        "${compose[@]}" ps -a || true
        echo "--- logs ---"
        "${compose[@]}" logs --no-color --tail=200 || true
    fi
    "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
    rm -f "$jar"
    exit "$status"
}
trap cleanup EXIT

# retry <seconds> <description> <command...>: run until the command succeeds.
retry() {
    local timeout=$1 what=$2 deadline
    shift 2
    deadline=$((SECONDS + timeout))
    until "$@"; do
        [ "$SECONDS" -lt "$deadline" ] || fail "timed out after ${timeout}s waiting for: $what"
        sleep 2
    done
}

step "Start stack ($image)"
# pull only the dependencies; the candidate image must come from the local daemon
"${compose[@]}" pull db redis mqtt
"${compose[@]}" up -d --no-build --pull never
hostport=$("${compose[@]}" port web 80)
base="http://127.0.0.1:${hostport##*:}"
echo "emoncms at $base"

step "Web UI answers (database schema initialised, Apache up)"
login_page() { curl -fsS --max-time 10 "$base/" -o /tmp/smoke-index.html; }
retry 240 "web UI on $base" login_page
grep -qi 'emoncms' /tmp/smoke-index.html || fail "login page does not mention emoncms"
grep -qi 'name="username"\|id="username"' /tmp/smoke-index.html || fail "login page has no username field"

step "Database schema exists"
tables=$("${compose[@]}" exec -T web sh -c \
    'mysql --skip-ssl -h "$MYSQL_HOST" -u "$MYSQL_USER" -p"$MYSQL_PASSWORD" "$MYSQL_DATABASE" -sse "SHOW TABLES"')
for t in users input feeds; do
    echo "$tables" | grep -qx "$t" || fail "table '$t' missing"
done

step "Background services running"
service_up() {
    "${compose[@]}" exec -T web /command/s6-svstat "/run/service/$1" 2>&1 | tee /dev/stderr | grep -q '^up'
}
for svc in apache2 emoncms_mqtt service-runner feedwriter; do
    retry 60 "s6 service $svc up" service_up "$svc"
done
# "up" alone can be a restart loop (s6 reports up for a second after each respawn), so
# require every service to stay up with no restart over a few seconds.
stable_since() { "${compose[@]}" exec -T web /command/s6-svstat "/run/service/$1" | sed -n 's/^up (pid \([0-9]*\).*/\1/p'; }
declare -A pids
for svc in apache2 emoncms_mqtt service-runner feedwriter; do pids[$svc]=$(stable_since "$svc"); done
sleep 8
for svc in "${!pids[@]}"; do
    [ "$(stable_since "$svc")" = "${pids[$svc]}" ] && [ -n "${pids[$svc]}" ] \
        || fail "s6 service $svc is restarting (pid changed or not up)"
done

step "Redis reachable from web container"
"${compose[@]}" exec -T redis redis-cli ping | grep -q PONG || fail "redis not answering"

step "Register and log in"
reg=$(curl -fsS --max-time 20 "$base/user/register.json" \
    --data-urlencode "username=$username" --data-urlencode "password=$password" \
    --data-urlencode "email=$email" --data-urlencode "timezone=UTC")
[ "$(jq -r '.success' <<<"$reg")" = true ] || fail "register: $reg"
login=$(curl -fsS --max-time 20 -c "$jar" "$base/user/login.json" \
    --data-urlencode "username=$username" --data-urlencode "password=$password")
[ "$(jq -r '.success' <<<"$login")" = true ] || fail "login: $login"
curl -fsS --max-time 20 -b "$jar" "$base/user/get.json" | jq -e --arg u "$username" '.username == $u' >/dev/null \
    || fail "session does not belong to $username"
bad=$(curl -sS --max-time 20 "$base/user/auth.json" \
    --data-urlencode "username=$username" --data-urlencode "password=wrong-password")
[ "$(jq -r '.success' <<<"$bad")" = false ] || fail "wrong password was accepted"

step "Read/write API keys"
auth=$(curl -fsS --max-time 20 "$base/user/auth.json" \
    --data-urlencode "username=$username" --data-urlencode "password=$password")
write=$(jq -er '.apikey_write' <<<"$auth") || fail "no write apikey: $auth"
rkey=$(jq -er '.apikey_read' <<<"$auth") || fail "no read apikey: $auth"

api() { # api <path> [curl args...]  (write key, GET with query string)
    local path=$1
    shift
    curl -fsS --max-time 20 -G "$base/$path" --data-urlencode "apikey=$write" "$@"
}

step "Create feed and post a datapoint directly"
feedid=$(api feed/create.json --data-urlencode name=smoke_direct --data-urlencode tag=smoke \
    --data-urlencode engine=5 --data-urlencode 'options={"interval":10}' | jq -er '.feedid') \
    || fail "feed/create did not return a feedid"
now=$(date +%s)
t=$((now - now % 10))
api feed/insert.json --data-urlencode "id=$feedid" --data-urlencode "time=$t" \
    --data-urlencode value=21.5 | jq -e '. == 21.5' >/dev/null || fail "feed/insert failed"  # returns the stored value

step "Post input data over HTTP and process it into a feed"
api input/post --data-urlencode node=smoke --data-urlencode 'fulljson={"power":123,"temp":19.5}' \
    | jq -e '.success == true' >/dev/null || fail "input/post failed"
inputs=$(api input/list.json)
inputid=$(jq -er '.[] | select(.nodeid=="smoke" and .name=="power") | .id' <<<"$inputs") \
    || fail "input smoke/power not listed: $inputs"
logfeed=$(api feed/create.json --data-urlencode name=smoke_power --data-urlencode tag=smoke \
    --data-urlencode engine=5 --data-urlencode 'options={"interval":10}' | jq -er '.feedid')
# processlist is read from the POST body
setres=$(curl -fsS --max-time 20 "$base/input/process/set.json?apikey=$write&inputid=$inputid" \
    --data-urlencode "processlist=[{\"fn\":\"process__log_to_feed\",\"args\":[$logfeed]}]")
[ "$(jq -r '.success' <<<"$setres")" = true ] || fail "setting the input process list failed: $setres"
api input/post --data-urlencode node=smoke --data-urlencode 'fulljson={"power":456}' >/dev/null
check_last_value() {
    [ "$(api feed/value.json --data-urlencode "id=$logfeed" | tr -d '"')" = 456 ]
}
retry 30 "feed smoke_power last value 456" check_last_value

step "Post data over MQTT"
mqtt_input() {
    "${compose[@]}" exec -T mqtt mosquitto_pub -h localhost -u emonpi -P emonpimqtt2016 \
        -t emon/smokemqtt/voltage -m 230
    api input/list.json | jq -e '.[] | select(.nodeid=="smokemqtt" and .name=="voltage" and .value==230)' >/dev/null
}
retry 60 "MQTT message to create input smokemqtt/voltage" mqtt_input

step "Wait for feedwriter to flush the Redis buffer to disk"
# with redisbuffer on, feed/data.json merges buffered points, so a read alone would pass
# before feedwriter has written anything. Wait until the buffer for the feed is empty.
buffer_flushed() {
    local key
    key=$("${compose[@]}" exec -T redis redis-cli --scan --pattern "*feed:${feedid}:buffer" | tr -d '\r' | head -n1)
    [ -z "$key" ] || [ "$("${compose[@]}" exec -T redis redis-cli zcard "$key" | tr -d '\r')" = 0 ]
}
retry 180 "feedwriter to flush feed $feedid from the Redis buffer" buffer_flushed

step "Read data back from disk"
read_back() {
    curl -fsS --max-time 20 -G "$base/feed/data.json" --data-urlencode "apikey=$rkey" \
        --data-urlencode "id=$feedid" --data-urlencode "start=$((t - 10))000" \
        --data-urlencode "end=$((t + 10))000" --data-urlencode interval=10 \
        | jq -e 'map(select(.[1] == 21.5)) | length > 0' >/dev/null
}
retry 180 "feed data readable via feed/data.json" read_back

step "Read-only key cannot write"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -G "$base/feed/create.json" \
    --data-urlencode "apikey=$rkey" --data-urlencode name=nope --data-urlencode engine=5 \
    --data-urlencode 'options={"interval":10}')
created=$(curl -sS --max-time 20 -G "$base/feed/list.json" --data-urlencode "apikey=$rkey" | jq -r '[.[] | select(.name=="nope")] | length')
[ "$created" = 0 ] || fail "read-only key created a feed (HTTP $code)"

step "Bundled modules installed and pages respond"
for m in dashboard graph app device sync postprocess backup; do
    "${compose[@]}" exec -T web test -d "/var/www/emoncms/Modules/$m" || fail "module $m is not installed"
done
for m in dashboard/list graph/ device/view; do
    curl -fsS --max-time 20 -b "$jar" -o /dev/null "$base/$m" || fail "module page $m failed"
done

echo
echo "Smoke test passed."
