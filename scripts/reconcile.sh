
#!/usr/bin/env bash

set -euo pipefail

# ==================================================
# 1. CONFIGURACION GENERAL
# ==================================================

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PROJECT_NAME="ganadosaludai"

BRANCH="main"

INTERVAL=60

STATE_DIR="$HOME/.ganadosalud-gitops"

DEPLOY_DIR="$STATE_DIR/worktree"

LOG_FILE="$STATE_DIR/reconcile.log"

PID_FILE="$STATE_DIR/reconcile.pid"

LAST_COMMIT_FILE="$STATE_DIR/last_commit"

LAST_RELEASE_FILE="$STATE_DIR/last_release.json"

LOCK_FILE="$STATE_DIR/reconcile.lock"

mkdir -p "$STATE_DIR"

cd "$PROJECT_ROOT"

SERVICES=(
    backend
    frontend
    prometheus
    grafana
    alertmanager
    mlflow
)

COMPOSE=(
    docker compose
    --project-name "$PROJECT_NAME"
    -f "$DEPLOY_DIR/docker-compose.yml"
    -f "$DEPLOY_DIR/deploy/docker-compose.gitops.yml"
)

# ==================================================
# 2. FUNCION DE LOGS
# ==================================================

log() {

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"

}

# ==================================================
# 3. VALIDAR ENTORNO
# ==================================================

check_environment() {

    local command

    for command in git docker python3 curl flock; do

        if ! command -v "$command" > /dev/null 2>&1; then

            log "ERROR: Comando no disponible: $command"

            return 1

        fi

    done

    docker info > /dev/null 2>&1 || {

        log "ERROR: Docker no disponible"

        return 1

    }

    docker compose version > /dev/null 2>&1 || {

        log "ERROR: Docker Compose no disponible"

        return 1

    }

    return 0

}

# ==================================================
# 4. IDENTIFICAR VERSION APROBADA
# ==================================================

get_approved_commit() {

    local candidate
    local release
    local source_commit
    local parent_commit

    # Buscar el ultimo commit que modifico release.json.

    candidate="$(git log -1 \
        --format=%H \
        "origin/$BRANCH" \
        -- deploy/release.json)" || return 1

    if [ -z "$candidate" ]; then

        log "No existe una version aprobada" >&2

        return 1

    fi

    release="$(git show \
        "$candidate:deploy/release.json")" || return 1

    source_commit="$(printf '%s' "$release" |
        python3 -c '
import json
import re
import sys

release = json.load(sys.stdin)

required = [
    "git_commit",
    "imagen_referencia",
    "model_sha256",
    "dataset_sha256",
    "github_run_id",
    "mlflow_run_id"
]

for field in required:

    if not release.get(field):

        raise SystemExit(
            f"Campo requerido ausente: {field}"
        )

commit = release["git_commit"]

if not re.fullmatch(r"[a-f0-9]{40}", commit):

    raise SystemExit("Commit de origen invalido")

image = release["imagen_referencia"]

pattern = (
    r"ghcr\.io/vht23092011/"
    r"ganadosalud-ai-backend@sha256:[a-f0-9]{64}"
)

if not re.fullmatch(pattern, image):

    raise SystemExit("Referencia de imagen invalida")

for field in ["model_sha256", "dataset_sha256"]:

    if not re.fullmatch(
        r"[a-f0-9]{64}",
        release[field]
    ):

        raise SystemExit(f"Hash invalido: {field}")

print(commit)
')" || return 1

    # Verificar que el commit del codigo existe.

    git cat-file -e \
        "${source_commit}^{commit}" || return 1

    # El commit GitOps debe tener como padre
    # el commit de codigo aprobado por CI.

    parent_commit="$(git rev-parse \
        "${candidate}^")" || return 1

    if [ "$parent_commit" != "$source_commit" ]; then

        log "ERROR: Commit GitOps no coincide con el codigo aprobado" >&2

        return 1

    fi

    # La promocion solamente puede modificar
    # los archivos declarativos de despliegue.

    local changed_file

    while IFS= read -r changed_file; do

        case "$changed_file" in

            deploy/docker-compose.gitops.yml)
                ;;

            deploy/release.json)
                ;;

            *)
                log "ERROR: Cambio no permitido en promocion: $changed_file" >&2

                return 1
                ;;

        esac

    done < <(
        git diff --name-only \
            "$source_commit" \
            "$candidate"
    )

    # Confirmar que la version pertenece
    # al historial de la rama principal.

    git merge-base --is-ancestor \
        "$candidate" \
        "origin/$BRANCH" || return 1

    printf '%s\n' "$candidate"

}

