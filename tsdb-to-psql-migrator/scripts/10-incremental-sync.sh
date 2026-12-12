#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Update service endpoints
# Helper script to update database endpoints across deployments

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

if check_migration_step_status "MIGRATION_COMPLETED" "true"; then
    log_info "Migration has already been completed."
    exit 0
fi

log_info "Starting Data Sync After Cut-Over..."

# Configuration
DBLIST=${DBLIST:-}
INCREMENTAL_TABLES_INFO_FILE="${SCRIPT_DIR}/harness_tables_inc_sync_info.txt"

# Initialize SKIP_INC_SYNC_TABLES (may be set by pre-migration-checks.sh)
SKIP_INC_SYNC_TABLES=${SKIP_INC_SYNC_TABLES:-}

# If not set as env var, try to load from file
SKIP_TABLES_FILE="${MIGRATION_WORK_DIR}/skip_inc_sync_tables.txt"
if [ -z "${SKIP_INC_SYNC_TABLES}" ] && [ -f "${SKIP_TABLES_FILE}" ]; then
    SKIP_INC_SYNC_TABLES=$(cat "${SKIP_TABLES_FILE}" | tr '\n' ',' | sed 's/,$//')
    if [ -n "${SKIP_INC_SYNC_TABLES}" ]; then
        log_info "=========================================="
        log_info "Loaded empty tables to skip from file:"
        log_info "  ${SKIP_INC_SYNC_TABLES}"
        log_info "These tables will get FULL COPY instead of incremental sync"
        log_info "=========================================="
    else
        log_info "No empty tables to skip - all incremental tables have data"
    fi
fi

mkdir -p "${INCREMENTAL_SYNC_DIR}"

# Track errors
HAS_ERRORS=0
ERROR_SUMMARY=""

# ============================================================================
# COMMON FUNCTIONS
# ============================================================================

# Get column data type from PostgreSQL
get_col_type() {
    local col_name=$1
    local db=$2
    local schema=$3
    local table=$4
    
    execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "$db" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
        "SELECT data_type FROM information_schema.columns WHERE table_schema='${schema}' AND table_name='${table}' AND column_name='${col_name}';"
}

# Convert timestamp based on column type
convert_ts() {
    local col_type=$1
    local ts=$2

    case "$col_type" in
        'bigint'|'integer')
            date -d "$ts" +%s%3N 2>/dev/null || echo "0"
            ;;
        'timestamp with time zone'|'timestamp without time zone'|'date'|'timestamp')
            echo "'$ts'"
            ;;
        *)
            echo "'$ts'"
            ;;
    esac
}

# Create staging table
create_staging_table() {
    local db=$1
    local schema=$2
    local table=$3
    local staging="public.${table}_tsdb2psql_staging"
    
    local create_cmd="DROP TABLE IF EXISTS ${staging}; CREATE TABLE ${staging} (LIKE \"${schema}\".\"${table}\" INCLUDING DEFAULTS);"
    
    if execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "$db" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "${create_cmd}" > /dev/null 2>&1 ; then
        echo "$staging"
        return 0
    else
        return 1
    fi
}

# Drop staging table
drop_staging_table() {
    local db=$1
    local staging=$2
    
    execute_sql_verbose "${POSTGRES_HOST}" "${POSTGRES_PORT}" "$db" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
        "DROP TABLE IF EXISTS ${staging};" > /dev/null 2>&1
}

