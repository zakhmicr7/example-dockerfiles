#!/bin/bash
# Copyright 2025 Harness Inc. All rights reserved.
# Use of this source code is governed by the PolyForm Free Trial 1.0.0 license
# that can be found in the licenses directory at the root of this repository, also available at
# https://polyformproject.org/wp-content/uploads/2020/05/PolyForm-Free-Trial-1.0.0.txt.

# Update service endpoints
# Helper script to update database endpoints across deployments

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/0-common.sh"

if [ "${REVERT_UPDATE_ENDPOINT}" = "true" ]; then
    log_info "Service Endpoint REVERT Helper"
    log_info "========================================"
    update_migration_status "revert_endpoint_update" "in_progress" "Starting endpoint revert process"
else
    log_info "Service Endpoint Update Helper"
    log_info "========================================" 
    update_migration_status "update_endpoint" "in_progress" "Starting endpoint update process"
fi

log_info "TimescaleDB installed: ${TSDB_INSTALLED}"
log_info "TimescaleDB secret name: ${TSDB_SECRET_NAME}"
log_info "TimescaleDB secret password key: ${TSDB_SECRET_PASSWORD_KEY}"
log_info "TimescaleDB username key: ${TSDB_SECRET_USER_KEY}"
log_info "PostgreSQL installed: ${POSTGRES_INSTALLED}"
log_info "PostgreSQL secret name: ${POSTGRES_SECRET_NAME}"
log_info "PostgreSQL secret password key: ${POSTGRES_SECRET_PASSWORD_KEY}"
log_info "PostgreSQL username key: ${POSTGRES_SECRET_USER_KEY}"
log_info "PostgreSQL SSL enabled: ${POSTGRES_SSL_ENABLED}"

NAMESPACE=$(cat /var/run/secrets/kubernetes.io/serviceaccount/namespace)

TSDB_CONFIGMAPS_LIST="${MIGRATION_WORK_DIR}/tsdb-configmap-list.txt"
TSDB_DEPLOY_STS_LIST="${MIGRATION_WORK_DIR}/tsdb-deploy-sts-list.txt"
> "${TSDB_CONFIGMAPS_LIST}"
> "${TSDB_DEPLOY_STS_LIST}"

TSDB_CONFIGMAPS_VALUES="${MIGRATION_WORK_DIR}/tsdb-configmap-values.txt"
TSDB_DEPLOY_STS_VALUES="${MIGRATION_WORK_DIR}/tsdb-deploy-sts-values.txt"

log_info "Configuration:"
log_info "  Namespace: ${NAMESPACE}"
log_info "  Secret Name: ${TSDB_SECRET_NAME}"

update_tsdb_uri(){
    env_val=$1
    # 1. Replace $TSDB_PORT with $POSTGRES_PORT
    new_val="${env_val//\$TSDB_PORT/\$POSTGRES_PORT}"

    # 2. Replace $TSDB_HOST with $POSTGRES_HOST
    new_val="${new_val//\$TSDB_HOST/\$POSTGRES_HOST}"

    # 3. Extract first part of TSDB_HOST and replace in URI
    # Example: TSDB_HOST=timescaledb-single-chart.namespace -> timescaledb-single-chart
    tsdb_host_first_part="${TSDB_HOST%%.*}"
    if [ -n "$tsdb_host_first_part" ]; then
        # Replace patterns like "timescaledb-single-chart.namespace" or "timescaledb-single-chart" 
        # with $POSTGRES_HOST in the URI
        new_val=$(echo "$new_val" | sed "s|${tsdb_host_first_part}[^:]*|${POSTGRES_HOST}|g")
    fi
    
    # 4. Add or update SSL mode based on POSTGRES_SSLMODE
    if [ -n "${POSTGRES_SSLMODE}" ] && [ "${POSTGRES_SSLMODE}" != "disable" ]; then
        # Check if sslmode parameter already exists
        if [[ "$new_val" == *"sslmode="* ]]; then
            # Replace existing sslmode with the configured value
            new_val=$(echo "$new_val" | sed -E "s/sslmode=[^&]*/sslmode=${POSTGRES_SSLMODE}/g")
        elif [[ "$new_val" == *"?"* ]]; then
            # URI has query params but no sslmode - append it
            new_val="${new_val}&sslmode=${POSTGRES_SSLMODE}"
        else
            # URI has no query params - add sslmode
            new_val="${new_val}?sslmode=${POSTGRES_SSLMODE}"
        fi
    elif [ "${POSTGRES_SSLMODE}" = "disable" ]; then
        if [[ "$new_val" == *"sslmode="* ]]; then
            # Replace existing sslmode with the configured value
            new_val=$(echo "$new_val" | sed -E "s/sslmode=[^&]*/sslmode=${POSTGRES_SSLMODE}/g")
        fi
    fi
    
    echo "$new_val"
}

