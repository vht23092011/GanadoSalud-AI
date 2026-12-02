#!/usr/bin/env bash

set -euo pipefail

# ==================================================
# CONFIGURACION GENERAL
# ==================================================

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PROJECT_NAME="ganadosaludai"

BRANCH="main"

INTERVAL=60

STATE_DIR="$HOME/.ganadosalud-gitops"

LOG_FILE="$STATE_DIR/reconcile.log"

PID_FILE="$STATE_DIR/reconcile.pid"

LAST_COMMIT_FILE="$STATE_DIR/last_commit"

LOCK_FILE="$STATE_DIR/reconcile.lock"

mkdir -p "$STATE_DIR"

cd "$PROJECT_ROOT"

COMPOSE=(
    docker compose
    --project-name "$PROJECT_NAME"
    -f "$PROJECT_ROOT/docker-compose.yml"
    -f "$PROJECT_ROOT/deploy/docker-compose.gitops.yml"
)

SERVICES=(
    backend
    frontend
    prometheus
    grafana
    alertmanager
    mlflow
)

# ==================================================
# FUNCION DE LOGS
# ==================================================

log() {

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"

}

# ==================================================
# VERIFICAR ESTADO DE LOS SERVICIOS
# ==================================================

check_services() {

    local service
    local container_id
    local running
    local health

    for service in "${SERVICES[@]}"; do

        container_id="$("${COMPOSE[@]}" ps -q "$service")" \
            || return 1

        if [ -z "$container_id" ]; then

            log "Servicio ausente: $service"

            return 1

        fi

        running="$(docker inspect \
            --format '{{.State.Running}}' \
            "$container_id")" || return 1

        if [ "$running" != "true" ]; then

            log "Servicio detenido: $service"

            return 1

        fi

        health="$(docker inspect \
            --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
            "$container_id")" || return 1

        if [ "$health" = "unhealthy" ]; then

            log "Servicio no saludable: $service"

            return 1

        fi

    done

    return 0

}

# ==================================================
# RECONCILIAR ESTADO DESEADO
# ==================================================

reconcile() {

    local current_commit
    local remote_commit
    local deployed_commit=""
    local expected_image
    local expected_id
    local container_id
    local actual_id

    log "Consultando estado deseado en GitHub"

    if [ -n "$(git status --porcelain)" ]; then

        log "Existen cambios locales. Reconciliacion omitida."

        return 1

    fi

    if [ "$(git branch --show-current)" != "$BRANCH" ]; then

        log "El repositorio no esta en la rama $BRANCH"

        return 1

    fi

    git fetch origin "$BRANCH" || return 1

    current_commit="$(git rev-parse HEAD)" || return 1

    remote_commit="$(git rev-parse "origin/$BRANCH")" \
        || return 1

    if [ "$current_commit" != "$remote_commit" ]; then

        log "Nueva version detectada: $remote_commit"

        git merge --ff-only "origin/$BRANCH" || return 1

    fi

    current_commit="$(git rev-parse HEAD)" || return 1

    if [ -f "$LAST_COMMIT_FILE" ]; then

        deployed_commit="$(cat "$LAST_COMMIT_FILE")"

    fi

    # Despliegue inicial o nueva version

    if [ "$current_commit" != "$deployed_commit" ]; then

        log "Aplicando nueva version del estado deseado"

        if bash "$PROJECT_ROOT/scripts/deploy.sh"; then

            printf '%s\n' "$current_commit" \
                > "$LAST_COMMIT_FILE"

            log "Version desplegada: $current_commit"

        else

            log "ERROR: Despliegue no completado"

            return 1

        fi

    fi

    # Recuperacion de servicios ausentes o detenidos

    if ! check_services; then

        log "Diferencia detectada en los contenedores"

        "${COMPOSE[@]}" up -d \
            --remove-orphans \
            "${SERVICES[@]}" || return 1

    fi

    # Validar imagen esperada del backend

    expected_image="$(
        "${COMPOSE[@]}" config --format json |
        python3 -c '
import json
import sys

print(json.load(sys.stdin)["services"]["backend"]["image"])
'
    )" || return 1

    expected_id="$(docker image inspect \
        --format '{{.Id}}' \
        "$expected_image")" || return 1

    container_id="$("${COMPOSE[@]}" ps -q backend)" \
        || return 1

    if [ -z "$container_id" ]; then

        log "Backend no encontrado"

        return 1

    fi

    actual_id="$(docker inspect \
        --format '{{.Image}}' \
        "$container_id")" || return 1

    if [ "$expected_id" != "$actual_id" ]; then

        log "Drift detectado en la imagen del backend"

        "${COMPOSE[@]}" up -d \
            --no-deps \
            --force-recreate \
            backend || return 1

    fi

    # Aplicar configuracion declarativa

    "${COMPOSE[@]}" up -d \
        --remove-orphans \
        "${SERVICES[@]}" || return 1

    # Recuperar backend no saludable

    container_id="$("${COMPOSE[@]}" ps -q backend)" \
        || return 1

    if [ -n "$container_id" ]; then

        local backend_health

        backend_health="$(docker inspect \
            --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
            "$container_id")" || return 1

        if [ "$backend_health" = "unhealthy" ]; then

            log "Backend no saludable. Reiniciando servicio."

            "${COMPOSE[@]}" restart backend || return 1

        fi

    fi

    if check_services; then

        log "Estado reconciliado correctamente"

    else

        log "Servicios pendientes de recuperacion"

        return 1

    fi

}

