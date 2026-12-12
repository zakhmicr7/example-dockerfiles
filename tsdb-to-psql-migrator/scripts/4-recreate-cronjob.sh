#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Create CronJob to create hypertables in postgres

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

if check_migration_step_status "update_endpoint" "completed"; then
    log_info "TimescaleDB endpoint has already been updated for services."
    log_info "This step is expected to be run before endpoint update step."
    exit 0
fi

DBLIST=${DBLIST:-}
log_info "Creating cronJob for databases: $DBLIST"

# Test connection to target PostgreSQL
test_connection "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "PostgreSQL"

log_info "Creating pg_cron extension..."  

execute_sql_verbose "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
    "CREATE EXTENSION IF NOT EXISTS pg_cron;"


for DB in $DBLIST; do
    log_info "Creating cronJob to create hypertables for database: $DB"
    execute_sql_verbose "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
        "SELECT cron.schedule_in_database('${DB}_partman_run_maintenance', '0 1 * * *', 'select partman.run_maintenance()', '$DB')"
    log_success "CronJob created for database: $DB"
done

# Verify cronJob was created
log_info "Verifying cronJob was created..."

for DB in $DBLIST; do
    log_info "Verifying cronJob for database: $DB"
    JOB_ID=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
        "SELECT jobid FROM cron.job WHERE jobname = '${DB}_partman_run_maintenance';" | grep -v "jobid" | xargs)
    
    if [ -z "$JOB_ID" ]; then
        log_warning "No cronJob found for database: $DB"
    else
        log_success "CronJob verified for database: $DB (Job ID: $JOB_ID)"
    fi
done

log_success "CronJob creation process completed!"
