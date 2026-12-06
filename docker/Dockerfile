# srcds-arm container image (linux/arm64). Game files are downloaded on first start into /data,
# so keep /data on a volume:
#   docker build -f docker/Dockerfile -t srcds-arm .
#   docker run -d --name css --restart unless-stopped -p 27015:27015/udp -p 27015:27015/tcp \
#     -v srcds-data:/data -e SLOTS=24 -e MAP=de_dust2 srcds-arm

ARG UBUNTU=ubuntu:24.04

FROM ${UBUNTU} AS box64
ARG BOX64_VERSION=v0.4.4
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
      ca-certificates git cmake make gcc g++ python3 >/dev/null \
 && git clone -q --depth 1 --branch "${BOX64_VERSION}" https://github.com/ptitSeb/box64.git /src \
 && mkdir /src/build && cd /src/build \
 && cmake .. -DARM_DYNAREC=ON -DCMAKE_BUILD_TYPE=RelWithDebInfo -DBOX32=ON -DBOX32_BINFMT=OFF >/dev/null \
 && make -j"$(nproc)" >/dev/null \
 && make install DESTDIR=/out >/dev/null

FROM ${UBUNTU}
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
      ca-certificates curl unzip python3 procps bzip2 libicu74 >/dev/null \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --create-home --home-dir /data --shell /usr/sbin/nologin srcds
COPY --from=box64 /out/ /

ENV OPT_DIR=/opt/srcds-arm \
    ETC_DIR=/etc/srcds-arm \
    SRCDS_HOME=/data \
    DOWNLOAD_DIR=/opt/srcds-arm/downloads \
    NAME=css PORT=27015 SLOTS=24 MAP=de_dust2 ARCH=x64 BOX64_PROFILE=tuned EXTRA_ARGS=

COPY scripts/ /opt/srcds-arm/scripts/
COPY tools/ /opt/srcds-arm/tools/
COPY box64/srcds.box64rc /etc/srcds-arm/srcds.box64rc
COPY docker/entrypoint.sh /opt/srcds-arm/entrypoint.sh
RUN . /opt/srcds-arm/scripts/common.sh \
 && mkdir -p "$DOWNLOAD_DIR" /opt/srcds-arm/depotdownloader \
 && curl -fsSL --retry 3 -o /tmp/dd.zip "$DEPOTDL_URL" \
 && unzip -q /tmp/dd.zip -d /opt/srcds-arm/depotdownloader && rm /tmp/dd.zip \
 && chmod 755 /opt/srcds-arm/depotdownloader/DepotDownloader /opt/srcds-arm/scripts/* /opt/srcds-arm/entrypoint.sh \
 && : > /etc/srcds-arm/empty.box64rc

VOLUME /data
EXPOSE 27015/udp 27015/tcp
HEALTHCHECK --interval=30s --timeout=5s --start-period=600s \
  CMD python3 /opt/srcds-arm/tools/srcds_query.py info "127.0.0.1:${PORT}" --timeout 3 >/dev/null || exit 1
ENTRYPOINT ["/opt/srcds-arm/entrypoint.sh"]
