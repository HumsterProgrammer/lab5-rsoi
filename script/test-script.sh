#!/usr/bin/env bash

set -e

variant=${1:-${VARIANT}}
deployment=${2:-${DEPLOYMENT_NAME}}
namespace=${3:-${NAMESPACE}}

[[ -z $namespace ]] && namespace="default"

path=$(dirname "$0")

timed() {
  end=$(date +%s)
  dt=$(($end - $1))
  dd=$(($dt / 86400))
  dt2=$(($dt - 86400 * $dd))
  dh=$(($dt2 / 3600))
  dt3=$(($dt2 - 3600 * $dh))
  dm=$(($dt3 / 60))
  ds=$(($dt3 - 60 * $dm))

  LC_NUMERIC=C printf "\nTotal runtime: %02d min %02d seconds\n" "$dm" "$ds"
}

success() {
  newman run \
    --delay-request=100 \
    --folder=success \
    --export-environment "$variant"/postman/environment.json \
    --environment "$variant"/postman/environment.json \
    "$variant"/postman/collection.json
}

step() {
  local step=$1
  [[ $((step % 2)) -eq 0 ]] && replicas=1 || replicas=0

  printf "=== Step %d: scale %s to %s ===\n" "$step" "$deployment" "$replicas"

  kubectl scale deployment "$deployment" -n "$namespace" --replicas "$replicas"

  if [[ "$replicas" -eq 0 ]]; then
    # Ждём, пока поды реально исчезнут (иначе запрос ещё попадёт на живой под → 200)
    echo "Waiting for pods of $deployment to terminate..."
    kubectl wait -n "$namespace" \
      --for=delete pod \
      -l app.kubernetes.io/instance="$deployment" \
      --timeout=90s || true
  else
    # Ждём, пока deployment станет доступным (rollout status ждёт minAvailable)
    echo "Waiting for $deployment rollout to complete..."
    kubectl rollout status deployment "$deployment" -n "$namespace" --timeout=120s

    # Дополнительно ждём Ready у подов (rollout status иногда возвращается раньше,
    # чем readinessProbe успевает пройти)
    kubectl wait -n "$namespace" \
      --for=condition=Ready pod \
      -l app.kubernetes.io/instance="$deployment" \
      --timeout=120s
  fi

  # Небольшая пауза, чтобы kube-proxy/ingress-nginx обновили список эндпоинтов
  sleep 3

  newman run \
    --delay-request=100 \
    --folder=success \
    --export-environment "$variant"/postman/environment.json \
    --environment "$variant"/postman/environment.json \
    --env-var "password=${KEYCLOAK_TEST_PASSWORD}" \
    --env-var "clientSecret=${KEYCLOAK_CLIENT_SECRET}" \
    "$variant"/postman/collection.json

  printf "=== Step %d completed ===\n" "$step"
}

start=$(date +%s)
trap 'timed $start' EXIT

printf "=== Start test scenario ===\n"

# success execute
success

# stop service
step 1

# start service
step 2

# stop service
step 3

# start service
step 4
