# ---------------------------------------------------------------------------
# Stage 1: the microVM for 'ccd --dind=vm'
# ---------------------------------------------------------------------------
# A minimal Alpine guest (kernel + initramfs + root disk) that runs dockerd. 'ccd --dind=vm'
# boots it with QEMU inside the (unprivileged) ccd container, so the containers Claude starts
# live behind a real kernel boundary instead of on a --privileged daemon. Built as its own
# stage so none of the Alpine tooling ends up in the final image — only the three artifacts
# in /out are copied over (see the end of the file).
#
# The root disk is built with 'mkfs.ext4 -d' (no loop mount needed, so this works in an
# unprivileged build) and shipped as a compressed qcow2. At runtime QEMU opens it with
# snapshot=on: the guest root starts clean every session, while /var/lib/docker lives on a
# separate data disk in a volume.
FROM alpine:3.24 AS ccd-vm
RUN set -eux; \
    apk add --no-cache e2fsprogs qemu-img; \
    R=/rootfs; \
    mkdir -p "$R/etc/apk"; \
    cp -r /etc/apk/keys /etc/apk/repositories "$R/etc/apk/"; \
    apk add --root "$R" --initdb --no-cache \
      alpine-base linux-virt e2fsprogs docker docker-openrc qemu-guest-agent; \
    # Boot services. --initdb leaves every runlevel empty, so we wire them up ourselves.
    for s in devfs dmesg mdev hwdrivers; do ln -s "/etc/init.d/$s" "$R/etc/runlevels/sysinit/$s"; done; \
    for s in modules sysctl hostname bootmisc fsck root localmount networking cgroups; do \
      ln -s "/etc/init.d/$s" "$R/etc/runlevels/boot/$s"; done; \
    for s in qemu-guest-agent docker local; do ln -s "/etc/init.d/$s" "$R/etc/runlevels/default/$s"; done; \
    for s in mount-ro killprocs savecache; do ln -s "/etc/init.d/$s" "$R/etc/runlevels/shutdown/$s"; done; \
    echo ccd-vm > "$R/etc/hostname"; \
    printf 'auto lo\niface lo inet loopback\n\nauto eth0\niface eth0 inet dhcp\n' > "$R/etc/network/interfaces"; \
    # vda = root (snapshot), vdb = docker data (volume).
    printf '%s\n' \
      '/dev/vda / ext4 rw,relatime 0 0' \
      '/dev/vdb /var/lib/docker ext4 rw,relatime,nofail 0 2' \
      > "$R/etc/fstab"; \
    mkdir -p "$R/var/lib/docker"; \
    printf '9pnet_virtio\n9p\n' >> "$R/etc/modules"; \
    # 'workdir' = the repo via 9p, mounted at the same path as in the ccd container (its real
    # path on the host, base64 in ccd.workdir= on the kernel command line), so bind mounts
    # of it just work. A boot service, so it is there before dockerd starts.
    printf '%s\n' \
      '#!/sbin/openrc-run' \
      'description="Mount the ccd working directory (9p)"' \
      'depend() { need localmount; before docker; }' \
      'start() {' \
      '  enc="$(tr " " "\n" < /proc/cmdline | sed -n "s/^ccd\.workdir=//p")"' \
      '  d="$(printf %s "${enc:-L3dvcmtkaXI=}" | base64 -d)"' \
      '  ebegin "Mounting $d"' \
      '  mkdir -p "$d" && mount -t 9p -o trans=virtio,version=9p2000.L,msize=524288 workdir "$d"' \
      '  eend $?' \
      '}' \
      > "$R/etc/init.d/ccd-workdir"; \
    chmod 0755 "$R/etc/init.d/ccd-workdir"; \
    ln -s /etc/init.d/ccd-workdir "$R/etc/runlevels/boot/ccd-workdir"; \
    # The Docker API is published on TCP inside the guest; QEMU forwards it to 127.0.0.1:2375
    # in the ccd container only. Plain TCP is fine here: nothing outside the VM and the ccd
    # container can reach it.
    printf 'DOCKER_OPTS="-H unix:///var/run/docker.sock -H tcp://0.0.0.0:2375 --tls=false"\n' \
      >> "$R/etc/conf.d/docker"; \
    # The guest agent is how ccd shuts the VM down cleanly (unmounting the data disk) when
    # the session ends. Not the ACPI power button: arm64's 'virt' machine signals that via
    # gpio-keys, which Alpine's linux-virt doesn't ship.
    printf 'virtio_console\n' >> "$R/etc/modules"; \
    # Mirror dockerd's log to the serial console: ccd watches that file, so it can fail
    # fast — and show why — when the daemon in the VM doesn't come up.
    printf '#!/bin/sh\ntail -n +1 -F /var/log/docker.log > /dev/console 2>&1 &\n' \
      > "$R/etc/local.d/docker-console.start"; \
    chmod 0755 "$R/etc/local.d/docker-console.start"; \
    # No logins on the guest: drop the gettys, the serial console is only a log.
    sed -i -e '/getty/d' "$R/etc/inittab"; \
    kver="$(ls "$R/lib/modules")"; \
    chroot "$R" mkinitfs -o /boot/initramfs-virt "$kver"; \
    mkdir -p /out; \
    cp "$R/boot/vmlinuz-virt" "$R/boot/initramfs-virt" /out/; \
    rm -rf "$R/boot"/* "$R/var/cache/apk"/*; \
    mkfs.ext4 -q -L ccd-vm-root -d "$R" /out/root.img 1G; \
    qemu-img convert -c -O qcow2 /out/root.img /out/root.qcow2; \
    rm /out/root.img; \
    # mkinitfs writes the initramfs 0600; QEMU runs as 'claude' and has to read it.
    chmod 0644 /out/*; \
    ls -la /out

FROM ubuntu:26.04

ARG DEBIAN_FRONTEND=noninteractive

# Base + tooling that Claude Code often expects
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl wget ca-certificates gnupg \
    git git-lfs \
    ripgrep fd-find fzf jq \
    less vim nano \
    unzip zip tar \
    skopeo \
    python3 python3-pip python3-venv pipx \
    build-essential pkg-config \
    python3-yaml python3-requests python3-jinja2 python3-dateutil \
    python3-toml python3-bs4 python3-lxml python3-tabulate \
    python3-rich python3-pytest python3-pytest-xdist python3-cryptography \
    python3-numpy python3-pandas python3-matplotlib \
    sudo openssh-client \
    bash-completion \
    gosu \
    iptables uidmap \
    tzdata \
    bind9-dnsutils \
    && rm -rf /var/lib/apt/lists/*

# GitHub CLI from GitHub's own apt repository (cli.github.com) rather than Ubuntu's archive,
# which freezes gh at whatever version the release shipped with and so misses newer
# subcommands and API changes. The repo's 'stable' suite is the same for every Ubuntu
# codename. As with the other 'latest' tools, the newest version is picked up whenever this
# layer is rebuilt: on 'ccd --rebuild' or the periodic max-age rebuild.
RUN set -eux; \
    install -d -m 0755 /etc/apt/keyrings; \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
      -o /etc/apt/keyrings/githubcli-archive-keyring.gpg; \
    chmod 0644 /etc/apt/keyrings/githubcli-archive-keyring.gpg; \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends gh; \
    # Fail the build if apt picked Ubuntu's own (older) package after all.
    apt-cache policy gh | grep -A1 -F '***' | grep -q cli.github.com; \
    rm -rf /var/lib/apt/lists/*; \
    gh --version

# Ubuntu marks its Python as "externally managed" (PEP 668), which makes a plain
# 'pip install X' abort with an error instead of installing. In a throwaway container
# there is nothing to protect: we enable break-system-packages so Claude can install
# missing libraries itself.
RUN printf '[global]\nbreak-system-packages = true\n' > /etc/pip.conf

# fd is called 'fdfind' on Ubuntu -> alias it to 'fd'
RUN ln -s "$(which fdfind)" /usr/local/bin/fd

# uv/uvx: skills (BMAD among others) invoke scripts with 'uv run', which fails without uv
# and had to be rewritten to 'python3' by hand. Ubuntu doesn't package uv (yet), hence no
# apt line above; we pull it as a wheel from PyPI instead of via astral.sh's 'curl | sh'
# script. A root install lands in /usr/local/bin, so *every* user has it on PATH.
# Requires the break-system-packages setting from /etc/pip.conf above.
RUN pip3 install --root-user-action=ignore uv \
    && uv --version && uvx --version

# Docker binaries + compose and buildx plugins. Needed to run tests from inside the container
# that start containers themselves (testcontainers, docker compose, ...). We install both the
# client (for DooD mode with the host socket) and the daemon binaries dockerd/containerd/
# runc (for DinD mode with its own daemon in the container). The static binaries are
# independent of the Ubuntu codename in the Docker apt repo. Without buildx, 'docker build'
# falls back to the deprecated legacy builder, and fails outright under DOCKER_BUILDKIT=1.
ARG DOCKER_VERSION=27.5.1
ARG COMPOSE_VERSION=2.32.4
ARG BUILDX_VERSION=0.39.1
RUN set -eux; \
    arch="$(uname -m)"; \
    case "$arch" in \
      x86_64) goarch=amd64 ;; \
      aarch64) goarch=arm64 ;; \
      *) echo "no buildx build for $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://download.docker.com/linux/static/stable/${arch}/docker-${DOCKER_VERSION}.tgz" -o /tmp/docker.tgz; \
    tar -xzf /tmp/docker.tgz -C /tmp; \
    install -m 0755 /tmp/docker/* /usr/local/bin/; \
    rm -rf /tmp/docker /tmp/docker.tgz; \
    mkdir -p /usr/local/lib/docker/cli-plugins; \
    curl -fsSL "https://github.com/docker/compose/releases/download/v${COMPOSE_VERSION}/docker-compose-linux-${arch}" \
      -o /usr/local/lib/docker/cli-plugins/docker-compose; \
    chmod 0755 /usr/local/lib/docker/cli-plugins/docker-compose; \
    curl -fsSL "https://github.com/docker/buildx/releases/download/v${BUILDX_VERSION}/buildx-v${BUILDX_VERSION}.linux-${goarch}" \
      -o /usr/local/lib/docker/cli-plugins/docker-buildx; \
    chmod 0755 /usr/local/lib/docker/cli-plugins/docker-buildx; \
    docker buildx version

# Node.js LTS (required for Claude Code)
RUN curl -fsSL https://deb.nodesource.com/setup_lts.x | bash - \
    && apt-get install -y nodejs \
    && rm -rf /var/lib/apt/lists/*

# Claude Code + commonly used CLI helpers
RUN npm install -g @anthropic-ai/claude-code yarn pnpm \
    && npm cache clean --force

# Disable the auto-updater. Claude Code is installed globally as root here
# (/usr/lib/node_modules is owned by root), while the session runs as 'claude'
# — that user may not write in the npm prefix, which yields "Auto-update failed: no write
# permission to npm prefix". In a --rm container an update would be lost anyway;
# refresh the image with 'ccd --rebuild'.
ENV DISABLE_AUTOUPDATER=1

# ubuntu:26.04 already has an 'ubuntu' user on uid 1000 -> rename it to claude
RUN usermod -l claude -d /home/claude -m ubuntu \
    && groupmod -n claude ubuntu \
    && echo "claude ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers

# Chromium for browser work in the container: screenshots of a local dev server,
# HTML/PDF rendering and e2e tests (Playwright/Puppeteer). Ubuntu ships chromium only as a
# snap stub (chromium-browser 2:1snap1), which doesn't work in a container; Google's
# google-chrome .deb in turn only exists for amd64, while this image is also built on arm64
# (Colima/Apple Silicon). Playwright does host Chromium builds for both architectures, and
# '--with-deps' installs the required system libs right away.
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright
RUN set -eux; \
    npm install -g playwright; \
    apt-get update; \
    playwright install --with-deps chromium; \
    rm -rf /var/lib/apt/lists/*; \
    npm cache clean --force; \
    chown -R claude:claude "$PLAYWRIGHT_BROWSERS_PATH"

# Chromium's own sandbox doesn't work in this container (the user-namespace sandbox is
# blocked by the host's seccomp/AppArmor -> "No usable sandbox!") and /dev/shm is only
# 64 MB by default, which makes tabs crash at random. The wrapper sets those two flags for
# every invocation, so 'chromium' and everything following CHROME_PATH just works.
RUN set -eux; \
    chrome_bin="$(find "$PLAYWRIGHT_BROWSERS_PATH" -maxdepth 3 -type f -name chrome -path '*chrome-linux*' | head -n1)"; \
    test -n "$chrome_bin"; \
    printf '#!/bin/sh\nexec %s --no-sandbox --disable-dev-shm-usage "$@"\n' "$chrome_bin" > /usr/local/bin/chromium; \
    chmod 0755 /usr/local/bin/chromium; \
    ln -s /usr/local/bin/chromium /usr/local/bin/chrome; \
    ln -s /usr/local/bin/chromium /usr/local/bin/google-chrome; \
    chromium --headless --dump-dom about:blank > /dev/null

# chromedriver for Selenium (Playwright doesn't need it: it talks CDP to the browser
# directly). The driver has to match the browser version exactly, so we take it from
# Chrome for Testing for the version Playwright installed above; unlike the google-chrome
# .deb, Chrome for Testing does publish a linux-arm64 build. chromedriver starts the
# 'chromium' wrapper, so --no-sandbox/--disable-dev-shm-usage apply there as well.
RUN set -eux; \
    version="$(chromium --version | grep -oE '[0-9]+(\.[0-9]+){3}')"; \
    case "$(uname -m)" in x86_64) plat=linux64 ;; aarch64) plat=linux-arm64 ;; esac; \
    curl -fsSL "https://storage.googleapis.com/chrome-for-testing-public/${version}/${plat}/chromedriver-${plat}.zip" -o /tmp/chromedriver.zip; \
    unzip -q /tmp/chromedriver.zip -d /tmp; \
    install -m 0755 "/tmp/chromedriver-${plat}/chromedriver" /usr/local/bin/chromedriver; \
    rm -rf /tmp/chromedriver.zip "/tmp/chromedriver-${plat}"; \
    chromedriver --version

# This way Puppeteer/Playwright projects no longer have to download their own browser.
ENV CHROME_PATH=/usr/local/bin/chromium \
    CHROME_BIN=/usr/local/bin/chromium \
    PUPPETEER_EXECUTABLE_PATH=/usr/local/bin/chromium \
    PUPPETEER_SKIP_DOWNLOAD=1 \
    CHROMEDRIVER_PATH=/usr/local/bin/chromedriver \
    SE_CHROMEDRIVER=/usr/local/bin/chromedriver

USER claude
ENV HOME=/home/claude
# By default Claude stores its main config as ~/.claude.json (a separate file in the
# home directory), while 'ccd' only mounts ~/.claude. That made .claude.json get lost on
# every '--rm' run ("configuration file not found"). CLAUDE_CONFIG_DIR moves
# .claude.json (and projects/sessions/backups) *into* the mounted directory, so everything is persistent.
ENV CLAUDE_CONFIG_DIR="${HOME}/.claude"
ENV SDKMAN_DIR="${HOME}/.sdkman"

# Install SDKMAN
RUN curl -fsSL "https://get.sdkman.io?rcupdate=false" | bash

# GraalVM (full JDK + native-image) and Maven via SDKMAN
ENV GRAAL_MAJOR=25

# SDKMAN identifiers are parsed out of the last column of 'sdk list java'; a plain grep on
# the version number no longer works since GraalVM switched its scheme (JDK 21 was
# '21.0.12-graal', JDK 25 is '25.3.4+1.r25-graal'). The '-graal$' anchor keeps GraalVM CE
# ('-graalce') out of the list.
# We don't just take the newest version: it is sometimes listed but not (yet)
# installable for this platform ("... is not available"), which made the build fail.
# So we walk through all GraalVM candidates of this major version (newest first) and
# keep going until one installs successfully.
RUN bash -lc 'source "${SDKMAN_DIR}/bin/sdkman-init.sh" && \
    listing=$(sdk list java) && \
    candidates=$(printf "%s\n" "$listing" | sed -E "s/.*\| *//; s/ +$//" \
      | grep -E "^${GRAAL_MAJOR}[.+][^ ]*-graal$" | sort -Vru || true) && \
    echo "GraalVM candidates (newest first): $candidates" && \
    installed="" && \
    for v in $candidates; do \
      echo ">> Attempting to install $v" && \
      if sdk install java "$v"; then \
        installed="$v"; \
        echo ">> Succeeded: $v"; \
        break; \
      fi; \
      echo ">> $v not available, trying next candidate..."; \
    done && \
    if [ -z "$installed" ]; then \
      echo "!! No GraalVM $GRAAL_MAJOR version could be installed; graal entries seen:" >&2; \
      printf "%s\n" "$listing" | grep -i graal >&2 || true; \
      exit 1; \
    fi && \
    sdk default java "$installed" && \
    sdk flush archives && sdk flush temp'

