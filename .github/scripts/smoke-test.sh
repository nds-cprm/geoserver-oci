#!/bin/sh
# Smoke test of the image (CI and locally: DOCKER=podman .github/scripts/smoke-test.sh <image>).
# 1. The image user is 1000:0.
# 2. Starts the container as it runs in production (arbitrary UID with group 0, read-only root
#    filesystem with a volume on each path the image writes), with another context path and a CORS
#    origin; waits for the web interface, requests the WMS capabilities, checks that the WFS offers
#    the excel2007 output format and checks the CORS header.
#    The JMS cluster configuration comes from a mounted cluster.properties (read-only, as a
#    ConfigMap); an old CLUSTER_CONFIG_* variable is ignored with a warning.
# 3. Restarts it (the volumes are kept): the context and web.xml are generated again, without error.
# 4. Starts it with the image user and no volumes: data dir files are created writable by the group.
# 5. Read-only root filesystem without a volume on conf/Catalina: the start is aborted with a message.
# 6. CORS: a preflight with Content-Type passes, an origin out of the list is refused, the default
#    is "*", an empty value adds no filter and an invalid value aborts the start.
# 7. CSRF and session: the session cookie is SameSite=Lax; an empty data dir gets the default data
#    access rules (security/layers.properties); the whitelist is normalized and gets the host of
#    PROXY_BASE_URL; GEOSERVER_CSRF_DISABLED ignores case; invalid values abort the start; a data dir
#    without layers.properties gives a warning.
# 8. Context path: "/" serves on the root context (ROOT.xml); a value Tomcat would serve on another
#    path ("/ROOT", "#") or with an invalid segment aborts the start.
# 9. GEOWEBCACHE_CACHE_DIR: a missing directory is created (tiles land there, writable by the group);
#    a relative path, a path with a space or a directory without write permission aborts the start.
# 10. JVM options: with a memory limit the heap is 75% of it (the root context run starts the server
#    so, with 1 CPU and G1 set explicitly), without a limit up to 4 GiB; options of the user are added after the image defaults (which
#    are kept), a maximum heap of the user replaces the default, another collector drops G1 tuning.
# 11. GEOSERVER_CONSOLE_DISABLED ignores case (TRUE disables the console: /web answers 404, REST
#    still answers); another value aborts the start.
# 12. GEOSERVER_APPSCHEMA_PROPERTIES_FILE: a readable file goes to the JVM (-Dapp-schema.properties);
#    a missing file, a directory or a relative path aborts the start.
set -eu

IMAGE=${1:?usage: $0 <image>}
DOCKER=${DOCKER:-docker}
NAME=geoserver-smoke-$$
TIMEOUT=${TIMEOUT:-300}

CLUSTER_SRC=$(mktemp -d)

