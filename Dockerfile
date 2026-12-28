# syntax=docker/dockerfile:1.7
# RA2OL Lobby Docker Image (prefix2)
# Built on top of the standalone Wine base image (see ./Dockerfile.wine):
#   patched Wine 10.0 + htesport.dll shim + innoextract 1.10-dev + static Debian trixie runtime.
# Override the base with --build-arg WINE_BASE_IMAGE=<image> (e.g. a locally built ra2cloud-wine).

ARG WINE_BASE_IMAGE=ghcr.io/ntdll1/ra2cloud-wine:10.0
FROM ${WINE_BASE_IMAGE}

COPY docker/configure_prefix_fonts.py /opt/ra2ol/configure_prefix_fonts.py
COPY docker/fwd_proxy.py /opt/ra2ol/fwd_proxy.py
COPY docker/http_bridge.py /opt/ra2ol/http_bridge.py
COPY docker/build_fetch.sh /opt/ra2ol/build_fetch.sh
COPY docker/entrypoint.sh /opt/ra2ol/entrypoint.sh
RUN chmod +x /opt/ra2ol/fwd_proxy.py /opt/ra2ol/http_bridge.py /opt/ra2ol/build_fetch.sh /opt/ra2ol/entrypoint.sh

# Initialize Wine prefix, configure CJK fonts, and enable builtin htesport.dll for gamemd-spawn.exe
RUN mkdir -p /opt/ra2ol/prefix /var/log/ra2ol && \
    WINEPREFIX=/opt/ra2ol/prefix WINEDLLOVERRIDES="mscoree,mshtml=" WINEDEBUG=-all \
      /opt/wine-10.0/bin/wineboot -u || true && \
    WINEPREFIX=/opt/ra2ol/prefix /opt/wine-10.0/bin/wineserver -w || true && \
    mkdir -p /opt/ra2ol/prefix/drive_c/windows/Fonts && \
    cp -n /usr/share/fonts/truetype/wqy/wqy-microhei.ttc /opt/ra2ol/prefix/drive_c/windows/Fonts/ || true && \
    cp -n /usr/share/fonts/truetype/wqy/wqy-zenhei.ttc /opt/ra2ol/prefix/drive_c/windows/Fonts/ || true && \
    WINEPREFIX=/opt/ra2ol/prefix /opt/wine-10.0/bin/wineserver -k || true && \
    WINEPREFIX=/opt/ra2ol/prefix /opt/wine-10.0/bin/wineserver -w || true && \
    python3 /opt/ra2ol/configure_prefix_fonts.py /opt/ra2ol/prefix && \
    WINEPREFIX=/opt/ra2ol/prefix /opt/wine-10.0/bin/wine reg add \
      'HKCU\Software\Wine\AppDefaults\gamemd-spawn.exe\DllOverrides' \
      /v htesport /t REG_SZ /d builtin /f && \
    WINEPREFIX=/opt/ra2ol/prefix /opt/wine-10.0/bin/wineserver -k || true

# Build-time platform & optional game fetch.
# FETCH_GAME=0 (default): skip docker/build_fetch.sh entirely. Produces a base image with
#   patched Wine 10.0 + Xvfb + noVNC + nginx + HTTP bridge + htesport.dll shim, without
#   pre-fetching HTEsport / HTRA2Game. Used by the initial GHCR workflow when secrets are unset.
# FETCH_GAME=1: run build_fetch.sh to install HTEsport 1.1.1.0 and optionally fetch HTRA2Game.
# STRONGLY RECOMMENDED: pass test account via BuildKit secrets (--secret id=ra2ol_user,... --secret id=ra2ol_pass,...)
# rather than --build-arg, so credentials never appear in 'docker history'.
ARG FETCH_GAME=0
ARG RA2OL_PROXY=""
ARG RA2OL_BUILD_USER=""
ARG RA2OL_BUILD_PASS=""
ARG SKIP_GAME_DOWNLOAD="0"

RUN --mount=type=secret,id=ra2ol_user,required=false \
    --mount=type=secret,id=ra2ol_pass,required=false \
    set -eu; \
    if [ "${FETCH_GAME}" = "1" ]; then \
      RA2OL_PROXY="${RA2OL_PROXY}" \
      RA2OL_BUILD_USER="${RA2OL_BUILD_USER}" \
      RA2OL_BUILD_PASS="${RA2OL_BUILD_PASS}" \
      SKIP_GAME_DOWNLOAD="${SKIP_GAME_DOWNLOAD}" \
      /opt/ra2ol/build_fetch.sh; \
    else \
      echo "[docker build] FETCH_GAME=${FETCH_GAME}: skipping docker/build_fetch.sh"; \
      echo "[docker build] Base image: patched Wine 10.0 + Xvfb + noVNC + nginx + HTTP bridge + htesport.dll shim."; \
      echo "[docker build] Rebuild with --build-arg FETCH_GAME=1 (and BuildKit secrets ra2ol_user / ra2ol_pass) to pre-fetch HTEsport / HTRA2Game."; \
    fi

EXPOSE 6080

ENTRYPOINT ["/opt/ra2ol/entrypoint.sh"]
