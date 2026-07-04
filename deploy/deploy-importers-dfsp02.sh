#!/usr/bin/env bash
# deploy-importers-dfsp02.sh
#
# Deploys ph-ee-importer-rdbms and ph-ee-importer-es to the phee-dfsp02 namespace on ph1.
#
# Run this from a machine that can reach the infrastructure (has jumphost access).
# The script must be run from the directory containing this file, or adjust SCRIPT_DIR below.
#
# Usage:
#   bash deploy-importers-dfsp02.sh [--skip-image-import] [--mysql-password <pwd>]
#
# Options:
#   --skip-image-import   Skip the Docker pull + k3s import step (use if images already imported)
#   --mysql-password      MySQL password for mifos user (default: "password")
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Config ---
ML2="ml2"
PH1="ph1"
PG1="pg1"
EL1="el1"

RDBMS_IMAGE="docker.io/openmf/ph-ee-importer-rdbms:v1.14.1"
ES_IMAGE="docker.io/openmf/ph-ee-importer-es:v1.14.0"

NAMESPACE="phee-dfsp02"
MYSQL_PASSWORD="password"
SKIP_IMAGE_IMPORT=false

# --- Argument parsing ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-image-import) SKIP_IMAGE_IMPORT=true; shift ;;
    --mysql-password) MYSQL_PASSWORD="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

echo "=== Step 0: Pre-flight checks ==="

echo "Checking Kafka topic zeebe-export-dfsp02 exists on rd1..."
ssh rd1 "sudo /opt/kafka/bin/kafka-topics.sh --bootstrap-server 10.126.100.9:9092 --list 2>/dev/null | grep zeebe-export-dfsp02" \
  && echo "  Topic exists." \
  || { echo "  WARNING: Topic zeebe-export-dfsp02 NOT found. Creating it..."; \
       ssh rd1 "sudo /opt/kafka/bin/kafka-topics.sh --bootstrap-server 10.126.100.9:9092 --create --topic zeebe-export-dfsp02 --partitions 1 --replication-factor 1 2>/dev/null || true"; }

echo "Checking Elasticsearch reachable on el1:9200..."
ssh el1 "curl -sf http://localhost:9200/_cluster/health?pretty" | grep -q '"status"' \
  && echo "  Elasticsearch OK." \
  || { echo "  ERROR: Elasticsearch not reachable on el1:9200"; exit 1; }

echo "Checking MySQL reachable on pg1:3306..."
ssh pg1 "mysql -u mifos -p${MYSQL_PASSWORD} dfsp02 -e 'SELECT 1;' 2>/dev/null" \
  && echo "  MySQL OK (password='${MYSQL_PASSWORD}')." \
  || { echo "  ERROR: MySQL not reachable with password='${MYSQL_PASSWORD}'"; \
       echo "  Try: --mysql-password mifos"; exit 1; }

# Patch the MySQL password into the RDBMS manifest
echo "=== Patching MySQL password in RDBMS manifest ==="
TMPDIR_MANIFESTS=$(mktemp -d)
cp "${SCRIPT_DIR}/ph-ee-importer-rdbms-dfsp02.yaml" "${TMPDIR_MANIFESTS}/ph-ee-importer-rdbms-dfsp02.yaml"
cp "${SCRIPT_DIR}/ph-ee-importer-es-dfsp02.yaml" "${TMPDIR_MANIFESTS}/ph-ee-importer-es-dfsp02.yaml"

# Replace the password placeholder in the ConfigMap and the Deployment env var
sed -i "s/schema_password: password/schema_password: ${MYSQL_PASSWORD}/g" \
  "${TMPDIR_MANIFESTS}/ph-ee-importer-rdbms-dfsp02.yaml"
sed -i "s/value: \"password\"/value: \"${MYSQL_PASSWORD}\"/g" \
  "${TMPDIR_MANIFESTS}/ph-ee-importer-rdbms-dfsp02.yaml"

echo "=== Step 1: Pull and import Docker images ==="

if [ "${SKIP_IMAGE_IMPORT}" = "false" ]; then

  echo "-- Checking if RDBMS image already present on ph1..."
  if ssh ph1 "sudo k3s ctr images ls 2>/dev/null | grep -q 'ph-ee-importer-rdbms.*v1.14.1'"; then
    echo "  RDBMS image already in k3s — skipping pull."
  else
    echo "  Pulling ${RDBMS_IMAGE} on ml2..."
    ssh ${ML2} "docker pull --platform linux/amd64 ${RDBMS_IMAGE}"
    echo "  Saving and importing RDBMS image into ph1 k3s..."
    ssh ${ML2} "docker save openmf/ph-ee-importer-rdbms:v1.14.1" \
      | ssh ${PH1} "sudo k3s ctr images import -"
    echo "  RDBMS image imported."
  fi

  echo "-- Checking if ES image already present on ph1..."
  if ssh ph1 "sudo k3s ctr images ls 2>/dev/null | grep -q 'ph-ee-importer-es.*v1.14.0'"; then
    echo "  ES image already in k3s — skipping pull."
  else
    echo "  Pulling ${ES_IMAGE} on ml2..."
    ssh ${ML2} "docker pull --platform linux/amd64 ${ES_IMAGE}"
    echo "  Saving and importing ES image into ph1 k3s..."
    ssh ${ML2} "docker save openmf/ph-ee-importer-es:v1.14.0" \
      | ssh ${PH1} "sudo k3s ctr images import -"
    echo "  ES image imported."
  fi

