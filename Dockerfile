# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# seizu-sandbox/1 images for Amazon Bedrock AgentCore Runtime. Two targets:
#
#   sandbox  (the default) Seizu's chat sandbox. Every input is pinned: the base
#            image and uv by digest, Python packages by hash from uv.lock.
#            Nothing is installed from apt.
#   agent    The sandbox plus what Seizu's coding agent runs: git, gh, Node.js
#            with npm, uv, and the claude, codex and opencode CLIs. Release tarballs
#            are pinned by SHA-256, the CLIs by integrity hash from
#            agent/package-lock.json, and git by a dated Debian snapshot.

ARG TARGETARCH

FROM ghcr.io/astral-sh/uv:0.13.13@sha256:b22461f453ec935bce4a4c3f81f6a0b108868936a28d19ba268187a561bb27af AS uv

# Release tarballs for the agent target, one stage per architecture so a build
# fetches only its own. A changed file fails the build at its checksum.
FROM scratch AS node-amd64
ADD --checksum=sha256:518674de2b621728a5e4486f5fb3b7d2900bb3cc4aa97969edaa463db99f9778 \
    https://nodejs.org/dist/v26.13.1/node-v26.13.1-linux-x64.tar.gz /node.tar.gz

FROM scratch AS node-arm64
ADD --checksum=sha256:80a330b35415382878df18d41afbd106ea89bfb3be0087d6608e289a14c5cc7d \
    https://nodejs.org/dist/v26.13.1/node-v26.13.1-linux-arm64.tar.gz /node.tar.gz

FROM scratch AS gh-amd64
ADD --checksum=sha256:79e7ab5db738c48777b696e374f8b428f0647debfb424f44d2f426370407fe2f \
    https://github.com/cli/cli/releases/download/v2.105.0/gh_2.105.0_linux_amd64.tar.gz /gh.tar.gz

FROM scratch AS gh-arm64
ADD --checksum=sha256:b1278c75107423d818f1937fd92cafc9e5e9b606631568f68d7fb816f5885a02 \
    https://github.com/cli/cli/releases/download/v2.105.0/gh_2.105.0_linux_arm64.tar.gz /gh.tar.gz

FROM node-${TARGETARCH} AS node
FROM gh-${TARGETARCH} AS gh

# -- sandbox -------------------------------------------------------------------

FROM python:3.15-slim-trixie@sha256:08a4c22c92b79ec821a7ad49768480039ee5b7accac3955228e75366e30abc8e AS sandbox

# The libraries sandboxed code can import (the `sandbox` group in
# pyproject.toml), wheels only, each checked against its hash in uv.lock. uv is
# mounted for the build and is not in the image.
RUN --mount=from=uv,source=/uv,target=/usr/local/bin/uv \
    --mount=type=bind,source=pyproject.toml,target=/build/pyproject.toml \
    --mount=type=bind,source=uv.lock,target=/build/uv.lock \
    --mount=type=tmpfs,target=/tmp \
    uv export --project /build --frozen --only-group sandbox --no-emit-project \
        --format requirements-txt --output-file /tmp/requirements.txt \
 && uv pip install --python /usr/local/bin/python3 --system --no-cache \
        --require-hashes --no-deps --only-binary :all: --compile-bytecode \
        --requirement /tmp/requirements.txt

# $HOME is a symlink into the workspace mount, so everything Seizu writes under
# /home/user persists between turns. The mount is attached per invocation; the
# directory here only stands in for it when the image runs without one.
RUN useradd --uid 1000 --user-group --no-create-home --home-dir /home/user --shell /bin/bash user \
 && install -d -o 1000 -g 1000 -m 0750 /mnt/workspace \
 && ln -s /mnt/workspace /home/user \
 && install -d -m 0755 /opt/seizu-sandbox

COPY --chmod=0644 sandbox/server.py sandbox/kernel.py /opt/seizu-sandbox/

ENV HOME=/home/user \
    LANG=C.UTF-8 \
    MPLBACKEND=Agg \
    MPLCONFIGDIR=/tmp/matplotlib \
    XDG_CACHE_HOME=/tmp/.cache \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PYTHONDONTWRITEBYTECODE=1

