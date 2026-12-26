#!/usr/bin/env bash
# Локальный прогон CI-пайплайна (эквивалент .github/workflows/classroom.yml)
#
# Использование:
#   ./scripts/run-local.sh                       # полный прогон
#   ./scripts/run-local.sh --from=keycloak       # начать с шага
#   ./scripts/run-local.sh --only=newman         # только один шаг
#   ./scripts/run-local.sh --skip-build          # пропустить сборку образов
#   ./scripts/run-local.sh --cleanup             # удалить все релизы
#   ./scripts/run-local.sh --list                # список шагов
#   ./scripts/run-local.sh --help

set -euo pipefail

# ---------- Конфигурация (переопределяется через env или .env) ----------
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

if [ -f ".env" ]; then
  # shellcheck disable=SC1091
  set -a; source .env; set +a
fi

MINIKUBE_DRIVER="${MINIKUBE_DRIVER:-docker}"
MINIKUBE_CPUS="${MINIKUBE_CPUS:-4}"
MINIKUBE_MEMORY="${MINIKUBE_MEMORY:-8g}"
MINIKUBE_PROFILE="${MINIKUBE_PROFILE:-minikube}"

KC_REALM="${KC_REALM:-rsoi}"
KC_CLIENT_ID="${KC_CLIENT_ID:-gateway-client}"
KC_USERNAME="${KC_USERNAME:-testuser}"
KC_PASSWORD="${KC_PASSWORD:-}"
KC_CLIENT_SECRET="${KC_CLIENT_SECRET:-}"

POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-postgres}"

INGRESS_FILE="${INGRESS_FILE:-deploy/ingress/gateway-ingress.yaml}"
KEYCLOAK_VALUES="${KEYCLOAK_VALUES:-deploy/helm/hotels-service/values-keycloak.yaml}"
HELM_CHART="${HELM_CHART:-./deploy/helm/hotels-service}"

SERVICES=(loyalty payment reservation gateway)
DATABASES=(loyalties payments reservations)

# ---------- Разбор аргументов ----------
FROM_STEP=""
ONLY_STEP=""
SKIP_BUILD=0
ACTION="run"

for arg in "$@"; do
  case "$arg" in
    --from=*)     FROM_STEP="${arg#*=}" ;;
    --only=*)     ONLY_STEP="${arg#*=}" ;;
    --skip-build) SKIP_BUILD=1 ;;
    --cleanup)    ACTION="cleanup" ;;
    --list)       ACTION="list" ;;
    --help|-h)    ACTION="help" ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done

# ---------- Логирование ----------
c_red=$'\033[31m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'
c_blue=$'\033[34m'; c_reset=$'\033[0m'

log()  { echo "${c_blue}[ci]${c_reset} $*"; }
warn() { echo "${c_yellow}[warn]${c_reset} $*" >&2; }
err()  { echo "${c_red}[error]${c_reset} $*" >&2; }
ok()   { echo "${c_green}[ok]${c_reset} $*"; }

# ---------- Утилиты ----------
require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    err "Не найдена команда: $1"
    exit 1
  fi
}

minikube_ip() {
  minikube -p "$MINIKUBE_PROFILE" ip 2>/dev/null
}

ensure_ingress_reachable() {
  local ip
  ip=$(minikube_ip)
  if [ -z "$ip" ]; then
    err "Не удалось получить IP minikube"
    exit 1
  fi
  if ! curl -fsS -m 3 "http://$ip/realms/master" -H "Host: keycloak.local" >/dev/null 2>&1; then
    if [[ "$(uname)" == "Darwin" ]]; then
      err "Ingress недоступен с хоста. На macOS запустите 'sudo minikube tunnel' в другом терминале и повторите."
    else
      err "Ingress недоступен. Проверьте: curl -H 'Host: keycloak.local' http://$ip/realms/master"
    fi
    exit 1
  fi
}

