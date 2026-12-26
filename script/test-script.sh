#!/usr/bin/env bash
# scripts/test-script.sh
# Usage: test-script.sh [variant] [deployment] [namespace]
#   e.g. test-script.sh v2 gateway default
#
# Expected env vars (from CI, secrets):
#   username, password, clientSecret
set -e

variant=${1:-${VARIANT:-v2}}
deployment=${2:-${DEPLOYMENT_NAME:-gateway}}
namespace=${3:-${NAMESPACE:-default}}

timed() {
  local end dt dd dt2 dh dt3 dm ds
  end=$(date +%s)
  dt=$((end - $1))
  dd=$((dt / 86400))
  dt2=$((dt - 86400 * dd))
  dh=$((dt2 / 3600))
  dt3=$((dt2 - 3600 * dh))
  dm=$((dt3 / 60))
  ds=$((dt3 - 60 * dm))
  LC_NUMERIC=C printf "\nTotal runtime: %02d min %02d seconds\n" "$dm" "$ds"
}

COLLECTION="$variant/postman/collection.json"
ENVIRONMENT="$variant/postman/environment.json"

[[ -f "$COLLECTION"  ]] || { echo "Collection not found:  $COLLECTION"  >&2; exit 1; }
[[ -f "$ENVIRONMENT" ]] || { echo "Environment not found: $ENVIRONMENT" >&2; exit 1; }

# --- Common newman env-var args (secrets come from workflow env:) ---
NEWMAN_ENV_ARGS=()
[[ -n "${username:-}"     ]] && NEWMAN_ENV_ARGS+=(--env-var "username=$username")
[[ -n "${password:-}"     ]] && NEWMAN_ENV_ARGS+=(--env-var "password=$password")
[[ -n "${clientSecret:-}" ]] && NEWMAN_ENV_ARGS+=(--env-var "clientSecret=$clientSecret")

run_newman() {
  local folder=$1
  echo
  echo "=== newman: folder '$folder' ==="
  newman run \
    --delay-request=100 \
    --folder="$folder" \
    --environment "$ENVIRONMENT" \
    --export-environment "$ENVIRONMENT" \
    "${NEWMAN_ENV_ARGS[@]}" \
    "$COLLECTION"
}

success() {
  run_newman "success"
}

step() {
  local step=$1
  local replicas
  if [[ $((step % 2)) -eq 0 ]]; then
    replicas=1
  else
    replicas=0
  fi

  printf "\n=== Step %d: scale %s to %s replicas (ns=%s) ===\n" \
    "$step" "$deployment" "$replicas" "$namespace"

  kubectl scale deployment "$deployment" -n "$namespace" --replicas "$replicas"

  if [[ "$replicas" -eq 0 ]]; then
    echo "Waiting for pods of $deployment to terminate..."
    kubectl wait -n "$namespace" \
      --for=delete pod \
      -l "app.kubernetes.io/instance=$deployment" \
      --timeout=90s || true
  else
    echo "Waiting for $deployment rollout..."
    kubectl rollout status deployment "$deployment" -n "$namespace" --timeout=120s
    kubectl wait -n "$namespace" \
      --for=condition=Ready pod \
      -l "app.kubernetes.io/instance=$deployment" \
      --timeout=120s
  fi

  # Дать kube-proxy / ingress-nginx обновить список endpoints
  sleep 3

  # Запускаем ПАПКУ, соответствующую номеру шага (step1..step4),
  # а не общий "success".
  run_newman "step$step"

  printf "=== Step %d completed ===\n" "$step"
}

start=$(date +%s)
trap 'timed "$start"' EXIT

printf "=== Start test scenario (variant=%s, deployment=%s, namespace=%s) ===\n" \
  "$variant" "$deployment" "$namespace"

# 1) все сервисы живы — полный happy-path
success

# 2) gateway down — step1 ожидает 5xx
step 1

# 3) gateway up   — step2 ожидает 200
step 2

# 4) gateway down — step3 ожидает 5xx
step 3

# 5) gateway up   — step4 ожидает 200
step 4
