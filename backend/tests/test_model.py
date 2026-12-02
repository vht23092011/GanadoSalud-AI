from pathlib import Path

import joblib
import numpy as np
import pandas as pd
import pytest

MODEL_PATH = Path(__file__).resolve().parents[1] / 'app' / 'model.joblib'
CLASSES = {'Sano', 'Observación', 'Enfermo'}


@pytest.fixture(scope='module')
def model():
    assert MODEL_PATH.is_file(), f'No existe {MODEL_PATH}'
    return joblib.load(MODEL_PATH)


@pytest.fixture
def sample():
    return pd.DataFrame([{
        'Día': 10,
        'Alimento_Consumido_kg': 20,
        'Pasos_por_día': 2500,
        'Horas_de_Reposo': 7,
        'Temperatura_Corp_C': 38.5,
        'Nivel_Actividad': 'Moderado',
    }])


def test_model_interface(model):
    assert callable(getattr(model, 'predict', None))
    assert callable(getattr(model, 'predict_proba', None))


def test_model_classes(model):
    assert set(model.classes_) == CLASSES


def test_model_prediction(model, sample):
    predictions = model.predict(sample)
    assert len(predictions) == 1
    assert predictions[0] in CLASSES


def test_model_probabilities(model, sample):
    probabilities = model.predict_proba(sample)
    assert probabilities.shape == (1, len(CLASSES))
    assert np.isfinite(probabilities).all()
    assert ((probabilities >= 0) & (probabilities <= 1)).all()
    np.testing.assert_allclose(probabilities.sum(axis=1), 1, atol=1e-6)


def test_model_repeatability(model, sample):
    np.testing.assert_array_equal(model.predict(sample), model.predict(sample))
    np.testing.assert_allclose(model.predict_proba(sample), model.predict_proba(sample))