update_deploy_sts_env(){
    resource_type=$1
    resource_name=$2
    env_name=$3
    new_value=$4
    ns=$5

    log_info "  Setting ${env_name}=${new_value}"
    # Update the environment variable - resource_type is already lowercase
    if kubectl set env "${resource_type}/${resource_name}" -n "${ns}" "${env_name}=${new_value}" 2>/dev/null; then
        log_success "  Updated ${resource_type}/${resource_name}"
    else
        log_warning "  Failed to update ${resource_type}/${resource_name}"
    fi
}

update_deploy_sts_secretref(){
    resource_type=$1
    resource_name=$2
    ns=$3
    env_name=$4
    secret_name=$5
    secret_key=$6

    log_info "  Setting ${env_name} to reference ${secret_name} (secure)"

    env_index=$(kubectl get ${resource_type} "${resource_name}" -n "${ns}" -o json | \
        jq '.spec.template.spec.containers[0].env | map(.name) | index("'"${env_name}"'")')

    if [ "$env_index" != "null" ] && [ -n "$env_index" ]; then
        kubectl patch ${resource_type} "${resource_name}" -n "${ns}" --type='json' -p '[
          {
            "op": "replace",
            "path": "/spec/template/spec/containers/0/env/'"${env_index}"'",
            "value": {
              "name": "'"${env_name}"'",
              "valueFrom": {
                "secretKeyRef": {
                  "name": "'"${secret_name}"'",
                  "key": "'"${secret_key}"'"
                }
              }
            }
          }
        ]' && log_success "Updated ${resource_type}/${resource_name} to use secret ${secret_name} (${secret_key})" || log_warning "  Failed to update secret reference"
    else
        log_warning "  Environment variable ${env_name} not found in ${resource_type}"
    fi
}

rollout_restart(){
    resource_type=$1
    resource_name=$2
    ns=$3

    log_info "Restarting ${resource_type}/${resource_name}..."
    if kubectl rollout restart "${resource_type}/${resource_name}" -n "${ns}" 2>/dev/null; then
        log_success "Restarted ${resource_type}/${resource_name}"
    else
        log_warning "Failed to restart ${resource_type}/${resource_name}"
    fi
}

log_info "Ensuring ${TSDB_SECRET_NAME} exists..."

if ! kubectl get secret "${TSDB_SECRET_NAME}" -n "${NAMESPACE}" &>/dev/null; then
    log_error "Secret ${TSDB_SECRET_NAME} not found..."
    exit 1
fi

if ! kubectl get secret "${POSTGRES_SECRET_NAME}" -n "${NAMESPACE}" &>/dev/null; then
    log_error "Secret ${POSTGRES_SECRET_NAME} not found..."
    exit 1
fi

# Find all configMaps with TimescaleDB environment variables
log_info "Finding ConfigMaps with TimescaleDB keys..."

# Always update the key list (ns|resource|key)
kubectl get configmaps -n "${NAMESPACE}" -o json | \
  jq -r '.items[] | . as $cm | ($cm.data // {} | to_entries[]) | select(.key | test("timescale|tsdb"; "i")) | "\($cm.metadata.namespace)|\($cm.metadata.name)|\(.key)"' \
  | sort -u > "${TSDB_CONFIGMAPS_LIST}"


# Find all deployments and statefulsets with TimescaleDB environment variables
log_info "Finding all deployments and statefulsets with TimescaleDB environment variables..."

