
#!/usr/bin/env bash

set -euo pipefail

# ==================================================
# GANADOSALUD AI
# RECONCILIADOR GITOPS Y MLOPS
# ==================================================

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

# Configuracion de sincronizacion MLflow.

MLFLOW_SYNC_STATE_DIR="$STATE_DIR/mlflow-sync"

MLFLOW_SYNC_SCRIPT="$DEPLOY_DIR/scripts/sync_mlflow.sh"

MLFLOW_CONTAINER="ganadosalud_mlflow"

mkdir -p "$STATE_DIR"
mkdir -p "$MLFLOW_SYNC_STATE_DIR"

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

    # Verificar que el commit de codigo existe.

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
    local changed_files

    changed_files="$(git diff --name-only \
        "$source_commit" \
        "$candidate")" || return 1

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

    done <<< "$changed_files"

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

with open(sys.argv[1], encoding="utf-8") as file:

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

with open(sys.argv[1], encoding="utf-8") as file:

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

with open(sys.argv[1], encoding="utf-8") as file:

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
    local backend_recreated=false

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

            if [ "$service" = "backend" ]; then

                backend_recreated=true

            fi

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

        backend_recreated=true

    fi

    # Reiniciar Nginx cuando el backend fue recreado.

    if [ "$backend_recreated" = "true" ]; then

        log "Reiniciando frontend para actualizar conexion"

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
# 16. CONSULTAR ESTADO REMOTO DE MLFLOW
# ==================================================

check_mlflow_sync_status() {

    local source_run_id="$1"
    local expected_hash="$2"

    docker exec -i \
        -e MLFLOW_HTTP_REQUEST_TIMEOUT=15 \
        -e MLFLOW_HTTP_REQUEST_MAX_RETRIES=1 \
        "$MLFLOW_CONTAINER" \
        python - "$source_run_id" "$expected_hash" <<'PY'
import json
import sys

from mlflow import MlflowClient

source_run_id = sys.argv[1]
expected_hash = sys.argv[2]

client = MlflowClient(
    tracking_uri="http://127.0.0.1:5000",
    registry_uri="http://127.0.0.1:5000"
)

experiment = client.get_experiment_by_name(
    "GanadoSalud_AI"
)

def pending():

    print(json.dumps({
        "estado": "PENDING"
    }))

    sys.exit(0)


if experiment is None:

    pending()

runs = client.search_runs(
    experiment_ids=[experiment.experiment_id],
    filter_string=(
        "tags.`gitops.source_run_id` = "
        f"'{source_run_id}'"
    ),
    max_results=10
)

if len(runs) > 1:

    raise SystemExit(
        "Entrenamientos duplicados en MLflow"
    )

if not runs:

    pending()

run = runs[0]

if run.info.status != "FINISHED":

    pending()

if run.data.tags.get(
    "gitops.sync_status"
) != "COMPLETED":

    pending()

if run.data.tags.get(
    "gitops.model_sha256"
) != expected_hash:

    raise SystemExit(
        "SHA-256 registrado en MLflow inconsistente"
    )

versions = client.search_model_versions(
    "name = 'GanadoSalud_RandomForest'"
)

matches = [
    version
    for version in versions
    if version.run_id == run.info.run_id
]

if len(matches) > 1:

    raise SystemExit(
        "Versiones duplicadas en Model Registry"
    )

if not matches:

    pending()

version = matches[0]

if version.status != "READY":

    pending()

if version.tags.get(
    "gitops.model_sha256"
) != expected_hash:

    raise SystemExit(
        "SHA-256 de la version registrada inconsistente"
    )

print(json.dumps({
    "estado": "COMPLETED",
    "mlflow_run_id_destino": run.info.run_id,
    "version_modelo_destino": str(version.version),
    "modelo": version.name,
    "experiment_id": experiment.experiment_id,
    "model_sha256": expected_hash
}))
PY

}

# ==================================================
# 17. GUARDAR EVIDENCIA DE SINCRONIZACION MLFLOW
# ==================================================