# Copy data from source to staging
copy_to_staging() {
    local db=$1
    local schema=$2
    local table=$3
    local staging=$4
    local cols_list=$5
    local where_clause=$6
    
    local source_copy_cmd="COPY (SELECT ${cols_list} FROM \"${schema}\".\"${table}\" WHERE ${where_clause}) TO STDOUT WITH (FORMAT csv)"
    local target_copy_cmd="COPY ${staging}(${cols_list}) FROM STDIN WITH (FORMAT csv)"
    
    log_info "  [DEBUG] Source COPY: ${source_copy_cmd}"
    log_info "  [DEBUG] Target COPY: ${target_copy_cmd}"
    
    # Set SSL mode for TimescaleDB source connection
    set_pgsslmode_for_host "${TIMESCALE_READ_HOST}"
    local tsdb_ssl_mode="${PGSSLMODE}"
    
    # Set SSL mode for PostgreSQL target connection
    set_pgsslmode_for_host "${POSTGRES_HOST}"
    local pg_ssl_mode="${PGSSLMODE}"
    
    # Copy data with proper SSL modes
    # Note: Keep stderr separate from data stream to avoid mixing errors with CSV data
    local copy_error_file="${MIGRATION_WORK_DIR}/copy_error_staging_${schema}_${table}_$$.log"
    
    if (PGPASSWORD="${TSDB_PASSWORD}" PGSSLMODE="${tsdb_ssl_mode}" psql -h "${TIMESCALE_READ_HOST}" -p "${TIMESCALE_READ_PORT}" -U "${TSDB_USER}" -d "$db" -c "${source_copy_cmd}" 2>"${copy_error_file}") | \
        (PGPASSWORD="${POSTGRES_PASSWORD}" PGSSLMODE="${pg_ssl_mode}" psql -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT}" -U "${POSTGRES_USER}" -d "$db" -c "${target_copy_cmd}" 2>>"${copy_error_file}"); then
        rm -f "${copy_error_file}"
        return 0
    else
        log_error "  Failed to copy data to staging table"
        if [ -f "${copy_error_file}" ] && [ -s "${copy_error_file}" ]; then
            log_error "  Error details:"
            while IFS= read -r err_line; do
                log_error "    ${err_line}"
            done < <(head -20 "${copy_error_file}")
            rm -f "${copy_error_file}"
        fi
        return 1
    fi
}

# Get row count from staging
get_staging_count() {
    local db=$1
    local staging=$2
    
    execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "$db" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
        "SELECT COUNT(*) FROM ${staging};"
}

