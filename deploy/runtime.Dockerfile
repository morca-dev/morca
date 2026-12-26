# morca's runtime image, ghcr.io/morca-dev/morca-runtime:<morca version>, which
# a project's image builds FROM (deploy/project.Dockerfile): morca's own
# `morca` (bin/scheduler.mojo) and `morca_maintain` (bin/morca_maintain.mojo),
# git, the CA bundles where objectstore, OpenSSL and flare look for
# them, llvm-symbolizer, and the /opt/morca layout and environment that
# deploy/hetzner and `morca aws` run. On distroless (glibc, libstdc++, CA
# certificates and tzdata, no shell), with a static busybox for `sh` and
# the tools the stacks run in it (`sys`, below). morca's CI builds and tests it on every
# pull request, pushes main's as morca-runtime:<sha> and a release PR's as
# morca-runtime:inputs-<key> (deploy/runtime/inputs.sh: the key of this
# file and what it COPYs), which a release tags <version>
# (.github/workflows/runtime-image.yml). Build it from the
# repository root:
#
#     docker build -f deploy/runtime.Dockerfile -t morca-runtime:dev .
#
# The binaries are the morca-mojo package's own (#455, docs/binaries.md):
# deploy/runtime/pixi.toml is a project that adds this checkout of
# morca-mojo, installed from its lock (deploy/runtime/lock.sh), and the
# package builds `morca` and `morca_maintain` into its bin/, so they link the
# same packages a project's pipelines do and are the binaries a project
# runs. Like the project's image, everything has line tables (-g1),
# compressed, and is built for a CPU every server of the platform has, not
# for the CPU of the machine building it (pixi.toml's package section):
# Neoverse N1 on arm64, since GitHub's arm64 runners are Neoverse N2, with
# SVE2, and Hetzner's CAX servers Neoverse N1, where an N2 binary dies with
# SIGILL (exit 132); N1 code runs on N2, V1, V2 and Graviton. x86-64-v3
# (AVX2) on amd64.
#
# The stages are ordered for the layer cache: `env` is the pixi environment
# and depends only on morca's pixi.toml, src/ and the lock; `git` takes
# nothing from it.
FROM ghcr.io/prefix-dev/pixi:0.78.0-bookworm AS env
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev git ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY pixi.toml /src/morca/pixi.toml
COPY src /src/morca/src
# At /src/project, the directory deploy/project.Dockerfile builds a project
# in, so the CA bundle paths compiled into conda's libcurl and OpenSSL are
# the same in both (below).
COPY deploy/runtime/pixi.toml deploy/runtime/pixi.lock /src/project/
WORKDIR /src/project
RUN pixi install --locked

FROM env AS build
RUN env=/src/project/.pixi/envs/default && mkdir -p /out/bin /out/share && cp pixi.lock /out/share/pixi.lock \
    && cp -L $env/bin/morca $env/bin/morca_maintain /out/bin/
