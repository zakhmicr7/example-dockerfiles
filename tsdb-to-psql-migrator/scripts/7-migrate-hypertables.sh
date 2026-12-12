#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Script to migrate hypertables from TimescaleDB to PostgreSQL
# This Script will 
# 1. Get all hypertables list for each database as saved in DB_hypertables.txt
# 2. Generate a short list (schema|table format) from the full hypertable list
# 3. Use parallel-copy-tables.sh to copy all hypertables in parallel

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

if check_migration_step_status "update_endpoint" "completed"; then
    log_info "TimescaleDB endpoint has already been updated for services."
    log_info "This step is expected to be run before endpoint update step."
    exit 0
fi

HYPERTABLES_LIST_FILE="${HYPERTABLES_LIST_DIR}/${TSDB_DATABASE}_hypertables_list.txt"
HYPERTABLES_LIST_SHORT="${HYPERTABLES_LIST_DIR}/${TSDB_DATABASE}_hypertables_list_short.txt"

# Configure parallel processing
MAX_PARALLEL_JOBS="${MAX_PARALLEL_JOBS:-4}"

if [ ! -f "${HYPERTABLES_LIST_FILE}" ]; then
    log_error "Hypertables list file not found: ${HYPERTABLES_LIST_FILE}. please re-run recreate-hypertables.sh"
    exit 1
fi

log_info "Starting hypertable migration process for DB: ${TSDB_DATABASE} ..."

# Step 1: Generate short list (schema|table format)
log_info "Generating short hypertables list..."
log_info "  Input:  ${HYPERTABLES_LIST_FILE}"
log_info "  Output: ${HYPERTABLES_LIST_SHORT}"

# Parse hypertable list and create schema|table entries
# Input format: db|schema|table|column|col_type|interval|retention
# Output format: schema|table
awk -F'|' '
  # Skip empty lines and comments
  /^[[:space:]]*($|#)/ { next }
  
  {
    # Extract schema and table (fields 2 and 3 for full format)
    if (NF >= 3) {
      schema = $2
      table = $3
    } else if (NF == 2) {
      # If only 2 fields, assume schema|table format already
      schema = $1
      table = $2
    } else {
      next  # Skip unexpected formats
    }
    
    # Trim leading/trailing whitespace
    gsub(/^[ \t]+|[ \t]+$/, "", schema)
    gsub(/^[ \t]+|[ \t]+$/, "", table)
    
    # Print unique schema|table entries
    if (schema != "" && table != "") {
      print schema "|" table
    }
  }
' "${HYPERTABLES_LIST_FILE}" | sort -u > "${HYPERTABLES_LIST_SHORT}"

TOTAL_HYPERTABLES=$(wc -l < "${HYPERTABLES_LIST_SHORT}" | xargs)
log_success "Generated short list with ${TOTAL_HYPERTABLES} unique hypertables"

if [ "${TOTAL_HYPERTABLES}" -eq 0 ]; then
    log_warning "No hypertables found to migrate. Exiting."
    exit 0
fi

# Display sample entries
log_info "Sample entries from short list:"
head -n 5 "${HYPERTABLES_LIST_SHORT}" | while read -r line; do
    log_info "  ${line}"
done

# Step 2: Use parallel-copy-tables.sh to copy all hypertables
log_info "=========================================="
log_info "Starting parallel hypertable copy..."
log_info "=========================================="

START_TIME=$(get_timestamp)

# Call the generic parallel copy script
if "${SCRIPT_DIR}/parallel-copy-tables.sh" "${HYPERTABLES_LIST_SHORT}" "${MAX_PARALLEL_JOBS}"; then
    END_TIME=$(get_timestamp)
    
    log_success "=========================================="
    log_success "Hypertable Migration Completed Successfully"
    log_success "=========================================="
    log_info "Migration started at: ${START_TIME}"
    log_info "Migration completed at: ${END_TIME}"
    calculate_duration "${START_TIME}" "${END_TIME}"
    
    update_migration_status "migrate_hypertables" "completed" "Hypertables migrated successfully for DATABASE ${POSTGRES_DATABASE}"
    exit 0
else
    END_TIME=$(get_timestamp)
    
    log_error "=========================================="
    log_error "Hypertable Migration Failed"
    log_error "=========================================="
    log_info "Migration started at: ${START_TIME}"
    log_info "Migration failed at: ${END_TIME}"
    calculate_duration "${START_TIME}" "${END_TIME}"
    
    update_migration_status "migrate_hypertables" "failed" "Some hypertables failed to migrate for DATABASE ${POSTGRES_DATABASE}"
    exit 1
fi
