
#!/usr/bin/env bash

# ==================================================
# GANADOSALUD AI
# Sincronizacion automatizada de MLflow
# ==================================================

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

RELEASE_FILE="$PROJECT_ROOT/deploy/release.json"

REPOSITORY="vht23092011/GanadoSalud-AI"

MLFLOW_CONTAINER="ganadosalud_mlflow"

STATE_DIR="$HOME/.ganadosalud-gitops"

EVIDENCE_DIR="$STATE_DIR/evidence"

mkdir -p "$EVIDENCE_DIR"

echo "=================================================="
echo " SINCRONIZACION MLFLOW - GANADOSALUD AI"
echo "=================================================="

# Evitar sincronizaciones simultaneas.
exec 9>"$STATE_DIR/mlflow-sync.lock"
flock -n 9 || {
    echo "Existe otra sincronizacion en ejecucion"
    exit 1
}

for command in gh docker python3 curl; do
    command -v "$command" >/dev/null || {
        echo "Comando no disponible: $command"
        exit 1
    }
done

if [[ ! -f "$RELEASE_FILE" ]]; then
    echo "No se encontro deploy/release.json"
    exit 1
fi

RUN_ID="$(python3 -c '
import json, sys
print(json.load(open(sys.argv[1]))["github_run_id"])
' "$RELEASE_FILE")"

RUN_ATTEMPT="$(python3 -c '
import json, sys
print(json.load(open(sys.argv[1]))["github_run_attempt"])
' "$RELEASE_FILE")"

SOURCE_RUN_ID="$(python3 -c '
import json, sys
print(json.load(open(sys.argv[1]))["mlflow_run_id"])
' "$RELEASE_FILE")"

[[ "$RUN_ID" =~ ^[0-9]+$ ]]
[[ "$RUN_ATTEMPT" =~ ^[0-9]+$ ]]
[[ "$SOURCE_RUN_ID" =~ ^[a-f0-9]{32}$ ]]

ARTIFACT_NAME="mlflow-${RUN_ID}-${RUN_ATTEMPT}"

WORK_DIR="$(mktemp -d)"

CONTAINER_DIR="/tmp/ganadosalud-sync-${RUN_ID}-${RUN_ATTEMPT}"

cleanup() {
    rm -rf "$WORK_DIR"

    docker exec "$MLFLOW_CONTAINER" \
        rm -rf "$CONTAINER_DIR" \
        >/dev/null 2>&1 || true
}

trap cleanup EXIT

echo "GitHub Run ID: $RUN_ID"
echo "MLflow Run ID: $SOURCE_RUN_ID"
echo "Artefacto: $ARTIFACT_NAME"

# ==================================================
# 1. VALIDAR DISPONIBILIDAD
# ==================================================

echo "[1/5] Validando servidor MLflow"

curl --fail --silent --show-error \
    http://127.0.0.1:5001/health

echo

# ==================================================
# 2. DESCARGAR ARTEFACTOS
# ==================================================

echo "[2/5] Descargando artefactos de GitHub Actions"

gh run download "$RUN_ID" \
    --repo "$REPOSITORY" \
    --name "$ARTIFACT_NAME" \
    --dir "$WORK_DIR"

test -s "$WORK_DIR/backend/mlflow.db"
test -d "$WORK_DIR/backend/mlruns"

# ==================================================
# 3. TRANSFERIR AL CONTENEDOR
# ==================================================

echo "[3/5] Preparando archivos para importacion"

docker exec "$MLFLOW_CONTAINER" \
    mkdir -p "$CONTAINER_DIR"

docker cp \
    "$WORK_DIR/backend" \
    "$MLFLOW_CONTAINER:$CONTAINER_DIR/"

docker cp \
    "$RELEASE_FILE" \
    "$MLFLOW_CONTAINER:$CONTAINER_DIR/release.json"

docker cp \
    "$PROJECT_ROOT/scripts/sync_mlflow.py" \
    "$MLFLOW_CONTAINER:$CONTAINER_DIR/sync_mlflow.py"

# ==================================================
# 4. IMPORTAR ENTRENAMIENTO
# ==================================================

echo "[4/5] Importando entrenamiento a MLflow"

EVIDENCE_FILE="$EVIDENCE_DIR/mlflow-sync-${RUN_ID}-${RUN_ATTEMPT}.log"

docker exec "$MLFLOW_CONTAINER" \
    python "$CONTAINER_DIR/sync_mlflow.py" \
    --source "$CONTAINER_DIR/backend" \
    --release "$CONTAINER_DIR/release.json" \
    2>&1 | tee "$EVIDENCE_FILE"

# ==================================================
# 5. RESULTADOS
# ==================================================

echo "[5/5] Sincronizacion completada"

echo "=================================================="
echo " SINCRONIZACION MLFLOW EXITOSA"
echo "=================================================="

echo "GitHub Run ID: $RUN_ID"
echo "MLflow Run ID original: $SOURCE_RUN_ID"
echo "Evidencia: $EVIDENCE_FILE"
echo "MLflow: http://localhost:5001"
