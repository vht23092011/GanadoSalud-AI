from pathlib import Path

import numpy as np
import pandas as pd
import pytest

DATASET = Path(__file__).resolve().parents[1] / 'dataset.csv'
NUMERIC = ['Día', 'Alimento_Consumido_kg', 'Pasos_por_día',
           'Horas_de_Reposo', 'Temperatura_Corp_C']
CATEGORICAL = 'Nivel_Actividad'
TARGET = 'Diagnóstico'
CLASSES = {'Sano', 'Observación', 'Enfermo'}


@pytest.fixture(scope='module')
def dataset():
    assert DATASET.is_file(), f'No existe {DATASET}'
    return pd.read_csv(DATASET)


def test_dataset_not_empty(dataset):
    assert not dataset.empty


def test_required_columns(dataset):
    required = set(NUMERIC + [CATEGORICAL, TARGET])
    assert required <= set(dataset.columns), required - set(dataset.columns)


def test_missing_values(dataset):
    assert not dataset[NUMERIC + [CATEGORICAL, TARGET]].isna().any().any()


def test_numeric_types(dataset):
    for column in NUMERIC:
        assert pd.api.types.is_numeric_dtype(dataset[column]), column
        assert np.isfinite(dataset[column]).all(), column


def test_numeric_ranges(dataset):
    for column in NUMERIC:
        assert (dataset[column] >= 0).all(), column
    assert dataset['Horas_de_Reposo'].between(0, 24).all()
    assert (dataset['Temperatura_Corp_C'] > 0).all()


def test_activity_categories(dataset):
    assert set(dataset[CATEGORICAL]) <= {'Bajo', 'Moderado', 'Alto'}


def test_target_classes(dataset):
    assert set(dataset[TARGET]) == CLASSES
