#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID=""
CHANNEL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) PROJECT_ID="$2"; shift 2 ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

if [[ -z "${PROJECT_ID}" ]]; then
  echo "Usage: $0 --project <PROJECT_ID> [--channel projects/<PROJECT_ID>/notificationChannels/<ID>]"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLICY_DIR="${SCRIPT_DIR}/../policies"

for f in "${POLICY_DIR}"/*.json; do
  echo "Creating policy from $(basename "$f") in project ${PROJECT_ID}..."
  if [[ -n "${CHANNEL}" ]]; then
    gcloud monitoring policies create \
      --project="${PROJECT_ID}" \
      --policy-from-file="${f}" \
      --notification-channels="${CHANNEL}" \
      --quiet
  else
    gcloud monitoring policies create \
      --project="${PROJECT_ID}" \
      --policy-from-file="${f}" \
      --quiet
  fi
done

echo "Done! Verify in Console: https://console.cloud.google.com/monitoring/alerting?project=${PROJECT_ID}"
