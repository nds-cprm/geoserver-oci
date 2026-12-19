#!/bin/sh
# Smoke test of the image (CI and locally: DOCKER=podman .github/scripts/smoke-test.sh <image>).
# 1. The image user is 1000:0.
# 2. Starts the container as it runs in production (arbitrary UID with group 0, read-only root
#    filesystem with a volume on each path the image writes), with another context path and a CORS
#    origin; waits for the web interface, requests the WMS capabilities and checks the CORS header.
#    The JMS cluster configuration comes from a mounted cluster.properties (read-only, as a
#    ConfigMap); an old CLUSTER_CONFIG_* variable is ignored with a warning.
# 3. Restarts it (the volumes are kept): the context and web.xml are generated again, without error.
# 4. Starts it with the image user and no volumes: data dir files are created writable by the group.
# 5. Read-only root filesystem without a volume on conf/Catalina: the start is aborted with a message.
# 6. CORS: a preflight with Content-Type passes, an origin out of the list is refused, the default
#    is "*", an empty value adds no filter and an invalid value aborts the start.
set -eu

IMAGE=${1:?usage: $0 <image>}
DOCKER=${DOCKER:-docker}
NAME=geoserver-smoke-$$
TIMEOUT=${TIMEOUT:-300}

CLUSTER_SRC=$(mktemp -d)

cleanup() {
    "$DOCKER" rm -f "$NAME" "$NAME-default" "$NAME-novol" > /dev/null 2>&1 || :
    rm -rf "$CLUSTER_SRC"
}
trap cleanup EXIT

# status code and Access-Control-Allow-Origin of a request (extra curl arguments after the URL)
cors_probe() {
    c=$1; shift
    "$DOCKER" exec "$c" curl -s -o /dev/null -D - "$@" | tr -d '\r' |
        awk 'NR == 1 { code = $2 } tolower($0) ~ /^access-control-allow-origin:/ { sub(/^[^:]*: */, ""); acao = $0 }
             END { print code " " (acao == "" ? "-" : acao) }'
}

fail() {
    echo "FAIL: $*" >&2
    for c in "$NAME" "$NAME-default" "$NAME-novol"; do
        "$DOCKER" logs "$c" 2>&1 | tail -20 >&2 || :
    done
    exit 1
}

# waits until <url> answers 200 inside container <name>
wait_http() {
    i=0
    while [ "$i" -lt "$TIMEOUT" ]; do
        [ "$("$DOCKER" inspect -f '{{.State.Running}}' "$1")" = true ] || fail "$1 stopped"
        code=$("$DOCKER" exec "$1" curl -s -o /dev/null -w '%{http_code}' "$2" || :)
        [ "$code" = 200 ] && return 0
        sleep 5
        i=$((i + 5))
    done
    fail "$2 did not answer 200 in ${TIMEOUT}s (last: $code)"
}

# Java user.name (from the passwd entry, with the nss_wrapper environment of the server; docker exec
# does not go through the entrypoint) and user.home (last -Duser.home of the server, PID 1)
java_user() {
    "$DOCKER" exec "$1" sh -c 'env $(tr "\0" "\n" < /proc/1/environ |
            grep -E "^(LD_PRELOAD|NSS_WRAPPER_PASSWD|NSS_WRAPPER_GROUP)=") \
        java -XshowSettings:properties -version 2>&1 | grep -E "^ *user\.name =" | tr -s " "
        echo " user.home = $(tr "\0" "\n" < /proc/1/cmdline | sed -n "s/^-Duser\.home=//p" | tail -n 1)"
        echo " passwd home = $(env $(tr "\0" "\n" < /proc/1/environ | grep -E "^(LD_PRELOAD|NSS_WRAPPER_PASSWD|NSS_WRAPPER_GROUP)=") \
            getent passwd "$(id -u)" | cut -d: -f6)"'
}

echo "## image user"
[ "$("$DOCKER" image inspect "$IMAGE" --format '{{.Config.User}}')" = 1000:0 ] || fail "image user is not 1000:0"

echo "## --user 1000680000:0, --read-only, context /geoserver-admin, CORS origin, mounted cluster.properties"
# the image default (cluster disabled) with an instance name, mounted read-only like a ConfigMap
"$DOCKER" run --rm --entrypoint cat "$IMAGE" \
    /usr/local/tomcat/webapps.dist/geoserver/WEB-INF/templates/cluster/cluster.properties > "$CLUSTER_SRC/cluster.properties"
