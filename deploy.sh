#!/bin/bash
# Copyright (c) 2024, Oracle and/or its affiliates.
# Licensed under the Universal Permissive License v1.0 as shown at https://oss.oracle.com/licenses/upl.

# Helper script to deploy OCI Kubernetes Monitoring solution using Helm charts.
# The script automatically discovers the current OKE cluster details, enables
# Logging Analytics, creates IAM dynamic groups and policies, provisions a log
# group and installs the monitoring Helm chart. The script assumes OCI CLI,
# kubectl and Helm are installed and configured for the target cluster.

set -euo pipefail

# Logging helpers
log() {
    echo -e "$(date '+%Y-%m-%d %H:%M:%S') $1"
}

error_and_exit() {
    log "$1"
    exit 1
}

# Check dependencies
command -v kubectl >/dev/null 2>&1 || error_and_exit "kubectl command not found"
command -v helm >/dev/null 2>&1 || error_and_exit "helm command not found"
command -v oci >/dev/null 2>&1 || error_and_exit "oci CLI command not found"
command -v jq >/dev/null 2>&1 || error_and_exit "jq command not found"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
CHART_DIR="${SCRIPT_DIR}/charts/oci-onm"

# Derive cluster OCID from kubeconfig (cluster name is prefixed with 'cluster.')
CLUSTER_OCID=$(kubectl config view --minify -o jsonpath='{.clusters[0].name}' | cut -d. -f2-)
if [[ -z "${CLUSTER_OCID}" ]]; then
    error_and_exit "Unable to determine cluster OCID from kubeconfig"
fi

# Fetch cluster information
CLUSTER_INFO=$(oci ce cluster get --cluster-id "${CLUSTER_OCID}" \
    --query 'data.{name:name,compartment:compartment-id,timeCreated:"time-created"}' --raw-output)
CLUSTER_NAME=$(echo "${CLUSTER_INFO}" | jq -r '.name')
OKE_COMPARTMENT_OCID=$(echo "${CLUSTER_INFO}" | jq -r '.compartment')
CLUSTER_CREATED_AT=$(echo "${CLUSTER_INFO}" | jq -r '.timeCreated')
CLUSTER_CREATED_TS=$(date -u -d "${CLUSTER_CREATED_AT}" '+%Y%m%d%H%M%S')
TENANCY_OCID=$(grep '^tenancy=' ~/.oci/config | head -n1 | cut -d= -f2)

# Determine Logging Analytics namespace
LA_NAMESPACE=$(oci os ns get --query 'data' --raw-output)
if [[ -z "${LA_NAMESPACE}" || "${LA_NAMESPACE}" == "null" ]]; then
    error_and_exit "Unable to determine Logging Analytics namespace"
fi

# Enable Logging Analytics namespace
log "Enabling Logging Analytics namespace ${LA_NAMESPACE}"
oci log-analytics namespace update \
    --namespace-name "${LA_NAMESPACE}" \
    --is-enabled true \
    --compartment-id "${OKE_COMPARTMENT_OCID}" >/dev/null

# Create or retrieve Logging Analytics log group
LOG_GROUP_NAME="${CLUSTER_NAME}-${CLUSTER_CREATED_TS}"
EXISTING_LOG_GROUP_OCID=$(oci log-analytics log-group list \
    --namespace-name "${LA_NAMESPACE}" \
    --compartment-id "${OKE_COMPARTMENT_OCID}" \
    --query "data[?\"display-name\"=='${LOG_GROUP_NAME}'].id | [0]" --raw-output)

if [[ -z "${EXISTING_LOG_GROUP_OCID}" || "${EXISTING_LOG_GROUP_OCID}" == "null" ]]; then
    log "Creating log group ${LOG_GROUP_NAME}"
    LA_LOG_GROUP_OCID=$(oci log-analytics log-group create \
        --namespace-name "${LA_NAMESPACE}" \
        --compartment-id "${OKE_COMPARTMENT_OCID}" \
        --display-name "${LOG_GROUP_NAME}" \
        --description "Log group for OKE cluster ${CLUSTER_NAME} created at ${CLUSTER_CREATED_AT}" \
        --query 'data.id' --raw-output)
