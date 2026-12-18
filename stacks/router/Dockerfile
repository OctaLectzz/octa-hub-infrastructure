ARG BASE_IMAGE=ghcr.io/decolua/9router:0.6.3
FROM ${BASE_IMAGE}

USER root
RUN apk add --no-cache \
      chromium \
      xvfb \
      ttf-dejavu \
      ca-certificates \
      dbus-libs \
    && printf "#!/bin/sh\nexec /usr/bin/chromium --no-sandbox --disable-dev-shm-usage \"\$@\"\n" > /usr/local/bin/router-chrome \
    && chmod 0755 /usr/local/bin/router-chrome \
    && /usr/bin/chromium --version \
    && command -v Xvfb

COPY patch-muse-video.mjs /tmp/patch-muse-video.mjs
RUN node /tmp/patch-muse-video.mjs && rm -f /tmp/patch-muse-video.mjs