else
  echo "  (--skip-image-import set; skipping Docker pull/import)"
fi

echo "=== Step 2: Inspect image configs (optional sanity check) ==="

echo "Checking RDBMS importer config file location on ml2..."
ssh ${ML2} "docker run --rm --entrypoint='' openmf/ph-ee-importer-rdbms:mifos-v2.0.0 \
  find / -name 'application*.yml' -o -name 'application*.yaml' 2>/dev/null | head -10" 2>/dev/null || true

echo "Checking ES importer config file location on ml2..."
ssh ${ML2} "docker run --rm --entrypoint='' openmf/ph-ee-importer-es:latest \
  find / -name 'application*.yml' -o -name 'application*.yaml' 2>/dev/null | head -10" 2>/dev/null || true

echo "=== Step 3: Apply Kubernetes manifests ==="

echo "Copying manifests to ph1..."
scp "${TMPDIR_MANIFESTS}/ph-ee-importer-rdbms-dfsp02.yaml" ${PH1}:/tmp/
scp "${TMPDIR_MANIFESTS}/ph-ee-importer-es-dfsp02.yaml" ${PH1}:/tmp/

echo "Applying manifests on ph1..."
ssh ${PH1} "sudo kubectl apply -f /tmp/ph-ee-importer-rdbms-dfsp02.yaml"
ssh ${PH1} "sudo kubectl apply -f /tmp/ph-ee-importer-es-dfsp02.yaml"

echo "Cleaning up temp files..."
rm -rf "${TMPDIR_MANIFESTS}"

echo "=== Step 4: Wait for pods to be ready ==="

echo "Waiting up to 3 minutes for pods to start in ${NAMESPACE}..."
ssh ${PH1} "sudo kubectl rollout status deployment/ph-ee-importer-rdbms -n ${NAMESPACE} --timeout=180s" || true
ssh ${PH1} "sudo kubectl rollout status deployment/ph-ee-importer-es -n ${NAMESPACE} --timeout=180s" || true

echo ""
echo "=== Step 5: Verify pod status and logs ==="

echo "--- Pod status ---"
ssh ${PH1} "sudo kubectl get pods -n ${NAMESPACE} -l 'app in (ph-ee-importer-rdbms,ph-ee-importer-es)' -o wide"

echo ""
echo "--- RDBMS importer logs (last 30 lines) ---"
RDBMS_POD=$(ssh ${PH1} "sudo kubectl get pods -n ${NAMESPACE} -l app=ph-ee-importer-rdbms -o jsonpath='{.items[0].metadata.name}' 2>/dev/null")
if [ -n "${RDBMS_POD}" ]; then
  ssh ${PH1} "sudo kubectl logs -n ${NAMESPACE} ${RDBMS_POD} --tail=30" || true
fi

echo ""
echo "--- ES importer logs (last 30 lines) ---"
ES_POD=$(ssh ${PH1} "sudo kubectl get pods -n ${NAMESPACE} -l app=ph-ee-importer-es -o jsonpath='{.items[0].metadata.name}' 2>/dev/null")
if [ -n "${ES_POD}" ]; then
  ssh ${PH1} "sudo kubectl logs -n ${NAMESPACE} ${ES_POD} --tail=30" || true
fi

echo ""
echo "=== Step 6: Verify data pipeline (after a test transfer) ==="

echo "Checking for zeebe-* indices in Elasticsearch..."
ssh ${EL1} "curl -s http://localhost:9200/_cat/indices?v | grep zeebe" || echo "  No zeebe indices yet (expected if no transfers sent yet)"

echo ""
echo "Checking transfer count in MySQL dfsp02.transfers..."
ssh ${PG1} "mysql -u mifos -p${MYSQL_PASSWORD} dfsp02 -e 'SELECT COUNT(*) AS transfer_count FROM transfers;' 2>/dev/null" || \
  echo "  Could not query MySQL (no transfers yet or table doesn't exist yet)"

echo ""
echo "=== Deployment complete ==="
echo ""
echo "NEXT STEPS:"
echo "  1. If pods are CrashLoopBackOff, check logs with:"
echo "     ssh ${PH1} 'sudo kubectl logs -n ${NAMESPACE} -l app=ph-ee-importer-rdbms --previous'"
echo "     ssh ${PH1} 'sudo kubectl logs -n ${NAMESPACE} -l app=ph-ee-importer-es --previous'"
echo ""
echo "  2. Common issues:"
echo "     - MySQL password wrong: re-run with --mysql-password mifos"
echo "     - Health endpoint not /actuator/health: remove livenessProbe/readinessProbe"
echo "     - Wrong config mount path: check 'find / -name application-tenants.yml' inside container"
echo ""
echo "  3. To watch logs live:"
echo "     ssh ${PH1} 'sudo kubectl logs -n ${NAMESPACE} -l app=ph-ee-importer-rdbms -f'"
