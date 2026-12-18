#!/bin/bash
set -ef -o pipefail

# Files created by GeoServer (data dir, GeoWebCache) stay writable by the group (0 in OpenShift and
# in the image user), so another UID of the same group (another pod, a new UID) keeps using them.
# catalina.sh applies UMASK again (its default, 0027, would take the group write permission away)
export UMASK=${UMASK:-0007}
umask "$UMASK"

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

if [[ -z "$JAVA_OPTS" ]]
then
    export JAVA_OPTS="-server -Djava.awt.headless=true -Xms2G -Xmx4G"
fi

if [[ -z "$CATALINA_OPTS" ]]
then 
    CATALINA_OPTS="-XX:PerfDataSamplingInterval=500 \
        -XX:SoftRefLRUPolicyMSPerMB=36000 \
        -XX:NewRatio=2 \
        -XX:+UseG1GC \
        -XX:+UseStringDeduplication \
        -XX:InitiatingHeapOccupancyPercent=70"
fi

if [[ -z "$GEOSERVER_OPTS" ]]
then
    GEOSERVER_OPTS="-XX:PerfDataSamplingInterval=500 \
        -Dorg.geotools.referencing.forceXY=true \
        -Dorg.geotools.shapefile.datetime=true \
        -Dgeoserver.login.autocomplete=off \
        -Doracle.jdbc.timezoneAsRegion=false"
fi

# Geoserver Data dir
GEOSERVER_OPTS="$GEOSERVER_OPTS -DGEOSERVER_DATA_DIR=${GEOSERVER_DATA_DIR}"

# Copy Geoserver Data dir if not exists

if [[ $(ls -A "$GEOSERVER_DATA_DIR" | wc -l) -eq 0 ]]
then
    echo "GEOSERVER_DATA_DIR is empty. Now copying default config..."
    find ./webapps.dist/geoserver/data -maxdepth 1 -type f -name "*.xml" | xargs cp -vt $GEOSERVER_DATA_DIR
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
GEOSERVER_WEB_XML=$CATALINA_RUNTIME_DIR/geoserver/web.xml
TPL=$(envsubst < webapps.dist/geoserver/WEB-INF/templates/cross-origin.xml.envsubst)
sed "/<\/web-app>/i $(echo $TPL)" webapps.dist/geoserver/WEB-INF/web.xml > "$GEOSERVER_WEB_XML"
unset TPL

# JMS Cluster
if [[ -z "$CLUSTER_CONFIG_DIR" ]]
then
    CLUSTER_CONFIG_DIR=$GEOSERVER_DATA_DIR/cluster

    if [[ ! -d "$CLUSTER_CONFIG_DIR" ]]
    then
        mkdir -p $CLUSTER_CONFIG_DIR
    fi
fi

CLUSTER_CONFIG_PROPERTIES="$CLUSTER_CONFIG_DIR/cluster.properties"

if [[ ! -f $CLUSTER_CONFIG_PROPERTIES ]]
then 
    export CLUSTER_CONFIG_READONLY=${CLUSTER_CONFIG_READONLY:-disabled}
    export CLUSTER_CONFIG_DURABLE=${CLUSTER_CONFIG_DURABLE:-false}
    export CLUSTER_CONFIG_EMBEDDED_BROKER=${CLUSTER_CONFIG_EMBEDDED_BROKER:-disabled}
    export CLUSTER_CONFIG_CONNECTION_RETRY=${CLUSTER_CONFIG_CONNECTION_RETRY:-10}
    export CLUSTER_CONFIG_TOGGLE_MASTER=${CLUSTER_CONFIG_TOGGLE_MASTER:-false}
    export CLUSTER_CONFIG_CONNECTION=${CLUSTER_CONFIG_CONNECTION:-disabled}
    export CLUSTER_CONFIG_TOGGLE_SLAVE=${CLUSTER_CONFIG_TOGGLE_SLAVE:-false}
    export CLUSTER_CONFIG_CONNECTION_MAXWAIT=${CLUSTER_CONFIG_CONNECTION_MAXWAIT:-500}
    
    envsubst < webapps.dist/geoserver/WEB-INF/templates/cluster.properties.envsubst > $CLUSTER_CONFIG_PROPERTIES

    if [[ -n "$CLUSTER_CONFIG_INSTANCE_NAME" ]]
    then
        # the last line must end with a newline, or instanceName is glued to it (group=...instanceName=...),
        # and the instance would join another group
        [[ -z $(tail -c 1 "$CLUSTER_CONFIG_PROPERTIES") ]] || echo >> "$CLUSTER_CONFIG_PROPERTIES"
        echo "instanceName=${CLUSTER_CONFIG_INSTANCE_NAME}" >> "$CLUSTER_CONFIG_PROPERTIES"
    fi
