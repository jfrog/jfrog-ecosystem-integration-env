# The Go release used to build runc (below) and installed in the image. scripts/update_versions.py bumps it.
ARG GO_TARBALL=go1.26.12.linux-amd64.tar.gz

# runc is built from source, with the Go above and a patched golang.org/x/net, instead of using the
# runc release binary: the newest release, v1.6.0, is built with Go 1.26.11 and x/net 0.63.0
# (CVE-2026-97044, -97047, -97048, -97049, -97053). It is built without the optional libpathrs
# Rust library, so runc uses its Go path handling.
# Go back to the release binary when a runc release is built with the fixed Go and x/net versions.
FROM ubuntu:24.04 AS runc-builder
ARG GO_TARBALL
ARG RUNC_VERSION=1.6.0
# The commit of the v1.6.0 tag, checked after cloning.
ARG RUNC_COMMIT=8445dfbfd07c1253fbe1264277655037e62bb1d6
ARG XNET_VERSION=0.64.0
ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get install -yq --no-install-recommends ca-certificates curl git make gcc libc6-dev pkg-config libseccomp-dev \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL "https://golang.org/dl/${GO_TARBALL}" | tar -zxC /usr/local
ENV PATH=/usr/local/go/bin:${PATH} GOTOOLCHAIN=local
RUN git clone --branch "v${RUNC_VERSION}" --depth 1 https://github.com/opencontainers/runc.git /src/runc \
    && cd /src/runc \
    && test "$(git rev-parse HEAD)" = "${RUNC_COMMIT}" \
    && go get "golang.org/x/net@v${XNET_VERSION}" \
    && go mod tidy \
    && go mod vendor \
    && make static RUNC_BUILDTAGS=-libpathrs \
    && ./runc --version \
    && go version -m runc | grep -E "^runc: go|golang.org/x/net" \
    && go version -m runc | grep -qE "golang.org/x/net[[:space:]]+v${XNET_VERSION}"

FROM ubuntu:24.04

SHELL ["/bin/bash", "-c"]
RUN useradd -ms /bin/bash frogger
WORKDIR /home/frogger
ARG JAVA_VERSION=17

# Environment variables
ENV HOME=/home/frogger
ENV JAVA_HOME=/home/frogger/.sdkman/candidates/java/current
ENV PATH=/home/frogger/.sdkman/candidates/java/current/bin:/home/frogger/.sdkman/candidates/maven/current/bin:/home/frogger/.sdkman/candidates/gradle/current/bin:/usr/local/go/bin:/home/frogger/go/bin:${PATH}
ENV M2_HOME=/home/frogger/.sdkman/candidates/maven/current

# Build time arguments
ARG APT_KEY_DONT_WARN_ON_DANGEROUS_USAGE=true
ARG DEBIAN_FRONTEND=noninteractive