RUN bash -lc 'source "${SDKMAN_DIR}/bin/sdkman-init.sh" && \
    echo "Installing: maven" && \
    sdk install maven && \
    sdk flush archives && sdk flush temp'

# Make sure the SDKMAN init is loaded in every *interactive* shell (for the 'sdk' function, among others).
RUN echo 'source "${SDKMAN_DIR}/bin/sdkman-init.sh"' >> "${HOME}/.bashrc"

# Put Java/Maven firmly on PATH via the image ENV. Normally SDKMAN only puts them on PATH via
# the ~/.bashrc line above, but Ubuntu's .bashrc bails out at the top with a guard
# (case $- in *i*) ;; *) return) for non-interactive shells. The entrypoint starts Claude
# with 'bash -lc' (login, but NOT interactive) and Claude Code runs its Bash tool
# non-interactively too — in both cases the SDKMAN init is never reached, which meant
# 'java'/'mvn'/'native-image' weren't found ("no local Maven/JDK"). Via the
# 'current' symlinks (which SDKMAN creates for the default candidate) *every* process now
# inherits them, regardless of which shell init runs.
ENV JAVA_HOME="${SDKMAN_DIR}/candidates/java/current"
ENV MAVEN_HOME="${SDKMAN_DIR}/candidates/maven/current"
ENV PATH="${JAVA_HOME}/bin:${MAVEN_HOME}/bin:${PATH}"

