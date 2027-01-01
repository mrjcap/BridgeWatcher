FROM mcr.microsoft.com/dotnet/runtime:11.0.1-alpine3.25-amd64@sha256:ca49a10fe2a3654d115c932959e6c133003d5e57fccc9cee699cff530060acd7

# renovate: datasource=github-releases depName=PowerShell/PowerShell
ARG POWERSHELL_VERSION=7.7.1
ARG PUID=99
ARG PGID=100

SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

# hadolint ignore=DL3018
RUN apk update && \
    apk upgrade --no-cache && \
    apk add --no-cache --upgrade \
        tzdata \
        ca-certificates \
        curl \
        icu-libs \
        icu-data-full \
        krb5-libs \
        libgcc \
        libintl \
        libssl3 \
        libstdc++ \
        zlib && \
    POWERSHELL_ASSET="powershell-${POWERSHELL_VERSION}-linux-musl-x64.tar.gz" && \
    POWERSHELL_RELEASE_URL="https://github.com/PowerShell/PowerShell/releases/download/v${POWERSHELL_VERSION}" && \
    curl --fail --show-error --silent --location \
        "${POWERSHELL_RELEASE_URL}/${POWERSHELL_ASSET}" \
        -o /tmp/powershell.tar.gz && \
    curl --fail --show-error --silent --location \
        "${POWERSHELL_RELEASE_URL}/hashes.sha256" \
        -o /tmp/hashes.sha256 && \
    POWERSHELL_SHA256="$(iconv -f UTF-16 -t UTF-8 /tmp/hashes.sha256 | \
        tr -d '\r' | \
        awk -v asset="*${POWERSHELL_ASSET}" '$2 == asset { print $1 }')" && \
    test -n "${POWERSHELL_SHA256}" && \
    printf '%s  %s\n' "${POWERSHELL_SHA256}" /tmp/powershell.tar.gz | sha256sum -c - && \
    mkdir -p /opt/microsoft/powershell/7 && \
    tar zxf /tmp/powershell.tar.gz -C /opt/microsoft/powershell/7 && \
    chmod +x /opt/microsoft/powershell/7/pwsh && \
    ln -s /opt/microsoft/powershell/7/pwsh /usr/bin/pwsh && \
    rm /tmp/powershell.tar.gz /tmp/hashes.sha256 && \
    cp /usr/share/zoneinfo/Europe/Athens /etc/localtime && \
    echo "Europe/Athens" > /etc/timezone && \
    rm -rf /var/cache/apk/*

ENV TZ=Europe/Athens
ENV DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=false
ENV LC_ALL=en_US.UTF-8
ENV LANG=en_US.UTF-8
ENV XDG_CACHE_HOME=/tmp/.cache
ENV XDG_CONFIG_HOME=/tmp/.config
ENV XDG_DATA_HOME=/tmp/.local/share
ENV BRIDGEWATCHER_PENDING_DIR=/app/checkpoints

RUN if [ "${PGID}" = "100" ]; then \
        adduser -D -u ${PUID} -G users -h /home/appuser -s /bin/sh appuser; \
    else \
        addgroup -g ${PGID} appgroup && \
        adduser -D -u ${PUID} -G appgroup -h /home/appuser -s /bin/sh appuser; \
    fi && \
    mkdir -p /home/appuser/scripts/modules \
            /app/logs \
            /app/checkpoints \
            /tmp && \
    chown -R ${PUID}:${PGID} /home/appuser /app/logs /app/checkpoints && \
    chmod -R 755 /home/appuser /app/logs && \
    chmod 700 /app/checkpoints && \
    chmod 1777 /tmp

USER appuser
WORKDIR /home/appuser/scripts

COPY --chmod=0555 ./BridgeWatcher ./modules/BridgeWatcher
COPY --chmod=0555 run.ps1 .

ENTRYPOINT ["pwsh", "-NoLogo", "-NoProfile", "-File", "./run.ps1"]

# hadolint ignore=DL3025
HEALTHCHECK --interval=60s --timeout=10s --start-period=30s --retries=3 \
    CMD ["sh", "-c", "d=\"${BRIDGEWATCHER_OUT:-/app/logs}\"; m=10; if [ -r /tmp/.bridgewatcher-health ]; then IFS='|' read -r hd hm < /tmp/.bridgewatcher-health || true; [ -n \"$hd\" ] && d=\"$hd\"; case \"$hm\" in ''|*[!0-9]*) ;; *) m=\"$hm\" ;; esac; fi; test -n \"$(find \"$d\" -maxdepth 1 -name bridge_status.json -mmin \"-$m\" 2>/dev/null)\""]
