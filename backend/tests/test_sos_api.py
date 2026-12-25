"""API tests for the GHOSTLINK backend.

Run from backend/:
    pip install -r requirements-dev.txt
    python -m pytest tests -q

Uses a throwaway SQLite database via dependency override, so the real
resqmesh.db is never touched.
"""

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import StaticPool

from app.database import Base, get_db
from app.main import app

engine = create_engine(
    "sqlite://",
    connect_args={"check_same_thread": False},
    poolclass=StaticPool,
)
TestingSessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)


def override_get_db():
    db = TestingSessionLocal()
    try:
        yield db
    finally:
        db.close()


@pytest.fixture(autouse=True)
def fresh_db():
    Base.metadata.drop_all(bind=engine)
    Base.metadata.create_all(bind=engine)
    app.dependency_overrides[get_db] = override_get_db
    yield
    app.dependency_overrides.clear()


@pytest.fixture()
def client():
    with TestClient(app) as test_client:
        yield test_client


def make_payload(**overrides):
    payload = {
        "victim_name": "Ravi Kumar",
        "injury_type": "Critical",
        "victim_count": 2,
        "emergency_level": "HIGH",
        "latitude": 18.6298,
        "longitude": 73.7997,
        "battery_percentage": 76,
        "device_id": "device-a1b2c3",
        "client_message_id": "outbox_1_device-a1b2c3",
    }
    payload.update(overrides)
    return payload


def test_health(client):
    assert client.get("/health").status_code == 200
    assert client.get("/api/health").status_code == 200


def test_create_sos_returns_utc_timestamp(client):
    response = client.post("/api/sos", json=make_payload())
    assert response.status_code == 201
    body = response.json()
    assert body["status"] == "PENDING"
    assert body["client_message_id"] == "outbox_1_device-a1b2c3"
    assert body["created_at"].endswith("Z")


def test_duplicate_client_message_id_is_idempotent(client):
    first = client.post("/api/sos", json=make_payload())
    second = client.post("/api/sos", json=make_payload())
    assert first.status_code == 201
    assert second.status_code == 201
    assert first.json()["uuid"] == second.json()["uuid"]
    assert len(client.get("/api/sos").json()) == 1


def test_unknown_field_is_rejected_not_dropped(client):
    response = client.post("/api/sos", json=make_payload(hop_count=3))
    assert response.status_code == 400


def test_validation_bounds(client):
    assert client.post("/api/sos", json=make_payload(victim_count=0)).status_code == 400
    assert client.post("/api/sos", json=make_payload(victim_count=999999)).status_code == 400
    assert client.post("/api/sos", json=make_payload(victim_name="   ")).status_code == 400
    assert client.post("/api/sos", json=make_payload(latitude=999)).status_code == 400


def test_status_lifecycle_is_forward_only(client):
    created = client.post("/api/sos", json=make_payload()).json()
    uuid = created["uuid"]
    assert client.put(f"/api/sos/{uuid}/status", json={"status": "RECEIVED"}).status_code == 200
    assert client.put(f"/api/sos/{uuid}/status", json={"status": "RESCUED"}).status_code == 200
    backwards = client.put(f"/api/sos/{uuid}/status", json={"status": "PENDING"})
    assert backwards.status_code == 409


def test_list_pagination(client):
    for i in range(3):
        client.post("/api/sos", json=make_payload(client_message_id=f"msg-{i}"))
    page = client.get("/api/sos", params={"limit": 2, "offset": 0}).json()
    assert len(page) == 2
    rest = client.get("/api/sos", params={"limit": 2, "offset": 2}).json()
    assert len(rest) == 1
