# TL npm factory builder — linux-x64, glibc (UBI8), Node 20 (default) + Node 22 (side) + Go + Rust.
# Used by Konflux build-npm-package tasks; onboarder recipes run via build-npm-package.
# Keep ARG BASEIMAGE in sync with baseimage.lock.
ARG BASEIMAGE=registry.access.redhat.com/ubi8/ubi@sha256:bd097b288df365aec7bad694c87036534ce94d1a4974c943f417f757f8eb2ac4
# Syft: Red Hat tech-preview image (SPDX SBOM; pin intentionally).
ARG SYFT_IMAGE=registry.redhat.io/rh-syft-tech-preview/syft-rhel9:1.29.0-1756223792@sha256:15ed82f0b5311a570ccb8ea02135d9776c6d61e545c51b256b3fc5b5db20ba67

FROM ${SYFT_IMAGE} AS syft-bin

FROM ${BASEIMAGE} AS tools

LABEL maintainer="Red Hat Trusted Libraries"
LABEL io.k8s.description="npm TL factory builder (Node 20+22, Go, Rust, cmake, glibc)"
LABEL org.opencontainers.image.source="https://github.com/calungaproject/plumbing"

ENV LC_ALL=en_US.UTF-8 \
    LANG=en_US.UTF-8 \
    LANGUAGE=en_US.UTF-8 \
    NODE_ENV=production \
    NPM_CONFIG_UPDATE_NOTIFIER=false \
    NPM_BUILDER_NODE_ROOT=/opt/nodejs

RUN dnf -y module enable nodejs:20 && \
    dnf -y module enable python39:3.9 && \
    dnf -y install \
        --setopt install_weak_deps=0 \
        glibc-langpack-en \
        nodejs \
        npm \
        git \
        golang \
        python3 \
        python3-pip \
        python39 \
        ca-certificates \
        tar \
        gzip \
        xz \
        jq \
        which \
        findutils \
        grep \
        patch \
        make \
        cmake \
        gcc \
        gcc-c++ \
        pkg-config \
        openssl-devel \
        && dnf clean all \
        && rm -rf /var/cache/dnf

# Side-by-side Node 22 (AppStream module via installroot; default PATH stays Node 20).
# Node 22's bundled node-gyp needs Python >=3.8 (walrus); select-builder-node points
# npm_config_python at python3.9 when major 22 is selected.
COPY build_scripts/install-nodejs-side.sh /tmp/install-nodejs-side.sh
RUN chmod +x /tmp/install-nodejs-side.sh && \
    /tmp/install-nodejs-side.sh 22 && \
    rm -f /tmp/install-nodejs-side.sh && \
    dnf clean all && \
    rm -rf /var/cache/dnf

# gcc-toolset pin: edit gcc-toolset.lock only (single source of truth).
COPY gcc-toolset.lock build_scripts/install-gcc-toolset.sh /tmp/
RUN chmod +x /tmp/install-gcc-toolset.sh && \
    /tmp/install-gcc-toolset.sh && \
    rm -f /tmp/install-gcc-toolset.sh /tmp/gcc-toolset.lock && \
    dnf clean all && \
    rm -rf /var/cache/dnf

# Rust version pin: edit rust-toolset.lock only (single source of truth).
COPY rust-toolset.lock build_scripts/install-rust-toolset.sh /tmp/
RUN chmod +x /tmp/install-rust-toolset.sh && \
    /tmp/install-rust-toolset.sh && \
    rm -f /tmp/install-rust-toolset.sh /tmp/rust-toolset.lock && \
    dnf clean all && \
    rm -rf /var/cache/dnf

COPY --from=syft-bin /usr/local/bin/syft /usr/local/bin/syft

RUN useradd -m -u 1001 -s /bin/bash builder

##########################
# UNIT TESTS (must pass)
##########################
FROM tools AS test
COPY scripts /src/scripts
COPY tests /src/tests
RUN chmod +x /src/scripts/* /src/tests/*.sh \
    && /src/tests/run_tests.sh \
    && touch /tmp/npm-builder-tests-ok

##########################
# ASSEMBLE THE FINAL IMAGE
##########################
FROM tools
# Gate the final image on the unit-test stage.
COPY --from=test /tmp/npm-builder-tests-ok /tmp/npm-builder-tests-ok

COPY --chmod=755 scripts/shasum /usr/local/bin/shasum
COPY --chmod=755 scripts/build-npm-package scripts/build-npm-packages scripts/collect-npm-artifacts scripts/collect-npm-package-outputs scripts/generate-npm-sbom scripts/generate-npm-cdx scripts/verify-npm-sbom scripts/assess-npm-compliance scripts/lookup-npm-tl-compliance scripts/record-npm-packages-built scripts/npm-workdir-load.sh scripts/npm-publish-pulp scripts/select-builder-node scripts/apply-publish-version-override scripts/reattach-npm-cdx scripts/flush-npm-priority-queue scripts/enqueue-npm-priority-dead-letter scripts/record-npm-factory-resolve /usr/local/bin/
COPY --chmod=644 scripts/npm-workdir-env.sh scripts/lib/npm-sbom-identity.sh scripts/lib/npm-sbom-identity.jq scripts/lib/configure-git-auth.sh scripts/lib/write_npm_cdx.py scripts/lib/spdx_license_ids.json scripts/lib/dual-registry-proxy.js scripts/lib/dual-registry-proxy.sh scripts/lib/npm-priority-common.sh /usr/local/lib/npm-builder/
ENV NPM_BUILDER_LIB=/usr/local/lib/npm-builder

# gcc-toolset + rust-toolset + llvm-toolset under /opt/rh/* — node-gyp uses CC/CXX.
# GCC_TOOLSET must match gcc-toolset.lock (currently 14).
ENV GCC_TOOLSET_ROOT=/opt/rh/gcc-toolset-14/root \
    CC=/opt/rh/gcc-toolset-14/root/usr/bin/gcc \
    CXX=/opt/rh/gcc-toolset-14/root/usr/bin/g++ \
    PATH="/opt/rh/gcc-toolset-14/root/usr/bin:/opt/rh/rust-toolset/root/usr/bin:/opt/rh/llvm-toolset/root/usr/bin:/usr/local/bin:${PATH}"

WORKDIR /work
USER builder

CMD ["bash"]