# ==================================================
# EJECUCION CONTINUA
# ==================================================

run_loop() {

    exec 9>"$LOCK_FILE"

    if ! flock -n 9; then

        log "Ya existe un reconciliador activo"

        exit 0

    fi

    echo "$$" > "$PID_FILE"

    trap 'rm -f "$PID_FILE"' EXIT

    trap 'exit 0' INT TERM

    log "Reconciliador GitOps iniciado"

    log "Intervalo: $INTERVAL segundos"

    while true; do

        if ! reconcile; then

            log "Reconciliacion pendiente. Se reintentara."

        fi

        sleep "$INTERVAL"

    done

}

# ==================================================
# INICIAR RECONCILIADOR
# ==================================================

start() {

    if [ -f "$PID_FILE" ]; then

        local pid

        pid="$(cat "$PID_FILE")"

        if kill -0 "$pid" 2>/dev/null; then

            log "Reconciliador activo. PID: $pid"

            return 0

        fi

        rm -f "$PID_FILE"

    fi

    nohup bash "$PROJECT_ROOT/scripts/reconcile.sh" \
        --loop \
        >> "$LOG_FILE" 2>&1 < /dev/null &

    log "Inicio del reconciliador solicitado"

    log "Logs: $LOG_FILE"

}

# ==================================================
# DETENER RECONCILIADOR
# ==================================================

stop() {

    if [ -f "$PID_FILE" ]; then

        local pid

        pid="$(cat "$PID_FILE")"

        if kill -0 "$pid" 2>/dev/null; then

            kill "$pid"

            log "Detencion del reconciliador solicitada"

        else

            rm -f "$PID_FILE"

        fi

    else

        log "No existe un reconciliador activo"

    fi

}

# ==================================================
# MOSTRAR ESTADO
# ==================================================

status() {

    if [ -f "$PID_FILE" ] &&
        kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then

        log "Reconciliador activo"

        echo "PID: $(cat "$PID_FILE")"

    else

        log "Reconciliador detenido"

    fi

    if [ -f "$LAST_COMMIT_FILE" ]; then

        echo "Ultimo commit desplegado:"

        cat "$LAST_COMMIT_FILE"

    fi

    if [ -f "$LOG_FILE" ]; then

        echo "Ultimos eventos:"

        tail -n 15 "$LOG_FILE"

    fi

}

# ==================================================
# MENU DE EJECUCION
# ==================================================

case "${1:---once}" in

    --start)
        start
        ;;

    --stop)
        stop
        ;;

    --status)
        status
        ;;

    --loop)
        run_loop
        ;;

    --once)

        exec 9>"$LOCK_FILE"

        flock -n 9 || {

            log "Ya existe una reconciliacion activa"

            exit 1

        }

        reconcile

        ;;

    *)
        echo "Uso:"
        echo "  reconcile.sh --start"
        echo "  reconcile.sh --stop"
        echo "  reconcile.sh --status"
        echo "  reconcile.sh --once"
        exit 1
        ;;

esac