
"""
GanadoSalud AI
Pipeline automatizado de entrenamiento y versionado.

Modelo: Random Forest Classifier
Evidencia final: MLOps y GitOps

Compatible con:
- Ejecución local
- Docker Compose
- GitHub Actions
- MLflow Tracking
- MLflow Model Registry
"""

from pathlib import Path
import hashlib
import subprocess
import json
import os
import sys
import time

import joblib
import pandas as pd
import mlflow
import mlflow.sklearn
import sklearn

from mlflow.models import infer_signature
from mlflow.tracking import MlflowClient

from sklearn.compose import ColumnTransformer
from sklearn.ensemble import RandomForestClassifier
from sklearn.impute import SimpleImputer

from sklearn.metrics import (
    accuracy_score,
    balanced_accuracy_score,
    classification_report,
    confusion_matrix
)

from sklearn.model_selection import train_test_split
from sklearn.pipeline import Pipeline
from sklearn.preprocessing import OneHotEncoder


# ==================================================
# 1. CONFIGURACIÓN GENERAL
# ==================================================

ROOT = Path(__file__).resolve().parent

DATA = ROOT / "dataset.csv"
MODEL = ROOT / "app" / "model.joblib"
METRICS = ROOT / "metrics.json"

MODEL_NAME = "GanadoSalud_RandomForest"
EXPERIMENT_NAME = "GanadoSalud_AI"

NUMERIC = [
    "Día",
    "Alimento_Consumido_kg",
    "Pasos_por_día",
    "Horas_de_Reposo",
    "Temperatura_Corp_C"
]

CATEGORICAL = [
    "Nivel_Actividad"
]

FEATURES = NUMERIC + CATEGORICAL

TARGET = "Diagnóstico"

RANDOM_STATE = 42
TEST_SIZE = 0.2
N_ESTIMATORS = 180
MIN_SAMPLES_LEAF = 3


# ==================================================
# 2. CONFIGURACIÓN MLFLOW
# ==================================================

MLFLOW_DB = ROOT / "mlflow.db"

TRACKING_URI = os.getenv(
    "MLFLOW_TRACKING_URI",
    f"sqlite:///{MLFLOW_DB.as_posix()}"
)

REGISTRY_URI = os.getenv(
    "MLFLOW_REGISTRY_URI",
    TRACKING_URI
)

MAX_RETRIES = 10
RETRY_SECONDS = 5


def configure_mlflow():

    mlflow.set_tracking_uri(TRACKING_URI)
    mlflow.set_registry_uri(REGISTRY_URI)

    print(f"\nMLflow Tracking URI: {TRACKING_URI}")
    print(f"MLflow Registry URI: {REGISTRY_URI}")

    if TRACKING_URI.startswith(("http://", "https://")):

        print("Modo de ejecución: Servidor MLflow")

        client = MlflowClient(
            tracking_uri=TRACKING_URI
        )

        for attempt in range(1, MAX_RETRIES + 1):

            try:

                client.search_experiments(max_results=1)

                print("Conexión con MLflow exitosa.")

                break

            except Exception as error:

                print(
                    f"Esperando servidor MLflow "
                    f"({attempt}/{MAX_RETRIES})..."
                )

                if attempt == MAX_RETRIES:

                    raise RuntimeError(
                        "No fue posible conectar con MLflow."
                    ) from error

                time.sleep(RETRY_SECONDS)

    else:

        print("Modo de ejecución: SQLite local")

    mlflow.set_experiment(EXPERIMENT_NAME)


# ==================================================
# 3. TRAZABILIDAD DE DATOS Y CÓDIGO
# ==================================================

def get_file_hash(file_path):

    sha256 = hashlib.sha256()

    with file_path.open("rb") as file:

        for block in iter(
            lambda: file.read(65536),
            b""
        ):

            sha256.update(block)

    return sha256.hexdigest()


def get_dataset_hash():

    return get_file_hash(DATA)


def get_git_commit():

    # GitHub Actions o entorno Docker
    environment_commit = (
        os.getenv("GITHUB_SHA")
        or os.getenv("GIT_COMMIT")
    )

    if environment_commit:

        return environment_commit

    # Ejecución local
    try:

        return subprocess.check_output(
            ["git", "rev-parse", "HEAD"],
            cwd=ROOT,
            stderr=subprocess.DEVNULL,
            text=True
        ).strip()

    except (
        subprocess.CalledProcessError,
        FileNotFoundError
    ):

        return "no_disponible"


def get_git_status():

    try:

        result = subprocess.check_output(
            ["git", "status", "--porcelain"],
            cwd=ROOT,
            stderr=subprocess.DEVNULL,
            text=True
        ).strip()

        if result:

            return "dirty"

        return "clean"

    except (
        subprocess.CalledProcessError,
        FileNotFoundError
    ):

        return "no_disponible"