else
    LA_LOG_GROUP_OCID="${EXISTING_LOG_GROUP_OCID}"
    log "Using existing log group ${LOG_GROUP_NAME}"
fi

# Create dynamic group
DG_NAME="oci-kubernetes-monitoring-$(echo -n "${CLUSTER_OCID}" | md5sum | awk '{print substr($1,1,8)}')"
DG_RULE="ANY {ALL {instance.compartment.id='${OKE_COMPARTMENT_OCID}'}, ALL {resource.type='managementagent', resource.compartment.id='${OKE_COMPARTMENT_OCID}'}}"
DG_ID=$(oci iam dynamic-group list --compartment-id "${TENANCY_OCID}" \
    --query "data[?name=='${DG_NAME}'].id | [0]" --raw-output)

if [[ -z "${DG_ID}" || "${DG_ID}" == "null" ]]; then
    log "Creating dynamic group ${DG_NAME}"
    DG_ID=$(oci iam dynamic-group create \
        --compartment-id "${TENANCY_OCID}" \
        --name "${DG_NAME}" \
        --description "Dynamic group for monitoring agents on OKE cluster ${CLUSTER_NAME} (${CLUSTER_OCID})" \
        --matching-rule "${DG_RULE}" \
        --query 'data.id' --raw-output)
else
    log "Dynamic group ${DG_NAME} already exists"
fi

# Create policy
POLICY_NAME="oci-kubernetes-monitoring-$(echo -n "${CLUSTER_OCID}" | md5sum | awk '{print substr($1,1,8)}')"
POLICY_ID=$(oci iam policy list --compartment-id "${TENANCY_OCID}" \
    --query "data[?name=='${POLICY_NAME}'].id | [0]" --raw-output)

read -r -d '' POLICY_STATEMENTS <<POLICY
[
  "Allow dynamic-group ${DG_NAME} to use metrics in compartment id ${OKE_COMPARTMENT_OCID} WHERE target.metrics.namespace = 'mgmtagent_kubernetes_metrics'",
  "Allow dynamic-group ${DG_NAME} to {LOG_ANALYTICS_LOG_GROUP_UPLOAD_LOGS} in compartment id ${OKE_COMPARTMENT_OCID}",
  "Allow dynamic-group ${DG_NAME} to {LOG_ANALYTICS_DISCOVERY_UPLOAD} in tenancy"
]
POLICY

if [[ -z "${POLICY_ID}" || "${POLICY_ID}" == "null" ]]; then
    log "Creating policy ${POLICY_NAME}"
    POLICY_ID=$(oci iam policy create \
        --compartment-id "${TENANCY_OCID}" \
        --name "${POLICY_NAME}" \
        --description "Policy for OCI Kubernetes Monitoring on cluster ${CLUSTER_NAME} (${CLUSTER_OCID})" \
        --statements "${POLICY_STATEMENTS}" \
        --query 'data.id' --raw-output)
else
    log "Policy ${POLICY_NAME} already exists"
fi

log "Configuration summary:\n  Cluster OCID: ${CLUSTER_OCID}\n  Cluster Name: ${CLUSTER_NAME}\n  Cluster Created: ${CLUSTER_CREATED_AT}\n  Compartment OCID: ${OKE_COMPARTMENT_OCID}\n  LA Namespace: ${LA_NAMESPACE}\n  Log Group: ${LOG_GROUP_NAME} (${LA_LOG_GROUP_OCID})"
read -r -p "Proceed with deployment? (y/N): " CONFIRM
if [[ ! "${CONFIRM}" =~ ^[Yy]$ ]]; then
    log "Deployment aborted by user"
    exit 0
fi

# Install Helm chart
log "Installing Helm chart"
HELM_CMD=(helm upgrade --install oci-onm "${CHART_DIR}" \
    --set "global.kubernetesClusterID=${CLUSTER_OCID}" \
    --set "global.kubernetesClusterName=${CLUSTER_NAME}" \
    --set "oci-onm-logan.ociLANamespace=${LA_NAMESPACE}" \
    --set "oci-onm-logan.ociLALogGroupID=${LA_LOG_GROUP_OCID}")

"${HELM_CMD[@]}"

log "Deployment complete"

