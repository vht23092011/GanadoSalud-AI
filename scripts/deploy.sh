#!/usr/bin/env bash

set -euo pipefail

# ==================================================
# CONFIGURACION GENERAL
# ==================================================

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PROJECT_NAME="ganadosaludai"

HEALTH_URL="http://localhost:8000/health"

FRONTEND_URL="http://localhost:3000"

MAX_RETRIES=30

RETRY_SECONDS=5

cd "$PROJECT_ROOT"

COMPOSE=(
    docker compose
    --project-name "$PROJECT_NAME"
    -f "$PROJECT_ROOT/docker-compose.yml"
    -f "$PROJECT_ROOT/deploy/docker-compose.gitops.yml"
)

echo "========================================"
echo " GanadoSalud AI - Despliegue GitOps"
echo "========================================"

echo "Fecha: $(date)"
echo "Commit: $(git rev-parse HEAD)"

# ==================================================
# 1. VALIDAR CONFIGURACION
# ==================================================

echo "[1/7] Validando Docker Compose"

"${COMPOSE[@]}" config --quiet

# ==================================================
# 2. DESCARGAR IMAGEN VERSIONADA
# ==================================================

echo "[2/7] Descargando imagen desde GHCR"

"${COMPOSE[@]}" pull backend

# ==================================================
# 3. CONSTRUIR SERVICIOS COMPLEMENTARIOS
# ==================================================

echo "[3/7] Preparando frontend y MLflow"

"${COMPOSE[@]}" build frontend mlflow

# ==================================================
# 4. DESPLEGAR SERVICIOS
# ==================================================

echo "[4/7] Desplegando contenedores"

"${COMPOSE[@]}" up -d --remove-orphans \
    backend \
    frontend \
    prometheus \
    grafana \
    alertmanager \
    mlflow

# ==================================================
# 5. VALIDAR BACKEND
# ==================================================

echo "[5/7] Validando backend FastAPI"

BACKEND_READY=false

for attempt in $(seq 1 "$MAX_RETRIES"); do

    RESPONSE="$(curl -fsS --max-time 5 "$HEALTH_URL" || true)"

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
# 6. VALIDAR FRONTEND
# ==================================================

echo "[6/7] Validando frontend"

FRONTEND_READY=false

for attempt in $(seq 1 "$MAX_RETRIES"); do

    if curl -fsS --max-time 5 "$FRONTEND_URL" >/dev/null; then

        echo "Frontend disponible"

        FRONTEND_READY=true

        break

    fi

    sleep "$RETRY_SECONDS"

done

if [ "$FRONTEND_READY" != "true" ]; then

    echo "ERROR: Frontend no disponible"

    "${COMPOSE[@]}" logs --tail=100 frontend

    exit 1

fi

# ==================================================
# 7. MOSTRAR RESULTADOS
# ==================================================

echo "[7/7] Estado de los contenedores"

"${COMPOSE[@]}" ps

echo "========================================"
echo " DESPLIEGUE COMPLETADO"
echo "========================================"

echo "Backend:     http://localhost:8000"
echo "Frontend:    http://localhost:3000"
echo "MLflow:      http://localhost:5001"
echo "Prometheus:  http://localhost:9090"
echo "Grafana:     http://localhost:3001"
echo "Alertmanager:http://localhost:9093"

if [ -n "${CODESPACE_NAME:-}" ]; then

    echo "URL del frontend en Codespaces:"

    echo "https://${CODESPACE_NAME}-3000.${GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN:-app.github.dev}"

fi

echo "Commit desplegado: $(git rev-parse HEAD)"

echo "Fecha de finalizacion: $(date)"