fi

# Geoserver Interface
GEOSERVER_CONSOLE_DISABLED=${GEOSERVER_CONSOLE_DISABLED:-false}

if [[ "$GEOSERVER_CONSOLE_DISABLED" == "true" ]]
then
    GEOSERVER_OPTS="$GEOSERVER_OPTS -DGEOSERVER_CONSOLE_DISABLED=${GEOSERVER_CONSOLE_DISABLED}"
fi

# CSRF Whitelist
GEOSERVER_CSRF_DISABLED=${GEOSERVER_CSRF_DISABLED:-false}
GEOSERVER_OPTS="$GEOSERVER_OPTS -DGEOSERVER_CSRF_DISABLED=${GEOSERVER_CSRF_DISABLED}"

if [[ "$GEOSERVER_CSRF_DISABLED" == "false" && -n $GEOSERVER_CSRF_WHITELIST ]]
then
    GEOSERVER_OPTS="$GEOSERVER_OPTS -DGEOSERVER_CSRF_WHITELIST=$GEOSERVER_CSRF_WHITELIST"
fi

# Marlin Rendering Engine
GEOSERVER_DISABLE_MARLIN=${GEOSERVER_DISABLE_MARLIN:-false}

if [[ "$GEOSERVER_DISABLE_MARLIN" == "false" ]]
then
    GEOSERVER_OPTS="$GEOSERVER_OPTS \
        -Xbootclasspath/a:$(find $CATALINA_HOME/webapps.dist/geoserver -name marlin*.jar -print -quit)\
        -Dsun.java2d.renderer=org.marlin.pisces.MarlinRenderingEngine"
fi

# Geowebcache
if [[ -n "$GEOWEBCACHE_CACHE_DIR" ]]
then
    if [[ -e "$GEOWEBCACHE_CACHE_DIR" && -w "$GEOWEBCACHE_CACHE_DIR" ]]
    then
        GEOSERVER_OPTS="$GEOSERVER_OPTS -DGEOWEBCACHE_CACHE_DIR=$GEOWEBCACHE_CACHE_DIR"
    else
        echo "The directory $GEOWEBCACHE_CACHE_DIR is not writable by user"
        exit 1
    fi
fi

# AppSchema Plugin - Properties file
if [[ -r $GEOSERVER_APPSCHEMA_PROPERTIES_FILE ]]
then
    GEOSERVER_OPTS="$GEOSERVER_OPTS -Dapp-schema.properties=$GEOSERVER_APPSCHEMA_PROPERTIES_FILE"
fi

# user.home from HOME (last, so it wins over a user.home in the options)
export CATALINA_OPTS="${CATALINA_OPTS} ${GEOSERVER_OPTS} -Duser.home=${HOME}"

# Tomcat context (path from GEOSERVER_CONTEXT_PATH, "/a/b" -> a#b.xml), rewritten at every start; a
# context left by an earlier start with another path is removed (the volume may outlive the container)
_CONTEXT_NAME=${GEOSERVER_CONTEXT_PATH#/}
_CONTEXT_FILE=$CATALINA_RUNTIME_DIR/localhost/${_CONTEXT_NAME//\//#}.xml
find "$CATALINA_RUNTIME_DIR/localhost" -maxdepth 1 -name '*.xml' -delete
echo "<Context docBase=\"$CATALINA_HOME/webapps.dist/geoserver\" altDDName=\"$GEOSERVER_WEB_XML\" />" > "$_CONTEXT_FILE"

exec "$@"
