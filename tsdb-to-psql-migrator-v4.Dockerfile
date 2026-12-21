#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.


# TimescaleDB to PostgreSQL Migration Tool
# Multi-stage build for optimized image size

FROM postgres:14.20-bookworm AS base

# Install required tools
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    curl \
    jq \
    ca-certificates \
    findutils \
    coreutils \
    util-linux \
    zstd \
    tar \
    gzip \
    && rm -rf /var/lib/apt/lists/*

# Install kubectl for Kubernetes operations
RUN curl -LO "https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl" && \
    chmod +x kubectl && \
    mv kubectl /usr/local/bin/kubectl

# Create migration user and directories
RUN groupadd -g 1000 migrator && \
    useradd -m -u 1000 -g migrator migrator && \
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

# Default command
CMD ["/bin/bash"]