# The line tables compressed, which llvm-symbolizer reads as they are.
RUN for b in /out/bin/*; do objcopy --compress-debug-sections=zlib "$b" || exit 1; done
# Only the pixi environment's libraries the binaries link or dlopen: libpq
# (postgres), flare's shims (morca ui, apps) and every tin's shim, such as
# objectstore's and the codecs' (zstd, for Iceberg writes), and libbrotlienc,
# which brotli-mojo dlopens itself, without a shim, from 0.3.0 on; and
# llvm-symbolizer, which Mojo's runtime runs to name a crash's frames, with
# what it links. Stripped of their symbol tables. Not conda's libpsl, which
# brings ICU (36 MB) and which libcurl alone links: the image has Debian's
# libpsl5. Not libsqlite3 either, which links ICU too: the image runs on
# Postgres. OpenSSL stays conda's: libcurl and libpq need 3.2. And liblake,
# which morca.tables loads (#454), from morca-mojo's lib/: not stripped,
# its line tables compressed like the binaries', so a crash inside it is
# symbolised. ldd reads the package's binaries where they're installed, not
# the copies in /out/bin: the package build gives them an rpath relative to
# themselves ($ORIGIN/../lib), which from /out/bin finds nothing, and Mojo's
# runtime (libKGENCompilerRTShared) would be left out (#455).
RUN env=/src/project/.pixi/envs/default && mkdir -p /out/lib /out/libexec \
    && cp -L $env/bin/llvm-symbolizer /out/libexec/ \
    && loaded=$(ls $env/lib/libpq.so.5 $env/lib/libflare_*.so $env/lib/lib*mojo*.so 2>/dev/null) \
    && loaded="$loaded $(ls $env/lib/libbrotlienc.so.1 2>/dev/null || true)" \
    && ldd $env/bin/morca $env/bin/morca_maintain $env/lib/liblake.so /out/libexec/* $loaded 2> /dev/null \
        | awk -v e="$env" '$3 ~ "^"e {print $3}' | grep -v -e '/libicu' -e '/libpsl' \
        | sort -u | xargs -r cp -L -t /out/lib \
    && cp -L -t /out/lib $loaded \
    && ln -s libpq.so.5 /out/lib/libpq.so \
    && for f in /out/lib/*; do [ -L "$f" ] || strip --strip-unneeded "$f" || exit 1; done \
    && cp -L $env/lib/liblake.so /out/lib/ \
    && objcopy --compress-debug-sections=zlib /out/lib/liblake.so

# git, for pipelines that clone or fetch: only the `git` binary (every
# builtin) and git-remote-https, without Perl, Tcl/Tk, gettext, Python or
# expat (Debian's git package and what it pulls in: 90 MB; this, 5 MB).
# git-remote-https has a libcurl of its own, built here and linked
# statically, with only http and https in it (#642): no libcurl.so for git in
# the image. It links OpenSSL dynamically, against Debian's 3.0 headers, and
# runs on the pixi environment's newer 3.x in /opt/morca/lib, which libpq and
# flare need anyway: one OpenSSL in the image, updated with the lock. It
# reads the CA certificates of the image's ca-certificates,
# /etc/ssl/certs/ca-certificates.crt. Nothing here comes from the pixi
# environment, so git is built again only when this stage changes.
FROM debian:bookworm-slim AS git
# The tarballs are pinned by their sha256 (git: kernel.org's sha256sums.asc;
# curl: curl.se/info, its signature checked) and fetched with retries from
# mirrors in turn: edge timeouts failed image builds (#468). Bump
# GIT_SHA256 with GIT_VERSION and CURL_SHA256 with CURL_VERSION; curl's
# security fixes reach git only through CURL_VERSION.
ARG GIT_VERSION=2.51.2
ARG GIT_SHA256=233d7143a2d58e60755eee9b76f559ec73ea2b3c297f5b503162ace95966b4e3
ARG CURL_VERSION=8.24.0
ARG CURL_SHA256=fc2186817a3966cc99567da5d7284bcd5ed0538d654a634f666ebeeeebe4b174
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl gcc make libc6-dev \
      libssl-dev zlib1g-dev xz-utils \
    && rm -rf /var/lib/apt/lists/*
RUN fetch() { f=$1 sum=$2; shift 2; \
        for u in "$@"; do \
            curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 -o "/tmp/$f" "$u/$f" \
                && echo "$sum  /tmp/$f" | sha256sum -c - && tar xJf "/tmp/$f" -C /usr/src && rm "/tmp/$f" && return; \
            rm -f "/tmp/$f"; \
        done; return 1; } \
    && fetch curl-$CURL_VERSION.tar.xz $CURL_SHA256 https://curl.se/download \
        https://github.com/curl/curl/releases/download/curl-$(echo $CURL_VERSION | tr . _) \
    && fetch git-$GIT_VERSION.tar.xz $GIT_SHA256 https://mirrors.edge.kernel.org/pub/software/scm/git \
        https://cdn.kernel.org/pub/software/scm/git https://www.kernel.org/pub/software/scm/git
RUN cd /usr/src/curl-$CURL_VERSION \
    && ./configure --prefix=/deps --disable-shared --enable-static --with-openssl --with-zlib \
        --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt --without-ca-path \
        --without-libpsl --without-libidn2 --without-nghttp2 --without-brotli --without-zstd --without-libssh2 \
        --without-librtmp --without-gssapi --disable-ldap --disable-ldaps --disable-ftp --disable-file --disable-rtsp \
        --disable-dict --disable-telnet --disable-tftp --disable-pop3 --disable-imap --disable-smb --disable-smtp \
        --disable-gopher --disable-mqtt --disable-ipfs --disable-websockets --disable-docs --disable-manual \
        CFLAGS='-O2 -ffunction-sections -fdata-sections' > /tmp/configure.log \
        || { tail -30 /tmp/configure.log; exit 1; }; \
    make -s -j"$(nproc)" -C lib install && make -s -C include install
RUN cd /usr/src/git-$GIT_VERSION \
    && make -j"$(nproc)" prefix=/opt/morca gitexecdir=/opt/morca/libexec/git \
        template_dir=/opt/morca/libexec/git/templates \
        NO_PERL=1 NO_TCLTK=1 NO_GETTEXT=1 NO_PYTHON=1 NO_EXPAT=1 NO_OPENSSL=1 NO_INSTALL_HARDLINKS=1 \
        CURL_CFLAGS='-I/deps/include -DCURL_STATICLIB' \
        CURL_LDFLAGS='-Wl,--gc-sections -L/deps/lib -lcurl -lssl -lcrypto' \
        git git-remote-http \
    && mkdir -p /opt/morca/bin /opt/morca/libexec/git/templates \
    && install -s git /opt/morca/libexec/git/git \
    && install -s git-remote-http /opt/morca/libexec/git/git-remote-https \
    && ln -s ../libexec/git/git /opt/morca/bin/git

# What the distroless base lacks, from the Debian it's built from:
# - a static busybox, for `sh`: MORCA_SECRET_FETCH runs as `sh
#   /etc/orca/secret-fetch` through `sh -c` (morca.control), and so do
#   morca's git calls (morca.config) and `morca aws`; morca-stack runs the
#   scheduler with cgroups through `/bin/sh -c 'mount -o remount,rw ... &&
#   exec setpriv ...'`, checks images with `test`, and probes the UI and
#   apps with `nc`; operators `docker exec scheduler sh`. Every applet is
#   linked where busybox puts it (/bin/sh, /usr/bin/env, ...), except
#   where a file below already is (setpriv, ldd).
# - util-linux's setpriv, at /usr/bin/setpriv: busybox's has no
#   --bounding-set, which the scheduler's cgroup start drops CAP_SYS_ADMIN
#   with. Call it by that path: busybox's sh runs its own applet for a
#   bare `setpriv` (Debian builds it standalone), whatever PATH says.
# - ldd (deploy/runtime/ldd; glibc's is bash), for the image tests.
# - the Debian libraries the binaries, git, setpriv and /opt/morca/lib link
#   that the base hasn't: libpsl5 for libcurl (see above) with what it
#   links, zlib for git, libcap-ng for setpriv. Whatever ldd resolves
#   outside /opt/morca and the base, so nothing is listed by hand.
FROM gcr.io/distroless/cc-debian12 AS base

FROM debian:bookworm-slim AS sys
RUN apt-get update && apt-get install -y --no-install-recommends busybox-static libpsl5 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=base / /base
COPY --from=build /out/lib /opt/morca/lib
COPY --from=build /out/bin /opt/morca/bin
COPY --from=build /out/libexec /opt/morca/libexec
COPY --from=git /opt/morca /opt/morca
COPY deploy/runtime/ldd /out/usr/bin/ldd
RUN t=$(cd /usr/lib && echo *-linux-gnu) && mkdir -p /out/bin /out/usr/lib/$t \
    && cp /bin/busybox /out/bin/busybox && cp "$(command -v setpriv)" /out/usr/bin/setpriv && chmod 755 /out/usr/bin/ldd \
    && for a in $(/bin/busybox --list-full); do case $a in */busybox | */setpriv | */ldd | linuxrc) continue ;; esac; \
            mkdir -p "/out/${a%/*}" && ln -s /bin/busybox "/out/$a" || exit 1; done \
    && for f in /opt/morca/bin/* /opt/morca/libexec/llvm-symbolizer /opt/morca/libexec/git/git* \
            /opt/morca/lib/*.so* /out/usr/bin/setpriv; do LD_LIBRARY_PATH=/opt/morca/lib ldd "$f" 2> /dev/null; done \
        | awk '$2 == "=>" && $3 ~ /^\// && $3 !~ /^\/opt\/morca\// {print $1, $3}' | sort -u \
        | while read -r n p; do [ -e "/base/lib/$t/$n" ] || [ -e "/base/usr/lib/$t/$n" ] \
            || cp -L "$p" "/out/usr/lib/$t/$n" || exit 1; done \
    && ls /out/usr/lib/$t && /bin/busybox | head -1 && /bin/busybox --list-full | tr '\n' ' '

FROM base
COPY --from=sys /out /
COPY --from=build /out/lib /opt/morca/lib
COPY --from=build /out/bin /opt/morca/bin
COPY --from=build /out/libexec /opt/morca/libexec
COPY --from=build /out/share /opt/morca/share
COPY --from=git /opt/morca /opt/morca
# libcurl (objectstore) and OpenSSL (flare) look for CA certificates
# under the build environment's prefix, compiled in when conda relocated
# them: /src/project/.pixi/envs/default/ssl, here and in a project's image
# alike. A fetch that hands flare $CONDA_PREFIX/ssl/cacert.pem finds the
# same bundle at /opt/morca/ssl. /opt/morca/pipelines is where a project's
# image puts its pipelines. Schedules read the base's TZif files
# (/usr/share/zoneinfo).
COPY --from=build /src/project/.pixi/envs/default/ssl /opt/morca/ssl
RUN mkdir -p /opt/morca/pipelines /src/project/.pixi/envs/default \
    && ln -s /opt/morca/ssl /src/project/.pixi/envs/default/ssl
ARG MORCA_VERSION=""
LABEL org.opencontainers.image.title="morca-runtime" org.opencontainers.image.version="${MORCA_VERSION}"
# The oldest deploy/hetzner tools (deploy/hetzner/VERSION) this morca works
# with: deploy.sh, promote.sh and up.sh read it from the registry and stop
# when they're older (#461). A project's image built FROM this one inherits
# it. Raise it, to the tools' new VERSION, when morca comes to need what
# only newer tools do (a morca-stack command, a setting); it is never above
# deploy/hetzner/VERSION (scripts/hetzner-version.sh). 0.34.0: the tools
# that pass HANDOVER_WAIT_SECONDS to the scheduler (#397).
LABEL dev.morca.hetzner-min="0.34.0"
# postgres.mojo and flare find what they dlopen under $CONDA_PREFIX/lib.
ENV CONDA_PREFIX=/opt/morca LD_LIBRARY_PATH=/opt/morca/lib PATH=/opt/morca/bin:/opt/morca/pipelines:/usr/bin:/bin \
    LLVM_SYMBOLIZER_PATH=/opt/morca/libexec/llvm-symbolizer GIT_EXEC_PATH=/opt/morca/libexec/git
ENTRYPOINT ["/opt/morca/bin/morca"]
