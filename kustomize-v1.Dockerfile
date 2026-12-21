# Copyright 2022 The Kubernetes Authors.
# SPDX-License-Identifier: Apache-2.0

# build
# Hardened go -dev image (shell + toolchain) replaces golang:1.27.1.
FROM harness0.harness.io/oci/hhi-images-4x8h6l/go:1.27.5-dev@sha256:ee3622eac374fa2d17aa0fdcab7f32ddddd0a1ac5bc6ed8e5801b868aa35c9b8 AS builder
ARG VERSION
ARG DATE
RUN mkdir /build
ADD kustomize/ /build/
WORKDIR /build/kustomize
RUN CGO_ENABLED=0 GO111MODULE=on go build \
    -ldflags="-s -X sigs.k8s.io/kustomize/api/provenance.version=${VERSION} \
    -X sigs.k8s.io/kustomize/api/provenance.buildDate=${DATE}"

# only copy binary
# Hardened busybox -dev image (shell + apk) replaces alpine, which has no hardened image.
FROM harness0.harness.io/oci/hhi-images-4x8h6l/busybox:1.38.0-dev@sha256:9d6fbb2013322d1c4644fc300473e0642ef04ed72436a4f51fbdfc969bb0e326
# The original ran as root (no USER); hardened base defaults to uid 1000.
USER root
# install dependencies (hardened package catalogue); ca-certificates for https git remotes
RUN apk add --no-cache git openssh openssh-keygen ca-certificates
COPY --from=builder /build/kustomize/kustomize /app/
WORKDIR /app
ENV PATH="$PATH:/app"
ENTRYPOINT ["/app/kustomize"]
