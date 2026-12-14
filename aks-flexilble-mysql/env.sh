#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Environment for: AKS + Veeam Kasten + Azure Database for MySQL Flexible Server
# Usage:  source ./scripts/env.sh
# Edit the values below before sourcing. Anything already exported wins.
# ---------------------------------------------------------------------------

# ---- Azure basics ----
export AZ_SUBSCRIPTION_ID="${AZ_SUBSCRIPTION_ID:-}"          # empty = current `az account` subscription
export AZ_LOCATION="${AZ_LOCATION:-centralindia}"
export RG_NAME="${RG_NAME:-se-aks-rg}"

# ---- AKS ----
export AKS_CLUSTER_NAME="${AKS_CLUSTER_NAME:-se-aks}"
export AKS_NODE_COUNT="${AKS_NODE_COUNT:-2}"
export AKS_NODE_VM_SIZE="${AKS_NODE_VM_SIZE:-Standard_D4s_v5}"

# ---- Azure Database for MySQL Flexible Server ----
# Server name must be globally unique (becomes <name>.mysql.database.azure.com)
export MYSQL_SERVER_NAME="${MYSQL_SERVER_NAME:-se-aks-mysql-$(whoami | tr -cd 'a-z0-9' | cut -c1-8)}"
export MYSQL_DB_NAME="${MYSQL_DB_NAME:-selabdb}"
export MYSQL_ADMIN_USER="${MYSQL_ADMIN_USER:-dbadmin}"
export MYSQL_VERSION="${MYSQL_VERSION:-8.0.21}"              # 8.0.21 matches the 8.0 client in the Kanister mysql-sidecar image
export MYSQL_TIER="${MYSQL_TIER:-Burstable}"
export MYSQL_SKU="${MYSQL_SKU:-Standard_B1ms}"
export MYSQL_STORAGE_GB="${MYSQL_STORAGE_GB:-20}"
export MYSQL_PORT="3306"
# MYSQL_ADMIN_PASSWORD is prompted for if not exported (never stored in this file)

# ---- Kasten ----
export K10_NAMESPACE="kasten-io"
export K10_RELEASE="k10"
export K10_CHART_VERSION="${K10_CHART_VERSION:-}"            # empty = latest chart
export K10_STORAGE_CLASS="${K10_STORAGE_CLASS:-managed-csi}"
export K10_SA_NAME="k10-admin-sa"
# Who may reach the Kasten dashboard LoadBalancer. Use your public IP /32.
# Example: export K10_ALLOWED_CIDRS="203.0.113.10/32"   (comma-separate several)
export K10_ALLOWED_CIDRS="${K10_ALLOWED_CIDRS:-}"

# Kanister tools image used inside the blueprint (has mysqldump 8.0 + kando).
# Match it to the Kanister version of your Kasten release (see readme, "Versions").
export KANISTER_VERSION="${KANISTER_VERSION:-0.121.0}"

# ---- Location profile (Azure Blob) ----
# Storage account names: 3-24 chars, lowercase letters and digits, globally unique
export STORAGE_ACCOUNT="${STORAGE_ACCOUNT:-seaksk10$(whoami | tr -cd 'a-z0-9' | cut -c1-8)}"
export STORAGE_CONTAINER="${STORAGE_CONTAINER:-k10-backups}"
export K10_PROFILE_NAME="azure-blob"

# ---- App namespace / blueprint objects ----
export APP_NAMESPACE="dummy"
export DB_SECRET_NAME="azure-mysql-credentials"
export DB_CONFIGMAP_NAME="azure-mysql-config"
export BLUEPRINT_NAME="azure-mysql-flex-bp"
export BINDING_NAME="azure-mysql-flex-binding"
export BINDING_LABEL_KEY="kasten.io/blueprint-profile"
export BINDING_LABEL_VALUE="azure-mysql-flex"
# Label on the namespace itself (identifies it as a Kasten-protected external-DB app)
export NAMESPACE_LABEL_KEY="kasten.io/protect"
export NAMESPACE_LABEL_VALUE="azure-mysql"
export POLICY_NAME="dummy-azure-mysql-backup"
export CLIENT_POD="mysql-client"

export AZURE_CORE_ONLY_SHOW_ERRORS=true