# ---------- Шаги ----------
step_check_prereqs() {
  require_cmd minikube
  require_cmd kubectl
  require_cmd helm
  require_cmd curl
  require_cmd jq

  helm version --short >/dev/null 2>&1 || { err "Helm не работает"; exit 1; }

  if [ -z "$KC_USERNAME" ] || [ -z "$KC_PASSWORD" ] || [ -z "$KC_CLIENT_SECRET" ]; then
    err "Не заданы KC_USERNAME / KC_PASSWORD / KC_CLIENT_SECRET."
    err "Создайте .env с этими переменными или экспортируйте их."
    exit 1
  fi
  ok "Секреты заданы"

  if [[ "$(uname)" == "Darwin" ]]; then
    warn "macOS: для доступа к Ingress нужен 'sudo minikube tunnel' в другом терминале."
  fi
}

step_start_minikube() {
  if minikube -p "$MINIKUBE_PROFILE" status --format='{{.Host}}' 2>/dev/null | grep -q Running; then
    log "Minikube уже запущен"
  else
    minikube -p "$MINIKUBE_PROFILE" start \
      --driver="$MINIKUBE_DRIVER" \
      --cpus="$MINIKUBE_CPUS" \
      --memory="$MINIKUBE_MEMORY"
  fi
  kubectl cluster-info >/dev/null
}

step_enable_ingress() {
  minikube -p "$MINIKUBE_PROFILE" addons enable ingress >/dev/null 2>&1 || true
  kubectl wait --namespace ingress-nginx \
    --for=condition=available deployment/ingress-nginx-controller \
    --timeout=600s
}

step_build_images() {
  if [ "$SKIP_BUILD" = "1" ]; then
    log "Сборка образов пропущена (--skip-build)"
    return 0
  fi
  minikube -p "$MINIKUBE_PROFILE" image build -t hotels/loyalty:latest     ./v2/service_loyalty
  minikube -p "$MINIKUBE_PROFILE" image build -t hotels/payment:latest     ./v2/service_payment
  minikube -p "$MINIKUBE_PROFILE" image build -t hotels/reservation:latest ./v2/service_reservation
  minikube -p "$MINIKUBE_PROFILE" image build -t hotels/gateway:latest     ./v2/service_gateway

  log "Проверка образов в minikube"
  minikube -p "$MINIKUBE_PROFILE" image ls | grep -E 'hotels/(loyalty|payment|reservation|gateway)'
}

step_deploy_postgres() {
  helm upgrade --install postgres \
    oci://registry-1.docker.io/bitnamicharts/postgresql \
    --set auth.postgresPassword="$POSTGRES_PASSWORD" \
    --set primary.persistence.enabled=false \
    --timeout 5m
  kubectl rollout status statefulset/postgres-postgresql --timeout=300s
}

