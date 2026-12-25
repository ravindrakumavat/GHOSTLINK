from datetime import datetime, timezone
from typing import Optional

from pydantic import BaseModel, ConfigDict, Field, field_serializer, field_validator

from app.enums import InjuryType, EmergencyLevel, PriorityLevel, SosStatus


class SosRequestCreate(BaseModel):
    # Reject unknown fields so mobile/backend contract drift fails loudly
    # instead of silently discarding SOS data.
    model_config = ConfigDict(extra="forbid")

    victim_name: str = Field(..., min_length=1, max_length=255, examples=["Ravi Kumar"])
    injury_type: InjuryType
    victim_count: int = Field(..., ge=1, le=10000, examples=[1])
    emergency_level: EmergencyLevel
    latitude: float = Field(..., ge=-90, le=90, examples=[18.6298])
    longitude: float = Field(..., ge=-180, le=180, examples=[73.7997])
    battery_percentage: int = Field(..., ge=0, le=100, examples=[76])
    device_id: str = Field(..., min_length=1, max_length=255, examples=["device-a1b2c3"])
    # Client-generated idempotency key (the mobile outbox localId). Retries
    # and multi-gateway relays of the same SOS carry the same value, so the
    # backend can return the existing record instead of duplicating it.
    client_message_id: Optional[str] = Field(
        default=None, min_length=1, max_length=255, examples=["outbox_1730000000000_device-a1b2c3"]
    )

    @field_validator("victim_name", "device_id", "client_message_id", mode="before")
    @classmethod
    def _strip_and_reject_blank(cls, value):
        if isinstance(value, str):
            value = value.strip()
            if not value:
                raise ValueError("must not be blank")
        return value


class SosRequest(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    uuid: str
    victim_name: str
    injury_type: InjuryType
    victim_count: int
    emergency_level: EmergencyLevel
    latitude: float
    longitude: float
    battery_percentage: int
    device_id: str
    client_message_id: Optional[str] = None
    priority_score: float
    priority_level: PriorityLevel
    status: SosStatus
    created_at: datetime
    updated_at: datetime

    @field_serializer("created_at", "updated_at")
    def _serialize_utc(self, value: datetime) -> str:
        # SQLite returns naive datetimes; stored values are UTC, so emit an
        # explicit offset instead of letting clients parse them as local time.
        if value.tzinfo is None:
            value = value.replace(tzinfo=timezone.utc)
        return value.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


class SosStatusUpdate(BaseModel):
    model_config = ConfigDict(extra="forbid")

    status: SosStatus


class ErrorResponse(BaseModel):
    error: str
    message: str
