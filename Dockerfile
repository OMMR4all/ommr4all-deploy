# Base Image
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# Enable Networking on port 8001 (apache)
EXPOSE 8001

# Install system dependencies
RUN apt-get update && apt-get install -y \
    locales \
    git \
    wget curl gnupg \
    python3 python3-pip python3-venv python3-dev \
    libsm6 libxrender1 libfontconfig1 libgl1 \
    apache2 libapache2-mod-wsgi-py3 \
    && rm -rf /var/lib/apt/lists/*

# Install Node.js 22 LTS
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get install -y nodejs \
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

# Setup Apache (proxy modules forward /ws to the daphne ASGI service).
# The two sed calls point Apache's vhost and global logs at stdout/stderr so that
# `docker compose logs web` shows Django tracebacks instead of them disappearing
# into a file inside the container. apache2.conf keeps its file targets for bare metal.
#
# The vhost proxies /ws to ${OMMR4ALL_WS_URL}, which Apache takes from its process
# environment: envvars gets the default, and `:=` keeps a value that comes from the container
# environment instead (docker-compose.yml passes it through), so the service name is no longer
# baked into the image. apachectl sources envvars, hence configtest below already sees it.
RUN cp /opt/ommr4all/ommr4all-deploy-src/ommr4all-deploy/deploy/apache2.conf \
    /etc/apache2/sites-available/ommr4all.conf \
    && sed -i -e 's#ErrorLog .*#ErrorLog /dev/stderr#' \
              -e 's#CustomLog .*#CustomLog /dev/stdout combined#' \
        /etc/apache2/sites-available/ommr4all.conf \
    && sed -i 's#^ErrorLog .*#ErrorLog /dev/stderr#' /etc/apache2/apache2.conf \
    && printf '%s\n' ': "${OMMR4ALL_WS_URL:=ws://ws:8002/ws}"' 'export OMMR4ALL_WS_URL' \
        >> /etc/apache2/envvars \
    && a2enmod proxy proxy_http proxy_wstunnel \
    && a2ensite ommr4all.conf \
    && apachectl configtest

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
ENV HF_HOME=/opt/ommr4all/cache/huggingface \
    TORCH_HOME=/opt/ommr4all/cache/torch \
    YOLO_CONFIG_DIR=/opt/ommr4all/cache/ultralytics
RUN mkdir -p /opt/ommr4all/cache/huggingface /opt/ommr4all/cache/torch \
             /opt/ommr4all/cache/ultralytics \
    && chown -R www-data:www-data /opt/ommr4all/cache

# Run deploy script.
# --dbdir only sets the *baked-in default* db path; a runtime OMMR4ALL_DB_PATH wins.
# Which torch build to bake in (start.sh sets this; see the table in the README):
#   unset   default PyPI torch, already CUDA-enabled, but a CUDA 13 runtime -> needs
#           a 580+ driver, which is why the other two modes exist
#   cuda    newest cu126 build, for hosts whose driver predates CUDA 13
#   legacy  Pascal-compatible torch (sm_61, e.g. GTX 10xx)
ARG GPU_MODE=
RUN cd /opt/ommr4all/ommr4all-deploy-src \
    && if [ "$GPU_MODE" = "legacy" ]; then EXTRA=--gpu-legacy; \
       elif [ "$GPU_MODE" = "cuda" ]; then EXTRA=--gpu; fi \
    && python3 ommr4all-deploy/deploy.py --dbdir /opt/ommr4all/storage $EXTRA

# Entrypoint backs up + migrates the DB and creates the superuser (from
# DJANGO_SUPERUSER_* env vars) before handing over to Apache
RUN cp /opt/ommr4all/ommr4all-deploy/ommr4all-deploy/docker/entrypoint.sh /entrypoint.sh \
    && chmod +x /entrypoint.sh
ENTRYPOINT ["/entrypoint.sh"]

# Launch Apache
CMD ["apachectl", "-D", "FOREGROUND"]