def get_execution_environment():

    if os.getenv("GITHUB_ACTIONS") == "true":

        return "GitHub Actions"

    if Path("/.dockerenv").exists():

        return "Docker"

    return "Local"


# ==================================================
# 4. ENTRENAMIENTO
# ==================================================

def train():

    print("=" * 55)
    print("GANADOSALUD AI - PIPELINE MLOPS")
    print("=" * 55)

    configure_mlflow()

    # Validar existencia del dataset
    if not DATA.exists():

        raise FileNotFoundError(
            f"No se encontró el dataset: {DATA}"
        )

    # Cargar dataset
    df = pd.read_csv(DATA)

    missing = set(
        FEATURES + [TARGET]
    ) - set(df.columns)

    if missing:

        raise ValueError(
            f"Columnas faltantes: {sorted(missing)}"
        )

    if df.empty:

        raise ValueError(
            "El dataset no contiene registros."
        )

    if df[TARGET].isna().any():

        raise ValueError(
            "La variable objetivo contiene valores nulos."
        )

    # Información de trazabilidad
    dataset_hash = get_dataset_hash()

    git_commit = get_git_commit()

    git_status = get_git_status()

    execution_environment = get_execution_environment()

    print(f"\nEntorno: {execution_environment}")
    print(f"Registros del dataset: {len(df)}")
    print(f"Git Commit: {git_commit}")
    print(f"Estado de Git: {git_status}")

    # Separación entrenamiento / prueba
    x_train, x_test, y_train, y_test = train_test_split(
        df[FEATURES],
        df[TARGET],
        test_size=TEST_SIZE,
        random_state=RANDOM_STATE,
        stratify=df[TARGET]
    )

    # Preprocesamiento
    preprocessor = ColumnTransformer([
        (
            "numeric",
            SimpleImputer(
                strategy="median"
            ),
            NUMERIC
        ),
        (
            "categorical",
            Pipeline([
                (
                    "imputer",
                    SimpleImputer(
                        strategy="most_frequent"
                    )
                ),
                (
                    "onehot",
                    OneHotEncoder(
                        handle_unknown="ignore"
                    )
                )
            ]),
            CATEGORICAL
        )
    ])

    # Modelo Random Forest
    pipeline = Pipeline([
        (
            "preprocessor",
            preprocessor
        ),
        (
            "classifier",
            RandomForestClassifier(
                n_estimators=N_ESTIMATORS,
                min_samples_leaf=MIN_SAMPLES_LEAF,
                random_state=RANDOM_STATE,
                n_jobs=-1,
                class_weight="balanced_subsample"
            )
        )
    ])

    # ==================================================
    # 5. EXPERIMENTO MLFLOW
    # ==================================================

    with mlflow.start_run(
        run_name="RandomForest_GanadoSalud"
    ) as run:

        run_id = run.info.run_id

        # Registrar hiperparámetros
        mlflow.log_params({
            "modelo": "RandomForestClassifier",
            "n_estimators": N_ESTIMATORS,
            "min_samples_leaf": MIN_SAMPLES_LEAF,
            "test_size": TEST_SIZE,
            "random_state": RANDOM_STATE,
            "dataset_rows": len(df),
            "training_rows": len(x_train),
            "test_rows": len(x_test),
            "class_weight": "balanced_subsample",
            "python_version": sys.version.split()[0],
            "sklearn_version": sklearn.__version__,
            "mlflow_version": mlflow.__version__
        })

        # Registrar trazabilidad
        mlflow.set_tags({
            "proyecto": "GanadoSalud AI",
            "actividad": "Evidencia Final",
            "metodologia": "MLOps",
            "dataset_sha256": dataset_hash,
            "git_commit": git_commit,
            "git_status": git_status,
            "entorno": execution_environment,
            "github_run_id": os.getenv(
                "GITHUB_RUN_ID",
                "local"
            ),
            "tipo_datos": "simulados"
        })

        print("\nEntrenando modelo...")

        pipeline.fit(
            x_train,
            y_train
        )

        # ==================================================
        # 6. EVALUACIÓN
        # ==================================================

        pred = pipeline.predict(x_test)

        labels = sorted(
            df[TARGET].unique().tolist()
        )

        accuracy = accuracy_score(
            y_test,
            pred
        )

        balanced_accuracy = balanced_accuracy_score(
            y_test,
            pred
        )

        report = classification_report(
            y_test,
            pred,
            output_dict=True,
            zero_division=0
        )

        matrix = confusion_matrix(
            y_test,
            pred,
            labels=labels
        )

        # Métricas generales
        mlflow.log_metrics({
            "accuracy": accuracy,
            "balanced_accuracy": balanced_accuracy,
            "precision_weighted":
                report["weighted avg"]["precision"],
            "recall_weighted":
                report["weighted avg"]["recall"],
            "f1_weighted":
                report["weighted avg"]["f1-score"]
        })

        # Métricas por clase
        for label in labels:

            mlflow.log_metrics({
                f"precision_{label}":
                    report[label]["precision"],

                f"recall_{label}":
                    report[label]["recall"],

                f"f1_{label}":
                    report[label]["f1-score"]
            })

        # ==================================================
        # 7. REGISTRO Y VERSIONADO DEL MODELO
        # ==================================================

        input_example = x_train.head(5).copy()

        # Evitar problemas de esquema con columnas
        # numéricas enteras que puedan recibir valores nulos.
        input_example[NUMERIC] = (
            input_example[NUMERIC].astype("float64")
        )

        signature = infer_signature(
            input_example,
            pipeline.predict(input_example)
        )

        model_info = mlflow.sklearn.log_model(
            sk_model=pipeline,
            name="modelo_ganadosalud",
            signature=signature,
            input_example=input_example
        )

        registered_model = mlflow.register_model(
            model_uri=model_info.model_uri,
            name=MODEL_NAME
        )

        model_version = registered_model.version

        mlflow.set_tag(
            "model_version",
            str(model_version)
        )

        # ==================================================
        # 8. GENERACIÓN DE ARTEFACTOS
        # ==================================================

        MODEL.parent.mkdir(
            parents=True,
            exist_ok=True
        )

        # Guardar modelo para FastAPI
        joblib.dump(
            pipeline,
            MODEL
        )

        # Identificar el artefacto generado
        model_hash = get_file_hash(MODEL)

        mlflow.set_tag(
            "model_sha256",
            model_hash
        )

        # Registrar información de la versión
        registry_client = MlflowClient(
            tracking_uri=TRACKING_URI,
            registry_uri=REGISTRY_URI
        )

        registry_client.set_model_version_tag(
            name=MODEL_NAME,
            version=model_version,
            key="dataset_sha256",
            value=dataset_hash
        )

        registry_client.set_model_version_tag(
            name=MODEL_NAME,
            version=model_version,
            key="git_commit",
            value=git_commit
        )

        registry_client.set_model_version_tag(
            name=MODEL_NAME,
            version=model_version,
            key="model_sha256",
            value=model_hash
        )

        registry_client.set_model_version_tag(
            name=MODEL_NAME,
            version=model_version,
            key="uso",
            value="simulacion_academica"
        )

        metrics = {
            "proyecto": "GanadoSalud AI",
            "modelo": MODEL_NAME,
            "version_modelo": str(model_version),
            "mlflow_run_id": run_id,
            "git_commit": git_commit,
            "git_status": git_status,
            "dataset_sha256": dataset_hash,
            "model_sha256": model_hash,
            "entorno": execution_environment,
            "python_version": sys.version.split()[0],
            "sklearn_version": sklearn.__version__,
            "mlflow_version": mlflow.__version__,
            "filas": len(df),
            "entrenamiento": len(x_train),
            "prueba": len(x_test),
            "features": FEATURES,
            "clases": labels,
            "accuracy": accuracy,
            "balanced_accuracy": balanced_accuracy,
            "classification_report": report,
            "confusion_matrix": matrix.tolist(),
            "nota": (
                "Dataset simulado: métricas no "
                "equivalen a validación clínica."
            )
        }

        # Guardar métricas
        METRICS.write_text(
            json.dumps(
                metrics,
                indent=2,
                ensure_ascii=False
            ),
            encoding="utf-8"
        )

        # Registrar artefactos en MLflow
        mlflow.log_artifact(
            str(METRICS),
            artifact_path="metricas"
        )

        mlflow.log_artifact(
            str(MODEL),
            artifact_path="modelo"
        )

        # ==================================================
        # 9. RESULTADOS
        # ==================================================

        print("\n" + "=" * 55)
        print("ENTRENAMIENTO FINALIZADO")
        print("=" * 55)

        print(f"Accuracy: {accuracy:.4f}")

        print(
            f"Balanced Accuracy: "
            f"{balanced_accuracy:.4f}"
        )

        print(f"\nModelo: {MODEL_NAME}")
        print(f"Versión: {model_version}")
        print(f"MLflow Run ID: {run_id}")
        print(f"Git Commit: {git_commit}")
        print(f"Estado Git: {git_status}")
        print(f"Dataset SHA-256: {dataset_hash}")
        print(f"Modelo SHA-256: {model_hash}")
        print(f"Entorno: {execution_environment}")

        print(f"\nModelo guardado en: {MODEL}")
        print(f"Métricas guardadas en: {METRICS}")

        print("\nRegistro en MLflow completado.")


# ==================================================
# 10. EJECUCIÓN PRINCIPAL
# ==================================================

if __name__ == "__main__":

    train()
