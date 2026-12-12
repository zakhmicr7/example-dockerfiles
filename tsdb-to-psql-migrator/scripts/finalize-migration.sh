#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Update service endpoints
# Helper script to update database endpoints across deployments

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

log_info "Finalizing migration..."

if check_migration_step_status "cutover_full_copy" "failed"; then
    log_error "=========================================="
    log_error "Full table copy had some failure(s):"
    log_error "=========================================="
    if [ -f "${FULL_COPY_FAILED_FILE}" ] && [ -s "${FULL_COPY_FAILED_FILE}" ]; then
        while IFS= read -r line; do
            log_error "${line}"
        done < "${FULL_COPY_FAILED_FILE}"
    else
        log_error "No failed tables found. Need to check migration logs for more details."
    fi
    exit 0
else
    mark_migration_completed
fi

# Get current namespace dynamically
CURRENT_NS=$(cat /var/run/secrets/kubernetes.io/serviceaccount/namespace)
if [ -z "$CURRENT_NS" ]; then
    CURRENT_NS="default"
fi

# Scale down TimescaleDB
if [ "${TSDB_SCALE_DOWN}" = "true" ]; then
    log_info "Searching for TimescaleDB StatefulSet..."
    TSDB_STS=$(kubectl get statefulsets -n "${CURRENT_NS}" -o json | jq -r '.items[] | select(.metadata.name | test("timescaledb")) | .metadata.name' | head -1)

    if [ -z "$TSDB_STS" ]; then
        log_warning "Could not find TimescaleDB StatefulSet in namespace ${CURRENT_NS}"
    else
        log_success "Found TimescaleDB StatefulSet: ${TSDB_STS}"
        log_info "Scaling down ${TSDB_STS} to 0 replicas..."
        
        if kubectl scale statefulset "${TSDB_STS}" --replicas=0 -n "${CURRENT_NS}"; then
            log_success "Successfully applied scale down ${TSDB_STS} to 0 replicas"
        else
            log_error "Failed to apply scale down ${TSDB_STS} to 0 replicas"
            exit 1
        fi
    fi
fi

# Scale down Migrator itself
if [ "${MIGRATOR_SCALE_DOWN}" = "true" ]; then
    if kubectl scale statefulset tsdb-to-psql-migrator --replicas=0 -n "${CURRENT_NS}"; then
        log_success "Successfully applied scale down tsdb-to-psql-migrator to 0 replicas"
    else
        log_error "Failed to apply scale down tsdb-to-psql-migrator to 0 replicas"
        exit 1
    fi
fi

log_success "Migration finalization completed!"
exit 0