FROM node:20-slim

# Install necessary tools: git, github cli, cron, jq, systemd-container, rsync, gettext-base, etc.
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    git \
    curl \
    cron \
    jq \
    systemd-container \
    rsync \
    gettext-base \
    sudo \
    default-jdk \
    bridge-utils \
    iptables \
    dnsmasq \
    isc-dhcp-client \
    iproute2 \
    sqlcipher \
    python3 \
    python3-pip \
    python3-venv \
    python3-dev \
    build-essential \
    && rm -rf /var/lib/apt/lists/*

# Install GitHub CLI (gh)
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | tee /etc/apt/sources.list.d/github-cli.list > /dev/null \
    && apt-get update \
    && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/*

# Install Poetry
ENV POETRY_HOME=/opt/poetry
RUN curl -sSL https://install.python-poetry.org | python3 - \
    && ln -s /opt/poetry/bin/poetry /usr/local/bin/poetry \
    && rm -rf /root/.cache

# Install opencode via NPM
RUN npm install -g opencode-ai \
    && npm cache clean --force \
    && rm -rf /root/.npm

# Snapshot the base OS/toolchain filesystem into /nspawn-root BEFORE copying
# application files so edits to scripts, templates, or the dashboard do not
# invalidate this multi-gigabyte layer on rebuilds.
RUN mkdir /nspawn-root \
    && rsync -a \
        --exclude=/dev \
        --exclude=/proc \
        --exclude=/sys \
        --exclude=/tmp \
        --exclude=/run \
        --exclude=/mnt \
        --exclude=/media \
        --exclude=/lost+found \
        --exclude=/nspawn-root \
        --exclude=/root/.cache \
        --exclude=/root/.npm \
        / /nspawn-root/ \
    && mkdir -p /nspawn-root/dev /nspawn-root/proc /nspawn-root/sys /nspawn-root/tmp /nspawn-root/run /nspawn-root/app

# Copy application scripts, templates, and the report dashboard.
# Only /app/scripts (e.g. numes_config.py / numes_reasoning.mjs) is needed inside /nspawn-root.
COPY scripts /app/scripts
COPY scripts /nspawn-root/app/scripts
COPY templates /app/templates
COPY dashboard /app/dashboard
RUN chmod +x /app/scripts/*.sh /nspawn-root/app/scripts/*.sh

WORKDIR /app

# Setup entrypoint
ENTRYPOINT ["/app/scripts/entrypoint.sh"]
