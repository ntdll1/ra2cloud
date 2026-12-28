# syntax=docker/dockerfile:1.7
# RA2OL Lobby Docker Image (prefix2)
# Integrates patched Wine 10.0 + Xvfb + Fluxbox + x11vnc + noVNC + nginx + built-in HTTP bridge + HTEsport 1.1.1.0 + Redis AUTH shim

# ==============================================================================
# Stage 1: Build patched Wine 10.0 (split 64+32) and Wine builtin htesport.dll
# ==============================================================================
FROM debian:trixie AS wine-builder

ENV DEBIAN_FRONTEND=noninteractive

RUN dpkg --add-architecture i386 && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates curl xz-utils patch build-essential gcc-multilib g++-multilib \
      flex bison pkg-config mingw-w64 gettext file \
      libfreetype-dev libfreetype-dev:i386 libx11-dev libx11-dev:i386 \
      libxext-dev libxext-dev:i386 libxrender-dev libxrender-dev:i386 \
      libxrandr-dev libxrandr-dev:i386 libxi-dev libxi-dev:i386 \
      libxcursor-dev libxcursor-dev:i386 libxinerama-dev libxinerama-dev:i386 \
      libxcomposite-dev libxcomposite-dev:i386 libxxf86vm-dev libxxf86vm-dev:i386 \
      libxfixes-dev libxfixes-dev:i386 libgl-dev libgl-dev:i386 \
      libegl-dev libegl-dev:i386 libvulkan-dev libvulkan-dev:i386 \
      libfontconfig-dev libfontconfig-dev:i386 libgnutls28-dev libgnutls28-dev:i386 \
      libasound2-dev libasound2-dev:i386 libpulse-dev libpulse-dev:i386 \
      libdbus-1-dev libdbus-1-dev:i386 libudev-dev libudev-dev:i386 \
      libsdl2-dev libsdl2-dev:i386 libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
      libunwind-dev libcups2-dev libcups2-dev:i386 libpcap-dev \
      libkrb5-dev libkrb5-dev:i386 libwayland-dev libxkbcommon-dev libxkbregistry-dev && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/wine-build
COPY docker/patches/ /tmp/wine-build/patches/

RUN curl -fL --retry 3 --retry-delay 2 -o wine-10.0.tar.xz \
      https://dl.winehq.org/wine/source/10.0/wine-10.0.tar.xz && \
    tar -xf wine-10.0.tar.xz && \
    patch -d wine-10.0 -p1 --forward < patches/binutils2.44.patch && \
    patch -d wine-10.0 -p1 --forward < patches/ntdll-delayload-signed-iat-offset.patch && \
    mkdir -p build64 build32 && \
    cd build64 && ../wine-10.0/configure --enable-win64 --prefix=/opt/wine-10.0 && make -j"$(nproc)" && \
    cd ../build32 && ../wine-10.0/configure --with-wine64=../build64 --prefix=/opt/wine-10.0 && make -j"$(nproc)" && \
    make install && \
    cd ../build64 && make install && \
    /opt/wine-10.0/bin/wine --version

COPY lobby/wine_shims/ /opt/ra2ol/wine_shims/
RUN chmod +x /opt/ra2ol/wine_shims/build.sh && \
    /opt/ra2ol/wine_shims/build.sh

# ==============================================================================
# Stage 2: Build innoextract 1.10-dev (Debian's 1.9 cannot unpack Inno Setup 6.3)
# HTEsport 1.1.1.0 is packaged with Inno Setup 6.3.0.
# ==============================================================================
FROM debian:trixie AS innoextract-builder

ENV DEBIAN_FRONTEND=noninteractive
ARG INNOEXTRACT_COMMIT=6e9e34ed0876014fdb46e684103ef8c3605e382e

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates curl xz-utils cmake g++ make \
      libboost-iostreams-dev libboost-filesystem-dev libboost-date-time-dev \
      libboost-system-dev libboost-program-options-dev liblzma-dev zlib1g-dev libbz2-dev && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/innoextract-src
RUN curl -fL --retry 3 --retry-delay 2 \
      -o innoextract.tar.gz \
      "https://github.com/dscharrer/innoextract/archive/${INNOEXTRACT_COMMIT}.tar.gz" && \
    tar -xf innoextract.tar.gz --strip-components=1 && \
    mkdir build && cd build && \
    cmake -DCMAKE_BUILD_TYPE=Release -DUSE_LTO=OFF .. && \
    make -j"$(nproc)" && \
    ./innoextract --version

# ==============================================================================
# Stage 3: Runtime image (Wine 10.0 + Xvfb + noVNC + nginx + HTTP bridge + HTEsport)
# ==============================================================================
FROM debian:trixie AS runtime

ENV DEBIAN_FRONTEND=noninteractive
ENV LANG=zh_CN.UTF-8
ENV LC_ALL=zh_CN.UTF-8
ENV PATH="/opt/wine-10.0/bin:${PATH}"

RUN dpkg --add-architecture i386 && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates curl wget locales procps iproute2 p7zip-full \
      liblzma5 libboost-iostreams1.83.0 libboost-filesystem1.83.0 libboost-program-options1.83.0 \
      python3 python3-redis redis-server nginx \
      xvfb fluxbox x11vnc novnc websockify xdotool wmctrl \
      fonts-noto-cjk fonts-wqy-microhei fonts-wqy-zenhei \
      libfreetype6 libfreetype6:i386 libx11-6 libx11-6:i386 \
      libxext6 libxext6:i386 libxrender1 libxrender1:i386 \
      libxrandr2 libxrandr2:i386 libxi6 libxi6:i386 \
      libxcursor1 libxcursor1:i386 libxinerama1 libxinerama1:i386 \
      libxcomposite1 libxcomposite1:i386 libxxf86vm1 libxxf86vm1:i386 \
      libxfixes3 libxfixes3:i386 libgl1 libgl1:i386 libgl1-mesa-dri:i386 \
      libegl1 libegl1:i386 libfontconfig1 libfontconfig1:i386 \
      libgnutls30t64 libgnutls30t64:i386 libasound2t64 libasound2t64:i386 \
      libpulse0 libpulse0:i386 libdbus-1-3 libdbus-1-3:i386 \
      libudev1 libudev1:i386 libsdl2-2.0-0 libsdl2-2.0-0:i386 \
      libcups2t64 libcups2t64:i386 libkrb5-3 libkrb5-3:i386 && \
    sed -i 's/^# zh_CN.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' /etc/locale.gen && \
    locale-gen zh_CN.UTF-8 && \
    rm -rf /var/lib/apt/lists/*

COPY --from=wine-builder /opt/wine-10.0 /opt/wine-10.0
COPY --from=wine-builder /opt/ra2ol/wine_shims/i386-windows/htesport.dll /opt/ra2ol/wine_shims/i386-windows/htesport.dll
COPY --from=innoextract-builder /tmp/innoextract-src/build/innoextract /usr/local/bin/innoextract
RUN chmod +x /usr/local/bin/innoextract && innoextract --version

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