step_init_db() {
  local pgpass
  pgpass=$(kubectl get secret postgres-postgresql \
    -o jsonpath="{.data.postgres-password}" | base64 -d)

  for db in "${DATABASES[@]}"; do
    local exists
    exists=$(kubectl exec postgres-postgresql-0 -- \
      env PGPASSWORD="$pgpass" \
      psql -U postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$db'")
    if [ "$exists" != "1" ]; then
      kubectl exec postgres-postgresql-0 -- \
        env PGPASSWORD="$pgpass" psql -U postgres -c "CREATE DATABASE $db;"
    fi
  done

  shopt -s nullglob
  for f in ./postgres/*.sql; do
    local base db
    base=$(basename "$f" .sql)
    if grep -qE '^[[:space:]]*\\c' "$f"; then
      db=postgres
    else
      case "$base" in
        *loyal*)  db=loyalties ;;
        *pay*)    db=payments ;;
        *reserv*) db=reservations ;;
        *)        db=postgres ;;
      esac
    fi
    log "SQL: $f -> $db"
    kubectl exec -i postgres-postgresql-0 -- \
      env PGPASSWORD="$pgpass" \
      psql -v ON_ERROR_STOP=1 -U postgres -d "$db" -f - < "$f"
  done

  for db in "${DATABASES[@]}"; do
    local count
    count=$(kubectl exec postgres-postgresql-0 -- \
      env PGPASSWORD="$pgpass" \
      psql -U postgres -d "$db" -tAc \
      "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='public'")
    echo "  $db: $count tables"
    test "$count" -gt 0
  done
}

step_deploy_keycloak() {
  helm upgrade --install keycloak \
    oci://registry-1.docker.io/bitnamicharts/keycloak \
    -f "$KEYCLOAK_VALUES" \
    --timeout 10m
  kubectl rollout status statefulset/keycloak --timeout=600s
}

step_configure_keycloak() {
  local kc_pod kcadm config
  kc_pod=$(kubectl get pod -l app.kubernetes.io/name=keycloak \
    -o jsonpath='{.items[0].metadata.name}')
  kcadm=/opt/bitnami/keycloak/bin/kcadm.sh
  config=/tmp/kcadm.config

  kubectl exec "$kc_pod" -c keycloak -- test -x "$kcadm" \
    || { err "kcadm.sh не найден в $kc_pod"; \
         kubectl exec "$kc_pod" -c keycloak -- find /opt -name kcadm.sh; exit 1; }

  log "Ожидание Admin REST"
  for i in $(seq 1 40); do
    if kubectl exec "$kc_pod" -c keycloak -- "$kcadm" config credentials \
         --server http://localhost:8080 --realm master \
         --user admin --password admin --config "$config" >/dev/null 2>&1; then
      break
    fi
    sleep 2
  done

  if ! kubectl exec "$kc_pod" -c keycloak -- "$kcadm" get realms/"$KC_REALM" \
       --config "$config" >/dev/null 2>&1; then
    kubectl exec "$kc_pod" -c keycloak -- "$kcadm" create realms \
      -s realm="$KC_REALM" -s enabled=true -s sslRequired=NONE \
      --config "$config"
  fi

  local cid
  cid=$(kubectl exec "$kc_pod" -c keycloak -- "$kcadm" get clients -r "$KC_REALM" \
    -q clientId="$KC_CLIENT_ID" --fields id --format csv --noquotes \
    --config "$config" | tr -d '\r')

  if [ -z "$cid" ]; then
    kubectl exec "$kc_pod" -c keycloak -- "$kcadm" create clients -r "$KC_REALM" \
      -s clientId="$KC_CLIENT_ID" \
      -s enabled=true \
      -s publicClient=false \
      -s standardFlowEnabled=false \
      -s directAccessGrantsEnabled=true \
      -s serviceAccountsEnabled=false \
      -s clientAuthenticatorType=client-secret \
      --config "$config"
    cid=$(kubectl exec "$kc_pod" -c keycloak -- "$kcadm" get clients -r "$KC_REALM" \
      -q clientId="$KC_CLIENT_ID" --fields id --format csv --noquotes \
      --config "$config" | tr -d '\r')
  fi

  kubectl exec "$kc_pod" -c keycloak -- "$kcadm" update clients/"$cid" -r "$KC_REALM" \
    -s enabled=true \
    -s publicClient=false \
    -s standardFlowEnabled=false \
    -s directAccessGrantsEnabled=true \
    -s secret="$KC_CLIENT_SECRET" \
    --config "$config"

  local user_id
  user_id=$(kubectl exec "$kc_pod" -c keycloak -- "$kcadm" get users -r "$KC_REALM" \
    -q username="$KC_USERNAME" --fields id --format csv --noquotes \
    --config "$config" | tr -d '\r')

  if [ -z "$user_id" ]; then
    kubectl exec "$kc_pod" -c keycloak -- "$kcadm" create users -r "$KC_REALM" \
      -s username="$KC_USERNAME" \
      -s enabled=true \
      -s email="$KC_USERNAME@example.com" \
      -s firstName=Test \
      -s lastName=User \
      -s emailVerified=true \
      --config "$config"
    user_id=$(kubectl exec "$kc_pod" -c keycloak -- "$kcadm" get users -r "$KC_REALM" \
      -q username="$KC_USERNAME" --fields id --format csv --noquotes \
      --config "$config" | tr -d '\r')
  fi

  kubectl exec "$kc_pod" -c keycloak -- "$kcadm" update users/"$user_id" -r "$KC_REALM" \
    -s enabled=true -s emailVerified=true \
    --config "$config"

  kubectl exec "$kc_pod" -c keycloak -- "$kcadm" update users/"$user_id"/reset-password \
    -r "$KC_REALM" \
    -s type=password \
    -s value="$KC_PASSWORD" \
    -s temporary=false \
    -n \
    --config "$config"

  # Secret для сервисов (используется в values-gateway, если настроено)
  kubectl create secret generic keycloak-client-secret \
    --from-literal=client-secret="$KC_CLIENT_SECRET" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

step_deploy_services() {
  for svc in "${SERVICES[@]}"; do
    helm upgrade --install "$svc" "$HELM_CHART" \
      -f "$HELM_CHART/values-$svc.yaml"
  done
}

step_wait_services() {
  local failed=0
  for svc in "${SERVICES[@]}"; do
    if ! kubectl rollout status "deployment/$svc" --timeout=180s; then
      err "Rollout failed: deployment/$svc"
      failed=1
      break
    fi
  done

  if [ "$failed" -ne 0 ]; then
    echo "===== All pods ====="
    kubectl get pods -o wide
    echo "===== Events ====="
    kubectl get events --sort-by=.lastTimestamp | tail -30
    for svc in "${SERVICES[@]}"; do
      echo "===== describe deployment/$svc ====="
      kubectl describe deployment "$svc" | tail -30
    done
    exit 1
  fi
}

step_apply_ingress() {
  if [ ! -f "$INGRESS_FILE" ]; then
    err "Не найден файл Ingress: $INGRESS_FILE"
    err "Создайте его или укажите путь через INGRESS_FILE=..."
    exit 1
  fi
  kubectl apply -f "$INGRESS_FILE"

  local ip
  ip=$(minikube_ip)
  for i in $(seq 1 60); do
    if curl -fsS -m 3 "http://$ip/realms/master" -H "Host: keycloak.local" >/dev/null 2>&1; then
      ok "Keycloak Ingress готов"
      return 0
    fi
    sleep 2
  done
  err "Keycloak Ingress не поднялся"
  kubectl get ingress
  exit 1
}

step_configure_hosts() {
  local ip marker entry
  ip=$(minikube_ip)
  marker="# rsoi-lab5-minikube"
  entry="$ip gateway.local keycloak.local $marker"

  if grep -q "$marker" /etc/hosts 2>/dev/null; then
    # Обновляем существующую запись
    if [[ "$(uname)" == "Darwin" ]]; then
      sudo sed -i '' "/$marker/d" /etc/hosts
      echo "$entry" | sudo tee -a /etc/hosts >/dev/null
    else
      sudo sed -i "/$marker/d" /etc/hosts
      echo "$entry" | sudo tee -a /etc/hosts >/dev/null
    fi
  else
    echo "$entry" | sudo tee -a /etc/hosts >/dev/null
  fi
  ok "Запись добавлена в /etc/hosts: $ip -> gateway.local, keycloak.local"
}

step_smoke_jwt() {
  ensure_ingress_reachable

  local token
  token=$(curl -fsS -X POST \
    "http://keycloak.local/realms/$KC_REALM/protocol/openid-connect/token" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-urlencode "grant_type=password" \
    --data-urlencode "client_id=$KC_CLIENT_ID" \
    --data-urlencode "client_secret=$KC_CLIENT_SECRET" \
    --data-urlencode "username=$KC_USERNAME" \
    --data-urlencode "password=$KC_PASSWORD" \
    --data-urlencode "scope=openid profile email" \
    | jq -r '.access_token')

  if [ -z "$token" ] || [ "$token" = "null" ]; then
    err "Не получен access_token"
    exit 1
  fi

  export TOKEN="$token"
  python3 - <<'PY'
import base64, json, os
token = os.environ["TOKEN"]
parts = token.split(".")
assert len(parts) == 3, "not a JWT"
payload = json.loads(base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4)))

assert payload.get("exp"), "JWT has no exp"
assert payload.get("preferred_username"), "JWT has no preferred_username"
iss = payload.get("iss")
print(f"  iss: {iss}")
print(f"  preferred_username: {payload['preferred_username']}")
scope = payload.get("scope", "")
for s in ("openid", "profile", "email"):
    assert s in scope.split(), f"scope missing {s}: {scope}"
print("  scope:", scope)
PY
}

step_run_newman() {
  ensure_ingress_reachable

  if command -v newman >/dev/null 2>&1; then
    NEWMAN_CMD=(newman)
  else
    require_cmd npx
    NEWMAN_CMD=(npx --yes newman)
  fi

  "${NEWMAN_CMD[@]}" run \
    -e v2/postman/environment.json \
    v2/postman/collection.json \
    --folder "success" \
    --env-var "username=$KC_USERNAME" \
    --env-var "password=$KC_PASSWORD" \
    --env-var "clientSecret=$KC_CLIENT_SECRET" \
    --delay-request 100 \
    --reporters cli
}

# ---------- Управление шагами ----------
STEPS=(
  "check-prereqs"
  "start-minikube"
  "enable-ingress"
  "build-images"
  "deploy-postgres"
  "init-db"
  "deploy-keycloak"
  "configure-keycloak"
  "deploy-services"
  "wait-services"
  "apply-ingress"
  "configure-hosts"
  "smoke-jwt"
  "run-newman"
)

declare -A STEP_FN=(
  [check-prereqs]=step_check_prereqs
  [start-minikube]=step_start_minikube
  [enable-ingress]=step_enable_ingress
  [build-images]=step_build_images
  [deploy-postgres]=step_deploy_postgres
  [init-db]=step_init_db
  [deploy-keycloak]=step_deploy_keycloak
  [configure-keycloak]=step_configure_keycloak
  [deploy-services]=step_deploy_services
  [wait-services]=step_wait_services
  [apply-ingress]=step_apply_ingress
  [configure-hosts]=step_configure_hosts
  [smoke-jwt]=step_smoke_jwt
  [run-newman]=step_run_newman
)

list_steps() {
  echo "Доступные шаги:"
  for s in "${STEPS[@]}"; do
    echo "  - $s"
  done
}

cleanup() {
  log "Удаляем helm-релизы"
  for svc in keycloak postgres "${SERVICES[@]}"; do
    helm uninstall "$svc" 2>/dev/null || true
  done
  kubectl delete -f "$INGRESS_FILE" 2>/dev/null || true
  kubectl delete secret keycloak-client-secret 2>/dev/null || true

  log "Удаляем запись из /etc/hosts"
  if grep -q "# rsoi-lab5-minikube" /etc/hosts 2>/dev/null; then
    if [[ "$(uname)" == "Darwin" ]]; then
      sudo sed -i '' '/# rsoi-lab5-minikube/d' /etc/hosts
    else
      sudo sed -i '/# rsoi-lab5-minikube/d' /etc/hosts
    fi
  fi

  log "Готово. Minikube не остановлен — используйте 'minikube stop' или 'minikube delete' вручную."
}

# ---------- Основной цикл ----------
main() {
  case "$ACTION" in
    help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    list)
      list_steps
      exit 0
      ;;
    cleanup)
      cleanup
      exit 0
      ;;
    run)
      ;;
  esac

  # Валидация --from / --only
  if [ -n "$FROM_STEP" ] && [ -z "${STEP_FN[$FROM_STEP]:-}" ]; then
    err "Неизвестный шаг для --from: $FROM_STEP"
    list_steps
    exit 2
  fi
  if [ -n "$ONLY_STEP" ] && [ -z "${STEP_FN[$ONLY_STEP]:-}" ]; then
    err "Неизвестный шаг для --only: $ONLY_STEP"
    list_steps
    exit 2
  fi

  local started=0
  if [ -z "$FROM_STEP" ]; then
    started=1
  fi

  local total_start
  total_start=$(date +%s)

  for step in "${STEPS[@]}"; do
    if [ -n "$ONLY_STEP" ] && [ "$ONLY_STEP" != "$step" ]; then
      continue
    fi
    if [ "$started" = "0" ]; then
      if [ "$FROM_STEP" = "$step" ]; then
        started=1
      else
        echo "  skip: $step"
        continue
      fi
    fi

    echo ""
    echo "======================================================"
    echo "  STEP: $step"
    echo "======================================================"

    local step_start
    step_start=$(date +%s)
    "${STEP_FN[$step]}"
    local step_end
    step_end=$(date +%s)
    ok "$step завершён за $((step_end - step_start))s"
  done

  local total_end
  total_end=$(date +%s)
  echo ""
  echo "======================================================"
  ok "CI завершён за $((total_end - total_start))s"
  echo "======================================================"
}

main