save_mlflow_sync_state() {

    local release_file="$1"
    local sync_state_file="$2"
    local remote_result="$3"

    python3 - \
        "$release_file" \
        "$sync_state_file.tmp" \
        "$remote_result" <<'PY' || return 1
import json
import sys

from datetime import datetime, timezone

with open(sys.argv[1], encoding="utf-8") as file:

    release = json.load(file)

remote = json.loads(sys.argv[3])

if remote["estado"] != "COMPLETED":

    raise SystemExit(
        "La sincronizacion no esta completada"
    )

state = {
    "proyecto": "GanadoSalud AI",
    "estado": "SINCRONIZACION_EXITOSA",
    "fecha_utc": datetime.now(
        timezone.utc
    ).isoformat(),
    "entorno": "GitHub Codespaces",
    "experimento": "GanadoSalud_AI",
    "experiment_id": remote["experiment_id"],
    "modelo": remote["modelo"],
    "github_run_id": release["github_run_id"],
    "github_run_attempt": release["github_run_attempt"],
    "mlflow_run_id_original": release["mlflow_run_id"],
    "mlflow_run_id_destino": remote[
        "mlflow_run_id_destino"
    ],
    "git_commit": release["git_commit"],
    "version_modelo_original": release[
        "version_modelo"
    ],
    "version_modelo_destino": remote[
        "version_modelo_destino"
    ],
    "imagen_referencia": release[
        "imagen_referencia"
    ],
    "dataset_sha256": release["dataset_sha256"],
    "model_sha256": release["model_sha256"],
    "accuracy": release["accuracy"],
    "balanced_accuracy": release[
        "balanced_accuracy"
    ]
}

with open(
    sys.argv[2],
    "w",
    encoding="utf-8"
) as file:

    json.dump(
        state,
        file,
        indent=4,
        ensure_ascii=False
    )

PY

    mv "$sync_state_file.tmp" \
        "$sync_state_file" || return 1

    log "Evidencia MLflow registrada: $sync_state_file"

    return 0

}

# ==================================================
# 18. SINCRONIZAR ENTRENAMIENTO MLFLOW
# ==================================================

sync_mlflow_training() {

    local release_file
    local source_run_id
    local expected_hash
    local sync_state_file
    local remote_result
    local remote_status

    release_file="$DEPLOY_DIR/deploy/release.json"

    # Permitir el funcionamiento de versiones
    # anteriores a la integracion de MLflow.

    if [ ! -f "$MLFLOW_SYNC_SCRIPT" ]; then

        log "La version aprobada no incluye sincronizacion MLflow"

        return 0

    fi

    if [ ! -f "$release_file" ]; then

        log "ERROR MLFLOW: release.json no encontrado"

        return 1

    fi

    # Obtener el identificador del entrenamiento
    # aprobado por GitHub Actions.

    source_run_id="$(python3 \
        - "$release_file" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as file:

    release = json.load(file)

run_id = release["mlflow_run_id"]

if not re.fullmatch(r"[a-f0-9]{32}", run_id):

    raise SystemExit("MLflow Run ID invalido")

print(run_id)
PY
    )" || return 1

    expected_hash="$(python3 \
        - "$release_file" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as file:

    release = json.load(file)

model_hash = release["model_sha256"]

if not re.fullmatch(r"[a-f0-9]{64}", model_hash):

    raise SystemExit("SHA-256 invalido")

print(model_hash)
PY
    )" || return 1

    sync_state_file="$MLFLOW_SYNC_STATE_DIR/${source_run_id}.json"

    # Comprobar disponibilidad del servidor.

    if ! curl -fsS \
        --max-time 10 \
        http://localhost:5001/health \
        > /dev/null; then

        log "MLflow no disponible para sincronizacion"

        return 1

    fi

    # Consultar el servidor antes de descargar
    # nuevamente los artefactos.

    remote_result="$(check_mlflow_sync_status \
        "$source_run_id" \
        "$expected_hash")" || {

        log "ERROR: No se pudo consultar MLflow"

        return 1

    }

    remote_status="$(printf '%s' "$remote_result" |
        python3 -c '
import json
import sys

