from typing import Optional

from sqlalchemy import asc, desc
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.models import SosRequest
from app.schemas import SosRequestCreate
from app.enums import EmergencyLevel, SosStatus
from app.priority import compute_priority


class InvalidStatusTransition(Exception):
    """Raised when a status update would move an SOS backwards."""


_STATUS_ORDER = {
    SosStatus.PENDING: 0,
    SosStatus.RECEIVED: 1,
    SosStatus.ASSIGNED: 2,
    SosStatus.RESCUED: 3,
}


def _get_by_client_message_id(db: Session, client_message_id: str) -> Optional[SosRequest]:
    return (
        db.query(SosRequest)
        .filter(SosRequest.client_message_id == client_message_id)
        .first()
    )


def create_sos_request(db: Session, payload: SosRequestCreate) -> SosRequest:
    # Idempotency: a retry or a second gateway relaying the same SOS carries
    # the same client_message_id and must return the existing record.
    if payload.client_message_id:
        existing = _get_by_client_message_id(db, payload.client_message_id)
        if existing is not None:
            return existing

    priority_score, priority_level = compute_priority(
        injury_type=payload.injury_type,
        emergency_level=payload.emergency_level,
        victim_count=payload.victim_count,
        battery_percentage=payload.battery_percentage,
    )

    db_obj = SosRequest(
        victim_name=payload.victim_name,
        injury_type=payload.injury_type,
        victim_count=payload.victim_count,
        emergency_level=payload.emergency_level,
        latitude=payload.latitude,
        longitude=payload.longitude,
        battery_percentage=payload.battery_percentage,
        device_id=payload.device_id,
        client_message_id=payload.client_message_id,
        priority_score=priority_score,
        priority_level=priority_level,
        status=SosStatus.PENDING,
    )
    db.add(db_obj)
    try:
        db.commit()
    except IntegrityError:
        # Concurrent submission of the same client_message_id won the race;
        # the unique constraint held, so return the winner's record.
        db.rollback()
        if payload.client_message_id:
            existing = _get_by_client_message_id(db, payload.client_message_id)
            if existing is not None:
                return existing
        raise
    except Exception:
        db.rollback()
        raise
    db.refresh(db_obj)
    return db_obj


def get_sos_request(db: Session, uuid: str) -> Optional[SosRequest]:
    return db.query(SosRequest).filter(SosRequest.uuid == uuid.lower()).first()


def list_sos_requests(
    db: Session,
    status: Optional[SosStatus] = None,
    emergency_level: Optional[EmergencyLevel] = None,
    sort: str = "newest",
    limit: int = 500,
    offset: int = 0,
) -> list[SosRequest]:
    query = db.query(SosRequest)

    if status is not None:
        query = query.filter(SosRequest.status == status)
    if emergency_level is not None:
        query = query.filter(SosRequest.emergency_level == emergency_level)

    # Secondary sort on uuid keeps ordering deterministic for equal timestamps.
    if sort == "newest":
        query = query.order_by(desc(SosRequest.created_at), desc(SosRequest.uuid))
    else:
        query = query.order_by(asc(SosRequest.created_at), asc(SosRequest.uuid))

    return query.offset(offset).limit(limit).all()


def update_sos_status(
    db: Session, uuid: str, new_status: SosStatus
) -> Optional[SosRequest]:
    db_obj = get_sos_request(db, uuid)
    if db_obj is None:
        return None
    # Forward-only lifecycle; same-status updates are idempotent no-ops.
    if _STATUS_ORDER[new_status] < _STATUS_ORDER[db_obj.status]:
        raise InvalidStatusTransition(
            f"Cannot move SOS from {db_obj.status.value} back to {new_status.value}."
        )
    db_obj.status = new_status
    try:
        db.commit()
    except Exception:
        db.rollback()
        raise
    db.refresh(db_obj)
    return db_obj


def delete_sos_request(db: Session, uuid: str) -> bool:
    db_obj = get_sos_request(db, uuid)
    if db_obj is None:
        return False
    db.delete(db_obj)
    try:
        db.commit()
    except Exception:
        db.rollback()
        raise
    return True