# Always update the key list (ns|resource|env_name)
kubectl get deployments,statefulsets -n "${NAMESPACE}" -o json | \
  jq -r '
    .items[]
    | . as $r
    | (
        (($r.spec.template.spec.containers? // []) + ($r.spec.template.spec.initContainers? // []))
        | map(.env? // [])
        | add // []
      ) as $envs
    | $envs[]
    | select(.name | test("timescale|tsdb"; "i"))
    | "\($r.metadata.namespace)|\($r.kind)/\($r.metadata.name)|\(.name)"
  ' | grep -iEv 'StatefulSet/tsdb-to-psql-migrator' | sort -u > "${TSDB_DEPLOY_STS_LIST}"


# Add special resources to the lists
log_info "Adding special resources to processing lists..."

# Add chaos-manager deployment if it exists
if kubectl get deployment chaos-manager -n "${NAMESPACE}" &>/dev/null; then
    echo "${NAMESPACE}|Deployment/chaos-manager|PG_USER" >> "${TSDB_DEPLOY_STS_LIST}"
    echo "${NAMESPACE}|Deployment/chaos-manager|PG_PASSWORD" >> "${TSDB_DEPLOY_STS_LIST}"
    log_info "  Added chaos-manager to deployment list"
fi

# Add chaos-manager configmap if it exists
if kubectl get configmap chaos-manager -n "${NAMESPACE}" &>/dev/null; then
    echo "${NAMESPACE}|chaos-manager|PG_HOST" >> "${TSDB_CONFIGMAPS_LIST}"
    echo "${NAMESPACE}|chaos-manager|PG_PORT" >> "${TSDB_CONFIGMAPS_LIST}"
    if [ "${POSTGRES_SSL_ENABLED}" = "true" ]; then
        echo "${NAMESPACE}|chaos-manager|PG_SSLMODE" >> "${TSDB_CONFIGMAPS_LIST}"
    fi
    log_info "  Added chaos-manager to configmap list"
fi

if [ "${POSTGRES_SSL_ENABLED}" = "true" ]; then
    # Add ti-service SSL mode if PostgreSQL SSL is enabled
    if kubectl get deployment ti-service -n "${NAMESPACE}" &>/dev/null; then
        echo "${NAMESPACE}|Deployment/ti-service|TI_SERVICE_TIMESCALE_SSL_MODE" >> "${TSDB_DEPLOY_STS_LIST}"
        log_info "  Added ti-service SSL mode to deployment list"
    fi

    # Add looker TIMESCALE_SSL 
    if kubectl get deployment looker -n "${NAMESPACE}" &>/dev/null; then
        echo "${NAMESPACE}|Deployment/looker|TIMESCALE_SSL" >> "${TSDB_DEPLOY_STS_LIST}"
        log_info "  Added looker TIMESCALE_SSL to deployment list"
    fi
fi

# Add ff-*-server configmaps if they exist
ff_cm_list=$(kubectl get configmaps -n "${NAMESPACE}" -o json | jq -r '.items[] | select(.metadata.name | startswith("ff-")) | select(.metadata.name | endswith("-server")) | .metadata.name')
if [ -n "$ff_cm_list" ]; then
    while IFS= read -r ff_cm; do
        [ -z "$ff_cm" ] && continue
        echo "${NAMESPACE}|${ff_cm}|ANALYTICS_DB_HOST" >> "${TSDB_CONFIGMAPS_LIST}"
        echo "${NAMESPACE}|${ff_cm}|ANALYTICS_DB_NAME" >> "${TSDB_CONFIGMAPS_LIST}"
        echo "${NAMESPACE}|${ff_cm}|ANALYTICS_DB_PORT" >> "${TSDB_CONFIGMAPS_LIST}"
        echo "${NAMESPACE}|${ff_cm}|ANALYTICS_SSL_MODE" >> "${TSDB_CONFIGMAPS_LIST}"
        log_info "  Added ${ff_cm} to configmap list"
    done <<< "$ff_cm_list"
fi

# Add ff-*-server deployments if they exist
ff_servers=$(kubectl get deployments -n "${NAMESPACE}" -o json | jq -r '.items[] | select(.metadata.name | startswith("ff-")) | select(.metadata.name | endswith("-server")) | .metadata.name')
if [ -n "$ff_servers" ]; then
    while IFS= read -r ff_server; do
        [ -z "$ff_server" ] && continue
        echo "${NAMESPACE}|Deployment/${ff_server}|ANALYTICS_DB_USER" >> "${TSDB_DEPLOY_STS_LIST}"
        echo "${NAMESPACE}|Deployment/${ff_server}|ANALYTICS_DB_PASS" >> "${TSDB_DEPLOY_STS_LIST}"
        log_info "  Added ${ff_server} to deployment list"
    done <<< "$ff_servers"
fi

# Add ff-timescale-migration configmap if it exists
if kubectl get configmap ff-timescale-migration -n "${NAMESPACE}" &>/dev/null; then
    echo "${NAMESPACE}|ff-timescale-migration|DB_HOST" >> "${TSDB_CONFIGMAPS_LIST}"
    echo "${NAMESPACE}|ff-timescale-migration|DB_PORT" >> "${TSDB_CONFIGMAPS_LIST}"
    echo "${NAMESPACE}|ff-timescale-migration|SSL_MODE" >> "${TSDB_CONFIGMAPS_LIST}"
    log_info "  Added ff-timescale-migration to configmap list"
fi

log_success "Special resources added to processing lists"

log_info "Found TimescaleDB resources:"
log_info "$(cat "${TSDB_CONFIGMAPS_LIST}")"
log_info "$(cat "${TSDB_DEPLOY_STS_LIST}")"

# Only capture values if file doesn't exist (first run only)
if [ ! -f "${TSDB_CONFIGMAPS_VALUES}" ]; then
    log_info "First run detected - capturing original ConfigMap values..."
    
    while IFS='|' read -r ns cm_name key_name; do
        [ -z "$ns" ] || [ -z "$cm_name" ] || [ -z "$key_name" ] && continue
        
        # Fetch the current value for this key
        key_val=$(kubectl get configmap "${cm_name}" -n "${ns}" -o jsonpath="{.data.${key_name}}" 2>/dev/null || echo "")
        echo "${ns}|${cm_name}|${key_name}|${key_val}" >> "${TSDB_CONFIGMAPS_VALUES}"
    done < "${TSDB_CONFIGMAPS_LIST}"
    
    log_success "Original ConfigMap values saved to ${TSDB_CONFIGMAPS_VALUES}"
else
    log_info "Using existing ConfigMap values file: ${TSDB_CONFIGMAPS_VALUES}"
fi

if [ ! -f "${TSDB_DEPLOY_STS_VALUES}" ]; then
    log_info "First run detected - capturing original Deployment/StatefulSet values..."
    
    while IFS='|' read -r ns resource env_name; do
        [ -z "$ns" ] || [ -z "$resource" ] || [ -z "$env_name" ] && continue
        
        resource_type=$(echo "$resource" | cut -d'/' -f1 | tr '[:upper:]' '[:lower:]')
        resource_name=$(echo "$resource" | cut -d'/' -f2)
        
        # Fetch the current value for this env variable
        env_val=$(kubectl get "${resource_type}" "${resource_name}" -n "${ns}" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="'"${env_name}"'")].value}' 2>/dev/null || echo "")
        
        echo "${ns}|${resource}|${env_name}|${env_val}" >> "${TSDB_DEPLOY_STS_VALUES}"
    done < "${TSDB_DEPLOY_STS_LIST}"
    
    log_success "Original Deployment/StatefulSet values saved to ${TSDB_DEPLOY_STS_VALUES}"
else
    log_info "Using existing Deployment/StatefulSet values file: ${TSDB_DEPLOY_STS_VALUES}"
fi

# Parse and update environment variables for each resource
log_info "Updating environment variables for all resources..."

if [ "${REVERT_UPDATE_ENDPOINT}" = "true" ]; then
    # REVERT MODE - Read from value file and restore
    if [ -s "${TSDB_CONFIGMAPS_VALUES}" ]; then
        log_info "Reverting ConfigMaps to original values..."
        
        while IFS='|' read -r ns cm_name key_name original_value; do
            [ -z "$ns" ] || [ -z "$cm_name" ] || [ -z "$key_name" ] && continue
            log_info "Processing ConfigMap/${cm_name} - ${key_name}"
            log_info "  Reverting to: ${original_value}"
            
            kubectl patch configmap "${cm_name}" -n "${ns}" --type='json' \
                -p="[{\"op\":\"replace\",\"path\":\"/data/${key_name}\",\"value\":\"${original_value}\"}]" && \
                log_success "  Reverted ConfigMap/${cm_name}" || log_warning "  Failed to revert"
        done < "${TSDB_CONFIGMAPS_VALUES}"
        log_success "ConfigMap keys reverted"
    else
        log_error "No ConfigMap values file found for revert. Cannot proceed."
        exit 1
    fi
else
    # UPDATE MODE - Calculate new values and update
    if [ -s "${TSDB_CONFIGMAPS_LIST}" ]; then
        log_info "Updating ConfigMaps to PostgreSQL..."
        
        while IFS='|' read -r ns cm_name key_name; do
            [ -z "$ns" ] || [ -z "$cm_name" ] || [ -z "$key_name" ] && continue
            log_info "Processing ConfigMap/${cm_name} - ${key_name}"
            
            key_val=$(kubectl get configmap "${cm_name}" -n "${ns}" -o jsonpath="{.data.${key_name}}")
            [ -z "$key_val" ] && { log_warning "  Could not retrieve value"; continue; }
            
            new_val=""
            if echo "$key_name" | grep -iq "host"; then
                new_val="${POSTGRES_HOST}"
            elif echo "$key_name" | grep -iq "port"; then
                new_val="${POSTGRES_PORT}"
            elif echo "$key_name" | grep -iq "uri\|url"; then
                log_info "  Current URI: ${key_val}"
                new_val=$(update_tsdb_uri "$key_val")
                log_info "  New URI: ${new_val}"
                
            elif echo "$key_name" | grep -iq "sslmode\|ssl_mode\|ssl-mode"; then
                log_info "  Updating SSL mode to: ${POSTGRES_SSLMODE}"
                new_val="${POSTGRES_SSLMODE}"
                
            elif echo "$key_name" | grep -iq "ssl"; then
                if [ "${POSTGRES_SSL_ENABLED}" = "true" ]; then
                    log_info "  Updating ${key_name} to: true"
                    new_val="true"
                else
                    log_info "  Updating ${key_name} to: false"
                    new_val="false"
                fi
            else
                log_warning "  Skipping ${key_name}"; continue
            fi
            
            if [ -n "$new_val" ]; then
                log_info "  Setting ${key_name}=${new_val}"
                kubectl patch configmap "${cm_name}" -n "${ns}" --type='json' \
                    -p="[{\"op\":\"replace\",\"path\":\"/data/${key_name}\",\"value\":\"${new_val}\"}]" && \
                    log_success "  Updated ConfigMap/${cm_name}" || log_warning "  Failed to update"
            fi
        done < "${TSDB_CONFIGMAPS_LIST}"
        log_success "ConfigMap keys updated"
    else
        log_info "No ConfigMaps with TimescaleDB keys found"
    fi
fi

if [ "${REVERT_UPDATE_ENDPOINT}" = "true" ]; then
    # REVERT MODE - Read from value file and restore
    if [ -s "${TSDB_DEPLOY_STS_VALUES}" ]; then
        log_info "Reverting Deployments/StatefulSets to original values..."
        
        while IFS='|' read -r ns resource env_name original_value; do
            [ -z "$ns" ] || [ -z "$resource" ] || [ -z "$env_name" ] && continue
            
            resource_type=$(echo "$resource" | cut -d'/' -f1 | tr '[:upper:]' '[:lower:]')
            resource_name=$(echo "$resource" | cut -d'/' -f2)
            
            log_info "Processing ${resource_type}/${resource_name} - ${env_name}"
            log_info "  Reverting to: ${original_value}"

            # Handle password fields differently - patch back to old TSDB secret
            if echo "$env_name" | grep -iq "pass\|password"; then
                update_deploy_sts_secretref "${resource_type}" "${resource_name}" "${ns}" "${env_name}" \
                    "${TSDB_SECRET_NAME}" "${TSDB_SECRET_PASSWORD_KEY}"

            elif [ "${TSDB_INSTALLED}" = "false" ] && echo "$env_name" | grep -iq "user\|username"; then
                update_deploy_sts_secretref "${resource_type}" "${resource_name}" "${ns}" "${env_name}" \
                    "${TSDB_SECRET_NAME}" "${TSDB_SECRET_USER_KEY}"

            else
                # For non-password fields, use the original value
                update_deploy_sts_env "${resource_type}" "${resource_name}" "${env_name}" "${original_value}" "${ns}"
            fi            
        done < "${TSDB_DEPLOY_STS_VALUES}"
        log_success "Deployment/StatefulSet values reverted"
    else
        log_error "No Deployment/StatefulSet values file found for revert. Cannot proceed."
        exit 1
    fi
else
    # UPDATE MODE - Calculate new values and update
    while IFS='|' read -r ns resource env_name; do
        [ -z "$ns" ] || [ -z "$resource" ] || [ -z "$env_name" ] && continue
        
        resource_type=$(echo "$resource" | cut -d'/' -f1 | tr '[:upper:]' '[:lower:]')  # Convert to lowercase
        resource_name=$(echo "$resource" | cut -d'/' -f2)

        log_info "Processing ${resource_type}/${resource_name} - ${env_name}"
        
        # Determine the value based on env name pattern
        if echo "$env_name" | grep -iq "host"; then
            update_deploy_sts_env ${resource_type} ${resource_name} ${env_name} ${POSTGRES_HOST} ${ns}

        elif echo "$env_name" | grep -iq "port"; then
            update_deploy_sts_env ${resource_type} ${resource_name} ${env_name} ${POSTGRES_PORT} ${ns}

        elif echo "$env_name" | grep -iq "user\|username"; then
            if [ "${TSDB_INSTALLED}" = "true" ]; then
                update_deploy_sts_env ${resource_type} ${resource_name} ${env_name} ${POSTGRES_USER} ${ns}
            else
                update_deploy_sts_secretref "${resource_type}" "${resource_name}" "${ns}" "${env_name}" \
                    "${POSTGRES_SECRET_NAME}" "${POSTGRES_SECRET_USER_KEY}"
            fi
            
        elif echo "$env_name" | grep -iq "pass\|password"; then
            update_deploy_sts_secretref "${resource_type}" "${resource_name}" "${ns}" "${env_name}" \
                "${POSTGRES_SECRET_NAME}" "${POSTGRES_SECRET_PASSWORD_KEY}"                            
        elif echo "$env_name" | grep -iq "uri\|url"; then
            log_info "Setting ${env_name} to Postgres URI"

            env_val=$(kubectl get ${resource_type} "${resource_name}" -n "${ns}" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="'"${env_name}"'")].value}')

            if [ -n "$env_val" ]; then
                log_info "  Current URI: ${env_val}"
                new_val=$(update_tsdb_uri "$env_val")
                log_info "  New URI: ${new_val}"
                update_deploy_sts_env "${resource_type}" "${resource_name}" "${env_name}" "${new_val}" "${ns}"
            else
                log_warning "  Could not retrieve current value for ${env_name}"
            fi
        elif echo "$env_name" | grep -iq "sslmode\|ssl_mode\|ssl-mode"; then
            log_info "  Updating SSL mode to: ${POSTGRES_SSLMODE}"
            update_deploy_sts_env "${resource_type}" "${resource_name}" "${env_name}" "${POSTGRES_SSLMODE}" "${ns}"
            
        elif echo "$env_name" | grep -iq "ssl"; then
            if [ "${POSTGRES_SSL_ENABLED}" = "true" ]; then
                log_info "  Updating ${env_name} to: true"
                update_deploy_sts_env "${resource_type}" "${resource_name}" "${env_name}" "true" "${ns}"
            else
                log_info "  Updating ${env_name} to: false"
                update_deploy_sts_env "${resource_type}" "${resource_name}" "${env_name}" "false" "${ns}"
            fi
        else
            log_warning "  Skipping ${env_name} - Not updating..."
            continue
        fi
    
    done < "${TSDB_DEPLOY_STS_LIST}"
fi

log_success "Environment variables updated for all resources"

# Check connections
log_info "Verifying database connections"

log_info "Testing direct PostgreSQL connection..."
test_connection "${POSTGRES_HOST}" "${POSTGRES_PORT}" "${POSTGRES_DATABASE}" "${POSTGRES_USER}" "${POSTGRES_PASSWORD}" "PostgreSQL"

if [ "${REVERT_UPDATE_ENDPOINT}" = "true" ]; then
    log_success "Endpoint revert process completed!"
    update_migration_status "revert_endpoint_update" "completed" "Successfully reverted endpoints to TimescaleDB"
else
    log_success "Endpoint update process completed!"
    update_migration_status "update_endpoint" "completed" "Successfully updated endpoints to PostgreSQL"
fi

# Final summary
log_success "Application endpoint updated to PostgreSQL"
log_info "Database credentials updated in all deployments and statefulsets"
log_info ""
log_info "Next Steps:"
log_info "1. Monitor application logs for any connection issues"
log_info "2. Verify application functionality"
log_info "3. Resource list saved to: ${TSDB_DEPLOY_STS_LIST}"

exit 0