cleanup() {
    "$DOCKER" rm -f "$NAME" "$NAME-default" "$NAME-novol" "$NAME-root" "$NAME-noconsole" > /dev/null 2>&1 || :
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
    for c in "$NAME" "$NAME-default" "$NAME-novol" "$NAME-root" "$NAME-noconsole"; do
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
    --tmpfs /srv/geoserver/cache:mode=0770,gid=0 \
    -e GEOWEBCACHE_CACHE_DIR=/srv/geoserver/cache/gwc \
    -e GEOSERVER_CONTEXT_PATH=/geoserver-admin \
    -e GEOSERVER_CORS_ALLOWED_ORIGINS=https://example.org \
    -e GEOSERVER_CSRF_WHITELIST=' example.org, www.example.org ' \
    -e PROXY_BASE_URL=https://gs.example.org/geoserver-admin \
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
# Excel output format of the WFS: the excel profile up to 2.26, GEOSERVER_PLUGIN_MODULES from 2.27 on
"$DOCKER" exec "$NAME" curl -s "$URL/ows?service=WFS&version=1.1.0&request=GetCapabilities" |
    grep -q '>excel2007<' || fail "WFS GetCapabilities without the excel2007 output format"
echo "WFS output format excel2007: registered"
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

echo "## CSRF and session"
cookie=$("$DOCKER" exec "$NAME" curl -s -o /dev/null -D - "$URL/web/" | tr -d '\r' | grep -i '^set-cookie: JSESSIONID=' || :)
echo "$cookie" | grep -qi '; SameSite=Lax' || fail "session cookie without SameSite=Lax: '$cookie'"
echo "$cookie"
"$DOCKER" exec "$NAME" grep -qx '\*\.\*\.w=GROUP_ADMIN,ADMIN' /srv/geoserver/data/security/layers.properties ||
    fail "security/layers.properties not created in the empty data dir"
echo "security/layers.properties created"
"$DOCKER" logs "$NAME" 2>&1 | grep -qx "CSRF: whitelist example.org,www.example.org,gs.example.org" ||
    fail "CSRF whitelist (normalized, with the host of PROXY_BASE_URL)"
"$DOCKER" exec "$NAME" sh -c 'tr "\0" "\n" < /proc/1/cmdline' |
    grep -qx -- '-DGEOSERVER_CSRF_WHITELIST=example.org,www.example.org,gs.example.org' ||
    fail "GEOSERVER_CSRF_WHITELIST not passed to the JVM"
echo "CSRF: whitelist example.org,www.example.org,gs.example.org"

echo "## GeoWebCache cache directory created"
modes=$("$DOCKER" exec "$NAME" stat -c '%a %n' /srv/geoserver/cache/gwc/geowebcache.xml) ||
    fail "geowebcache.xml not created in GEOWEBCACHE_CACHE_DIR"
echo "$modes"
echo "$modes" | awk '{ if (substr($1, 2, 1) !~ /[67]/) exit 1 }' || fail "GeoWebCache files not writable by the group"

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
    'stat -c "%a %n" /srv/geoserver/data/global.xml /srv/geoserver/data/cluster/cluster.properties \
        /srv/geoserver/data/security/layers.properties')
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

echo "## CSRF: case of GEOSERVER_CSRF_DISABLED, invalid values abort the start"
out=$("$DOCKER" run --rm -e GEOSERVER_CSRF_DISABLED=TRUE "$IMAGE" true 2>&1) ||
    fail "GEOSERVER_CSRF_DISABLED=TRUE should be accepted: $out"
echo "$out" | grep -q "CSRF protection of the web console is disabled" || fail "no warning with CSRF disabled: $out"
for v in GEOSERVER_CSRF_DISABLED=yes GEOSERVER_CSRF_WHITELIST=https://example.org GEOSERVER_CSRF_WHITELIST=example.org:8443; do
    if out=$("$DOCKER" run --rm -e "$v" "$IMAGE" true 2>&1); then
        fail "$v should abort the start"
    fi
    echo "$out" | grep -q "${v%%=*}=.* is invalid" || fail "no message about $v: $out"
done
echo "TRUE accepted with a warning; yes, a scheme and a port: aborted with the message"

echo "## data dir without security/layers.properties: warning"
out=$("$DOCKER" run --rm --entrypoint sh "$IMAGE" -c \
    'echo "<global/>" > "$GEOSERVER_DATA_DIR/global.xml" && exec /docker-entrypoint.sh true' 2>&1) || :
echo "$out" | grep -q "WARNING: .*security/layers.properties does not exist" || fail "no warning about layers.properties: $out"
echo "warning about layers.properties"

echo "## context path: root, invalid values abort the start"
"$DOCKER" run -d --name "$NAME-root" --memory 2g --cpus 1 -e GEOSERVER_CONTEXT_PATH=/ "$IMAGE" > /dev/null
wait_http "$NAME-root" http://127.0.0.1:8080/web/
"$DOCKER" exec "$NAME-root" sh -c 'tr "\0" "\n" < /proc/1/cmdline' | grep -qx -- -XX:MaxRAMPercentage=75 ||
    fail "server started without -XX:MaxRAMPercentage=75 under a memory limit"
