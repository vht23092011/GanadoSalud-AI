
"""
GanadoSalud AI
Sincronizacion incremental de entrenamientos MLflow.

Origen: GitHub Actions.
Destino: MLflow en GitHub Codespaces.

No realiza un nuevo entrenamiento ni reemplaza
la base de datos del servidor remoto.
"""

import argparse
import hashlib
import json
import math
import sqlite3
from pathlib import Path

import mlflow
from mlflow import MlflowClient
from mlflow.entities import Metric, Param, RunTag
from mlflow.exceptions import MlflowException


TRACKING_URI = "http://127.0.0.1:5000"
EXPERIMENT_NAME = "GanadoSalud_AI"
MODEL_NAME = "GanadoSalud_RandomForest"


def sha256_file(path):
    digest = hashlib.sha256()

    with open(path, "rb") as file:
        for block in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(block)

    return digest.hexdigest()


def resolve_artifact(uri, source_root):
    marker = "/backend/mlruns/"

    if marker not in uri:
        raise RuntimeError(
            f"Ruta de artefacto no reconocida: {uri}"
        )

    relative = uri.split(marker, 1)[1]

    root = (source_root / "mlruns").resolve()
    path = (root / relative).resolve()

    if not path.is_relative_to(root):
        raise RuntimeError("Ruta de artefacto invalida")

    if not path.is_dir():
        raise FileNotFoundError(path)

    return path


def read_source(source_root, release):
    database = source_root / "mlflow.db"

    if not database.is_file():
        raise FileNotFoundError(database)

    connection = sqlite3.connect(
        f"{database.as_uri()}?mode=ro",
        uri=True
    )

    connection.row_factory = sqlite3.Row

    source_run_id = release["mlflow_run_id"]

    try:
        integrity = connection.execute(
            "PRAGMA integrity_check"
        ).fetchone()[0]

        if integrity != "ok":
            raise RuntimeError("Base de datos corrupta")

        run = connection.execute(
            """
            SELECT *
            FROM runs
            WHERE run_uuid = ?
            """,
            (source_run_id,)
        ).fetchone()

        if run is None or run["status"] != "FINISHED":
            raise RuntimeError(
                "Entrenamiento aprobado no encontrado"
            )

        experiment = connection.execute(
            """
            SELECT name
            FROM experiments
            WHERE experiment_id = ?
            """,
            (run["experiment_id"],)
        ).fetchone()

        if experiment["name"] != EXPERIMENT_NAME:
            raise RuntimeError("Experimento inesperado")

        params = connection.execute(
            """
            SELECT key, value
            FROM params
            WHERE run_uuid = ?
            """,
            (source_run_id,)
        ).fetchall()

        metrics = connection.execute(
            """
            SELECT key, value, timestamp, step
            FROM metrics
            WHERE run_uuid = ?
            ORDER BY timestamp, step
            """,
            (source_run_id,)
        ).fetchall()

        tags = connection.execute(
            """
            SELECT key, value
            FROM tags
            WHERE run_uuid = ?
            """,
            (source_run_id,)
        ).fetchall()

        version = connection.execute(
            """
            SELECT *
            FROM model_versions
            WHERE name = ?
              AND run_id = ?
              AND version = ?
            """,
            (
                MODEL_NAME,
                source_run_id,
                int(release["version_modelo"])
            )
        ).fetchone()

        if version is None:
            raise RuntimeError(
                "Version original no encontrada"
            )

        run_artifacts = resolve_artifact(
            run["artifact_uri"],
            source_root
        )

        model_artifacts = resolve_artifact(
            version["storage_location"],
            source_root
        )

        joblib_file = (
            run_artifacts / "modelo" / "model.joblib"
        )

        actual_hash = sha256_file(joblib_file)

        if actual_hash != release["model_sha256"]:
            raise RuntimeError(
                "SHA-256 del modelo no coincide"
            )

        metrics_file = (
            run_artifacts / "metricas" / "metrics.json"
        )

        metadata = json.loads(
            metrics_file.read_text(encoding="utf-8")
        )

        for key in (
            "accuracy",
            "balanced_accuracy"
        ):
            if not math.isclose(
                float(metadata[key]),
                float(release[key]),
                rel_tol=1e-9,
                abs_tol=1e-12
            ):
                raise RuntimeError(
                    f"Metrica inconsistente: {key}"
                )

        for key in (
            "dataset_sha256",
            "git_commit",
            "mlflow_run_id"
        ):
            if metadata[key] != release[key]:
                raise RuntimeError(
                    f"Metadato inconsistente: {key}"
                )

        if not (model_artifacts / "MLmodel").is_file():
            raise RuntimeError("Falta archivo MLmodel")

        if not (model_artifacts / "model.pkl").is_file():
            raise RuntimeError("Falta modelo serializado")

        return {
            "run": dict(run),
            "params": [dict(row) for row in params],
            "metrics": [dict(row) for row in metrics],
            "tags": [dict(row) for row in tags],
            "version": dict(version),
            "run_artifacts": run_artifacts,
            "model_artifacts": model_artifacts
        }

    finally:
        connection.close()