# OS prerequisites + CVE patches. Single layer with apt cache stripped at the end
# so the cache doesn't bloat the image. --no-install-recommends drops doc/locale extras.
# Also remove the EXTERNALLY-MANAGED marker that Ubuntu 24.04's Python 3.12 ships:
# PEP 668 otherwise blocks `pip install` outside a venv, which is overly restrictive
# for a build-environment image where pipenv/poetry/cryptography must be installed
# system-wide and end users expect `pip` to work for ad-hoc package installs.
RUN apt-get update && apt-get -yq upgrade \
    && apt-get install -yq --no-install-recommends \
         apt-transport-https apt-utils ca-certificates curl git gettext gnupg \
         jq lsb-release python3-pip python3-venv unzip uuid zip \
    && rm -f /usr/lib/python3*/EXTERNALLY-MANAGED \
    && rm -rf /var/lib/apt/lists/*

# Node.js 24 LTS + Yarn + python symlinks. NodeSource repo is set up then nodejs installed
# in the same layer; npm cache is cleaned to keep the layer minimal.
# npm 11.19.1 (bundled with Node 24) ships undici 6.28.0 (CVE-2026-109383); it is replaced
# with the fixed 6.29.1 from the same 6.x line so npm's own API usage stays compatible.
RUN curl -sL https://deb.nodesource.com/setup_24.x | bash - \
    && apt-get install -yq --no-install-recommends nodejs \
    && npm install -g --no-fund yarn \
    && UNDICI_VERSION=6.29.1 \
    && mkdir /tmp/undici-fix \
    && (cd /tmp/undici-fix && npm pack --silent undici@${UNDICI_VERSION} && tar -xzf undici-${UNDICI_VERSION}.tgz) \
    && rm -rf /usr/lib/node_modules/npm/node_modules/undici \
    && mv /tmp/undici-fix/package /usr/lib/node_modules/npm/node_modules/undici \
    && rm -rf /tmp/undici-fix \
    && npm cache clean --force \
    && rm -rf /root/.npm /var/lib/apt/lists/* \
    && ln -sf /usr/bin/pip3 /usr/bin/pip \
    && ln -s /usr/bin/python3 /usr/bin/python

# Pipenv + Poetry. Then explicitly upgrade pip / setuptools / cryptography to
# versions past the known-vulnerable ones (CVE-2025-8869 in pip < 25.3,
# CVE-2026-133949 / XRAY-1172638 in pip < 26.2.2, which bundles a certifi with compromised certificates,
# CVE-2025-47273 in setuptools < 78.1.1, multiple CVEs in cryptography < 46.0.3).
# Finally refresh the wheels that virtualenv bundles for venv creation;
# without this, scans flag the old pip/setuptools wheel files inside
# site-packages/virtualenv/seed/wheels/embed/ even after our system upgrade.
# virtualenv also ships pip 26.0.1 (CVE-2026-133949 / XRAY-1172638) as the seed wheel for Python 3.9, the last
# pip that supports 3.9. This image has Python 3.12 only, so that wheel is deleted. The cache directories may not exist, so find errors are ignored;
# the test workflow checks that no pip 26.0.1 file is left.
# --no-cache-dir avoids baking the wheel cache into the layer.
# The *.cdx.json SBOM files shipped by pip/virtualenv list setuptools 70.3.0 (pip's build-time tool,
# not installed), and scanners report it as CVE-2025-47273, so they are deleted.
# --ignore-installed on the upgrade: Ubuntu's apt-packaged python3-pip /
# python3-setuptools / python3-cryptography deliberately omit the RECORD
# metadata, so pip cannot uninstall them to perform an upgrade. Instead we
# install the new versions fresh into /usr/local/lib/python3.12/site-packages/,
# which shadows the apt copies on sys.path.
RUN pip install --no-cache-dir --quiet pipenv poetry \
    && pip install --no-cache-dir --quiet --upgrade --ignore-installed \
         'pip>=26.2.2' 'setuptools>=78.1.1' 'cryptography>=46.0.3' \
    && virtualenv --upgrade-embed-wheels \
    && { find /usr/local/lib/python3.12/dist-packages/virtualenv "$HOME/.cache/virtualenv" "$HOME/.local/share/virtualenv" \
           -name 'pip-26.0.1-*.whl' -delete 2>/dev/null || true; } \
    && find /usr/local/lib/python3.12/dist-packages -name '*.cdx.json' -delete

# Install Go
ARG GO_TARBALL
RUN curl -fL https://golang.org/dl/${GO_TARBALL} | tar -zxC /usr/local

# Microsoft .NET SDK + Mono toolchain (NuGet, msbuild). Both apt sources are
# registered, then a single apt install + cache strip in the same layer.
# The Mono signing key is fetched from download.mono-project.com (CI-allowlisted)
# and dearmored, since keyserver.ubuntu.com is blocked and apt-key is deprecated.
# Note: Mono's apt repo does not (yet) publish a noble channel; we point at
# stable-focal, which the Mono project keeps backward-compatible for newer
# Ubuntu releases. Re-evaluate if/when Mono publishes a noble channel.
RUN curl -sL https://packages.microsoft.com/config/ubuntu/24.04/packages-microsoft-prod.deb -o packages-microsoft-prod.deb \
    && dpkg -i packages-microsoft-prod.deb && rm packages-microsoft-prod.deb \
    && curl -fsSL https://download.mono-project.com/repo/xamarin.gpg \
         | gpg --dearmor -o /usr/share/keyrings/mono-archive-keyring.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/mono-archive-keyring.gpg] https://download.mono-project.com/repo/ubuntu stable-focal main" \
         > /etc/apt/sources.list.d/mono-official-stable.list \
    && rm /etc/apt/sources.list.d/microsoft-prod.list \
    && apt-get update \
    && apt-get install -yq --no-install-recommends \
         dotnet-sdk-8.0 mono-devel \
    && rm -rf /var/lib/apt/lists/*

# NuGet CLI. The `nuget` apt package from the Mono focal repo bundles NuGet 5.7.0
# (CVE-2024-0057, CVE-2023-29337, CVE-2022-41032), so install a current nuget.exe
# and expose it as `nuget` via a mono wrapper.
ARG NUGET_VERSION=6.14.4
RUN mkdir -p /usr/local/lib/nuget \
    && curl -fsSL https://dist.nuget.org/win-x86-commandline/v${NUGET_VERSION}/nuget.exe -o /usr/local/lib/nuget/nuget.exe \
    && printf '#!/bin/sh\nexec mono /usr/local/lib/nuget/nuget.exe "$@"\n' > /usr/local/bin/nuget \
    && chmod +x /usr/local/bin/nuget

# MSBuild. The Mono `msbuild` apt package (16.10.1) bundles NuGet.Packaging/Common/Protocol 5.7.0
# and Newtonsoft.Json 8.0.3 (CVE-2024-0057 and others), so `msbuild` is served by the
# .NET SDK instead, which ships current NuGet libraries.
RUN printf '#!/bin/sh\nexec dotnet msbuild "$@"\n' > /usr/local/bin/msbuild \
    && chmod +x /usr/local/bin/msbuild

# Java JDK 17 + Maven + Gradle 9.9.2 via SDKMAN. Archives are flushed and SDKMAN
# scratch dirs removed to keep the layer small.
# Gradle 9.9.2 bundles jackson 2.22.4 and guava 33.7.2-jre, so no jar patching is needed.
# `gradle --version` confirms Gradle still starts.
RUN curl -s "https://get.sdkman.io" | bash \
    && source "/home/frogger/.sdkman/bin/sdkman-init.sh" \
    && sdk install java `sdk list java | grep -E "$JAVA_VERSION.*tem" | head -1 | awk '{print $NF}'` && java -version \
    && sdk install maven \
    && sdk install gradle 9.9.4 \
    && /home/frogger/.sdkman/candidates/gradle/current/bin/gradle --version >/dev/null \
    && sdk flush archives \
    && rm -rf /home/frogger/.sdkman/tmp /home/frogger/.sdkman/var/log

# Podman + Docker CLI. Docker apt source uses a signed-by keyring; everything
# installed in one layer with the apt cache stripped.
#
# Why runc is replaced: the runc inside containerd.io embeds an old golang.org/x/net (CVE-2026-39821 /
# XRAY-988717), and the runc v1.6.0 release binary is built with Go 1.26.11 and x/net 0.63.0. The
# runc-builder stage at the top builds v1.6.0 from source with fixed versions.
# It replaces /usr/bin/runc in the SAME layer that installs containerd.io. A COPY in a later layer only
# hides the old runc: it stays in the layer below, and the Xray watch on the jfrog-cli release bundles
# scans every layer, so it blocked the distribution of the jfrog-cli-full-v2-jf 2.138.0 image.
# scripts/check_overwritten_binaries.sh (scan workflow) fails when a later layer overwrites a binary.
RUN --mount=type=bind,from=runc-builder,source=/src/runc/runc,target=/tmp/runc \
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
         | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" \
         > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -yq --no-install-recommends \
         podman docker-ce-cli containerd.io \
    && install -m 0755 /tmp/runc /usr/bin/runc \
    && runc --version \
    && rm -rf /var/lib/apt/lists/*
