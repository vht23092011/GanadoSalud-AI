
"""
GanadoSalud AI
Migración de MLflow local a MLflow Server en Docker.

Conserva:
- Experimentos
- Ejecuciones
- Métricas
- Hiperparámetros
- Model Registry
- Versiones de modelos
- Referencias de artefactos
"""

from pathlib import Path
import sqlite3


# ==================================================
# 1. CONFIGURACIÓN
# ==================================================

ROOT = Path(__file__).resolve().parent.parent

BACKUP = ROOT / "backups" / "mlflow"

SOURCE_DB = BACKUP / "mlflow.db"

SOURCE_ARTIFACTS = BACKUP / "mlruns"

DESTINATION = BACKUP / "migration"

DESTINATION_DB = DESTINATION / "mlflow.db"

NEW_URI = "mlflow-artifacts:/"


# ==================================================
# 2. VALIDAR RESPALDO
# ==================================================

if not SOURCE_DB.is_file():

    raise FileNotFoundError(
        f"No existe el respaldo: {SOURCE_DB}"
    )

if not SOURCE_ARTIFACTS.is_dir():

    raise FileNotFoundError(
        f"No existen los artefactos: {SOURCE_ARTIFACTS}"
    )

DESTINATION.mkdir(
    parents=True,
    exist_ok=True
)

if DESTINATION_DB.exists():

    raise FileExistsError(
        f"Ya existe una migración: {DESTINATION_DB}"
    )


# ==================================================
# 3. COPIAR BASE DE DATOS
# ==================================================

with sqlite3.connect(
    f"file:{SOURCE_DB}?mode=ro",
    uri=True
) as source:

    with sqlite3.connect(DESTINATION_DB) as destination:

        source.backup(destination)


# ==================================================
# 4. MIGRAR REFERENCIAS DE ARTEFACTOS
# ==================================================

conn = sqlite3.connect(DESTINATION_DB)

try:

    row = conn.execute("""
        SELECT artifact_location
        FROM experiments
        WHERE name = 'GanadoSalud_AI'
    """).fetchone()

    if row is None:

        raise RuntimeError(
            "No se encontró el experimento GanadoSalud_AI."
        )

    # Obtener la ruta original directamente desde SQLite.
    # Evita problemas con espacios y caracteres acentuados.
    old_root = row[0].rsplit("/", 1)[0] + "/"

    print("=" * 60)
    print("MIGRACIÓN MLFLOW - GANADOSALUD AI")
    print("=" * 60)

    print(f"\nRuta anterior: {old_root}")
    print(f"Nueva URI: {NEW_URI}")

    columns = [
        ("experiments", "artifact_location"),
        ("runs", "artifact_uri"),
        ("model_versions", "storage_location"),
        ("model_versions", "source"),
        ("logged_models", "artifact_location")
    ]

    with conn:

        for table, column in columns:

            cursor = conn.execute(
                f"""
                UPDATE {table}
                SET {column} = ? || substr({column}, ?)
                WHERE substr({column}, 1, ?) = ?
                """,
                (
                    NEW_URI,
                    len(old_root) + 1,
                    len(old_root),
                    old_root
                )
            )

            print(
                f"{table}.{column}: "
                f"{cursor.rowcount} registros actualizados"
            )

        # Verificar que las referencias físicas existan.
        for table, column in columns:

            rows = conn.execute(
                f"SELECT {column} FROM {table}"
            ).fetchall()

            for (uri,) in rows:

                if uri and uri.startswith(NEW_URI):

                    relative = uri[len(NEW_URI):]

                    artifact = SOURCE_ARTIFACTS / relative

                    if not artifact.exists():

                        raise FileNotFoundError(
                            f"Artefacto faltante: {artifact}"
                        )

    # ==================================================
    # 5. VALIDAR INTEGRIDAD
    # ==================================================

    integrity = conn.execute(
        "PRAGMA integrity_check;"
    ).fetchone()[0]

    if integrity != "ok":

        raise RuntimeError(
            f"Error de integridad: {integrity}"
        )

    print("\nIntegridad SQLite:", integrity)

    print("\nVERSIONES CONSERVADAS")

    versions = conn.execute("""
        SELECT name, version, source, storage_location
        FROM model_versions
        ORDER BY version
    """).fetchall()

    for name, version, source, location in versions:

        print(f"\nModelo: {name}")
        print(f"Versión: {version}")
        print(f"Origen: {source}")
        print(f"Artefactos: {location}")

    print("\n" + "=" * 60)
    print("PREPARACIÓN DE MIGRACIÓN FINALIZADA")
    print("=" * 60)

    print(f"\nBase de datos migrada: {DESTINATION_DB}")

except Exception:

    conn.close()

    DESTINATION_DB.unlink(missing_ok=True)

    raise

finally:

    conn.close()