def get_experiment(client):
    experiment = client.get_experiment_by_name(
        EXPERIMENT_NAME
    )

    if experiment is not None:
        return experiment.experiment_id

    return client.create_experiment(EXPERIMENT_NAME)


def get_existing_run(client, experiment_id, source_run_id):
    runs = client.search_runs(
        experiment_ids=[experiment_id],
        filter_string=(
            "tags.`gitops.source_run_id` = "
            f"'{source_run_id}'"
        ),
        max_results=10
    )

    if len(runs) > 1:
        raise RuntimeError(
            "Existen entrenamientos duplicados"
        )

    return runs[0] if runs else None


def ensure_registered_model(client):
    try:
        client.get_registered_model(MODEL_NAME)

    except MlflowException as error:
        if error.error_code != "RESOURCE_DOES_NOT_EXIST":
            raise

        client.create_registered_model(MODEL_NAME)


def get_existing_version(client, destination_run_id):
    versions = client.search_model_versions(
        f"name = '{MODEL_NAME}'"
    )

    matches = [
        version for version in versions
        if version.run_id == destination_run_id
    ]

    if len(matches) > 1:
        raise RuntimeError(
            "Existen versiones duplicadas"
        )

    return matches[0] if matches else None


def verify_remote_artifacts(
    client,
    run_id,
    release,
    source
):
    import tempfile

    with tempfile.TemporaryDirectory() as directory:
        downloaded = Path(
            client.download_artifacts(
                run_id,
                "modelo/model.joblib",
                directory
            )
        )

        if sha256_file(downloaded) != release["model_sha256"]:
            raise RuntimeError(
                "El modelo remoto no coincide"
            )

        downloaded_model = Path(
            client.download_artifacts(
                run_id,
                "modelo_mlflow",
                directory
            )
        )

        for original in source["model_artifacts"].rglob("*"):
            if not original.is_file():
                continue

            relative = original.relative_to(
                source["model_artifacts"]
            )

            remote = downloaded_model / relative

            if not remote.is_file():
                raise RuntimeError(
                    f"Artefacto remoto faltante: {relative}"
                )

            if sha256_file(remote) != sha256_file(original):
                raise RuntimeError(
                    f"Artefacto inconsistente: {relative}"
                )