print(json.load(sys.stdin)["estado"])
')" || return 1

    # Si el entrenamiento ya existe, evitar
    # descargar e importar nuevamente.

    if [ "$remote_status" = "COMPLETED" ]; then

        log "Entrenamiento MLflow previamente sincronizado"

        log "MLflow Run ID original: $source_run_id"

        # Recuperar evidencia local si no existe.

        if [ ! -f "$sync_state_file" ]; then

            save_mlflow_sync_state \
                "$release_file" \
                "$sync_state_file" \
                "$remote_result" || return 1

        fi

        return 0

    fi

    if [ "$remote_status" != "PENDING" ]; then

        log "ERROR: Estado de sincronizacion desconocido"

        return 1

    fi

    # GitHub CLI solamente es requerido cuando
    # se necesita descargar un entrenamiento.

    if ! command -v gh > /dev/null 2>&1; then

        log "ERROR MLFLOW: GitHub CLI no disponible"

        return 1

    fi

    log "=================================================="

    log "INICIANDO SINCRONIZACION AUTOMATICA DE MLFLOW"

    log "=================================================="

    log "MLflow Run ID original: $source_run_id"

    # Ejecutar el script desde el worktree aprobado.

    if ! bash "$MLFLOW_SYNC_SCRIPT"; then

        log "ERROR: Sincronizacion MLflow pendiente"

        log "Se reintentara en el siguiente ciclo"

        return 1

    fi

    # Verificar nuevamente el estado remoto
    # antes de registrar la sincronizacion exitosa.

    remote_result="$(check_mlflow_sync_status \
        "$source_run_id" \
        "$expected_hash")" || return 1

    remote_status="$(printf '%s' "$remote_result" |
        python3 -c '
import json
import sys

print(json.load(sys.stdin)["estado"])
')" || return 1

    if [ "$remote_status" != "COMPLETED" ]; then

        log "ERROR: MLflow no confirma la sincronizacion"

        return 1

    fi

    # Guardar evidencia independiente del despliegue.

    save_mlflow_sync_state \
        "$release_file" \
        "$sync_state_file" \
        "$remote_result" || return 1

    log "=================================================="

    log "SINCRONIZACION MLFLOW EXITOSA"

    log "=================================================="

    log "MLflow Run ID original: $source_run_id"

    log "Evidencia: $sync_state_file"

    return 0

}

# ==================================================
# 19. RECONCILIAR ESTADO DESEADO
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

    # ==================================================
    # DESPLIEGUE INICIAL O NUEVA VERSION APROBADA
    # ==================================================

    if [ "$approved_commit" != "$deployed_commit" ] ||
        [ "$approved_commit" != "$worktree_commit" ]; then

        log "Nueva version aprobada disponible"

        deploy_approved_version \
            "$approved_commit" || return 1

        # La sincronizacion de MLflow es independiente
        # del resultado del despliegue.

        if ! sync_mlflow_training; then

            log "ADVERTENCIA: Sincronizacion MLflow pendiente"

            log "GanadoSalud AI permanece desplegado"

        fi

        return 0

    fi

    # ==================================================
    # VALIDAR DIRECTORIO DE DESPLIEGUE
    # ==================================================

    if [ -n "$(git -C "$DEPLOY_DIR" status --porcelain)" ]; then

        log "ERROR: Directorio de despliegue modificado"

        log "Reconciliacion suspendida por seguridad"

        return 1

    fi

    validate_desired_state || return 1

    # ==================================================
    # APLICAR CONFIGURACION DECLARATIVA
    # ==================================================

    "${COMPOSE[@]}" up -d \
        --no-build \
        --remove-orphans \
        "${SERVICES[@]}" || return 1

    # ==================================================
    # DETECTAR Y RECUPERAR DRIFT
    # ==================================================

    if ! check_current_state; then

        log "DRIFT DETECTADO"

        if ! recover_services; then

            log "Ejecutando redespliegue de version aprobada"

            deploy_approved_version \
                "$approved_commit" || return 1

        fi

    fi

    check_current_state || return 1

    # ==================================================
    # SINCRONIZAR MLFLOW
    # ==================================================

    # Verificar en cada ciclo si el entrenamiento
    # aprobado ya fue importado.
    #
    # Si existe, no se descargan los artefactos.
    # Si no existe, se realiza la importacion.
    # Si falla, se reintenta en el siguiente ciclo.

    if ! sync_mlflow_training; then

        log "ADVERTENCIA: Sincronizacion MLflow pendiente"

        log "Se reintentara automaticamente"

    fi

    log "Estado reconciliado correctamente"

    return 0

}

