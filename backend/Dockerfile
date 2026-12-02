
# ==================================================
# GANADOSALUD AI - BACKEND
# FASTAPI + RANDOM FOREST
# ==================================================

FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1
ENV PYTHONUNBUFFERED=1
ENV PIP_NO_CACHE_DIR=1

WORKDIR /app

# 1. INSTALACIÓN DE DEPENDENCIAS

COPY requirements.txt .

RUN pip install --no-cache-dir -r requirements.txt

# 2. COPIAR APLICACIÓN Y MODELO ENTRENADO

COPY app/ ./app/

# Verificar que el modelo existe

RUN test -s /app/app/model.joblib

# 3. CONFIGURACIÓN DE SEGURIDAD

RUN useradd --create-home appuser \
    && chown -R appuser:appuser /app

USER appuser

# 4. CONFIGURACIÓN DEL SERVICIO

EXPOSE 8000

HEALTHCHECK --interval=30s \
    --timeout=5s \
    --start-period=45s \
    CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=4)" || exit 1

# 5. EJECUCIÓN DE FASTAPI

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