# Build WHERE NOT EXISTS condition for deduplication
build_where_not_exists() {
    local schema=$1
    local table=$2
    local unique_keys=$3
    
    local unique_keys_array=(${unique_keys//,/ })
    local conditions=""
    
    for key in "${unique_keys_array[@]}"; do
        key=$(echo "$key" | xargs)
        if [ -z "$conditions" ]; then
            conditions="\"${schema}\".\"${table}\".\"${key}\" = staging.\"${key}\""
        else
            conditions="${conditions} AND \"${schema}\".\"${table}\".\"${key}\" = staging.\"${key}\""
        fi
    done
    
    echo "$conditions"
}

# Process insertOnly table
process_insert_only_table() {
    local db=$1
    local schema=$2
    local table=$3
    local created_at=$4
    local unique_keys=$5
    local cols_list=$6
    local last_timestamp=$7
    
    log_info "  Processing insertOnly table"
    
    # Get column type and convert timestamp
    local col_type=$(get_col_type "$created_at" "$db" "$schema" "$table")
    if [ -z "$col_type" ]; then
        log_error "  Failed to get column type for ${created_at}"
        return 1
    fi
    
    local conv_ts=$(convert_ts "$col_type" "$last_timestamp")
    log_info "  Syncing insertOnly (${created_at} > ${last_timestamp}, type: ${col_type})"
    
    # Create staging table
    local staging=$(create_staging_table "$db" "$schema" "$table")
    if [ $? -ne 0 ]; then
        log_error "  Failed to create staging table"
        return 1
    fi
    log_success "  ✓ Staging table created: ${staging}"
    
    # Copy new rows to staging
    local where_clause="\"${created_at}\" > ${conv_ts}"
    if ! copy_to_staging "$db" "$schema" "$table" "$staging" "$cols_list" "$where_clause"; then
        log_error "  Failed to copy new rows"
        drop_staging_table "$db" "$staging"
        return 1
    fi
    
    # Get row count
    local rows=$(get_staging_count "$db" "$staging")
    if [ "$rows" -le 0 ]; then
        log_info "  No new rows to insert"
        drop_staging_table "$db" "$staging"
        return 0
    fi
    
    log_info "  Fetched ${rows} new rows, inserting with deduplication..."
    
    # Build WHERE NOT EXISTS condition
    local where_conditions=$(build_where_not_exists "$schema" "$table" "$unique_keys")
    
    # Insert with deduplication
    local insert_cmd="INSERT INTO \"${schema}\".\"${table}\" (${cols_list}) 
                      SELECT ${cols_list} 
                      FROM ${staging} staging
                      WHERE NOT EXISTS (
                          SELECT 1 
                          FROM \"${schema}\".\"${table}\"
                          WHERE ${where_conditions}
                      );"
    
    log_info "  [DEBUG] INSERT: ${insert_cmd}"
    
    # Execute INSERT and capture output
    local insert_output=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "$db" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "${insert_cmd}" 2>&1)

    if [ $? -eq 0 ]; then
        # Parse INSERT output to get actual inserted count
        local inserted_count=$(echo "$insert_output" | grep -oP 'INSERT 0 \K\d+' || echo "$rows")
        
        if [ -z "$inserted_count" ]; then
            inserted_count=$rows
        fi
        
        local skipped_count=$((rows - inserted_count))
        log_success "  ✓ Inserted ${inserted_count} new rows (${skipped_count} duplicates skipped)"
    else
        log_error "  INSERT failed"
        log_error "  Error: ${insert_output}"
        drop_staging_table "$db" "$staging"
        return 1
    fi    

    drop_staging_table "$db" "$staging"
    return 0
}

# Process updateable table
process_updateable_table() {
    local db=$1
    local schema=$2
    local table=$3
    local created_at=$4
    local updated_at=$5
    local unique_keys=$6
    local cols=$7
    local cols_list=$8
    local last_timestamp=$9
    
    log_info "  Processing updateable table"
    
    # Get updated_at column type
    local updated_type=$(get_col_type "$updated_at" "$db" "$schema" "$table")
    if [ -z "$updated_type" ]; then
        log_error "  Failed to get column type for ${updated_at}"
        return 1
    fi
    
    local conv_ts_upd=$(convert_ts "$updated_type" "$last_timestamp")
    log_info "  Syncing updateable (${updated_at} > ${last_timestamp}, type: ${updated_type})"
    
    # Create staging table
    local staging=$(create_staging_table "$db" "$schema" "$table")
    if [ $? -ne 0 ]; then
        log_error "  Failed to create staging table"
        return 1
    fi
    log_success "  ✓ Staging table created: ${staging}"
    
    # Build WHERE clause
    local where_clause
    if [ -n "$created_at" ]; then
        local created_type=$(get_col_type "$created_at" "$db" "$schema" "$table")
        if [ -n "$created_type" ]; then
            local conv_ts_crt=$(convert_ts "$created_type" "$last_timestamp")
            where_clause="\"${created_at}\" > ${conv_ts_crt} OR \"${updated_at}\" > ${conv_ts_upd}"
        else
            where_clause="\"${updated_at}\" > ${conv_ts_upd}"
        fi
    else
        where_clause="\"${updated_at}\" > ${conv_ts_upd}"
    fi
    
    # Copy changed rows to staging
    if ! copy_to_staging "$db" "$schema" "$table" "$staging" "$cols_list" "$where_clause"; then
        log_error "  Failed to fetch changed rows"
        drop_staging_table "$db" "$staging"
        return 1
    fi
    
    # Get row count
    local rows=$(get_staging_count "$db" "$staging")
    if [ -z "$rows" ]; then
        log_error "  Failed to get staging table count"
        drop_staging_table "$db" "$staging"
        return 1
    fi
    
    if [ "$rows" -le 0 ]; then
        log_info "  No changed rows"
        drop_staging_table "$db" "$staging"
        return 0
    fi
    
    log_info "  Fetched ${rows} changed rows, performing UPSERT..."
    
    # Build UPDATE SET clause (exclude unique key columns and created_at)
    local excluded_cols="${unique_keys}"
    if [ -n "$created_at" ]; then
        excluded_cols="${excluded_cols},${created_at}"
    fi
    
    local update_set=$(echo "$cols" | grep -v -w -F -f <(echo "$excluded_cols" | tr ',' '\n') | \
        awk '{if(NR>1) printf ","; printf "%s=EXCLUDED.%s", $1, $1}')
    
    if [ -z "$update_set" ]; then
        log_error "  Failed to build UPDATE SET clause (all columns are unique keys?)"
        drop_staging_table "$db" "$staging"
        return 1
    fi
    
    # UPSERT
    local upsert_cmd="INSERT INTO \"${schema}\".\"${table}\" (${cols_list}) 
                      SELECT ${cols_list} FROM ${staging} 
                      ON CONFLICT (${unique_keys}) DO UPDATE SET ${update_set};"
    
    log_info "  [DEBUG] UPSERT: ${upsert_cmd}"
    
    if execute_sql_verbose "${POSTGRES_HOST}" "${POSTGRES_PORT}" "$db" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "${upsert_cmd}"; then
        log_success "  ✓ Upserted ${rows} rows"
    else
        log_error "  UPSERT failed"
        drop_staging_table "$db" "$staging"
        return 1
    fi
    
    drop_staging_table "$db" "$staging"
    return 0
}

# ============================================================================
# MAIN EXECUTION
# ============================================================================

# Test connections
log_info "Testing database connections..."
TIMESCALE_READ_HOST="${SECONDARY_TSDB_HOST}"
TIMESCALE_READ_PORT="${SECONDARY_TSDB_PORT}"

if test_connection "${TIMESCALE_READ_HOST}" "${TIMESCALE_READ_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "TimescaleDB" ; then
    log_info "TimescaleDB read-replica connection test successful"
else
    log_error "TimescaleDB read-replica connection test failed"
    log_info "Trying connection test with primary timescale"
    TIMESCALE_READ_HOST="${TSDB_HOST}"
    TIMESCALE_READ_PORT="${TSDB_PORT}"
    
    if test_connection "${TIMESCALE_READ_HOST}" "${TIMESCALE_READ_PORT}" "${TSDB_DATABASE}" "${TSDB_USER}" "${TSDB_PASSWORD}" "TimescaleDB" ; then
        log_info "TimescaleDB primary connection test successful"
    else
        log_error "TimescaleDB primary connection test failed"
        exit 1
    fi
fi
test_connection "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "PostgreSQL"

# Get last dump timestamp
if [ -f "${TIMESTAMP_FILE}" ]; then
    log_info "Last dump timestamp: $(cat "${TIMESTAMP_FILE}")"
else
    log_info "No previous dump timestamp found"
fi

# ============================================================================
# FULL COPY FOR SMALL TABLES
# ============================================================================

if check_migration_step_status "cutover_full_copy" "completed" || check_migration_step_status "cutover_full_copy" "failed"; then
    log_info "Full copy for small tables has already been run."
    if [ -f "${FULL_COPY_FAILED_FILE}" ] && [ -s "${FULL_COPY_FAILED_FILE}" ]; then
        log_warning "Previous full copy had table failure(s). Details will be reported at the end."
    fi
elif $SKIP_CUTOVER_FULL_COPY; then
    log_info "Skipping full copy for small tables..."
else
    log_info "Running full copy for small tables..."

    # Reset the failed tables file for this fresh run
    > "${FULL_COPY_FAILED_FILE}"
    export EXTERNAL_FAILED_TABLES_FILE="${FULL_COPY_FAILED_FILE}"

    for DB in $DBLIST; do
        log_info "Running full copy for small tables in database: $DB"

        INCREMENTAL_SYNC_DIR_DB="${INCREMENTAL_SYNC_DIR}/${DB}"
        mkdir -p "${INCREMENTAL_SYNC_DIR_DB}"
        
        FULL_TABLES_LIST_FILE="${INCREMENTAL_SYNC_DIR_DB}/${DB}_full_tables_list.txt"
        FULL_DUMP_TABLES_LIST_FILE="${INCREMENTAL_SYNC_DIR_DB}/${DB}_full_dump_tables_list.txt"
        
        # Query to get all regular tables
        log_info "Fetching full tables list for database: $DB"
        
        if execute_sql "${TIMESCALE_READ_HOST}" "${TIMESCALE_READ_PORT}" "$DB" "${TSDB_USER}" "${TSDB_PASSWORD}" "
            SELECT t.table_schema || '|' || t.table_name AS tbl
            FROM information_schema.tables t
            JOIN pg_namespace n ON n.nspname = t.table_schema
            JOIN pg_class c ON c.relname = t.table_name AND c.relnamespace = n.oid
            WHERE t.table_schema NOT IN ('pg_catalog', 'information_schema')
            AND t.table_schema NOT LIKE '_timescaledb_%'
            AND t.table_schema NOT LIKE 'harness_util_%'
            AND t.table_type = 'BASE TABLE'
            AND t.table_name NOT IN ('migrations', 'indexmigrations', 'schema_migrations')
            AND NOT EXISTS (
                SELECT 1 FROM pg_inherits i WHERE i.inhrelid = c.oid
            )
            ORDER BY t.table_schema, t.table_name;
        " > "${FULL_TABLES_LIST_FILE}"; then
            FULL_TABLES_COUNT=$(wc -l < "${FULL_TABLES_LIST_FILE}" | xargs)
            log_success "Found ${FULL_TABLES_COUNT} regular tables in database $DB"
            
            if [ "${FULL_TABLES_COUNT}" -eq 0 ]; then
                log_warning "No regular tables found to copy for database: $DB"
                continue
            fi

            # Filter tables based on incremental sync configuration
            log_info "Filtering tables based on incremental sync configuration..."
            
            DB_INCREMENTAL_SCHEMA_TABLE="${INCREMENTAL_SYNC_DIR_DB}/${DB}_incremental_temp_table.txt"
            DB_INCREMENTAL_SCHEMA_TABLE_FILTERED="${INCREMENTAL_SYNC_DIR_DB}/${DB}_incremental_filtered_table.txt"
            
            if [ -s "${INCREMENTAL_TABLES_INFO_FILE}" ]; then
                # Extract tables configured for incremental sync
                awk -F'|' -v db="$DB" '
                    NR > 1 && $1 == db {
                        schema = $2
                        table = $3
                        gsub(/^[ \t"]+|[ \t"]+$/, "", schema)
                        gsub(/^[ \t"]+|[ \t"]+$/, "", table)
                        if (schema != "" && table != "") {
                            print schema "|" table
                        }
                    }
                ' "${INCREMENTAL_TABLES_INFO_FILE}" | sort -u > "${DB_INCREMENTAL_SCHEMA_TABLE}"
                
                DB_INCREMENTAL_COUNT=$(wc -l < "${DB_INCREMENTAL_SCHEMA_TABLE}" | xargs)
                log_info "Found ${DB_INCREMENTAL_COUNT} tables configured for incremental sync in database: $DB"
                
                # Exclude empty tables from incremental sync (they will be treated as full dump)
                if [ -n "${SKIP_INC_SYNC_TABLES}" ]; then
                    log_info "Excluding empty tables from incremental sync: ${SKIP_INC_SYNC_TABLES}"
                    
                    # Convert comma-separated list to array for filtering
                    IFS=',' read -ra SKIP_TABLES <<< "${SKIP_INC_SYNC_TABLES}"
                    
                    # Filter out empty tables from incremental sync list
                    > "${DB_INCREMENTAL_SCHEMA_TABLE_FILTERED}"
                    while IFS='|' read -r schema table; do
                        skip_table=false
                        for skip in "${SKIP_TABLES[@]}"; do
                            if [ "${table}" = "${skip}" ]; then
                                log_info "  Excluding empty table from incremental sync: ${table}"
                                skip_table=true
                                break
                            fi
                        done
                        
                        if [ "${skip_table}" = "false" ]; then
                            echo "${schema}|${table}" >> "${DB_INCREMENTAL_SCHEMA_TABLE_FILTERED}"
                        fi
                    done < "${DB_INCREMENTAL_SCHEMA_TABLE}"
                    
                    FILTERED_INCREMENTAL_COUNT=$(wc -l < "${DB_INCREMENTAL_SCHEMA_TABLE_FILTERED}" | xargs)
                    log_info "Incremental sync tables after excluding empty tables: ${FILTERED_INCREMENTAL_COUNT}"
                    
                    # Use filtered list for incremental sync
                    mv "${DB_INCREMENTAL_SCHEMA_TABLE_FILTERED}" "${DB_INCREMENTAL_SCHEMA_TABLE}"
                fi
                
                if [ -s "${DB_INCREMENTAL_SCHEMA_TABLE}" ]; then
                    # Separate incremental tables from full dump tables
                    awk -F'|' 'NR==FNR {incremental[$1"|"$2]=1; next} !($1"|"$2 in incremental)' \
                        "${DB_INCREMENTAL_SCHEMA_TABLE}" \
                        "${FULL_TABLES_LIST_FILE}" > "${FULL_DUMP_TABLES_LIST_FILE}"
                else
                    log_info "No tables left for incremental sync after filtering"
                    cp "${FULL_TABLES_LIST_FILE}" "${FULL_DUMP_TABLES_LIST_FILE}"
                fi
            else
                log_info "No incremental sync configuration, all tables will be treated as full dump"
                cp "${FULL_TABLES_LIST_FILE}" "${FULL_DUMP_TABLES_LIST_FILE}"
            fi
            
            FULL_DUMP_TABLES_COUNT=$(wc -l < "${FULL_DUMP_TABLES_LIST_FILE}" | xargs)
            log_success "Tables requiring full dump: ${FULL_DUMP_TABLES_COUNT}"
            
            if [ "${FULL_DUMP_TABLES_COUNT}" -gt 0 ]; then
                export POSTGRES_DATABASE="$DB"
                export TSDB_DATABASE="$DB"

                log_info "Copying full dump tables for database: $DB"
                if "${SCRIPT_DIR}/parallel-copy-tables.sh" "${FULL_DUMP_TABLES_LIST_FILE}" "${MAX_PARALLEL_JOBS}"; then
                    log_success "Successfully copied full dump tables for database: $DB"
                else
                    log_error "Failed to copy some full dump tables for database: $DB"
                    HAS_ERRORS=1
                    ERROR_SUMMARY="${ERROR_SUMMARY}\n- Failed to copy some full dump tables for database: $DB"
                fi
            else
                log_info "No full dump tables for database: $DB (all are incremental)"
            fi
        else
            log_error "Failed to fetch tables list for database: $DB"
            HAS_ERRORS=1
            ERROR_SUMMARY="${ERROR_SUMMARY}\n- Failed to fetch tables list for database: $DB"
        fi
    done

    if [ $HAS_ERRORS -eq 0 ]; then
        log_success "Full data copy for small tables completed successfully"
        update_migration_status "cutover_full_copy" "completed" "Full data copy for small tables completed successfully"
    else
        log_error "Full data copy for small tables completed with errors"
        echo -e "${ERROR_SUMMARY}"
        update_migration_status "cutover_full_copy" "failed" "Full data copy for small tables completed with errors"
    fi
fi

# ============================================================================
# INCREMENTAL SYNC
# ============================================================================

log_info "Preparing Incremental Sync for Required Tables..."

CURRENT_COUNT=0

while IFS='|' read -r database schema table traffic_type created_at updated_at hypertable unique_keys migration_type || [ -n "$database" ]; do
    # Clean fields
    database=$(echo "$database" | tr -d '"' | xargs)
    schema=$(echo "$schema" | tr -d '"' | xargs)
    table=$(echo "$table" | tr -d '"' | xargs)
    traffic_type=$(echo "$traffic_type" | tr -d '"' | xargs)
    created_at=$(echo "$created_at" | tr -d '"' | xargs)
    updated_at=$(echo "$updated_at" | tr -d '"' | xargs)
    hypertable=$(echo "$hypertable" | tr -d '"' | xargs)
    unique_keys=$(echo "$unique_keys" | tr -d '"' | xargs)
    migration_type=$(echo "$migration_type" | tr -d '"' | xargs)

    # Skip header row
    [ "${database}" == "Database" ] && continue
    
    # Skip empty tables (identified in pre-migration check)
    if [ -n "${SKIP_INC_SYNC_TABLES}" ]; then
        if echo ",${SKIP_INC_SYNC_TABLES}," | grep -q ",${table},"; then
            log_info "Skipping table '${table}' - empty table (0 rows)"
            continue
        fi
    fi

    CURRENT_COUNT=$((CURRENT_COUNT + 1))
    
    log_info "----------------------------------------"
    log_info "[$CURRENT_COUNT] ${schema}.${table} (${traffic_type})"
    log_info "  Database: $database"
    log_info "  Unique keys: ${unique_keys}"
    
    # Get last timestamp
    LAST_TIMESTAMP=$(get_db_dump_timestamp "$database" "${TIMESTAMP_FILE}")
    if [ -z "$LAST_TIMESTAMP" ]; then
        log_warning "  No last dump timestamp found for database: $database"
        LAST_TIMESTAMP="1970-01-01 00:00:00+00"
    fi
    log_info "  Last timestamp: ${LAST_TIMESTAMP}"
    
    # Check table exists
    TABLE_EXISTS=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "$database" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
        "SELECT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema='${schema}' AND table_name='${table}');")
    
    if [ "$TABLE_EXISTS" != "t" ]; then
        log_warning "  Table does not exist in PostgreSQL, skipping"
        continue
    fi
    
    # Get columns
    COLS=$(execute_sql "${POSTGRES_HOST}" "${POSTGRES_PORT}" "$database" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" \
        "SELECT column_name FROM information_schema.columns WHERE table_schema='${schema}' AND table_name='${table}' ORDER BY ordinal_position;")
    
    if [ -z "$COLS" ]; then
        log_error "  Failed to get column list, skipping"
        HAS_ERRORS=1
        ERROR_SUMMARY="${ERROR_SUMMARY}\n- Failed to get column list for table: $table"
        continue
    fi
    
    COLS_LIST=$(echo "$COLS" | tr '\n' ',' | sed 's/,$//')
    log_info "  Columns: ${COLS_LIST}"
    
    # Process based on traffic type
    if [ "$traffic_type" = "insertOnly" ]; then
        if [ -z "$created_at" ] || [ -z "$unique_keys" ]; then
            log_warning "  Missing created_at or unique_keys for insertOnly table, skipping"
            HAS_ERRORS=1
            ERROR_SUMMARY="${ERROR_SUMMARY}\n- Missing created_at or unique_keys for insertOnly table: $table"
            continue
        fi
        
        if ! process_insert_only_table "$database" "$schema" "$table" "$created_at" "$unique_keys" "$COLS_LIST" "$LAST_TIMESTAMP"; then
            HAS_ERRORS=1
            ERROR_SUMMARY="${ERROR_SUMMARY}\n- Failed to process insertOnly table: $table"
        fi
    else
        if [ -z "$updated_at" ] || [ -z "$unique_keys" ]; then
            log_warning "  Missing updated_at or unique_keys, skipping"
            continue
        fi
        
        if ! process_updateable_table "$database" "$schema" "$table" "$created_at" "$updated_at" "$unique_keys" "$COLS" "$COLS_LIST" "$LAST_TIMESTAMP"; then
            HAS_ERRORS=1
            ERROR_SUMMARY="${ERROR_SUMMARY}\n- Failed to process updateable table: $table"
        fi
    fi

done < "${INCREMENTAL_TABLES_INFO_FILE}"

# ============================================================================
# FINAL STATUS
# ============================================================================

if [ $HAS_ERRORS -eq 1 ]; then
    log_error "=========================================="
    log_error "Incremental sync completed with errors:"
    log_error "=========================================="
    echo -e "${ERROR_SUMMARY}"
    exit 1
fi

log_success "=========================================="
log_success "Incremental Sync Completed Successfully!"
log_success "=========================================="
exit 0