# ==================================================
# 20. EJECUCION CONTINUA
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

    log "=================================================="

    log "RECONCILIADOR GITOPS Y MLOPS INICIADO"

    log "=================================================="

    log "Intervalo: $INTERVAL segundos"

    log "Repositorio: $PROJECT_ROOT"

    log "Directorio de despliegue: $DEPLOY_DIR"

    log "Sincronizacion automatica MLflow habilitada"

    log "Directorio de evidencias: $MLFLOW_SYNC_STATE_DIR"

    while true; do

        if ! reconcile; then

            log "Reconciliacion pendiente. Se reintentara."

        fi

        sleep "$INTERVAL"

    done

}

# ==================================================
# 21. INICIAR RECONCILIADOR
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
# 22. DETENER RECONCILIADOR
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
# 23. MOSTRAR ESTADO
# ==================================================

status() {

    if [ -f "$PID_FILE" ] &&
        kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then

        log "Reconciliador activo"

        echo "PID: $(cat "$PID_FILE")"

    else

        log "Reconciliador detenido"

    fi

    # ==================================================
    # ESTADO DEL DESPLIEGUE
    # ==================================================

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

    # ==================================================
    # ESTADO DE SINCRONIZACION MLFLOW
    # ==================================================

    echo ""

    echo "=================================================="

    echo " ESTADO DE SINCRONIZACION MLFLOW"

    echo "=================================================="

    local sync_file
    local count=0

    if [ -d "$MLFLOW_SYNC_STATE_DIR" ]; then

        for sync_file in "$MLFLOW_SYNC_STATE_DIR"/*.json; do

            [ -f "$sync_file" ] || continue

            count=$((count + 1))

            echo ""

            python3 -m json.tool "$sync_file"

        done

    fi

    echo ""

    echo "Evidencias locales de sincronizacion: $count"

    if [ "$count" -eq 0 ]; then

        echo "No existen evidencias de sincronizacion"

    fi

    # Consultar el estado remoto del entrenamiento
    # correspondiente a la version desplegada.

    if [ -f "$LAST_RELEASE_FILE" ]; then

        local source_run_id
        local expected_hash
        local remote_result

        source_run_id="$(python3 -c '
import json
import sys

with open(sys.argv[1]) as file:
    print(json.load(file)["mlflow_run_id"])
' "$LAST_RELEASE_FILE")" || return 1

        expected_hash="$(python3 -c '
import json
import sys

with open(sys.argv[1]) as file:
    print(json.load(file)["model_sha256"])
' "$LAST_RELEASE_FILE")" || return 1

        echo ""

        echo "Estado remoto del entrenamiento vigente:"

        if remote_result="$(check_mlflow_sync_status \
            "$source_run_id" \
            "$expected_hash")"; then

            printf '%s\n' "$remote_result" |
                python3 -m json.tool

        else

            echo "No fue posible consultar MLflow"

        fi

    fi

    # ==================================================
    # ESTADO DE LOS CONTENEDORES
    # ==================================================

    if [ -e "$DEPLOY_DIR/.git" ]; then

        echo ""

        echo "Estado de los contenedores:"

        "${COMPOSE[@]}" ps || true

    fi

    # ==================================================
    # ULTIMOS EVENTOS
    # ==================================================

    if [ -f "$LOG_FILE" ]; then

        echo ""

        echo "Ultimos eventos:"

        tail -n 25 "$LOG_FILE"

    fi

}

# ==================================================
# 24. CONSULTAR LOGS
# ==================================================

show_logs() {

    touch "$LOG_FILE"

    tail -f "$LOG_FILE"

}

# ==================================================
# 25. MENU DE EJECUCION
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
