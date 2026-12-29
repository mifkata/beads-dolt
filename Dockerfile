FROM debian:bookworm-slim

# The gh repository is HTTPS, so apt can read it only after ca-certificates is in.
RUN apt-get update && apt-get install -y \
        curl \
        cron \
        default-mysql-client \
        ca-certificates \
        openssh-client \
        gosu \
        git \
    && install -d -m 755 /etc/apt/keyrings \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update && apt-get install -y gh \
    && rm -rf /var/lib/apt/lists/*

# Nothing reports usage: no dolt event upload, no gh telemetry.
ENV DOLT_DISABLE_EVENT_FLUSH=1 \
    GH_TELEMETRY=false

RUN curl -L https://github.com/dolthub/dolt/releases/latest/download/install.sh | bash

RUN useradd -m -s /bin/bash dev

# metrics.disabled also stops the server's daily heartbeat. root: make shell.
RUN dolt config --global --add metrics.disabled true && \
    gosu dev dolt config --global --add metrics.disabled true && \
    gosu dev git config --global user.name "dev" && \
    gosu dev git config --global user.email "dev@dolt.local" && \
    gosu dev dolt config --global --add user.name "dev" && \
    gosu dev dolt config --global --add user.email "dev@dolt.local"

COPY --chmod=755 bin/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY --chmod=755 bin/sync.sh /usr/local/bin/sync.sh

USER dev

EXPOSE 3307

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