# The entrypoint runs as root, maps 'claude' to the host uid/gid (if provided)
# and then drops privileges with gosu.
USER root

# Clipboard tools for the clipboard bridge (see entrypoint.sh). Only the *fallback* path
# needs these — the bridge itself talks to the host, so this is for the case where someone
# passes a real DISPLAY into the container instead. Kept in its own late layer rather than
# in the apt block at the top: touching that first RUN invalidates the whole cache, and a
# rebuild of this image means downloading GraalVM and Chromium all over again.
# libxtst6 (X Test extension) rides along in the same layer: Java AWT (java.awt.Robot,
# non-headless Swing/AWT) refuses to load libawt_xawt.so without it.
# zlib1g-dev likewise: GraalVM's native-image links against libz and fails with
# "It appears as though libz:.a is missing" without the headers/static lib.
RUN apt-get update && apt-get install -y --no-install-recommends \
    xclip wl-clipboard \
    libxtst6 \
    zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

# gitleaks, to scan a repo for committed secrets ('gitleaks git', 'gitleaks dir').
# Ubuntu does package it, but lags far behind upstream and its rule set is what matters
# here, so we pull the release binary and check it against the published checksums.
# Late, separate layer for the same cache reason as the clipboard tools above.
# 'latest' is resolved through GitHub's /releases/latest redirect (not the API, which is
# rate-limited). Like Claude Code itself, it is only re-resolved when this layer is rebuilt,
# i.e. on 'ccd --rebuild' or the periodic max-age rebuild. Pin with
# '--build-arg GITLEAKS_VERSION=8.30.1'.
ARG GITLEAKS_VERSION=latest
RUN set -eux; \
    version="${GITLEAKS_VERSION#v}"; \
    if [ "$version" = latest ]; then \
      tag_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/gitleaks/gitleaks/releases/latest)"; \
      version="${tag_url##*/v}"; \
      echo "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; \
    fi; \
    case "$(uname -m)" in \
      x86_64) arch=x64 ;; \
      aarch64) arch=arm64 ;; \
      *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;; \
    esac; \
    base="https://github.com/gitleaks/gitleaks/releases/download/v${version}"; \
    tarball="gitleaks_${version}_linux_${arch}.tar.gz"; \
    cd /tmp; \
    curl -fsSLO "${base}/${tarball}"; \
    curl -fsSL "${base}/gitleaks_${version}_checksums.txt" | grep " ${tarball}\$" | sha256sum -c -; \
    tar -xzf "$tarball" gitleaks; \
    install -m 0755 gitleaks /usr/local/bin/gitleaks; \
    rm -f "$tarball" gitleaks; \
    gitleaks version

# Mistral Vibe, Mistral's coding agent CLI ('vibe'); started by the 'vibed' wrapper, which is
# ccd under another name. Installed the way upstream recommends ('uv tool install'), but
# into /opt with the launcher in /usr/local/bin, so the 'claude' user (any uid) can run it.
# Only for this RUN: as image ENV those UV_TOOL_* paths would also send claude's own
# 'uv tool install' into root-owned /opt. Ubuntu's Python 3 satisfies Vibe's >=3.12; should
# uv still want its own interpreter, UV_PYTHON_INSTALL_DIR keeps that out of /root as well.
# Late, separate layer for the same cache reason as above; refreshed on 'ccd --rebuild' and
# the periodic max-age rebuild. Pin with '--build-arg MISTRAL_VIBE_VERSION=3.1.0'.
ARG MISTRAL_VIBE_VERSION=latest
RUN set -eux; \
    spec=mistral-vibe; \
    [ "$MISTRAL_VIBE_VERSION" = latest ] || spec="mistral-vibe==${MISTRAL_VIBE_VERSION}"; \
    UV_TOOL_DIR=/opt/uv/tools UV_TOOL_BIN_DIR=/usr/local/bin UV_PYTHON_INSTALL_DIR=/opt/uv/python \
      UV_CACHE_DIR=/tmp/uv-cache uv tool install "$spec"; \
    rm -rf /tmp/uv-cache /root/.vibe; \
    vibe --version
# Vibe's daily update check offers 'uv tool upgrade', which can't work here: the tool lives
# in root-owned /opt and a --rm container would lose the upgrade anyway. Same story as
# Claude Code's auto-updater above — 'ccd --rebuild' is the update path.
ENV VIBE_ENABLE_UPDATE_CHECKS=false

# gh-stack, GitHub's extension for stacked pull requests ('gh stack init|add|submit|...').
# gh keeps extensions per user under ~/.local/share/gh/extensions, so it is installed as
# 'claude' (gosu, since this part of the file runs as root); the entrypoint's chown of the
# home directory keeps it usable when the uid is remapped to the host's. Home is not a
# volume, so an extension installed by hand in a session would be gone on the next start.
# Late, separate layer for the same cache reason as above; refreshed on 'ccd --rebuild' and
# the periodic max-age rebuild. Pin with '--build-arg GH_STACK_VERSION=v0.3.0'.
ARG GH_STACK_VERSION=latest
RUN set -eux; \
    pin=""; \
    [ "$GH_STACK_VERSION" = latest ] || pin="--pin=${GH_STACK_VERSION}"; \
    gosu claude gh extension install github/gh-stack $pin; \
    gosu claude gh stack --help > /dev/null; \
    # Not 'gh extension list': that one wants a login. The manifest shows the version.
    cat /home/claude/.local/share/gh/extensions/gh-stack/manifest.yml

# gh-actions-lock, GitHub's extension that writes and verifies the Actions dependency
# lockfile ('gh actions-lock'), pinning every action a workflow uses to an exact commit.
# Installed as 'claude' for the same reasons as gh-stack above. Pin with
# '--build-arg GH_ACTIONS_LOCK_VERSION=v0.5.1'.
ARG GH_ACTIONS_LOCK_VERSION=latest
RUN set -eux; \
    pin=""; \
    [ "$GH_ACTIONS_LOCK_VERSION" = latest ] || pin="--pin=${GH_ACTIONS_LOCK_VERSION}"; \
    gosu claude gh extension install github/gh-actions-lock $pin; \
    gosu claude gh actions-lock --help > /dev/null; \
    cat /home/claude/.local/share/gh/extensions/gh-actions-lock/manifest.yml

# QEMU for 'ccd --dind=vm' (only the system emulator for this image's own architecture),
# plus the guest from the 'ccd-vm' stage. e2fsprogs formats the VM's Docker data disk on
# first use. Late layers for the same cache reason as above.
RUN set -eux; \
    case "$(uname -m)" in \
      x86_64)  qemu=qemu-system-x86 ;; \
      aarch64) qemu=qemu-system-arm ;; \
      *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;; \
    esac; \
    apt-get update; \
    apt-get install -y --no-install-recommends "$qemu" e2fsprogs; \
    rm -rf /var/lib/apt/lists/*
COPY --from=ccd-vm /out/ /opt/ccd-vm/

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

WORKDIR /workdir
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
