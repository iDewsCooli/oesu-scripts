# OESU Vault: Google Workspace backup worker
# Tools are pinned. Check for newer releases before building (VERIFY at build time):
#   rclone  https://rclone.org/downloads/
#   kopia   https://github.com/kopia/kopia/releases
#   GYB     https://github.com/GAM-team/got-your-back/releases
FROM python:3.12-slim

ARG RCLONE_VERSION=1.68.2
ARG KOPIA_VERSION=0.18.2
ARG GYB_VERSION=1.82

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl unzip xz-utils tini \
 && rm -rf /var/lib/apt/lists/*

# rclone
RUN curl -fsSL -o /tmp/rclone.zip "https://downloads.rclone.org/v${RCLONE_VERSION}/rclone-v${RCLONE_VERSION}-linux-amd64.zip" \
 && unzip -q /tmp/rclone.zip -d /tmp \
 && install -m 0755 /tmp/rclone-v${RCLONE_VERSION}-linux-amd64/rclone /usr/local/bin/rclone \
 && rm -rf /tmp/rclone*

# kopia
RUN curl -fsSL -o /tmp/kopia.tgz "https://github.com/kopia/kopia/releases/download/v${KOPIA_VERSION}/kopia-${KOPIA_VERSION}-linux-x64.tar.gz" \
 && tar -xzf /tmp/kopia.tgz -C /tmp \
 && install -m 0755 /tmp/kopia-${KOPIA_VERSION}-linux-x64/kopia /usr/local/bin/kopia \
 && rm -rf /tmp/kopia*

# Got Your Back (Gmail), installed from source so it runs on the same Python
RUN curl -fsSL -o /tmp/gyb.tgz "https://github.com/GAM-team/got-your-back/archive/refs/tags/v${GYB_VERSION}.tar.gz" \
 && mkdir -p /opt/gyb && tar -xzf /tmp/gyb.tgz -C /opt/gyb --strip-components=1 \
 && pip install --no-cache-dir -r /opt/gyb/requirements.txt \
 && printf '#!/bin/sh\nexec python /opt/gyb/gyb.py "$@"\n' > /usr/local/bin/gyb && chmod 0755 /usr/local/bin/gyb \
 && rm -f /tmp/gyb.tgz

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY vault ./vault
RUN printf '#!/bin/sh\nexec python -m vault.cli "$@"\n' > /usr/local/bin/vault && chmod 0755 /usr/local/bin/vault

# Runs unprivileged. /data and /secrets are mounted from the host.
RUN useradd --uid 10001 --create-home vault
USER vault
ENV VAULT_CONFIG=/etc/oesu-vault/config.yaml PYTHONUNBUFFERED=1
ENTRYPOINT ["/usr/bin/tini", "--", "vault"]
CMD ["status"]
