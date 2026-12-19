#!/bin/bash
set -ef -o pipefail

# Files created by GeoServer (data dir, GeoWebCache) stay writable by the group (0 in OpenShift and
# in the image user), so another UID of the same group (another pod, a new UID) keeps using them.
# catalina.sh applies UMASK again (its default, 0027, would take the group write permission away)
export UMASK=${UMASK:-0007}
umask "$UMASK"

# Context path (GEOSERVER_CONTEXT_PATH), checked before anything is written. Empty or "/" is the root
# context; trailing slashes are dropped and a missing leading slash is added. Each segment has only
# letters, digits and . _ ~ - ("." and ".." are refused). Tomcat names the context file after the
# path ("/a/b" -> a#b.xml, root -> ROOT.xml), so "#" would turn into "/", "##" into a version and
# "/ROOT" into the root context: refused, instead of serving on a path other than the one asked for
_CONTEXT_PATH=$GEOSERVER_CONTEXT_PATH
while [[ "$_CONTEXT_PATH" == */ ]]; do _CONTEXT_PATH=${_CONTEXT_PATH%/}; done
if [[ -n "$_CONTEXT_PATH" && "$_CONTEXT_PATH" != /* ]]; then _CONTEXT_PATH=/$_CONTEXT_PATH; fi
if [[ -n "$_CONTEXT_PATH" ]] && { [[ ! "$_CONTEXT_PATH" =~ ^(/[A-Za-z0-9._~-]+)+$ ]] ||
    [[ "$_CONTEXT_PATH" =~ /\.\.?(/|$) ]] || [[ "$_CONTEXT_PATH" == /ROOT ]]; }
then
    echo "GEOSERVER_CONTEXT_PATH='$GEOSERVER_CONTEXT_PATH' is invalid: use / (root) or /segment[/segment...]," \
        "each segment with letters, digits and . _ ~ - only (not . or .., and not /ROOT)" >&2
    exit 1
fi
echo "Context path: ${_CONTEXT_PATH:-/}"

# HOME (image default /tmp) is the home of any UID. The JVM ignores it and reads the passwd entry:
# it gets user.home through -Duser.home (below, with CATALINA_OPTS)
if [[ -z "$HOME" || "$HOME" == "/" ]]; then
    export HOME=/tmp
fi

# User: the image creates no user, so UID 1000 and an arbitrary UID (OpenShift) have no passwd
# entry (whoami fails, and the JVM gets user.name "?"). Register it through nss_wrapper, with HOME
# as its home
if ! whoami > /dev/null 2>&1; then
    if NSS_WRAPPER_DIR=$(mktemp -d 2> /dev/null); then
        export NSS_WRAPPER_PASSWD="${NSS_WRAPPER_DIR}/passwd"
        export NSS_WRAPPER_GROUP="${NSS_WRAPPER_DIR}/group"
        cp /etc/passwd "${NSS_WRAPPER_PASSWD}"
        cp /etc/group "${NSS_WRAPPER_GROUP}"
        echo "geoserver:x:$(id -u):$(id -g):GeoServer:${HOME}:/usr/sbin/nologin" >> "${NSS_WRAPPER_PASSWD}"
        if ! getent group "$(id -g)" > /dev/null; then
            echo "geoserver:x:$(id -g):" >> "${NSS_WRAPPER_GROUP}"
        fi
        export LD_PRELOAD=libnss_wrapper.so
    else
        echo "WARNING: /tmp is not writable by user $(id -u): starting without nss_wrapper (Java user.name will be '?')" >&2
    fi
fi

# JVM options. The image defaults always apply; JAVA_OPTS, CATALINA_OPTS and GEOSERVER_OPTS from the
# environment are added after them, so a repeated option of the user wins (the JVM takes the last
# one). catalina.sh puts JAVA_OPTS before CATALINA_OPTS, so everything goes into CATALINA_OPTS, in
# this order: image defaults, JAVA_OPTS, CATALINA_OPTS, GEOSERVER_OPTS, the properties set below
# from other variables, -Duser.home
_USER_JVM_OPTS="$JAVA_OPTS $CATALINA_OPTS"
_USER_ALL_OPTS="$_USER_JVM_OPTS $GEOSERVER_OPTS"

JVM_DEFAULT_OPTS="-Djava.awt.headless=true \
    -XX:+ExitOnOutOfMemoryError \
    -XX:PerfDataSamplingInterval=500 \
    -XX:SoftRefLRUPolicyMSPerMB=36000"

# G1, set explicitly: it is the default of Java 11 and 17 only with 2 or more CPUs and about 1.8 GB
# of memory or more; below that (a pod with limits.cpu 1, for example) the JVM picks the Serial
# collector. Left out, with its tuning, when the user chooses another collector (two collectors make
# the JVM refuse to start)
if [[ "$_USER_ALL_OPTS" =~ -XX:\+Use(Serial|Parallel|ParallelOld|ConcMarkSweep|Z|Shenandoah|Epsilon)GC ]]
then
    echo "JVM: collector chosen in the options (${BASH_REMATCH[0]}), G1 tuning left out"
else
    JVM_DEFAULT_OPTS="$JVM_DEFAULT_OPTS -XX:+UseG1GC -XX:+UseStringDeduplication -XX:InitiatingHeapOccupancyPercent=70"
fi

# Heap: with a memory limit on the container (cgroup v2 or v1), 75% of it (the JVM reads the limit);
# without a limit, up to 4 GiB (a percentage would be of the whole node). A maximum heap set by the
# user (-Xmx, -XX:MaxHeapSize, -XX:MaxRAM, -XX:MaxRAMPercentage) replaces both
_MEMORY_LIMIT=""
if [[ -r /sys/fs/cgroup/memory.max ]]
then
    _MEMORY_LIMIT=$(cat /sys/fs/cgroup/memory.max)
elif [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]
then
    _MEMORY_LIMIT=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
fi
# cgroup v1 reports "no limit" as a huge number (more than 1 PiB)
if [[ ! "$_MEMORY_LIMIT" =~ ^[0-9]+$ ]] || (( _MEMORY_LIMIT >= 1125899906842624 ))
then
    _MEMORY_LIMIT=""
fi
if [[ "$_USER_ALL_OPTS" =~ (-Xmx|-XX:MaxHeapSize=|-XX:MaxRAM=|-XX:MaxRAMPercentage=) ]]
then
    echo "JVM heap: maximum set in the options"
elif [[ -n "$_MEMORY_LIMIT" ]]
then
    JVM_DEFAULT_OPTS="$JVM_DEFAULT_OPTS -XX:MaxRAMPercentage=75"
    echo "JVM heap: 75% of the container memory limit ($(( _MEMORY_LIMIT / 1048576 )) MiB)"
else
    JVM_DEFAULT_OPTS="$JVM_DEFAULT_OPTS -Xmx4g"
    echo "JVM heap: up to 4 GiB (no memory limit on the container)"
fi

# GeoServer properties: image defaults, then the ones of the user (GEOSERVER_OPTS)
GEOSERVER_OPTS="-Dorg.geotools.referencing.forceXY=true \
    -Dorg.geotools.shapefile.datetime=true \
    -Dgeoserver.login.autocomplete=off \
    -Doracle.jdbc.timezoneAsRegion=false \
    $GEOSERVER_OPTS"
unset _USER_ALL_OPTS _MEMORY_LIMIT

# Geoserver Data dir
GEOSERVER_OPTS="$GEOSERVER_OPTS -DGEOSERVER_DATA_DIR=${GEOSERVER_DATA_DIR}"

# Copy Geoserver Data dir if not exists

if [[ $(ls -A "$GEOSERVER_DATA_DIR" | wc -l) -eq 0 ]]
then
    echo "GEOSERVER_DATA_DIR is empty. Now copying default config..."
    find ./webapps.dist/geoserver/data -maxdepth 1 -type f -name "*.xml" | xargs cp -vt $GEOSERVER_DATA_DIR
    # Data access rules of GeoServer's default data dir: anyone reads, only administrators write. Without
    # this file GeoServer applies no rule, and an anonymous WFS-T request can insert, change or delete features
    mkdir -p "$GEOSERVER_DATA_DIR/security"
    cp -v webapps.dist/geoserver/WEB-INF/templates/security/layers.properties "$GEOSERVER_DATA_DIR/security/"
elif [[ ! -e "$GEOSERVER_DATA_DIR/security/layers.properties" ]]
then
    echo "WARNING: $GEOSERVER_DATA_DIR/security/layers.properties does not exist: GeoServer applies no data access rule, and anonymous users may write through WFS-T. Create the rules in Security > Data, or see the README" >&2
fi

# Tomcat context and web.xml, generated at every start from the pristine files of the image
# (nothing in the image is written: it also runs with a read-only root filesystem). The context
# uses the generated web.xml (with the CORS filter) through altDDName
CATALINA_RUNTIME_DIR=$CATALINA_HOME/conf/Catalina
if ! mkdir -p "$CATALINA_RUNTIME_DIR/localhost" "$CATALINA_RUNTIME_DIR/geoserver" 2> /dev/null || \
   [[ ! -w "$CATALINA_RUNTIME_DIR/localhost" || ! -w "$CATALINA_RUNTIME_DIR/geoserver" ]]
then
    echo "$CATALINA_RUNTIME_DIR is not writable by user $(id -u): mount a volume there" \
        "(emptyDir, tmpfs) when the root filesystem is read-only" >&2
    exit 1
fi

# CORS
# Geoserver >= 2.27: https://discourse.osgeo.org/t/org-geoserver-filters-xframeoptionsfilter-lost/146457
# GEOSERVER_CORS_ALLOWED_ORIGINS: "*" or a comma separated list of origins (scheme://host[:port]).
# Empty: no CORS filter at all (the browser keeps cross-origin reads out). An empty list in the
# Tomcat filter would instead refuse with 403 every request with a foreign Origin, the console
# behind a TLS proxy included
GEOSERVER_WEB_XML=$CATALINA_RUNTIME_DIR/geoserver/web.xml
CORS_ALLOWED_ORIGINS=$(printf '%s' "$GEOSERVER_CORS_ALLOWED_ORIGINS" | tr -d '[:space:]')
CORS_ORIGIN_RE='https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?'
if [[ -z "$CORS_ALLOWED_ORIGINS" ]]
then
    cp webapps.dist/geoserver/WEB-INF/web.xml "$GEOSERVER_WEB_XML"
    echo "CORS: disabled (GEOSERVER_CORS_ALLOWED_ORIGINS is empty)"
elif [[ "$CORS_ALLOWED_ORIGINS" == "*" || "$CORS_ALLOWED_ORIGINS" =~ ^$CORS_ORIGIN_RE(,$CORS_ORIGIN_RE)*$ ]]
then
    # the value was validated: no character special to XML or to the awk replacement
    awk -v origins="$CORS_ALLOWED_ORIGINS" -v tpl=webapps.dist/geoserver/WEB-INF/templates/cors/cross-origin.xml '
        index($0, "</web-app>") { while ((getline line < tpl) > 0) { gsub(/@CORS_ALLOWED_ORIGINS@/, origins, line); print line } }
        { print }' webapps.dist/geoserver/WEB-INF/web.xml > "$GEOSERVER_WEB_XML"
    echo "CORS: allowed origins $CORS_ALLOWED_ORIGINS"
else
    echo "GEOSERVER_CORS_ALLOWED_ORIGINS='$GEOSERVER_CORS_ALLOWED_ORIGINS' is invalid: use \"*\" or origins" \
        "separated by commas, each one scheme://host[:port] (no path, no trailing slash)" >&2
    exit 1
fi
unset CORS_ALLOWED_ORIGINS CORS_ORIGIN_RE

# JMS Cluster
# cluster.properties comes from files: CLUSTER_CONFIG_SOURCE_DIR (a ConfigMap or Secret mount) is
# copied at every start to CLUSTER_CONFIG_DIR, which must be writable (GeoServer rewrites the file).
# Without a mounted cluster.properties, an existing one in CLUSTER_CONFIG_DIR is kept (data dir,
# changes from the UI); without both, the default of the image is used (cluster disabled)
CLUSTER_CONFIG_SOURCE_DIR=${CLUSTER_CONFIG_SOURCE_DIR:-/etc/geoserver/cluster}
export CLUSTER_CONFIG_DIR=${CLUSTER_CONFIG_DIR:-$GEOSERVER_DATA_DIR/cluster}
CLUSTER_CONFIG_PROPERTIES="$CLUSTER_CONFIG_DIR/cluster.properties"

for _var in $(compgen -v CLUSTER_CONFIG_); do
    case "$_var" in
        CLUSTER_CONFIG_DIR|CLUSTER_CONFIG_SOURCE_DIR|CLUSTER_CONFIG_PROPERTIES) ;;
        *) echo "WARNING: $_var is ignored: the JMS cluster is configured by a cluster.properties" \
               "mounted in $CLUSTER_CONFIG_SOURCE_DIR" >&2 ;;
    esac
done
unset _var

if ! mkdir -p "$CLUSTER_CONFIG_DIR" 2> /dev/null || [[ ! -w "$CLUSTER_CONFIG_DIR" ]]
then
    echo "$CLUSTER_CONFIG_DIR is not writable by user $(id -u): mount a volume there" \
        "(emptyDir, tmpfs) or set CLUSTER_CONFIG_DIR" >&2
    exit 1
fi

if [[ -f "$CLUSTER_CONFIG_SOURCE_DIR/cluster.properties" ]]
then
    # every file of the mount (cluster.properties, broker.xml...), following the symlinks of ConfigMap
    # and Secret mounts; hidden entries (..data) are skipped. Replaced, not overwritten: the file in
    # CLUSTER_CONFIG_DIR may belong to another UID of the group
    while IFS= read -r -d '' _src
    do
        _dst="$CLUSTER_CONFIG_DIR/$(basename "$_src")"
        rm -f "$_dst"
        cp -L "$_src" "$_dst"
        chmod 660 "$_dst"
    done < <(find -L "$CLUSTER_CONFIG_SOURCE_DIR" -mindepth 1 -maxdepth 1 -type f ! -name '.*' -print0)
    unset _src _dst
    echo "JMS cluster: configuration copied from $CLUSTER_CONFIG_SOURCE_DIR to $CLUSTER_CONFIG_DIR"
    # instanceName names the queue of the node in the broker (Consumer.<instanceName>.VirtualTopic...).
    # Without it, the extension draws a new UUID at every start and the queue of the previous start
    # stays in the broker without consumer, piling up messages. The mounted file is shared by all
    # replicas, so the stable name comes from the host name (pod name in a StatefulSet)
    if [[ -f "$CLUSTER_CONFIG_PROPERTIES" ]] && ! grep -qE '^[[:space:]]*instanceName[[:space:]]*[=:]' "$CLUSTER_CONFIG_PROPERTIES"
    then
        [[ -n "$(tail -c1 "$CLUSTER_CONFIG_PROPERTIES")" ]] && echo >> "$CLUSTER_CONFIG_PROPERTIES"
        echo "instanceName=${HOSTNAME:-$(cat /proc/sys/kernel/hostname)}" >> "$CLUSTER_CONFIG_PROPERTIES"
        echo "JMS cluster: instanceName set to the host name ${HOSTNAME:-$(cat /proc/sys/kernel/hostname)}"
    fi
elif [[ ! -f "$CLUSTER_CONFIG_PROPERTIES" ]]
then
    cp webapps.dist/geoserver/WEB-INF/templates/cluster/cluster.properties "$CLUSTER_CONFIG_PROPERTIES"
    chmod 660 "$CLUSTER_CONFIG_PROPERTIES"
fi

# Web console (/web). Disabled, it answers 404; REST (/rest, /gwc/rest) and the login endpoint keep
# working with credentials: to close REST, use a rule in security/rest.properties (see the README)
GEOSERVER_CONSOLE_DISABLED=$(printf '%s' "${GEOSERVER_CONSOLE_DISABLED:-false}" | tr '[:upper:]' '[:lower:]')
if [[ "$GEOSERVER_CONSOLE_DISABLED" != "true" && "$GEOSERVER_CONSOLE_DISABLED" != "false" ]]
then
    echo "GEOSERVER_CONSOLE_DISABLED='$GEOSERVER_CONSOLE_DISABLED' is invalid: use true or false" >&2
    exit 1
fi
GEOSERVER_OPTS="$GEOSERVER_OPTS -DGEOSERVER_CONSOLE_DISABLED=$GEOSERVER_CONSOLE_DISABLED"
if [[ "$GEOSERVER_CONSOLE_DISABLED" == "true" ]]
then
    echo "Web console disabled (REST stays available to administrators)"
fi

# CSRF protection of the web console (Wicket forms). GeoServer compares only the host of the Origin/Referer
# with the host of the request or with the whitelist (scheme and port ignored, subdomains accepted)
GEOSERVER_CSRF_DISABLED=$(printf '%s' "${GEOSERVER_CSRF_DISABLED:-false}" | tr '[:upper:]' '[:lower:]')
if [[ "$GEOSERVER_CSRF_DISABLED" != "true" && "$GEOSERVER_CSRF_DISABLED" != "false" ]]
then
    echo "GEOSERVER_CSRF_DISABLED='$GEOSERVER_CSRF_DISABLED' is invalid: use true or false" >&2
    exit 1
fi
GEOSERVER_OPTS="$GEOSERVER_OPTS -DGEOSERVER_CSRF_DISABLED=$GEOSERVER_CSRF_DISABLED"

if [[ "$GEOSERVER_CSRF_DISABLED" == "false" ]]
then
    CSRF_HOST_RE='[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?'
    CSRF_WHITELIST=$(printf '%s' "$GEOSERVER_CSRF_WHITELIST" | tr -d '[:space:]')
    if [[ -n "$CSRF_WHITELIST" && ! "$CSRF_WHITELIST" =~ ^$CSRF_HOST_RE(,$CSRF_HOST_RE)*$ ]]
    then
        echo "GEOSERVER_CSRF_WHITELIST='$GEOSERVER_CSRF_WHITELIST' is invalid: use host names separated by commas (no scheme, port or path), e.g. example.org,www.example.org" >&2
        exit 1
    fi
    # Behind a proxy with TLS the Origin (https://host) does not match the request Tomcat sees, so the
    # public host of PROXY_BASE_URL is accepted too (a template with ${...} has no fixed host and is skipped)
    if [[ "$PROXY_BASE_URL" =~ ^https?://($CSRF_HOST_RE)(:[0-9]+)?(/|$) ]]
    then
        CSRF_PROXY_HOST=${BASH_REMATCH[1]}
        if [[ ",$CSRF_WHITELIST," != *",$CSRF_PROXY_HOST,"* ]]
        then
            CSRF_WHITELIST=${CSRF_WHITELIST:+$CSRF_WHITELIST,}$CSRF_PROXY_HOST
        fi
    fi
    if [[ -n "$CSRF_WHITELIST" ]]
    then
        GEOSERVER_OPTS="$GEOSERVER_OPTS -DGEOSERVER_CSRF_WHITELIST=$CSRF_WHITELIST"
        echo "CSRF: whitelist $CSRF_WHITELIST"
    fi
    unset CSRF_HOST_RE CSRF_WHITELIST CSRF_PROXY_HOST
else
    echo "WARNING: CSRF protection of the web console is disabled (GEOSERVER_CSRF_DISABLED=true)" >&2
fi

# Marlin Rendering Engine
GEOSERVER_DISABLE_MARLIN=${GEOSERVER_DISABLE_MARLIN:-false}

if [[ "$GEOSERVER_DISABLE_MARLIN" == "false" ]]
then
    GEOSERVER_OPTS="$GEOSERVER_OPTS \
        -Xbootclasspath/a:$(find $CATALINA_HOME/webapps.dist/geoserver -name marlin*.jar -print -quit)\
        -Dsun.java2d.renderer=org.marlin.pisces.MarlinRenderingEngine"
fi

# GeoWebCache cache directory (tiles, geowebcache.xml with gridsets and blob stores, tmp). Unset: the
# data dir (gwc/). Created when missing; the path goes into CATALINA_OPTS, which catalina.sh splits
# on spaces, so it must be absolute and have no whitespace. GeoWebCache also reads the variable itself
if [[ -n "$GEOWEBCACHE_CACHE_DIR" ]]
then
    if [[ "$GEOWEBCACHE_CACHE_DIR" != /* || "$GEOWEBCACHE_CACHE_DIR" =~ [[:space:]] ]]
    then
        echo "GEOWEBCACHE_CACHE_DIR='$GEOWEBCACHE_CACHE_DIR' is invalid: use an absolute path without spaces" >&2
        exit 1
    fi
    if ! mkdir -p "$GEOWEBCACHE_CACHE_DIR" 2> /dev/null || [[ ! -w "$GEOWEBCACHE_CACHE_DIR" ]]
    then
        echo "GEOWEBCACHE_CACHE_DIR $GEOWEBCACHE_CACHE_DIR is not writable by user $(id -u) (group $(id -g)):" \
            "mount a volume there, writable by the group" >&2
        exit 1
    fi
    GEOSERVER_OPTS="$GEOSERVER_OPTS -DGEOWEBCACHE_CACHE_DIR=$GEOWEBCACHE_CACHE_DIR"
    echo "GeoWebCache cache: $GEOWEBCACHE_CACHE_DIR"
fi

# App-Schema: properties file for the ${...} interpolation of the mapping files (passwords of the
# source databases, for example). Read by the extension through -Dapp-schema.properties; environment
# variables are not interpolated. A path that cannot be read aborts the start (the mapping would
# fail later, far from the cause)
if [[ -n "$GEOSERVER_APPSCHEMA_PROPERTIES_FILE" ]]
then
    if [[ "$GEOSERVER_APPSCHEMA_PROPERTIES_FILE" != /* || "$GEOSERVER_APPSCHEMA_PROPERTIES_FILE" =~ [[:space:]] ]]
    then
        echo "GEOSERVER_APPSCHEMA_PROPERTIES_FILE='$GEOSERVER_APPSCHEMA_PROPERTIES_FILE' is invalid: use an absolute path without spaces" >&2
        exit 1
    fi
    if [[ ! -f "$GEOSERVER_APPSCHEMA_PROPERTIES_FILE" || ! -r "$GEOSERVER_APPSCHEMA_PROPERTIES_FILE" ]]
    then
        echo "GEOSERVER_APPSCHEMA_PROPERTIES_FILE $GEOSERVER_APPSCHEMA_PROPERTIES_FILE is not a file readable by user $(id -u) (group $(id -g))" >&2
        exit 1
    fi
    GEOSERVER_OPTS="$GEOSERVER_OPTS -Dapp-schema.properties=$GEOSERVER_APPSCHEMA_PROPERTIES_FILE"
    echo "App-Schema properties: $GEOSERVER_APPSCHEMA_PROPERTIES_FILE"
fi

# user.home from HOME (last, so it wins over a user.home in the options)
export CATALINA_OPTS="${JVM_DEFAULT_OPTS} ${_USER_JVM_OPTS} ${GEOSERVER_OPTS} -Duser.home=${HOME}"
export JAVA_OPTS=""
unset _USER_JVM_OPTS

# Tomcat context (path checked at the top, "/a/b" -> a#b.xml, root -> ROOT.xml), rewritten at every
# start; a context left by an earlier start with another path is removed (the volume may outlive the
# container)
_CONTEXT_NAME=${_CONTEXT_PATH#/}
_CONTEXT_NAME=${_CONTEXT_NAME:-ROOT}
_CONTEXT_FILE=$CATALINA_RUNTIME_DIR/localhost/${_CONTEXT_NAME//\//#}.xml
find "$CATALINA_RUNTIME_DIR/localhost" -maxdepth 1 -name '*.xml' -delete
echo "<Context docBase=\"$CATALINA_HOME/webapps.dist/geoserver\" altDDName=\"$GEOSERVER_WEB_XML\"><CookieProcessor sameSiteCookies=\"lax\" /></Context>" > "$_CONTEXT_FILE"

exec "$@"