# ==================================================
# 5. PREPARAR DIRECTORIO DE DESPLIEGUE
# ==================================================

prepare_worktree() {

    local approved_commit="$1"

    if [ ! -e "$DEPLOY_DIR/.git" ]; then

        log "Creando directorio independiente de despliegue"

        git worktree add \
            --detach \
            "$DEPLOY_DIR" \
            "$approved_commit" || return 1

    else

        log "Actualizando directorio de despliegue"

        git -C "$DEPLOY_DIR" checkout \
            --detach \
            "$approved_commit" || return 1

    fi

    local actual_commit

    actual_commit="$(git -C "$DEPLOY_DIR" \
        rev-parse HEAD)" || return 1

    if [ "$actual_commit" != "$approved_commit" ]; then

        log "ERROR: Worktree no coincide con version aprobada"

        return 1

    fi

    if [ -n "$(git -C "$DEPLOY_DIR" status --porcelain)" ]; then

        log "ERROR: El directorio de despliegue contiene cambios locales"

        return 1

    fi

    log "Directorio de despliegue preparado"

    log "Commit aprobado: $approved_commit"

}

# ==================================================
# 6. VALIDAR CONFIGURACION GITOPS
# ==================================================

validate_desired_state() {

    local expected_image
    local configured_image

    "${COMPOSE[@]}" config --quiet || return 1

    expected_image="$(python3 \
        - "$DEPLOY_DIR/deploy/release.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as file:

    release = json.load(file)

print(release["imagen_referencia"])
PY
)" || return 1

    configured_image="$(
        "${COMPOSE[@]}" config --format json |
        python3 -c '
import json
import sys

config = json.load(sys.stdin)

backend = config["services"]["backend"]

if backend.get("build"):

    raise SystemExit(
        "El backend no debe reconstruirse"
    )

print(backend["image"])
'
    )" || return 1

    if [ "$expected_image" != "$configured_image" ]; then

        log "ERROR: Imagen declarada diferente a la aprobada"

        return 1

    fi

    log "Estado deseado validado"

    return 0

}

# ==================================================
# 7. VERIFICAR ESTADO DE LOS SERVICIOS
# ==================================================

check_services() {

    local service
    local container_id
    local running
    local health

    for service in "${SERVICES[@]}"; do

        container_id="$("${COMPOSE[@]}" \
            ps -q "$service")" || return 1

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

        case "$health" in

            healthy|none)
                ;;

            *)
                log "Servicio no disponible: $service ($health)"

                return 1
                ;;

        esac

    done

    return 0

}

# ==================================================
# 8. VERIFICAR IMAGEN DESPLEGADA
# ==================================================

check_backend_image() {

    local expected_image
    local expected_id
    local container_id
    local actual_id

    expected_image="$(python3 \
        - "$DEPLOY_DIR/deploy/release.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as file:

    release = json.load(file)

print(release["imagen_referencia"])
PY
)" || return 1

    expected_id="$(docker image inspect \
        --format '{{.Id}}' \
        "$expected_image")" || return 1

    container_id="$("${COMPOSE[@]}" \
        ps -q backend)" || return 1

    if [ -z "$container_id" ]; then

        log "Backend no encontrado"

        return 1

    fi

    actual_id="$(docker inspect \
        --format '{{.Image}}' \
        "$container_id")" || return 1

    if [ "$expected_id" != "$actual_id" ]; then

        log "Drift detectado en la imagen del backend"

        return 1

    fi

    return 0

}

# ==================================================
# 9. VERIFICAR INTEGRIDAD DEL MODELO
# ==================================================

check_model_integrity() {

    local expected_hash
    local actual_hash
    local container_id

    expected_hash="$(python3 \
        - "$DEPLOY_DIR/deploy/release.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as file:

    release = json.load(file)

print(release["model_sha256"])
PY
)" || return 1

    container_id="$("${COMPOSE[@]}" \
        ps -q backend)" || return 1

    [ -n "$container_id" ] || return 1

    actual_hash="$(
        docker exec "$container_id" \
            sha256sum /app/app/model.joblib |
            awk '{print $1}'
    )" || return 1

    if [ "$expected_hash" != "$actual_hash" ]; then

        log "Drift detectado en el modelo de inteligencia artificial"

        return 1

    fi

    return 0

}

