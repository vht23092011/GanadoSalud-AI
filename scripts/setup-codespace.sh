#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$PROJECT_ROOT"

echo "========================================"
echo " GanadoSalud AI - Configuracion inicial"
echo "========================================"

echo "[1/6] Validando Git"
git --version

echo "[2/6] Validando Docker"
docker --version

echo "[3/6] Validando Docker Compose"
docker compose version

echo "[4/6] Validando motor Docker"

for attempt in $(seq 1 30); do
    if docker info >/dev/null 2>&1; then
        echo "Motor Docker disponible"
        break
    fi

    if [ "$attempt" -eq 30 ]; then
        echo "ERROR: Docker no esta disponible"
        exit 1
    fi

    sleep 2
done

echo "[5/6] Validando recursos"
free -h
df -h "$PROJECT_ROOT"

echo "[6/6] Validando Docker Compose"
docker compose config --quiet

echo "========================================"
echo " Entorno validado correctamente"
echo "========================================"