def synchronize(source_root, release):
    mlflow.set_tracking_uri(TRACKING_URI)
    mlflow.set_registry_uri(TRACKING_URI)

    client = MlflowClient(
        tracking_uri=TRACKING_URI,
        registry_uri=TRACKING_URI
    )

    source = read_source(source_root, release)

    source_run_id = release["mlflow_run_id"]

    experiment_id = get_experiment(client)

    traceability = {
        "gitops.source_run_id": source_run_id,
        "gitops.github_run_id": str(
            release["github_run_id"]
        ),
        "gitops.github_run_attempt": str(
            release["github_run_attempt"]
        ),
        "gitops.git_commit": release["git_commit"],
        "gitops.dataset_sha256": release["dataset_sha256"],
        "gitops.model_sha256": release["model_sha256"],
        "gitops.source_model_version": str(
            release["version_modelo"]
        ),
        "gitops.source_model_uri": source["version"]["source"],
        "gitops.image": release["imagen_referencia"],
        "gitops.environment": "GitHub Codespaces"
    }

    existing = get_existing_run(
        client,
        experiment_id,
        source_run_id
    )

    if existing is None:
        run = client.create_run(
            experiment_id=experiment_id,
            start_time=source["run"]["start_time"],
            run_name=(
                f"CI-{release['github_run_id']}-"
                f"{release['github_run_attempt']}"
            ),
            tags={
                **traceability,
                "gitops.sync_status": "IMPORTING"
            }
        )

        run_id = run.info.run_id

    else:
        run_id = existing.info.run_id

        print(
            f"Entrenamiento existente: {run_id}",
            flush=True
        )

    try:
        current = client.get_run(run_id)

        if (
            current.data.tags.get("gitops.sync_status")
            != "COMPLETED"
        ):
            original_tags = [
                RunTag(row["key"], row["value"])
                for row in source["tags"]
                if not row["key"].startswith("mlflow.")
                and not row["key"].startswith("gitops.")
            ]

            client.log_batch(
                run_id=run_id,
                params=[
                    Param(row["key"], row["value"])
                    for row in source["params"]
                ],
                tags=original_tags
            )

            for key, value in traceability.items():
                client.set_tag(run_id, key, value)

            # Evitar volver a registrar puntos de metricas
            # que ya fueron importados en un intento anterior.
            metric_keys = {
                row["key"] for row in source["metrics"]
            }

            existing_points = set()

            for key in metric_keys:
                for point in client.get_metric_history(
                    run_id, key
                ):
                    existing_points.add(
                        (
                            point.key,
                            point.value,
                            point.timestamp,
                            point.step
                        )
                    )

            pending = []

            for row in source["metrics"]:
                point = (
                    row["key"],
                    row["value"],
                    row["timestamp"],
                    row["step"]
                )

                if point not in existing_points:
                    pending.append(Metric(*point))
                    existing_points.add(point)

            for start in range(0, len(pending), 500):
                client.log_batch(
                    run_id=run_id,
                    metrics=pending[start:start + 500]
                )

            client.log_artifacts(
                run_id,
                str(source["run_artifacts"])
            )

            client.log_artifacts(
                run_id,
                str(source["model_artifacts"]),
                artifact_path="modelo_mlflow"
            )

        verify_remote_artifacts(
            client,
            run_id,
            release,
            source
        )

        ensure_registered_model(client)

        version = get_existing_version(
            client,
            run_id
        )

        if version is None:
            version = mlflow.register_model(
                model_uri=(
                    f"runs:/{run_id}/modelo_mlflow"
                ),
                name=MODEL_NAME,
                await_registration_for=120
            )

        if version.status != "READY":
            raise RuntimeError(
                f"Modelo no disponible: {version.status}"
            )

        for key, value in traceability.items():
            client.set_model_version_tag(
                MODEL_NAME,
                version.version,
                key,
                value
            )

        client.set_tag(
            run_id,
            "gitops.destination_model_version",
            str(version.version)
        )

        client.set_terminated(
            run_id,
            status="FINISHED",
            end_time=source["run"]["end_time"]
        )

        client.set_tag(
            run_id,
            "gitops.sync_status",
            "COMPLETED"
        )

        result = {
            "estado": "SINCRONIZACION_EXITOSA",
            "experimento": EXPERIMENT_NAME,
            "modelo": MODEL_NAME,
            "github_run_id": release["github_run_id"],
            "mlflow_run_id_original": source_run_id,
            "mlflow_run_id_destino": run_id,
            "version_original": release["version_modelo"],
            "version_destino": str(version.version),
            "model_sha256": release["model_sha256"],
            "accuracy": release["accuracy"],
            "balanced_accuracy": release["balanced_accuracy"]
        }

        print(
            json.dumps(
                result,
                indent=4,
                ensure_ascii=False
            ),
            flush=True
        )

    except Exception:
        client.set_tag(
            run_id,
            "gitops.sync_status",
            "FAILED"
        )
        raise


def main():
    parser = argparse.ArgumentParser()

    parser.add_argument(
        "--source",
        required=True,
        type=Path
    )

    parser.add_argument(
        "--release",
        required=True,
        type=Path
    )

    args = parser.parse_args()

    release = json.loads(
        args.release.read_text(encoding="utf-8")
    )

    synchronize(
        args.source.resolve(),
        release
    )


if __name__ == "__main__":
    main()