# ==================================================
# 10. VERIFICAR DISPONIBILIDAD FUNCIONAL
# ==================================================

check_application() {

    local response

    response="$(curl -fsS \
        --max-time 10 \
        http://localhost:3000/api/health)" || return 1

    printf '%s' "$response" | python3 -c '
import json
import sys

try:

    data = json.load(sys.stdin)

    valid = (
        data.get("status") == "ok"
        and data.get("modelo_cargado") is True
    )

    sys.exit(0 if valid else 1)

except Exception:

    sys.exit(1)
' || return 1

    return 0

}

# ==================================================
# 11. VERIFICAR OBSERVABILIDAD
# ==================================================

check_monitoring() {

    local endpoint

    local endpoints=(
        "http://localhost:5001/health"
        "http://localhost:9090/-/ready"
        "http://localhost:3001/api/health"
        "http://localhost:9093/-/ready"
    )

    for endpoint in "${endpoints[@]}"; do

        if ! curl -fsS \
            --max-time 5 \
            "$endpoint" > /dev/null; then

            log "Endpoint no disponible: $endpoint"

            return 1

        fi

    done

    return 0

}

# ==================================================
# 12. VERIFICAR ESTADO COMPLETO
# ==================================================

check_current_state() {

    check_services || return 1

    check_backend_image || return 1

    check_model_integrity || return 1

    check_application || return 1

    check_monitoring || return 1

    return 0

}

# ==================================================
# 13. REGISTRAR VERSION DESPLEGADA
# ==================================================

save_deployment_state() {

    local approved_commit="$1"

    cp "$DEPLOY_DIR/deploy/release.json" \
        "$LAST_RELEASE_FILE.tmp" || return 1

    mv "$LAST_RELEASE_FILE.tmp" \
        "$LAST_RELEASE_FILE" || return 1

    printf '%s\n' "$approved_commit" \
        > "$LAST_COMMIT_FILE.tmp" || return 1

    mv "$LAST_COMMIT_FILE.tmp" \
        "$LAST_COMMIT_FILE" || return 1

    log "Estado del despliegue registrado"

    log "Version desplegada: $approved_commit"

}

# ==================================================
# 14. EJECUTAR DESPLIEGUE APROBADO
# ==================================================

deploy_approved_version() {

    local approved_commit="$1"

    prepare_worktree "$approved_commit" || return 1

    validate_desired_state || return 1

    log "Ejecutando despliegue de version aprobada"

    # Ejecutar el script desde el commit aprobado,
    # no desde el directorio de desarrollo.

    if bash "$DEPLOY_DIR/scripts/deploy.sh"; then

        check_current_state || return 1

        save_deployment_state \
            "$approved_commit" || return 1

        log "DESPLIEGUE EXITOSO"

        return 0

    else

        log "ERROR: Despliegue no completado"

        return 1

    fi

}

# ==================================================
# 15. RECUPERAR SERVICIOS
# ==================================================

recover_services() {

    local service
    local container_id
    local health

    log "Iniciando recuperacion automatica"

    # Recuperar contenedores ausentes o detenidos.

    "${COMPOSE[@]}" up -d \
        --no-build \
        --remove-orphans \
        "${SERVICES[@]}" || return 1

    # Recrear contenedores no saludables.

    for service in "${SERVICES[@]}"; do

        container_id="$("${COMPOSE[@]}" \
            ps -q "$service")" || return 1

        [ -n "$container_id" ] || continue

        health="$(docker inspect \
            --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
            "$container_id")" || return 1

        if [ "$health" = "unhealthy" ]; then

            log "Recreando servicio no saludable: $service"

            "${COMPOSE[@]}" up -d \
                --no-build \
                --no-deps \
                --force-recreate \
                "$service" || return 1

        fi

    done

    # Recuperar imagen o modelo incorrecto.

    if ! check_backend_image ||
        ! check_model_integrity; then

        log "Restaurando imagen aprobada del backend"

        "${COMPOSE[@]}" pull backend || return 1

        "${COMPOSE[@]}" up -d \
            --no-build \
            --no-deps \
            --force-recreate \
            backend || return 1

        # Reiniciar Nginx para resolver nuevamente
        # la direccion interna del backend.

        "${COMPOSE[@]}" restart frontend || return 1

    fi

    local attempt

    for attempt in $(seq 1 12); do

        if check_current_state; then

            log "RECUPERACION AUTOMATICA EXITOSA"

            return 0

        fi

        sleep 5

    done

    log "Recuperacion parcial. Se requiere redespliegue."

    return 1

}

