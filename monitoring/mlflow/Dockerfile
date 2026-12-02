
# ==================================================
# GANADOSALUD AI - MLFLOW SERVER
# ==================================================

FROM python:3.11-slim

# Configuración de Python
ENV PYTHONDONTWRITEBYTECODE=1
ENV PYTHONUNBUFFERED=1
ENV PIP_NO_CACHE_DIR=1

# Directorio de trabajo
WORKDIR /mlflow

# Instalar dependencias compatibles
RUN pip install --no-cache-dir \
    mlflow==3.5.0 \
    SQLAlchemy==2.0.44

# Crear directorios persistentes
RUN mkdir -p /mlflow/data /mlflow/artifacts

# Puerto del servidor MLflow
EXPOSE 5000

# Comando predeterminado
CMD ["mlflow", "server", \
     "--backend-store-uri", "sqlite:////mlflow/data/mlflow.db", \
     "--artifacts-destination", "/mlflow/artifacts", \
     "--serve-artifacts", \
     "--host", "0.0.0.0", \
     "--port", "5000"]
