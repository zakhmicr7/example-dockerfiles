#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.


# TimescaleDB to PostgreSQL Migration Tool
# Multi-stage build for optimized image size

# Hardened postgres -dev image: the build needs a shell and apk. It already ships
# bash, curl, ca-certificates and the PostgreSQL client tools (psql, pg_dump, pg_isready).
FROM pkg.qa0.harness.io/ppblw9yprharzps_jtwt7g/hhi-images-fm7xmh/postgres:14.25-dev@sha256:a58586a01779e11a8696c141e9f629bafc2a033d8f18d4eee813a383abafb320 AS base

# Hardened images run as non-root by default; apk needs root
USER root

# Install required tools from the hardened package catalogue (apt -> apk):
#  - jq, zstd, findutils, coreutils, gzip, util-linux: same names
#  - tar -> gnutar; util-linux-misc provides column (used by the scripts)
#  - grep, sed, gawk, diffutils, openssl, xz: GNU tools the original Debian image shipped
#  - kubectl-1.37-default replaces the downloaded latest-stable kubectl (no URL download)
#  - bash, curl, ca-certificates are removed: already shipped by the base image
RUN apk add --no-cache \
    jq \
    findutils \
    coreutils \
    util-linux \
    util-linux-misc \
    zstd \
    gnutar \
    gzip \
    grep \
    sed \
    gawk \
    diffutils \
    openssl \
    xz \
    kubectl-1.37-default

# Create migration user and directories (busybox adduser/addgroup)
RUN addgroup -g 1000 migrator && \
    adduser -D -u 1000 -G migrator migrator && \
    mkdir -p /migration-data /scripts && \
    chown -R migrator:migrator /migration-data /scripts

# Copy scripts
COPY tsdb-to-psql-migrator/scripts/ /scripts/

RUN ls -l /scripts && \
    chmod +x /scripts/*.sh && \
    chown -R migrator:migrator /scripts

# Set working directory
WORKDIR /migration-data

# Labels
LABEL maintainer="DevOps Team" \
      description="TimescaleDB to PostgreSQL Migration Tool" \
      version="1.0" \
      component="tsdb-migrator"

# Environment variables with defaults
ENV MIGRATION_WORK_DIR=/migration-data \
    LOG_LEVEL=INFO \
    MAX_PARALLEL_JOBS=6 \
    MAX_RETRIES=3 \
    RETRY_DELAY_SECONDS=30 \
    DRY_RUN=false
    
# Volume for migration data
VOLUME ["/migration-data"]
    
# Expose metrics port (if monitoring is enabled)
EXPOSE 9090
    
# Health check
HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
CMD pg_isready -h ${POSTGRES_HOST:-localhost} -p ${POSTGRES_PORT:-5432} || exit 1

# Switch to non-root user
USER migrator

# Original image inherited the postgres entrypoint; keep it, with the original CMD
ENTRYPOINT ["/usr/bin/docker-entrypoint.sh"]
CMD ["/bin/bash"]