# ==================================================
# 16. RECONCILIAR ESTADO DESEADO
# ==================================================

reconcile() {

    local remote_commit
    local approved_commit
    local deployed_commit=""
    local worktree_commit=""

    check_environment || return 1

    log "Consultando estado deseado en GitHub"

    git fetch origin "$BRANCH" || return 1

    remote_commit="$(git rev-parse \
        "origin/$BRANCH")" || return 1

    approved_commit="$(get_approved_commit)" || return 1

    log "Ultimo commit remoto: $remote_commit"

    log "Ultima version aprobada: $approved_commit"

    if [ "$remote_commit" != "$approved_commit" ]; then

        log "Existen cambios posteriores sin promocion"

        log "Se conserva la ultima version aprobada"

    fi

    if [ -f "$LAST_COMMIT_FILE" ]; then

        deployed_commit="$(cat "$LAST_COMMIT_FILE")"

    fi

    if [ -e "$DEPLOY_DIR/.git" ]; then

        worktree_commit="$(git -C "$DEPLOY_DIR" \
            rev-parse HEAD)" || return 1

    fi

    # Despliegue inicial o nueva version aprobada.

    if [ "$approved_commit" != "$deployed_commit" ] ||
        [ "$approved_commit" != "$worktree_commit" ]; then

        log "Nueva version aprobada disponible"

        deploy_approved_version \
            "$approved_commit" || return 1

        return 0

    fi

    # Verificar que el directorio no fue alterado.

    if [ -n "$(git -C "$DEPLOY_DIR" status --porcelain)" ]; then

        log "ERROR: Directorio de despliegue modificado"

        log "Reconciliacion suspendida por seguridad"

        return 1

    fi

    validate_desired_state || return 1

    # Aplicar la configuracion declarativa.
    # Docker Compose no reconstruira el backend.

    "${COMPOSE[@]}" up -d \
        --no-build \
        --remove-orphans \
        "${SERVICES[@]}" || return 1

    # Detectar desviaciones del estado deseado.

    if ! check_current_state; then

        log "DRIFT DETECTADO"

        if ! recover_services; then

            log "Ejecutando redespliegue de version aprobada"

            deploy_approved_version \
                "$approved_commit" || return 1

        fi

    fi

    check_current_state || return 1

    log "Estado reconciliado correctamente"

    return 0

}

# ==================================================
# 17. EJECUCION CONTINUA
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

    log "Repositorio: $PROJECT_ROOT"

    log "Directorio de despliegue: $DEPLOY_DIR"

    while true; do

        if ! reconcile; then

            log "Reconciliacion pendiente. Se reintentara."

        fi

        sleep "$INTERVAL"

    done

}

# ==================================================
# 18. INICIAR RECONCILIADOR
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
# 19. DETENER RECONCILIADOR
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
# 20. MOSTRAR ESTADO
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

        echo ""

        echo "Ultimo commit desplegado:"

        cat "$LAST_COMMIT_FILE"

    fi

    if [ -f "$LAST_RELEASE_FILE" ]; then

        echo ""

        echo "Metadatos de la version desplegada:"

        python3 -m json.tool "$LAST_RELEASE_FILE"

    fi

    if [ -e "$DEPLOY_DIR/.git" ]; then

        echo ""

        echo "Estado de los contenedores:"

        "${COMPOSE[@]}" ps || true

    fi

    if [ -f "$LOG_FILE" ]; then

        echo ""

        echo "Ultimos eventos:"

        tail -n 25 "$LOG_FILE"

    fi

}

# ==================================================
# 21. CONSULTAR LOGS
# ==================================================

show_logs() {

    touch "$LOG_FILE"

    tail -f "$LOG_FILE"

}

# ==================================================
# 22. MENU DE EJECUCION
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

    --logs)
        show_logs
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

        echo "  reconcile.sh --logs"

        echo "  reconcile.sh --once"

        exit 1
        ;;

esac
