
#!/usr/bin/env bash

set -euo pipefail

# ==================================================
# 1. CONFIGURACION GENERAL
# ==================================================

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PROJECT_NAME="ganadosaludai"

HEALTH_URL="http://localhost:8000/health"

FRONTEND_URL="http://localhost:3000"

RELEASE_FILE="$PROJECT_ROOT/deploy/release.json"

MAX_RETRIES=30

RETRY_SECONDS=5

cd "$PROJECT_ROOT"

COMPOSE=(
    docker compose
    --project-name "$PROJECT_NAME"
    -f "$PROJECT_ROOT/docker-compose.yml"
    -f "$PROJECT_ROOT/deploy/docker-compose.gitops.yml"
)

echo "=================================================="
echo " GanadoSalud AI - Despliegue automatizado GitOps"
echo "=================================================="

echo "Fecha: $(date)"
echo "Commit: $(git rev-parse HEAD)"
echo "Entorno: Simulacion academica"

# ==================================================
# 2. VALIDAR CONFIGURACION DECLARATIVA
# ==================================================

echo ""
echo "[1/10] Validando Docker Compose"

"${COMPOSE[@]}" config --quiet

echo "Configuracion Docker Compose: CORRECTA"

# ==================================================
# 3. VALIDAR VERSION APROBADA
# ==================================================

echo ""
echo "[2/10] Validando version aprobada por GitHub Actions"

if [ ! -s "$RELEASE_FILE" ]; then

    echo "ERROR: No existe deploy/release.json"

    exit 1

fi

EXPECTED_IMAGE="$(python3 - "$RELEASE_FILE" <<'PY'
import json
import re
import sys

with open(sys.argv[1]) as file:
    release = json.load(file)

image = release["imagen_referencia"]

pattern = (
    r"ghcr\.io/vht23092011/"
    r"ganadosalud-ai-backend@sha256:[a-f0-9]{64}"
)

if not re.fullmatch(pattern, image):
    raise SystemExit("Referencia de imagen invalida")

print(image)
PY
)"

CONFIGURED_IMAGE="$(
    "${COMPOSE[@]}" config --format json |
    python3 -c '
import json
import sys

config = json.load(sys.stdin)

backend = config["services"]["backend"]

if backend.get("build"):
    raise SystemExit("El backend no debe reconstruirse")

print(backend["image"])
'
)"

if [ "$EXPECTED_IMAGE" != "$CONFIGURED_IMAGE" ]; then

    echo "ERROR: La imagen configurada no coincide"

    echo "Imagen aprobada: $EXPECTED_IMAGE"

    echo "Imagen configurada: $CONFIGURED_IMAGE"

    exit 1

fi

EXPECTED_MODEL_HASH="$(python3 - "$RELEASE_FILE" <<'PY'
import json
import re
import sys

with open(sys.argv[1]) as file:
    release = json.load(file)

model_hash = release["model_sha256"]

if not re.fullmatch(r"[a-f0-9]{64}", model_hash):
    raise SystemExit("SHA-256 del modelo invalido")

print(model_hash)
PY
)"

echo "Version aprobada: CORRECTA"

echo "Imagen: $EXPECTED_IMAGE"

echo "Metadatos de la version:"

python3 -m json.tool "$RELEASE_FILE"

# ==================================================
# 4. DESCARGAR IMAGEN VERSIONADA
# ==================================================

echo ""
echo "[3/10] Descargando imagen desde GHCR"

"${COMPOSE[@]}" pull backend

echo "Imagen descargada correctamente"

# ==================================================
# 5. CONSTRUIR SERVICIOS COMPLEMENTARIOS
# ==================================================

echo ""
echo "[4/10] Preparando frontend y MLflow"

"${COMPOSE[@]}" build frontend mlflow

echo "Servicios complementarios preparados"

# ==================================================
# 6. DESPLEGAR CONTENEDORES
# ==================================================

echo ""
echo "[5/10] Desplegando contenedores"

"${COMPOSE[@]}" up -d --remove-orphans \
    backend \
    frontend \
    prometheus \
    grafana \
    alertmanager \
    mlflow

echo "Contenedores iniciados"

# ==================================================
# 7. VALIDAR BACKEND FASTAPI
# ==================================================

echo ""
echo "[6/10] Validando backend FastAPI"

BACKEND_READY=false

for attempt in $(seq 1 "$MAX_RETRIES"); do

    RESPONSE="$(curl -fsS \
        --max-time 5 \
        "$HEALTH_URL" || true)"

    if printf '%s' "$RESPONSE" | python3 -c '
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
'; then

        echo "Backend disponible"

        echo "$RESPONSE"

        BACKEND_READY=true

        break

    fi

    echo "Intento $attempt/$MAX_RETRIES"

    sleep "$RETRY_SECONDS"

done

if [ "$BACKEND_READY" != "true" ]; then

    echo "ERROR: Backend no disponible"

    "${COMPOSE[@]}" logs --tail=100 backend

    exit 1

fi

