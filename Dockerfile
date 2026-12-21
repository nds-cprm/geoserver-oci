# https://docs.geoserver.org/main/en/user/production/index.html
# https://docs.geoserver.org/main/en/user/production/java.html
ARG JAVA_MAJOR_VERSION=17
ARG GEOSERVER_VERSION=2.28.6

ARG MAVEN_IMAGE_TAG=3.8-eclipse-temurin-${JAVA_MAJOR_VERSION}
ARG TOMCAT_IMAGE_TAG=9-jre${JAVA_MAJOR_VERSION}-temurin-jammy

FROM docker.io/library/maven:${MAVEN_IMAGE_TAG} AS builder

ARG GEOSERVER_VERSION
ARG GEOSERVER_GIT_URL=https://github.com/geoserver/geoserver.git
ARG MAVEN_OPTS="-Xmx512M"
# Profiles of the WAR (web/app/pom.xml) of GeoServer 2.27 and later. Up to 2.26 there is also "excel"
# (WFS output format); from 2.27 on GeoServer split it into modules without a WAR profile, built
# through GEOSERVER_PLUGIN_MODULES. The CI passes the list with excel (and no plugin modules) only
# to the older versions
ARG GEOSERVER_EXTENSIONS=oracle,sqlserver,app-schema,importer,jms-cluster,backup-restore,control-flow,elasticsearch,wps,wps-download,feature-pregeneralized
# Modules (paths under src/) released as plugins, without a profile in the WAR: each one is built and
# its jar, with the runtime dependencies the WAR does not have yet, goes to WEB-INF/lib.
# Default: the Excel output format of the WFS (GeoServer 2.27 and later). Empty: no plugin module
ARG GEOSERVER_PLUGIN_MODULES=extension/excel-core,extension/excel-wfs

ENV MAVEN_OPTS=${MAVEN_OPTS}

WORKDIR /root

RUN git clone ${GEOSERVER_GIT_URL} geoserver

WORKDIR /root/geoserver

RUN set -xe && \
    git checkout tags/${GEOSERVER_VERSION} -b docker-builder

VOLUME ["/root/.m2"]

WORKDIR /root/geoserver/src