USER 1000:1000

# Fails the build if a library does not import, and builds matplotlib's font
# cache into the image instead of into every session's first plot.
RUN python3 -c "import matplotlib.pyplot, numpy, openpyxl, pandas, requests, scipy, tabulate, yaml"

LABEL com.mappedsky.seizu.sandbox-protocol="seizu-sandbox/1"
WORKDIR /
EXPOSE 8080
ENTRYPOINT ["python3", "-I", "/opt/seizu-sandbox/server.py"]

# -- agent ---------------------------------------------------------------------

FROM sandbox AS agent

USER root

# git, and the libatomic Node.js links against, from the Debian archive as it
# was at the snapshot's timestamp, so a rebuild installs the same packages. The
# lists and archives live only for this step.
ARG DEBIAN_SNAPSHOT=20261120T000000Z
RUN --mount=type=tmpfs,target=/var/lib/apt/lists \
    --mount=type=tmpfs,target=/var/cache/apt \
    printf '%s\n' \
        'Types: deb' \
        "URIs: http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT}" \
        'Suites: trixie trixie-updates' \
        'Components: main' \
        'Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg' \
        '' \
        'Types: deb' \
        "URIs: http://snapshot.debian.org/archive/debian-security/${DEBIAN_SNAPSHOT}" \
        'Suites: trixie-security' \
        'Components: main' \
        'Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg' \
        > /etc/apt/sources.list.d/debian.sources \
 && apt-get -o Acquire::Check-Valid-Until=false -o Acquire::Retries=5 update \
 && apt-get install --yes --no-install-recommends -o Acquire::Retries=5 \
        git=1:2.47.3-0+deb13u1 \
        libatomic1=14.2.0-19

RUN --mount=from=node,source=/node.tar.gz,target=/build/node.tar.gz \
    --mount=from=gh,source=/gh.tar.gz,target=/build/gh.tar.gz \
    --mount=from=uv,source=/uv,target=/build/uv \
    --mount=from=uv,source=/uvx,target=/build/uvx \
    tar -xzf /build/node.tar.gz -C /usr/local --strip-components=1 --no-same-owner \
        --exclude='*/include' --exclude='*/share' \
        --exclude='*/CHANGELOG.md' --exclude='*/README.md' --exclude='*/LICENSE' \
 && tar -xzf /build/gh.tar.gz -C /usr/local/bin --strip-components=2 --no-same-owner \
        --wildcards '*/bin/gh' \
 && install -m 0755 /build/uv /build/uvx /usr/local/bin/

# The image is the pin: the CLIs must not update themselves into something else.
ENV DISABLE_AUTOUPDATER=1 \
    OPENCODE_DISABLE_AUTOUPDATE=1 \
    NPM_CONFIG_UPDATE_NOTIFIER=false

# The CLIs, exactly as agent/package-lock.json records them. Each one's native
# binary for this platform comes from a platform package: codex's is an
# optional dependency, and the other two copy theirs into place from install
# scripts. They
# are linked into /usr/local/bin, which every shell's PATH keeps, login shells
# included. $HOME is root's for the install, or npm and the install scripts
# would write into the workspace.
COPY agent/package.json agent/package-lock.json /opt/seizu-agent/
RUN --mount=type=tmpfs,target=/root \
    HOME=/root npm ci --prefix /opt/seizu-agent --omit=dev --no-audit --no-fund --loglevel=warn \
 && ln -s /opt/seizu-agent/node_modules/.bin/claude /opt/seizu-agent/node_modules/.bin/codex \
        /opt/seizu-agent/node_modules/.bin/opencode /usr/local/bin/

USER 1000:1000

# Fails the build if a tool does not run as the image's user, or if anything
# was left in the workspace. $HOME is pointed away from the workspace so nothing
# the tools write lands in the image.
RUN --mount=type=tmpfs,target=/tmp \
    export HOME=/tmp/home \
    && git --version && gh --version && node --version && npm --version \
    && uv --version && claude --version && codex --version && opencode --version \
    && test -z "$(ls -A /mnt/workspace)"

LABEL com.mappedsky.seizu.sandbox-variant="agent"

# The default target stays the chat sandbox.
FROM sandbox