# ==================================================
# 8. VALIDAR IMAGEN E INTEGRIDAD DEL MODELO
# ==================================================

echo ""
echo "[7/10] Verificando integridad del despliegue"

BACKEND_CONTAINER="$("${COMPOSE[@]}" ps -q backend)"

if [ -z "$BACKEND_CONTAINER" ]; then

    echo "ERROR: Contenedor backend no encontrado"

    exit 1

fi

EXPECTED_IMAGE_ID="$(docker image inspect \
    --format '{{.Id}}' \
    "$EXPECTED_IMAGE")"

ACTUAL_IMAGE_ID="$(docker inspect \
    --format '{{.Image}}' \
    "$BACKEND_CONTAINER")"

echo "ID de imagen esperado: $EXPECTED_IMAGE_ID"

echo "ID de imagen desplegado: $ACTUAL_IMAGE_ID"

if [ "$EXPECTED_IMAGE_ID" != "$ACTUAL_IMAGE_ID" ]; then

    echo "ERROR: La imagen desplegada no es la aprobada"

    exit 1

fi

echo "Integridad de imagen Docker: CORRECTA"

ACTUAL_MODEL_HASH="$(
    docker exec "$BACKEND_CONTAINER" \
        sha256sum /app/app/model.joblib |
        awk '{print $1}'
)"

echo "SHA-256 esperado: $EXPECTED_MODEL_HASH"

echo "SHA-256 obtenido: $ACTUAL_MODEL_HASH"

if [ "$EXPECTED_MODEL_HASH" != "$ACTUAL_MODEL_HASH" ]; then

    echo "ERROR: El modelo desplegado no coincide"

    exit 1

fi

echo "Integridad del modelo: CORRECTA"

# ==================================================
# 9. VALIDAR FRONTEND
# ==================================================

echo ""
echo "[8/10] Validando frontend React y Nginx"

FRONTEND_READY=false

for attempt in $(seq 1 "$MAX_RETRIES"); do

    if curl -fsS \
        --max-time 5 \
        "$FRONTEND_URL" > /dev/null; then

        echo "Frontend disponible"

        FRONTEND_READY=true

        break

    fi

    echo "Intento $attempt/$MAX_RETRIES"

    sleep "$RETRY_SECONDS"

done

if [ "$FRONTEND_READY" != "true" ]; then

    echo "ERROR: Frontend no disponible"

    "${COMPOSE[@]}" logs --tail=100 frontend

    exit 1

fi

# ==================================================
# 10. VALIDAR INTEGRACION NGINX - FASTAPI
# ==================================================

echo ""
echo "[9/10] Validando integracion Frontend - Backend"

echo "Verificando comunicacion mediante Nginx"

PROXY_HEALTH="$(curl -fsS \
    --max-time 15 \
    "$FRONTEND_URL/api/health")"

printf '%s' "$PROXY_HEALTH" | python3 -c '
import json
import sys

data = json.load(sys.stdin)

assert data["status"] == "ok"

assert data["modelo_cargado"] is True

print(json.dumps(
    data,
    indent=4,
    ensure_ascii=False
))

print("Comunicacion Nginx - FastAPI: CORRECTA")
'

# ==================================================
# 11. EJECUTAR PREDICCION DE PRUEBA
# ==================================================

echo ""
echo "Ejecutando prediccion de prueba"

PREDICTION="$(curl -fsS \
    --max-time 30 \
    -X POST "$FRONTEND_URL/api/predict" \
    -H "Content-Type: application/json" \
    -d '{
        "animal_id": "VACA_GITOPS_TEST",
        "dia": 10,
        "alimento_consumido_kg": 20,
        "pasos_por_dia": 2500,
        "horas_de_reposo": 7,
        "temperatura_corp_c": 38.5,
        "nivel_actividad": "Moderado"
    }')"

printf '%s' "$PREDICTION" | python3 -c '
import json
import math
import sys

data = json.load(sys.stdin)

expected_classes = {
    "Sano",
    "Observación",
    "Enfermo"
}

assert data["animal_id"] == "VACA_GITOPS_TEST"

assert data["prediccion"] in expected_classes

probabilities = data["probabilidades"]

assert set(probabilities) == expected_classes

assert all(
    isinstance(value, (int, float))
    and math.isfinite(value)
    and 0 <= value <= 1
    for value in probabilities.values()
)

assert abs(
    sum(probabilities.values()) - 1
) < 0.001

print(json.dumps(
    data,
    indent=4,
    ensure_ascii=False
))

print("Prediccion de prueba: CORRECTA")
'

echo "Integracion Frontend - Backend - Modelo: CORRECTA"

# ==================================================
# 12. VALIDAR SERVICIOS COMPLEMENTARIOS
# ==================================================

echo ""
echo "[10/10] Validando servicios de observabilidad"

check_endpoint() {

    local service="$1"

    local url="$2"

    for attempt in $(seq 1 "$MAX_RETRIES"); do

        if curl -fsS \
            --max-time 5 \
            "$url" > /dev/null; then

            echo "$service: DISPONIBLE"

            return 0

        fi

        sleep "$RETRY_SECONDS"

    done

    echo "ERROR: $service no disponible"

    return 1

}