# Each extension must be a profile of the WAR (web/app/pom.xml), and each plugin module a module of
# this GeoServer version, checked before the build: Maven only warns about an unknown profile, and a
# misspelled extension would be left out silently.
# One RUN: /root/.m2 is a VOLUME, so the modules installed by the first build do not outlive the step.
# A plugin jar whose artifact is already in the WAR (another version included) is not copied.
RUN missing=""; \
    for p in $(echo "$GEOSERVER_EXTENSIONS" | tr ',' ' '); do \
        grep -q "<id>$p</id>" web/app/pom.xml || missing="$missing $p"; \
    done; \
    if [ -n "$missing" ]; then \
        echo "GEOSERVER_EXTENSIONS: not a profile of web/app/pom.xml in GeoServer $GEOSERVER_VERSION:$missing" >&2; exit 1; \
    fi; \
    modules=$(echo "$GEOSERVER_PLUGIN_MODULES" | tr ',' ' '); \
    for m in $modules; do \
        [ -f "$m/pom.xml" ] || missing="$missing $m"; \
    done; \
    if [ -n "$missing" ]; then \
        echo "GEOSERVER_PLUGIN_MODULES: not a module of GeoServer $GEOSERVER_VERSION:$missing" >&2; exit 1; \
    fi; \
    mvn -DskipTests clean install \
        -P $GEOSERVER_EXTENSIONS | tee install.log && \
    if [ -n "$modules" ]; then \
        LIB=web/app/target/geoserver/WEB-INF/lib; \
        PLUGIN=/tmp/plugin-jars; \
        mkdir -p $PLUGIN; \
        mvn -DskipTests install -P allExtensions -pl "$GEOSERVER_PLUGIN_MODULES" >> install.log 2>&1 || \
            { tail -50 install.log >&2; exit 1; }; \
        for m in $modules; do \
            cp $m/target/*-$GEOSERVER_VERSION.jar $PLUGIN/ && \
            mvn -f $m/pom.xml dependency:copy-dependencies -DincludeScope=runtime \
                -DoutputDirectory=$PLUGIN >> install.log 2>&1 || { tail -50 install.log >&2; exit 1; }; \
        done; \
        for jar in $PLUGIN/*.jar; do \
            name=$(basename "$jar"); \
            artifact=$(echo "$name" | sed -E 's/-[0-9][^-]*(-[A-Za-z0-9.]+)?\.jar$//'); \
            if ls "$LIB/$artifact"-[0-9]*.jar > /dev/null 2>&1; then \
                echo "plugin modules: $name not copied, the WAR has $(cd $LIB && ls "$artifact"-[0-9]*.jar)" >> install.log; \
            else \
                cp "$jar" $LIB/ && echo "plugin modules: $name added" | tee -a install.log; \
            fi; \
        done; \
    fi && \
    mv install.log ./web/app/target/geoserver/install.log


FROM docker.io/library/tomcat:${TOMCAT_IMAGE_TAG} AS release

ARG GEOSERVER_VERSION
ARG GEOSERVER_DATA_DIR=/srv/geoserver/data

LABEL org.opencontainers.image.title="GeoServer SGB/CPRM"
LABEL org.opencontainers.image.description="Build de geoserver a partir do código fonte"
LABEL org.opencontainers.image.vendor="SGB/CPRM"
LABEL org.opencontainers.image.version="${GEOSERVER_VERSION}"
LABEL org.opencontainers.image.source="https://github.com/nds-cprm/geoserver-oci"
LABEL org.opencontainers.image.authors="Carlos Eduardo Mota <carlos.mota@sgb.gov.br>"

# base libs
# libnss-wrapper: passwd/group entries for UIDs absent from /etc/passwd (OpenShift arbitrary UID),
# so the JVM gets user.name and user.home (without them both are "?")
RUN apt-get -y update && \
    apt-get install -y --no-install-recommends --no-install-suggests \
        gettext-base libnss-wrapper && \
    apt-get -y autoremove && \
    rm -rf /var/lib/apt/lists/*

# Copy built
COPY --from=builder /root/geoserver/src/web/app/target/geoserver/ ./webapps.dist/geoserver/

ENV GEOSERVER_VERSION=${GEOSERVER_VERSION} \
    GEOSERVER_DATA_DIR=${GEOSERVER_DATA_DIR}

# Entrypoint
COPY docker-entrypoint.sh /

# CORS
# https://tomcat.apache.org/tomcat-9.0-doc/config/filter.html#CORS_Filter
# https://docs.geoserver.org/main/en/user/production/container.html#enable-cors-for-tomcat
ENV GEOSERVER_CORS_ALLOWED_ORIGINS="*"
ENV GEOSERVER_CONTEXT_PATH=/geoserver

# HOME of any UID: the entrypoint passes it to the JVM as user.home (the JVM ignores HOME) and
# uses it in the nss_wrapper entry of an arbitrary UID. /tmp is writable (tmpfs/emptyDir when read-only)
ENV HOME=/tmp

# JMS cluster: cluster.properties (and broker.xml, if any) mounted here, as a ConfigMap or Secret,
# is copied at every start to CLUSTER_CONFIG_DIR (default ${GEOSERVER_DATA_DIR}/cluster)
ENV CLUSTER_CONFIG_SOURCE_DIR=/etc/geoserver/cluster

COPY templates/cors ./webapps.dist/geoserver/WEB-INF/templates/cors
COPY templates/cluster ./webapps.dist/geoserver/WEB-INF/templates/cluster
COPY templates/security ./webapps.dist/geoserver/WEB-INF/templates/security

# Non-root: UID 1000 with group 0, so the image also runs with the arbitrary UID
# of OpenShift (always in group 0). No user is created: UID 1000 is not in
# /etc/passwd on purpose, and the entrypoint registers any UID (1000 or arbitrary)
# as geoserver through nss_wrapper, with HOME as its home. Nothing in the image is
# written at start: the entrypoint generates the Tomcat context and the web.xml
# with the CORS filter in conf/Catalina (the context points to it with
# altDDName). What is written at runtime, all writable by group 0:
#   ${GEOSERVER_DATA_DIR}                     GeoServer data dir (VOLUME)
#   conf/Catalina                             context and web.xml generated at start
#   logs, temp, work                          Tomcat (temp also holds the GeoTools EPSG database)
#   /tmp                                      HOME (Java user.home) and nss_wrapper files
# With a read-only root filesystem, mount a volume (tmpfs, emptyDir) on each of them
RUN mkdir -p ${GEOSERVER_DATA_DIR} /usr/local/tomcat/conf/Catalina/localhost && \
    chgrp -R 0 ${GEOSERVER_DATA_DIR} /usr/local/tomcat/conf/Catalina \
        /usr/local/tomcat/logs /usr/local/tomcat/temp /usr/local/tomcat/work && \
    chmod -R g=u ./webapps.dist/geoserver/data ${GEOSERVER_DATA_DIR} /usr/local/tomcat/conf/Catalina \
        /usr/local/tomcat/logs /usr/local/tomcat/temp /usr/local/tomcat/work && \
    chmod 755 /docker-entrypoint.sh

USER 1000:0

VOLUME [ "${GEOSERVER_DATA_DIR}" ]

ENTRYPOINT ["/docker-entrypoint.sh"]

CMD ["catalina.sh", "run"]