"$DOCKER" exec "$NAME-root" sh -c 'tr "\0" "\n" < /proc/1/cmdline' | grep -qx -- -XX:+UseG1GC ||
    fail "server started without -XX:+UseG1GC with 1 CPU"
"$DOCKER" logs "$NAME-root" 2>&1 | grep -q "JVM heap: 75% of the container memory limit (2048 MiB)" ||
    fail "no log line about the heap under a memory limit"
n=$("$DOCKER" exec "$NAME-root" ls -A /usr/local/tomcat/conf/Catalina/localhost | tr '\n' ' ')
[ "$n" = "ROOT.xml " ] || fail "root context file: $n"
"$DOCKER" rm -f "$NAME-root" > /dev/null
echo "/: served on the root context (ROOT.xml); heap 75% of the 2 GiB limit, G1 with 1 CPU"
for v in /ROOT '/geo#x' /a//b /a/../b '/geo server'; do
    if out=$("$DOCKER" run --rm -e "GEOSERVER_CONTEXT_PATH=$v" "$IMAGE" true 2>&1); then
        fail "GEOSERVER_CONTEXT_PATH=$v should abort the start"
    fi
    echo "$out" | grep -q "GEOSERVER_CONTEXT_PATH=.* is invalid" || fail "no message about GEOSERVER_CONTEXT_PATH=$v: $out"
done
echo "/ROOT, #, //, .. and a space: aborted with the message"

echo "## GEOWEBCACHE_CACHE_DIR: invalid values abort the start"
for v in gwc '/srv/geoserver/my cache' /usr/local/tomcat/gwc; do
    if out=$("$DOCKER" run --rm -e "GEOWEBCACHE_CACHE_DIR=$v" "$IMAGE" true 2>&1); then
        fail "GEOWEBCACHE_CACHE_DIR=$v should abort the start"
    fi
    echo "$out" | grep -q "GEOWEBCACHE_CACHE_DIR.*\(is invalid\|is not writable\)" ||
        fail "no message about GEOWEBCACHE_CACHE_DIR=$v: $out"
done
echo "relative, with a space and not writable: aborted with the message"

echo "## JVM options: defaults kept, options of the user added after them"
# CATALINA_OPTS as the entrypoint hands it to catalina.sh (the command runs after the entrypoint)
opts() {
    "$DOCKER" run --rm "$@" "$IMAGE" sh -c 'printf "%s\n" $CATALINA_OPTS; echo "JAVA_OPTS=[$JAVA_OPTS]"'
}
o=$(opts)
echo "$o" | grep -qx -- -Xmx4g || fail "no -Xmx4g without a memory limit: $o"
echo "$o" | grep -qx -- -XX:+UseG1GC || fail "-XX:+UseG1GC missing (Java picks Serial with 1 CPU): $o"
echo "$o" | grep -qx -- -XX:+UseStringDeduplication || fail "G1 tuning missing: $o"
echo "$o" | grep -qx -- -XX:+ExitOnOutOfMemoryError || fail "-XX:+ExitOnOutOfMemoryError missing: $o"
echo "$o" | grep -qx 'JAVA_OPTS=\[\]' || fail "JAVA_OPTS should be emptied (moved into CATALINA_OPTS): $o"
o=$(opts -e JAVA_OPTS=-Xmx1g -e GEOSERVER_OPTS=-Dsmoke.test=1 -e CATALINA_OPTS=-XX:+UseParallelGC)
echo "$o" | grep -qx -- -Dorg.geotools.referencing.forceXY=true || fail "GEOSERVER_OPTS dropped the defaults: $o"
echo "$o" | grep -qx -- -Dsmoke.test=1 || fail "GEOSERVER_OPTS not added: $o"
echo "$o" | grep -qx -- -Xmx1g || fail "JAVA_OPTS not added: $o"
echo "$o" | grep -q -- '-Xmx4g\|MaxRAMPercentage' && fail "default maximum heap kept with -Xmx of the user: $o"
echo "$o" | grep -q -- 'UseG1GC\|UseStringDeduplication\|InitiatingHeapOccupancyPercent' && fail "G1 kept with ParallelGC: $o"
[ "$(echo "$o" | grep -n -- -Xmx1g | cut -d: -f1)" -gt "$(echo "$o" | grep -n -- -XX:SoftRefLRUPolicyMSPerMB | cut -d: -f1)" ] ||
    fail "options of the user should come after the image defaults: $o"