echo "instanceName=smoke-test" >> "$CLUSTER_SRC/cluster.properties"
chmod 755 "$CLUSTER_SRC"
chmod 644 "$CLUSTER_SRC/cluster.properties"
TMPFS="--tmpfs /tmp --tmpfs /usr/local/tomcat/logs --tmpfs /usr/local/tomcat/temp --tmpfs /usr/local/tomcat/work"
# shellcheck disable=SC2086
"$DOCKER" run -d --name "$NAME" --user 1000680000:0 --read-only $TMPFS \
    --tmpfs /usr/local/tomcat/conf/Catalina:mode=0770,gid=0 \
    --tmpfs /srv/geoserver/data:mode=0770,gid=0 \
    -e GEOSERVER_CONTEXT_PATH=/geoserver-admin \
    -e GEOSERVER_CORS_ALLOWED_ORIGINS=https://example.org \
    -e HOME=/usr/local/tomcat/temp \
    -e JAVA_OPTS="-Xms256m -Xmx1g" \
    -v "$CLUSTER_SRC:/etc/geoserver/cluster:ro" \
    -e CLUSTER_CONFIG_TOGGLE_MASTER=true \
    "$IMAGE" > /dev/null
URL=http://127.0.0.1:8080/geoserver-admin
wait_http "$NAME" "$URL/web/"
code=$("$DOCKER" exec "$NAME" curl -s -o /dev/null -w '%{http_code}' \
    "$URL/ows?service=WMS&version=1.3.0&request=GetCapabilities")
[ "$code" = 200 ] || fail "WMS GetCapabilities: $code"
echo "WMS GetCapabilities: 200"
cors=$("$DOCKER" exec "$NAME" curl -s -o /dev/null -D - -H 'Origin: https://example.org' \
    "$URL/ows?service=WMS&version=1.3.0&request=GetCapabilities" | tr -d '\r' |
    grep -i '^access-control-allow-origin:' || :)
[ "$cors" = "Access-Control-Allow-Origin: https://example.org" ] || fail "CORS header: '$cors'"
echo "$cors"
r=$(cors_probe "$NAME" -X OPTIONS "$URL/wfs" -H 'Origin: https://example.org' \
    -H 'Access-Control-Request-Method: POST' -H 'Access-Control-Request-Headers: content-type')
[ "$r" = "200 https://example.org" ] || fail "CORS preflight of a POST with Content-Type: '$r'"
r=$(cors_probe "$NAME" "$URL/ows?service=WMS&version=1.3.0&request=GetCapabilities" -H 'Origin: https://evil.example')
[ "${r%% *}" = 403 ] || fail "origin out of the list should be refused: '$r'"
echo "CORS: preflight with Content-Type 200, origin out of the list 403"
code=$("$DOCKER" exec "$NAME" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/geoserver/web/)
[ "$code" = 404 ] || fail "the default context /geoserver should not exist: $code"

echo "## cluster.properties from the mount, old variable ignored"
"$DOCKER" exec "$NAME" grep -qx "instanceName=smoke-test" /srv/geoserver/data/cluster/cluster.properties ||
    fail "cluster.properties not copied from /etc/geoserver/cluster"
"$DOCKER" exec "$NAME" grep -qx "toggleMaster=false" /srv/geoserver/data/cluster/cluster.properties ||
    fail "CLUSTER_CONFIG_TOGGLE_MASTER should be ignored"
"$DOCKER" logs "$NAME" 2>&1 | grep -q "WARNING: CLUSTER_CONFIG_TOGGLE_MASTER is ignored" ||
    fail "no warning about CLUSTER_CONFIG_TOGGLE_MASTER"
echo "copied, instanceName=smoke-test, warning about CLUSTER_CONFIG_TOGGLE_MASTER"

echo "## arbitrary UID registered by nss_wrapper, HOME=/usr/local/tomcat/temp"
props=$(java_user "$NAME")
echo "$props"
echo "$props" | grep -q "user.name = geoserver" || fail "user.name of UID 1000680000"
echo "$props" | grep -qx " user.home = /usr/local/tomcat/temp" || fail "user.home from HOME"
echo "$props" | grep -qx " passwd home = /usr/local/tomcat/temp" || fail "nss_wrapper home from HOME"

