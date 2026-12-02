# ── Stage 1: the Angular client ────────────────────────────────────────────────────────
# Built here and copied into the runtime image as plain files, so that Node.js, npm and the
# ~1 GB of node_modules never end up in what gets pushed and pulled. The build itself is the
# same script the bare-metal deploy runs (ommr4all-deploy/deploy/build_client.sh).
#
# Node 24, not 22: @angular/cli 22.2.6 declares "^22.22.3 || ^24.15.0 || >=26.0.0" and
# aborts on anything else, so the 22 line only works from 22.22.3 on. Not the -slim variant:
# that has neither git nor a compiler, which some npm postinstall scripts want. This stage is
# discarded, so only the build host pays for its size.
FROM node:24-bookworm AS client

WORKDIR /build
COPY modules/ommr4all-client /build/client
COPY ommr4all-deploy/deploy/build_client.sh /build/build_client.sh
RUN bash /build/build_client.sh /build/client

# ── Stage 2: the runtime image ─────────────────────────────────────────────────────────
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# Enable Networking on port 8001 (apache)
EXPOSE 8001

# Install system dependencies. No Node.js: the client bundles come from the stage above.
#
# openjdk-17-jre-headless is for the notation preview: internal_storage ships the monodi SVG
# renderer as a JVM tool (jars plus the bin/one-shot launcher), which the page and document
# SVG endpoints shell out to. Without a JVM the launcher only prints "No java installations
# was detected" and both previews fail. 17 rather than the newer default, because the tool is
# a Scala 2.13 build from 2020 and that is the JDK generation it was made for.
RUN apt-get update && apt-get install -y \
    locales \
    git \
    wget curl gnupg \
    python3 python3-pip python3-venv python3-dev \
    libsm6 libxrender1 libfontconfig1 libgl1 \
    openjdk-17-jre-headless \
    apache2 libapache2-mod-wsgi-py3 \
    && rm -rf /var/lib/apt/lists/*

# Install uv
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh

# Setup locale
RUN locale-gen en_US.UTF-8
ENV LANG=en_US.UTF-8

# Copy the local checkout (including submodules at their checked-out branches;
# heavy paths like storage/, node_modules/ and .git/ are excluded via .dockerignore)
WORKDIR /opt/ommr4all
COPY . /opt/ommr4all/ommr4all-deploy-src
# the bundles from the client stage, where run_deploy.py --skip-client-build expects them
COPY --from=client /build/client/dist /opt/ommr4all/ommr4all-deploy-src/modules/ommr4all-client/dist

# Setup Apache (proxy modules forward /ws to the daphne ASGI service).
# The two sed calls point Apache's vhost and global logs at stdout/stderr so that
# `docker compose logs web` shows Django tracebacks instead of them disappearing
# into a file inside the container. apache2.conf keeps its file targets for bare metal.
#
# The vhost proxies /ws to ${OMMR4ALL_WS_URL}, which Apache takes from its process
# environment: envvars gets the default, and `:=` keeps a value that comes from the container
# environment instead (docker-compose.yml passes it through), so the service name is no longer
# baked into the image. apachectl sources envvars, hence configtest below already sees it.
#
# ServerName goes into the global file rather than the shared deploy/apache2.conf, so that
# bare-metal installations keep whatever name they are configured with. Without it every
# start logs "AH00558: Could not reliably determine the server's fully qualified domain
# name". The value is only Apache's own name (UseCanonicalName is Off, so redirects still
# follow the Host header); which hostnames are accepted is Django's ALLOWED_HOSTS.
#
# Debian's own configuration has to go, or Apache does not start as uid 33:
#   * ports.conf opens port 80, and a port below 1024 is forbidden for an unprivileged
#     process without NET_BIND_SERVICE -> "(13)Permission denied: AH00072: make_sock: could
#     not bind to address 0.0.0.0:80". Docker hides this (it sets
#     ip_unprivileged_port_start=0), Kubernetes does not. The file is not needed at all: our
#     vhost brings its own "Listen 8001".
#   * 000-default.conf and conf-enabled/other-vhosts-access-log.conf keep logging into files
#     under /var/log/apache2, even though the seds above moved *our* logs and the global
#     ErrorLog to stdout/stderr. Worse, the configtest below runs as root and creates
#     /var/log/apache2/error.log owned by root in the process, which as uid 33 then fails
#     with "(13)Permission denied: AH00091: could not open error log file".
RUN cp /opt/ommr4all/ommr4all-deploy-src/ommr4all-deploy/deploy/apache2.conf \
    /etc/apache2/sites-available/ommr4all.conf \
    && sed -i -e 's#ErrorLog .*#ErrorLog /dev/stderr#' \
              -e 's#CustomLog .*#CustomLog /dev/stdout combined#' \
        /etc/apache2/sites-available/ommr4all.conf \
    && sed -i 's#^ErrorLog .*#ErrorLog /dev/stderr#' /etc/apache2/apache2.conf \
    && printf 'ServerName localhost\n' >> /etc/apache2/apache2.conf \
    && : > /etc/apache2/ports.conf \
    && printf '%s\n' ': "${OMMR4ALL_WS_URL:=ws://ws:8002/ws}"' 'export OMMR4ALL_WS_URL' \
        >> /etc/apache2/envvars \
    && a2enmod proxy proxy_http proxy_wstunnel \
    && a2ensite ommr4all.conf \
    && a2dissite 000-default \
    && a2disconf other-vhosts-access-log \
    && apachectl configtest

# Prepare running the container as an unprivileged user (Kubernetes `runAsUser: 33` plus an
# `fsGroup` for the volumes, which many clusters require via Pod Security "restricted"). The
# default stays root, which is what the permission fixes in the entrypoint need.
# Apache writes its pid file, its mutexes and the mod_wsgi socket into APACHE_RUN_DIR, so that
# has to belong to the user it runs as. Where the runtime mounts a fresh tmpfs over /run
# (rootless podman does) the directory from this build is gone again; OMMR4ALL_APACHE_RUN_DIR
# then moves all three somewhere writable, e.g. /tmp/apache2 or a mounted emptyDir.
# /var/log/apache2 is in the list although nothing should write there any more (the default
# site and the other-vhosts access log are disabled above): recursively, because a root-owned
# error.log left behind by an earlier configtest -- or by a cached layer from before that
# change -- is enough to keep Apache from starting as uid 33.
RUN mkdir -p /var/run/apache2 /var/lock/apache2 \
    && chown www-data:www-data /var/run/apache2 /var/lock/apache2 \
    && chown -R www-data:www-data /var/log/apache2 \
    && printf '%s\n' \
        'if [ -n "${OMMR4ALL_APACHE_RUN_DIR:-}" ]; then' \
        '    mkdir -p "$OMMR4ALL_APACHE_RUN_DIR"' \
        '    export APACHE_RUN_DIR="$OMMR4ALL_APACHE_RUN_DIR"' \
        '    export APACHE_LOCK_DIR="$OMMR4ALL_APACHE_RUN_DIR"' \
        '    export APACHE_PID_FILE="$OMMR4ALL_APACHE_RUN_DIR/apache2.pid"' \
        'fi' \
        >> /etc/apache2/envvars

# Storage/database location inside the container. Both are read by settings.py
# and the entrypoint, and are overridden at runtime from the .env file (see
# docker-compose.yml). OMMR4ALL_DB_PATH is intentionally left unset here so that
# it defaults into the storage volume — a plain `docker run -v ...:/opt/ommr4all/storage`
# then still persists the database.
ENV OMMR4ALL_STORAGE_ROOT=/opt/ommr4all/storage

# Caches for the pretrained weights that are downloaded on first use: the Hugging Face hub
# (Swin for end2end, Chandra for the local LLM transcription, DINO for the discovery) honours
# HF_HOME, torchvision (ConvNeXt, Mask R-CNN) honours TORCH_HOME, and ultralytics puts its
# settings and the YOLO base checkpoints under YOLO_CONFIG_DIR. Without this they land in the
# home directory of the serving user, i.e. inside the container, and are downloaded again
# after every restart — Chandra alone is several GB. docker-compose.yml mounts a volume here.
# Created as www-data because the task workers run as that user (Apache drops root); a fresh
# named volume inherits that ownership from the image.
# MPLCONFIGDIR belongs in the same place: matplotlib otherwise builds its font cache in the
# home directory of the serving user (/var/www/.config/matplotlib), which uid 33 may not
# write -- it then falls back to a fresh cache in /tmp on *every* start.
ENV HF_HOME=/opt/ommr4all/cache/huggingface \
    TORCH_HOME=/opt/ommr4all/cache/torch \
    YOLO_CONFIG_DIR=/opt/ommr4all/cache/ultralytics \
    MPLCONFIGDIR=/opt/ommr4all/cache/matplotlib
# /opt/ommr4all/default_models is the mount point of the default-model volume. It is created
# here for the same reason: a mount point that does not exist in the image is created by the
# runtime as root, and a fresh named volume would then be root-owned - which an unprivileged
# container (user 33) could not seed into, since it may not chown it either.
RUN mkdir -p /opt/ommr4all/cache/huggingface /opt/ommr4all/cache/torch \
             /opt/ommr4all/cache/ultralytics /opt/ommr4all/cache/matplotlib \
             /opt/ommr4all/default_models \
    && chown -R www-data:www-data /opt/ommr4all/cache /opt/ommr4all/default_models

# Run deploy script.
# --dbdir only sets the *baked-in default* db path; a runtime OMMR4ALL_DB_PATH wins.
# Which torch build to bake in (start.sh sets this; see the table in the README):
#   unset   default PyPI torch, already CUDA-enabled, but a CUDA 13 runtime -> needs
#           a 580+ driver, which is why the other two modes exist
#   cuda    newest cu126 build, for hosts whose driver predates CUDA 13
#   legacy  Pascal-compatible torch (sm_61, e.g. GTX 10xx)
# --skip-client-build: the bundles were copied in from the client stage above, so no Node.js
# is needed here. deploy.py still copies them into the server's static directory.
# --skip-storage-backup: there is nothing to back up during a build -- the storage directory
# is created empty here and replaced by a volume at runtime -- and a failed build is thrown
# away anyway, so the rollback copy has no value. It also drops run_deploy's disk-space guard,
# which demands a 1 GiB margin for that copy and failed the build on a nearly full build host
# ("Not enough free disk space to safely back up storage before migrating").
ARG GPU_MODE=
RUN cd /opt/ommr4all/ommr4all-deploy-src \
    && if [ "$GPU_MODE" = "legacy" ]; then EXTRA=--gpu-legacy; \
       elif [ "$GPU_MODE" = "cuda" ]; then EXTRA=--gpu; fi \
    && python3 ommr4all-deploy/deploy.py --dbdir /opt/ommr4all/storage \
        --skip-client-build --skip-storage-backup $EXTRA

# Entrypoint backs up + migrates the DB and creates the superuser (from
# DJANGO_SUPERUSER_* env vars) before handing over to Apache
RUN cp /opt/ommr4all/ommr4all-deploy/ommr4all-deploy/docker/entrypoint.sh /entrypoint.sh \
    && chmod +x /entrypoint.sh
ENTRYPOINT ["/entrypoint.sh"]

# Launch Apache
CMD ["apachectl", "-D", "FOREGROUND"]
