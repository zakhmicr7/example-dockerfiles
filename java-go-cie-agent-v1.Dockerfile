# Copyright 2022 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# CIE AGENT - JAVA+GO+BUILD TOOLS

# Usage: Used to run CIE builds for harness-core compilation, test
# Test image locally by running this command:
#
# $ docker build \
#     -f Dockerfile-java-go-cie-agent" \
#     -t <tag> \
#     .

# Hardened base: openjdk 17 (-dev tag: this is a CI agent image that needs a shell and apk).
FROM pkg.harness.io/ymqymgu2ndutnzqyzs00ot/hhi-images-mmkbs8/openjdk:17.0.21.1-dev@sha256:3d7835f7437c5bad6e48f120ae008c302eb3ec82a34cffa0864e24eafb156505

# The original image ran as root; the hardened base's user is uid 1000.
USER root

RUN mkdir -p /deployments

# JAVA_APP_DIR is used by run-java.sh for finding the binaries
ENV JAVA_APP_DIR=/deployments \
    JAVA_MAJOR_VERSION=17

# Add run script as /deployments/run-java.sh and make it executable
COPY run-java.sh /deployments/
RUN chmod 755 /deployments/run-java.sh

# glibc-locale-en ships en_US.UTF-8 (already in the base, kept explicit below)
ENV LC_ALL en_US.UTF-8
ENV CC /usr/bin/gcc
ENV CXX /usr/bin/g++

# Package substitutions (microdnf/yum -> apk from the hardened catalogue):
# - yum, yum-utils, redhat-rpm-config and the docker/mongo/google yum repos: dropped (rpm package manager tooling)
# - nodejs -> nodejs-16 (+ npm-10), python -> python-3.10 (already provides `python`; python-as-3.10 conflicts with it)
# - gcc, gcc-c++ -> gcc-11-default (keeps gcc 11 line); glibc-devel -> glibc-dev; zlib-devel -> zlib-dev
# - rpm-build -> rpm; mongodb-org-shell -> mongo-7.0 (`mongo` shell); google-cloud-cli -> google-cloud-sdk
# - docker-ce, docker-ce-cli, containerd.io, docker-compose-plugin -> docker-29 (cli, dockerd, compose, buildx), containerd-2
# - bazel (bazelisk download), kubectl, helm, maven, go downloads -> catalogue packages
# - GNU tools and tools the original image shipped: coreutils, findutils, grep, sed, gawk, gnutar, gzip, diffutils, util-linux-misc, procps, etc.
# - sonar-scanner download: no catalogue package, dropped
##TODO: google-cloud-cli can be removed, update pipelines for the same
RUN apk add --no-cache \
        nodejs-16 npm-10 python-3.10 \
        mongo-7.0 google-cloud-sdk \
        autoconf binutils gdb glibc-dev zlib-dev rpm wget git gcc-11-default jq bc make patch m4 \
        docker-29 containerd-2 \
        bazelisk kubectl-1.33-default helm-3 maven-3.9 go-1.25 \
        coreutils findutils grep sed gawk gnutar gzip diffutils util-linux-misc procps \
        bash unzip zip xz bzip2 zstd file less openssl openssh openssh-client perl pkgconf gnupg ca-certificates \
        acl attr binutils-gold ed elfutils expat glib libcap libxml2 libgpg-error gpgme util-linux keyutils shadow nftables iptables-nft libselinux \
    && git --version \
    && ln -s "$(command -v bazelisk)" /usr/local/bin/bazel

CMD [ "/deployments/run-java.sh" ]

ENV GOPATH /usr/local

WORKDIR /opt/harness