check_endpoint \
    "MLflow" \
    "http://localhost:5001/health"

check_endpoint \
    "Prometheus" \
    "http://localhost:9090/-/ready"

check_endpoint \
    "Grafana" \
    "http://localhost:3001/api/health"

check_endpoint \
    "Alertmanager" \
    "http://localhost:9093/-/ready"

# ==================================================
# 13. MOSTRAR ESTADO DE LOS CONTENEDORES
# ==================================================

echo ""
echo "Estado final de los contenedores"

"${COMPOSE[@]}" ps

# ==================================================
# 14. MOSTRAR CONSUMO DE RECURSOS
# ==================================================

echo ""
echo "Consumo de recursos de los contenedores"

docker stats --no-stream \
    --format "table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}"

# ==================================================
# 15. GENERAR EVIDENCIA DEL DESPLIEGUE
# ==================================================

STATE_DIR="$HOME/.ganadosalud-gitops"

EVIDENCE_DIR="$STATE_DIR/evidence"

mkdir -p "$EVIDENCE_DIR"

TIMESTAMP="$(date -u '+%Y%m%dT%H%M%SZ')"

EVIDENCE_FILE="$EVIDENCE_DIR/deployment-$TIMESTAMP.json"

export EVIDENCE_FILE
export EXPECTED_IMAGE
export EXPECTED_MODEL_HASH
export ACTUAL_MODEL_HASH
export PREDICTION
export RELEASE_FILE

export DEPLOYED_COMMIT="$(git rev-parse HEAD)"

python3 - <<'PY'
import json
import os

from datetime import datetime, timezone
from pathlib import Path

release = json.loads(
    Path(os.environ["RELEASE_FILE"]).read_text()
)

evidence = {
    "proyecto": "GanadoSalud AI",
    "estado": "DESPLIEGUE_EXITOSO",
    "fecha_utc": datetime.now(timezone.utc).isoformat(),
    "entorno": "simulacion_academica",
    "plataforma": (
        "GitHub Codespaces"
        if os.environ.get("CODESPACE_NAME")
        else "Docker local"
    ),
    "commit_desplegado": os.environ["DEPLOYED_COMMIT"],
    "commit_codigo_aprobado": release["git_commit"],
    "github_run_id": release["github_run_id"],
    "mlflow_run_id": release["mlflow_run_id"],
    "version_modelo": release["version_modelo"],
    "imagen_desplegada": os.environ["EXPECTED_IMAGE"],
    "dataset_sha256": release["dataset_sha256"],
    "model_sha256_esperado": os.environ["EXPECTED_MODEL_HASH"],
    "model_sha256_obtenido": os.environ["ACTUAL_MODEL_HASH"],
    "accuracy": release["accuracy"],
    "balanced_accuracy": release["balanced_accuracy"],
    "validaciones": {
        "docker_compose": "CORRECTA",
        "version_aprobada": "CORRECTA",
        "imagen_docker": "CORRECTA",
        "integridad_modelo": "CORRECTA",
        "backend": "DISPONIBLE",
        "frontend": "DISPONIBLE",
        "proxy_nginx": "CORRECTA",
        "prediccion": "CORRECTA",
        "mlflow": "DISPONIBLE",
        "prometheus": "DISPONIBLE",
        "grafana": "DISPONIBLE",
        "alertmanager": "DISPONIBLE"
    },
    "prediccion_prueba": json.loads(
        os.environ["PREDICTION"]
    )
}

Path(os.environ["EVIDENCE_FILE"]).write_text(
    json.dumps(
        evidence,
        indent=4,
        ensure_ascii=False
    ) + "\n"
)

print("Evidencia generada correctamente")

print(os.environ["EVIDENCE_FILE"])
PY

# ==================================================
# 16. RESULTADO FINAL
# ==================================================

echo ""
echo "=================================================="
echo " DESPLIEGUE COMPLETADO EXITOSAMENTE"
echo "=================================================="

echo ""
echo "Servicios disponibles:"
echo ""

echo "Frontend:     http://localhost:3000"
echo "Backend:      http://localhost:8000"
echo "MLflow:       http://localhost:5001"
echo "Prometheus:   http://localhost:9090"
echo "Grafana:      http://localhost:3001"
echo "Alertmanager: http://localhost:9093"

if [ -n "${CODESPACE_NAME:-}" ]; then

    echo ""
    echo "URL del frontend en Codespaces:"

    echo "https://${CODESPACE_NAME}-3000.${GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN:-app.github.dev}"

    echo "La visibilidad del puerto debe verificarse en Codespaces."

fi

echo ""
echo "Imagen desplegada: $EXPECTED_IMAGE"

echo "Commit desplegado: $(git rev-parse HEAD)"

echo "Integridad del modelo: VERIFICADA"

echo "Prueba de prediccion: APROBADA"

echo "Evidencia: $EVIDENCE_FILE"

echo "Fecha de finalizacion: $(date)"

echo "=================================================="