echo "## restart (volumes kept)"
"$DOCKER" restart "$NAME" > /dev/null
wait_http "$NAME" "$URL/web/"
n=$("$DOCKER" exec "$NAME" sh -c 'ls /usr/local/tomcat/conf/Catalina/localhost' | tr '\n' ' ')
[ "$n" = "geoserver-admin.xml " ] || fail "contexts after restart: $n"
echo "contexts: $n"

echo "## image user, no volumes: data dir writable by the group; cluster.properties without instanceName"
# without instanceName, the host name (the pod name in a StatefulSet) keeps the broker queue stable
mkdir "$CLUSTER_SRC/noname"
grep -v '^instanceName=' "$CLUSTER_SRC/cluster.properties" > "$CLUSTER_SRC/noname/cluster.properties"
chmod 755 "$CLUSTER_SRC/noname"
chmod 644 "$CLUSTER_SRC/noname/cluster.properties"
"$DOCKER" run -d --name "$NAME-default" --hostname gs-node-0 -e JAVA_OPTS="-Xms256m -Xmx1g" \
    -v "$CLUSTER_SRC/noname:/etc/geoserver/cluster:ro" "$IMAGE" > /dev/null
wait_http "$NAME-default" http://127.0.0.1:8080/geoserver/web/
[ "$("$DOCKER" exec "$NAME-default" id -u)" = 1000 ] || fail "not running as UID 1000"
n=$("$DOCKER" exec "$NAME-default" grep -c '^instanceName=' /srv/geoserver/data/cluster/cluster.properties)
[ "$n" = 1 ] || fail "$n instanceName lines in cluster.properties"
"$DOCKER" exec "$NAME-default" grep -qx "instanceName=gs-node-0" /srv/geoserver/data/cluster/cluster.properties ||
    fail "instanceName is not the host name"
echo "instanceName=gs-node-0 (host name)"
props=$(java_user "$NAME-default")
echo "$props"
echo "$props" | grep -q "user.name = geoserver" || fail "user.name of the image user (nss_wrapper)"
echo "$props" | grep -qx " user.home = /tmp" || fail "user.home of the image user"
echo "$props" | grep -qx " passwd home = /tmp" || fail "nss_wrapper home of the image user"
r=$(cors_probe "$NAME-default" "http://127.0.0.1:8080/geoserver/wms?service=WMS&request=GetCapabilities" \
    -H 'Origin: https://evil.example')
[ "$r" = "200 *" ] || fail "default CORS (*): '$r'"
echo "CORS default: any origin, Access-Control-Allow-Origin: *"
modes=$("$DOCKER" exec "$NAME-default" sh -c \
    'stat -c "%a %n" /srv/geoserver/data/global.xml /srv/geoserver/data/cluster/cluster.properties')
echo "$modes"
echo "$modes" | awk '{ if (substr($1, 2, 1) !~ /[67]/) exit 1 }' || fail "data dir files not writable by the group"

echo "## read-only, no volume on conf/Catalina: start aborted"
# shellcheck disable=SC2086
"$DOCKER" run -d --name "$NAME-novol" --user 1000680000:0 --read-only $TMPFS \
    --tmpfs /srv/geoserver/data:mode=0770,gid=0 "$IMAGE" > /dev/null
"$DOCKER" wait "$NAME-novol" > /dev/null
"$DOCKER" logs "$NAME-novol" 2>&1 | grep -q "conf/Catalina is not writable" ||
    fail "no message about conf/Catalina"
echo "aborted with the message"

echo "## CORS: empty value without filter, invalid value aborts the start"
n=$("$DOCKER" run --rm -e GEOSERVER_CORS_ALLOWED_ORIGINS= "$IMAGE" \
    grep -c "CORS filter added by docker-entrypoint.sh" /usr/local/tomcat/conf/Catalina/geoserver/web.xml || :)
[ "$(echo "$n" | tail -1)" = 0 ] || fail "empty GEOSERVER_CORS_ALLOWED_ORIGINS should add no filter: $n"
if out=$("$DOCKER" run --rm -e GEOSERVER_CORS_ALLOWED_ORIGINS=https://example.org/ "$IMAGE" true 2>&1); then
    fail "GEOSERVER_CORS_ALLOWED_ORIGINS with a path should abort the start"
fi
echo "$out" | grep -q "GEOSERVER_CORS_ALLOWED_ORIGINS=.* is invalid" || fail "no message about the invalid origin: $out"
echo "empty: no filter; https://example.org/: aborted with the message"

echo OK