echo "no limit: -Xmx4g; JAVA_OPTS, CATALINA_OPTS and GEOSERVER_OPTS added after the defaults; ParallelGC drops G1 tuning"

echo "## GEOSERVER_CONSOLE_DISABLED: case ignored, invalid value aborts the start"
"$DOCKER" run -d --name "$NAME-noconsole" -e GEOSERVER_CONSOLE_DISABLED=TRUE -e JAVA_OPTS="-Xms256m -Xmx1g" "$IMAGE" > /dev/null
wait_http "$NAME-noconsole" "http://127.0.0.1:8080/geoserver/ows?service=WMS&version=1.3.0&request=GetCapabilities"
code=$("$DOCKER" exec "$NAME-noconsole" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/geoserver/web/)
[ "$code" = 404 ] || fail "console should be disabled with TRUE: /web/ $code"
code=$("$DOCKER" exec "$NAME-noconsole" curl -s -o /dev/null -w '%{http_code}' -u admin:geoserver \
    http://127.0.0.1:8080/geoserver/rest/about/version.json)
[ "$code" = 200 ] || fail "REST with the console disabled: $code"
"$DOCKER" rm -f "$NAME-noconsole" > /dev/null
if out=$("$DOCKER" run --rm -e GEOSERVER_CONSOLE_DISABLED=yes "$IMAGE" true 2>&1); then
    fail "GEOSERVER_CONSOLE_DISABLED=yes should abort the start"
fi
echo "$out" | grep -q "GEOSERVER_CONSOLE_DISABLED=.* is invalid" || fail "no message about GEOSERVER_CONSOLE_DISABLED=yes: $out"
echo "TRUE: /web/ 404, REST 200; yes: aborted with the message"

echo "## GEOSERVER_APPSCHEMA_PROPERTIES_FILE"
APPSCHEMA_SRC=$CLUSTER_SRC/appschema
mkdir "$APPSCHEMA_SRC"
echo "db.password=smoke" > "$APPSCHEMA_SRC/app-schema.properties"
chmod 755 "$APPSCHEMA_SRC"
chmod 644 "$APPSCHEMA_SRC/app-schema.properties"
o=$("$DOCKER" run --rm -v "$APPSCHEMA_SRC:/etc/geoserver/app-schema:ro" \
    -e GEOSERVER_APPSCHEMA_PROPERTIES_FILE=/etc/geoserver/app-schema/app-schema.properties \
    "$IMAGE" sh -c 'printf "%s\n" $CATALINA_OPTS')
echo "$o" | grep -qx -- -Dapp-schema.properties=/etc/geoserver/app-schema/app-schema.properties ||
    fail "-Dapp-schema.properties missing: $o"
for v in /etc/geoserver/app-schema/missing.properties /etc/geoserver app-schema.properties; do
    if out=$("$DOCKER" run --rm -e "GEOSERVER_APPSCHEMA_PROPERTIES_FILE=$v" "$IMAGE" true 2>&1); then
        fail "GEOSERVER_APPSCHEMA_PROPERTIES_FILE=$v should abort the start"
    fi
    echo "$out" | grep -q "GEOSERVER_APPSCHEMA_PROPERTIES_FILE.*\(is invalid\|is not a file readable\)" ||
        fail "no message about GEOSERVER_APPSCHEMA_PROPERTIES_FILE=$v: $out"
done
echo "file: -Dapp-schema.properties; missing, directory and relative: aborted with the message"

echo OK
