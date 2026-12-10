from __future__ import annotations

import asyncio
import base64
import json
import logging
import re
import secrets
import time
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
from typing import Any, Literal

from fastapi import Depends, FastAPI, File, Form, HTTPException, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.middleware.trustedhost import TrustedHostMiddleware
from livekit import api
from pydantic import BaseModel, Field

import auth
import billing
import db
import providers
from auth import AuthContext
from config import settings

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
log = logging.getLogger("aurel.backend")

EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")


@asynccontextmanager
async def lifespan(app: FastAPI):
    if settings.db_ready:
        try:
            db.init_schema()
            log.info("Supabase schema ready")
        except Exception:
            log.exception("Could not initialise Supabase schema")
    else:
        log.warning("SUPABASE_DB_URL missing; database endpoints will fail")
    try:
        yield
    finally:
        db.close_pool()


app = FastAPI(title="AUREL API", version="0.3.0", lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=settings.allowed_origins or ["*"],
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)
if settings.allowed_hosts and settings.allowed_hosts != ["*"]:
    # Caddy/nginx terminates TLS and forwards the public host name. Restricting
    # Host avoids accepted-host confusion when the API is exposed to the internet.
    app.add_middleware(TrustedHostMiddleware, allowed_hosts=settings.allowed_hosts)


class SignupBody(BaseModel):
    email: str
    password: str = Field(min_length=8, max_length=128)
    display_name: str | None = Field(default=None, max_length=80)


class LoginBody(BaseModel):
    email: str
    password: str = Field(min_length=1, max_length=128)


class RefreshBody(BaseModel):
    refresh_token: str = Field(min_length=10)


class VoiceTokenBody(BaseModel):
    language: str = "en-IN"
    display_name: str = "AUREL listener"


class VoiceEndBody(BaseModel):
    session_id: str


class ChatBody(BaseModel):
    prompt: str = Field(min_length=1, max_length=8000)
    history: list[dict[str, str]] = Field(default_factory=list)
    system: str | None = None


class TranslateBody(BaseModel):
    text: str = Field(min_length=1, max_length=6000)
    target_language: str = Field(min_length=2, max_length=40)
    source_language: str | None = Field(default=None, max_length=40)


class SummarizeBody(BaseModel):
    text: str = Field(min_length=10, max_length=30000)
    length: str = "standard"


class BriefingBody(BaseModel):
    reminders: list[dict[str, Any]] = Field(default_factory=list)
    notes: list[dict[str, Any]] = Field(default_factory=list)
    length_seconds: int = Field(default=120, ge=60, le=300)
    include_reminders: bool = True
    include_notes: bool = True
    include_weather: bool = False


class TtsBody(BaseModel):
    text: str = Field(min_length=1, max_length=4000)
    language: str | None = None


class BillingBody(BaseModel):
    product_id: str = Field(min_length=1, max_length=120)
    purchase_token: str = Field(min_length=1, max_length=4096)
    platform: str = "google_play"


class TranslationSessionBody(BaseModel):
    mode: Literal["solo", "duo"] = "solo"
    my_language: str = Field(min_length=2, max_length=16)
    peer_language: str = Field(min_length=2, max_length=16)
    display_name: str | None = Field(default=None, max_length=80)


class TranslationJoinBody(BaseModel):
    code: str = Field(min_length=6, max_length=12)
    my_language: str = Field(min_length=2, max_length=16)
    display_name: str | None = Field(default=None, max_length=80)


class TranslationTokenBody(BaseModel):
    display_name: str | None = Field(default=None, max_length=80)


def _quota_error(usage: dict[str, Any], kind: str) -> HTTPException:
    messages = {
        "text": "Your text AI allowance for this period is used up.",
        "voice": "Your voice allowance for this period is used up.",
        "transcription": "Your voice-note transcription allowance for this period is used up.",
    }
    return HTTPException(
        status_code=429,
        detail={
            "code": "quota_exceeded",
            "message": messages.get(kind, "Your allowance is used up."),
            "usage": usage,
        },
    )


def _ensure_text_quota(usage: dict[str, Any]) -> None:
    if usage["text_remaining"] <= 0:
        raise _quota_error(usage, "text")


def _provider_error(exc: Exception) -> HTTPException:
    if isinstance(exc, providers.ProviderError):
        return HTTPException(status_code=502, detail=str(exc))
    return HTTPException(status_code=502, detail=f"AI provider error: {str(exc)[:180]}")


def _clean_history(history: list[dict[str, str]]) -> list[dict[str, str]]:
    cleaned: list[dict[str, str]] = []
    for item in history[-12:]:
        role = str(item.get("role", "")).strip().lower()
        content = str(item.get("content", "")).strip()
        if role not in {"user", "assistant"} or not content:
            continue
        cleaned.append({"role": role, "content": content[:4000]})
    return cleaned


def _wav_duration_seconds(data: bytes) -> int:
    # 16 kHz mono 16-bit is what the Android recorder writes. Parse the WAV
    # header when possible, otherwise fall back to the fixed byte rate.
    try:
        if len(data) >= 44 and data[:4] == b"RIFF" and data[8:12] == b"WAVE":
            byte_rate = int.from_bytes(data[28:32], "little")
            data_bytes = len(data) - 44
            if byte_rate > 0:
                return max(1, round(data_bytes / byte_rate))
    except Exception:
        pass
    return max(1, round(len(data) / 32000))


# ---------------------------------------------------------------------------
# Live interpreter helpers
# ---------------------------------------------------------------------------

TRANSLATION_CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
_TRANSLATION_JOIN_ATTEMPTS: dict[str, list[float]] = {}
_TRANSLATION_JOIN_WINDOW = 600.0
_TRANSLATION_JOIN_LIMIT = 8
_LIVE_TTS_ATTEMPTS: dict[str, list[float]] = {}
_LIVE_TTS_WINDOW = 60.0
_LIVE_TTS_LIMIT = 90


def _translation_language(value: str, field: str) -> str:
    normalized = providers.normalize_language(value)
    if normalized not in providers.INTERPRETER_LANGUAGES:
        raise HTTPException(
            status_code=400,
            detail=f"{field} must be one of the supported Indian languages.",
        )
    return normalized


def _translation_code() -> str:
    return "".join(secrets.choice(TRANSLATION_CODE_ALPHABET) for _ in range(8))


def _translation_identity(session_id: str, user_id: str) -> str:
    user = re.sub(r"[^a-zA-Z0-9_]", "", user_id)[:14] or "guest"
    session = re.sub(r"[^a-zA-Z0-9_]", "", session_id)[-8:] or "room"
    return f"tx_{session}_{user}"


def _join_rate_limit(user_id: str) -> None:
    now = time.monotonic()
    attempts = [
        value
        for value in _TRANSLATION_JOIN_ATTEMPTS.get(user_id, [])
        if now - value < _TRANSLATION_JOIN_WINDOW
    ]
    if len(attempts) >= _TRANSLATION_JOIN_LIMIT:
        raise HTTPException(
            status_code=429,
            detail={
                "code": "join_rate_limited",
                "message": "Too many join attempts. Wait a few minutes and try again.",
            },
        )
    attempts.append(now)
    _TRANSLATION_JOIN_ATTEMPTS[user_id] = attempts


def _live_tts_rate_limit(user_id: str) -> None:
    now = time.monotonic()
    attempts = [
        value
        for value in _LIVE_TTS_ATTEMPTS.get(user_id, [])
        if now - value < _LIVE_TTS_WINDOW
    ]
    if len(attempts) >= _LIVE_TTS_LIMIT:
        raise HTTPException(
            status_code=429,
            detail={
                "code": "tts_rate_limited",
                "message": "Too many speech requests. Pause for a moment.",
            },
        )
    attempts.append(now)
    _LIVE_TTS_ATTEMPTS[user_id] = attempts


def _translation_metadata(
    session: dict[str, Any],
    *,
    user_id: str,
    my_language: str,
    peer_language: str | None,
    role: str,
    max_segments: int,
    display_name: str | None,
) -> dict[str, Any]:
    return {
        "aurel_translate": {
            "v": 1,
            "session_id": session["id"],
            "mode": session["mode"],
            "role": role,
            "my_language": my_language,
            "peer_language": peer_language,
            "target_language": peer_language,
            "user_id": user_id,
            "name": (display_name or "AUREL listener")[:80],
            "max_segments": max(0, int(max_segments)),
        }
    }


def _translation_token(
    session: dict[str, Any],
    *,
    user_id: str,
    my_language: str,
    peer_language: str | None,
    role: str,
    max_segments: int,
    display_name: str | None,
) -> dict[str, Any]:
    room = str(session["room_name"])
    identity = _translation_identity(str(session["id"]), user_id)
    metadata = _translation_metadata(
        session,
        user_id=user_id,
        my_language=my_language,
        peer_language=peer_language,
        role=role,
        max_segments=max_segments,
        display_name=display_name,
    )
    expires_at = session["expires_at"]
    if isinstance(expires_at, str):
        expires_at = datetime.fromisoformat(expires_at)
    if expires_at.tzinfo is None:
        expires_at = expires_at.replace(tzinfo=timezone.utc)
    remaining = int((expires_at - datetime.now(timezone.utc)).total_seconds())
    if remaining <= 30:
        raise HTTPException(status_code=410, detail="This interpreter session has expired.")
    ttl = min(30 * 60, max(60, remaining))
    token = (
        api.AccessToken(settings.livekit_api_key, settings.livekit_api_secret)
        .with_identity(identity)
        .with_name((display_name or "AUREL listener")[:80])
        .with_metadata(json.dumps(metadata, ensure_ascii=False))
        .with_grants(
            api.VideoGrants(
                room_join=True,
                room=room,
                can_publish=True,
                can_subscribe=False,
                can_publish_data=True,
                can_publish_sources=["microphone"],
            )
        )
        .with_ttl(timedelta(seconds=ttl))
        .to_jwt()
    )
    return {
        "url": settings.livekit_url,
        "token": token,
        "room": room,
        "identity": identity,
        "expires_in": ttl,
        "expires_at": expires_at.isoformat(),
        "session_id": session["id"],
        "code": session["code"],
        "mode": session["mode"],
        "status": session["status"],
        "role": role,
        "my_language": my_language,
        "peer_language": peer_language,
        "target_language": peer_language,
        "max_segments": max(0, int(max_segments)),
    }


def _translation_room_metadata(session: dict[str, Any]) -> str:
    return json.dumps(
        {
            "kind": "aurel_translation",
            "session_id": session["id"],
            "code": session["code"],
            "mode": session["mode"],
            "creator_language": session["creator_language"],
            "peer_language": session["peer_language"],
        },
        ensure_ascii=False,
    )


async def _create_translation_room(session: dict[str, Any]) -> None:
    max_participants = 3 if session["mode"] == "duo" else 2
    async with api.LiveKitAPI(
        settings.livekit_url,
        settings.livekit_api_key,
        settings.livekit_api_secret,
    ) as lk:
        await lk.room.create_room(
            api.CreateRoomRequest(
                name=session["room_name"],
                empty_timeout=300,
                departure_timeout=30,
                max_participants=max_participants,
                metadata=_translation_room_metadata(session),
                agents=[
                    api.RoomAgentDispatch(
                        agent_name=settings.livekit_translate_agent_name,
                        metadata=_translation_room_metadata(session),
                    )
                ],
            )
        )


async def _ensure_translation_room(session: dict[str, Any]) -> None:
    async with api.LiveKitAPI(
        settings.livekit_url,
        settings.livekit_api_key,
        settings.livekit_api_secret,
    ) as lk:
        rooms = await lk.room.list_rooms(
            api.ListRoomsRequest(names=[session["room_name"]])
        )
        if rooms.rooms:
            return
    await _create_translation_room(session)


async def _delete_translation_room(room_name: str | None) -> None:
    if not room_name:
        return
    try:
        async with api.LiveKitAPI(
            settings.livekit_url,
            settings.livekit_api_key,
            settings.livekit_api_secret,
        ) as lk:
            await lk.room.delete_room(api.DeleteRoomRequest(room=room_name))
    except Exception:
        log.info("interpreter room %s was already gone", room_name)


@app.get("/health")
async def health() -> dict[str, Any]:
    db_ok = False
    db_error = None
    if settings.db_ready:
        try:
            with db.connection() as conn:
                with conn.cursor() as cur:
                    cur.execute("select 1")
                    cur.fetchone()
            db_ok = True
        except Exception as exc:
            db_error = str(exc)[:200]
    return {
        "ok": db_ok and settings.livekit_ready and settings.sarvam_ready,
        "database": db_ok,
        "database_error": db_error,
        "livekit": settings.livekit_ready,
        "sarvam": settings.sarvam_ready,
        "auth": settings.auth_ready,
        "billing": settings.billing_ready,
        "models": {
            "chat": settings.sarvam_chat_model,
            "stt": settings.sarvam_stt_model,
            "tts": settings.sarvam_tts_model,
        },
        "limits": {
            "free": settings.limits_for("free"),
            "plus": settings.limits_for("plus"),
        },
    }


# ---------------------------------------------------------------------------
# Auth
# ---------------------------------------------------------------------------


@app.post("/v1/auth/signup")
async def signup(body: SignupBody) -> dict[str, Any]:
    email = body.email.strip().lower()
    if not EMAIL_RE.match(email):
        raise HTTPException(status_code=400, detail="Enter a valid email address.")
    try:
        return await auth.signup(email, body.password, body.display_name)
    except auth.AuthError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.message) from exc


@app.post("/v1/auth/login")
async def login(body: LoginBody) -> dict[str, Any]:
    email = body.email.strip().lower()
    if not EMAIL_RE.match(email):
        raise HTTPException(status_code=400, detail="Enter a valid email address.")
    try:
        return await auth.login(email, body.password)
    except auth.AuthError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.message) from exc


@app.post("/v1/auth/refresh")
async def refresh(body: RefreshBody) -> dict[str, Any]:
    try:
        return await auth.refresh(body.refresh_token)
    except auth.AuthError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.message) from exc


@app.get("/v1/auth/me")
async def me(user: AuthContext = Depends(auth.resolve_auth)) -> dict[str, Any]:
    usage = db.quota_status(user.user_id)
    return {
        "user_id": user.user_id,
        "mode": user.mode,
        "email": user.email,
        "usage": usage,
    }


@app.post("/v1/auth/logout")
async def logout(user: AuthContext = Depends(auth.resolve_auth)) -> dict[str, Any]:
    if user.access_token:
        await auth.logout(user.access_token)
    return {"ok": True}


# ---------------------------------------------------------------------------
# Voice
# ---------------------------------------------------------------------------


@app.post("/v1/voice/token")
async def voice_token(
    body: VoiceTokenBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    if not settings.livekit_ready:
        raise HTTPException(status_code=503, detail="LiveKit is not configured.")
    if not settings.sarvam_ready:
        raise HTTPException(status_code=503, detail="Sarvam is not configured.")
    if not settings.db_ready:
        raise HTTPException(status_code=503, detail="Database is not configured.")

    try:
        db.ensure_user(user.user_id, body.display_name, user.email, user.mode)
        db.close_stale_sessions(user.user_id)
        usage = db.quota_status(user.user_id)
    except Exception as exc:
        log.exception("database unavailable")
        raise HTTPException(status_code=503, detail="Database unavailable.") from exc

    if usage["active_voice_session_id"]:
        raise HTTPException(
            status_code=409,
            detail={
                "code": "session_active",
                "message": "A voice session is already active. End it before starting another.",
                "usage": usage,
            },
        )
    if not usage["can_start_voice"] or usage["voice_remaining_seconds"] <= 0:
        raise _quota_error(usage, "voice")

    language = providers.normalize_voice_language(body.language)
    if not providers.is_voice_language(body.language):
        log.warning(
            "voice token requested unsupported language %r; using %s",
            body.language,
            language,
        )
    conversation_metadata = json.dumps(
        {
            "language": language,
            "provider": "sarvam",
            "mode": "conversation",
            "protocol": 1,
        },
        separators=(",", ":"),
    )
    participant_attributes = {
        "aurel.language": language,
        "aurel.protocol": "1",
    }

    safe_user = re.sub(r"[^a-zA-Z0-9_]", "", user.user_id)[:16] or "guest"
    room_name = f"aurel_{safe_user}_{int(datetime.now().timestamp())}"
    identity = f"aurel_user_{safe_user}"
    dispatch = api.RoomAgentDispatch(
        agent_name=settings.livekit_agent_name,
        metadata=conversation_metadata,
        attributes=participant_attributes,
    )
    try:
        async with api.LiveKitAPI(
            settings.livekit_url,
            settings.livekit_api_key,
            settings.livekit_api_secret,
        ) as lk:
            await lk.room.create_room(
                api.CreateRoomRequest(
                    name=room_name,
                    empty_timeout=300,
                    departure_timeout=20,
                    metadata=conversation_metadata,
                    agents=[dispatch],
                )
            )
        session = db.start_session(user.user_id, room_name)
    except Exception as exc:
        log.exception("could not create LiveKit room")
        raise HTTPException(status_code=502, detail="Could not create the voice room.") from exc

    room_config = api.RoomConfiguration(agents=[dispatch])
    token = (
        api.AccessToken(settings.livekit_api_key, settings.livekit_api_secret)
        .with_identity(identity)
        .with_name("AUREL listener")
        .with_metadata(json.dumps({"language": language}, separators=(",", ":")))
        .with_attributes(participant_attributes)
        .with_grants(api.VideoGrants(room_join=True, room=room_name))
        .with_room_config(room_config)
        .with_ttl(timedelta(minutes=10))
        .to_jwt()
    )

    return {
        "url": settings.livekit_url,
        "token": token,
        "room": room_name,
        "identity": identity,
        "session_id": session["id"],
        "expires_in": 600,
        "model": settings.sarvam_chat_model,
        "language": language,
        "usage": usage,
    }


@app.post("/v1/voice/end")
async def voice_end(
    body: VoiceEndBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    try:
        row = db.end_session(user.user_id, body.session_id)
        usage = db.quota_status(user.user_id)
    except Exception as exc:
        log.exception("database unavailable")
        raise HTTPException(status_code=503, detail="Database unavailable.") from exc
    if row is None:
        raise HTTPException(status_code=404, detail="Session not found.")
    return {
        "session_id": row["id"],
        "status": row["status"],
        "duration_seconds": row["duration_seconds"],
        "usage": usage,
    }


@app.get("/v1/usage")
async def usage(user: AuthContext = Depends(auth.resolve_auth)) -> dict[str, Any]:
    try:
        return db.quota_status(user.user_id)
    except Exception as exc:
        log.exception("database unavailable")
        raise HTTPException(status_code=503, detail="Database unavailable.") from exc


# ---------------------------------------------------------------------------
# Live interpreter sessions
# ---------------------------------------------------------------------------


@app.post("/v1/translate/session")
async def create_translation_session(
    body: TranslationSessionBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    if not (settings.livekit_ready and settings.sarvam_ready and settings.db_ready):
        raise HTTPException(status_code=503, detail="The interpreter is not configured.")
    if body.mode == "duo" and user.mode != "supabase":
        raise HTTPException(
            status_code=401,
            detail="Sign in to use two-phone interpreter mode.",
        )
    my_language = _translation_language(body.my_language, "Your language")
    peer_language = _translation_language(body.peer_language, "The other language")
    if my_language == peer_language:
        raise HTTPException(
            status_code=400,
            detail="Choose two different languages for the two speakers.",
        )

    display_name = (body.display_name or "AUREL listener").strip()[:80]
    try:
        _, quota, previous_rooms = await asyncio.gather(
            asyncio.to_thread(db.expire_translation_sessions),
            asyncio.to_thread(db.text_quota_status, user.user_id),
            asyncio.to_thread(db.close_open_translation_sessions, user.user_id),
        )
    except Exception as exc:
        log.exception("interpreter database unavailable")
        raise HTTPException(status_code=503, detail="Database unavailable.") from exc
    _ensure_text_quota(quota)
    if previous_rooms:
        await asyncio.gather(
            *[_delete_translation_room(room) for room in previous_rooms]
        )

    session_id = f"ts_{secrets.token_hex(10)}"
    room_name = f"aurel_tr_{session_id[3:]}"
    expires_at = datetime.now(timezone.utc) + timedelta(minutes=120)
    code = _translation_code()
    provisional = {
        "id": session_id,
        "code": code,
        "mode": body.mode,
        "status": "active" if body.mode == "solo" else "waiting",
        "room_name": room_name,
        "creator_language": my_language,
        "peer_language": peer_language,
    }
    room_task = asyncio.create_task(_create_translation_room(provisional))
    row: dict[str, Any] | None = None
    try:
        for attempt in range(3):
            try:
                row = await asyncio.to_thread(
                    db.create_translation_session,
                    session_id=session_id,
                    code=code,
                    mode=body.mode,
                    room_name=room_name,
                    creator_user_id=user.user_id,
                    creator_language=my_language,
                    peer_language=peer_language,
                    expires_at=expires_at,
                )
                break
            except db.TranslationCodeConflict:
                code = _translation_code()
                if attempt == 2:
                    raise HTTPException(
                        status_code=503, detail="Could not allocate an interpreter code."
                    ) from None
        assert row is not None
        await room_task
    except HTTPException:
        await asyncio.gather(room_task, return_exceptions=True)
        await _delete_translation_room(room_name)
        raise
    except Exception as exc:
        log.exception("could not create interpreter session")
        await asyncio.gather(room_task, return_exceptions=True)
        await _delete_translation_room(room_name)
        if row is not None:
            db.end_translation_session(session_id, user.user_id)
        raise HTTPException(status_code=502, detail="Could not open the interpreter room.") from exc

    try:
        token = _translation_token(
            row,
            user_id=user.user_id,
            my_language=my_language,
            peer_language=peer_language,
            role="solo" if body.mode == "solo" else "creator",
            max_segments=quota["text_remaining"],
            display_name=display_name,
        )
    except Exception as exc:
        db.end_translation_session(session_id, user.user_id)
        await _delete_translation_room(room_name)
        log.exception("could not issue interpreter token")
        raise HTTPException(
            status_code=502, detail="Could not open the interpreter room."
        ) from exc
    return token


@app.post("/v1/translate/session/join")
async def join_translation_session(
    body: TranslationJoinBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    if not (settings.livekit_ready and settings.sarvam_ready and settings.db_ready):
        raise HTTPException(status_code=503, detail="The interpreter is not configured.")
    if user.mode != "supabase":
        raise HTTPException(status_code=401, detail="Sign in to join a two-phone session.")
    _join_rate_limit(user.user_id)
    my_language = _translation_language(body.my_language, "Your language")
    code = body.code.strip().upper()
    display_name = (body.display_name or "AUREL listener").strip()[:80]
    try:
        _, quota = await asyncio.gather(
            asyncio.to_thread(db.expire_translation_sessions),
            asyncio.to_thread(db.text_quota_status, user.user_id),
        )
    except Exception as exc:
        log.exception("interpreter database unavailable")
        raise HTTPException(status_code=503, detail="Database unavailable.") from exc
    _ensure_text_quota(quota)
    try:
        row = await asyncio.to_thread(
            db.join_translation_session,
            code=code,
            user_id=user.user_id,
            language=my_language,
        )
    except Exception as exc:
        log.exception("could not join interpreter session")
        raise HTTPException(status_code=503, detail="Could not join the session.") from exc
    if row is None:
        existing = await asyncio.to_thread(db.translation_session_by_code, code)
        if existing and existing["status"] == "waiting" and existing["creator_language"] == my_language:
            raise HTTPException(
                status_code=400,
                detail="Choose a language different from the other person's language.",
            )
        raise HTTPException(
            status_code=404,
            detail="That code is invalid, expired, or the session already has two people.",
        )
    try:
        room_task = asyncio.create_task(_ensure_translation_room(row))
        token = _translation_token(
            row,
            user_id=user.user_id,
            my_language=my_language,
            peer_language=row["creator_language"],
            role="joiner",
            max_segments=quota["text_remaining"],
            display_name=display_name,
        )
        await room_task
    except Exception as exc:
        db.end_translation_session(row["id"], user.user_id)
        await _delete_translation_room(row["room_name"])
        log.exception("could not issue interpreter join token")
        raise HTTPException(status_code=502, detail="Could not open the interpreter room.") from exc
    return token


@app.post("/v1/translate/session/{session_id}/token")
async def refresh_translation_token(
    session_id: str,
    body: TranslationTokenBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    if not (settings.livekit_ready and settings.sarvam_ready and settings.db_ready):
        raise HTTPException(status_code=503, detail="The interpreter is not configured.")
    try:
        row, quota = await asyncio.gather(
            asyncio.to_thread(db.translation_session_for_user, session_id, user.user_id),
            asyncio.to_thread(db.text_quota_status, user.user_id),
        )
    except Exception as exc:
        log.exception("interpreter database unavailable")
        raise HTTPException(status_code=503, detail="Database unavailable.") from exc
    if row is None:
        raise HTTPException(status_code=404, detail="Interpreter session not found.")
    if row["ended_at"] is not None or row["status"] in {"ended", "expired", "abandoned"}:
        raise HTTPException(status_code=410, detail="This interpreter session has ended.")
    if row["expires_at"] <= datetime.now(timezone.utc):
        db.end_translation_session(session_id, user.user_id)
        await _delete_translation_room(row["room_name"])
        raise HTTPException(status_code=410, detail="This interpreter session has expired.")
    is_creator = str(row["creator_user_id"]) == user.user_id
    if row["mode"] == "solo":
        role = "solo"
        my_language = row["creator_language"]
        peer_language = row["peer_language"]
    elif is_creator:
        role = "creator"
        my_language = row["creator_language"]
        peer_language = row["joiner_language"] or row["peer_language"]
    else:
        role = "joiner"
        my_language = row["joiner_language"] or row["creator_language"]
        peer_language = row["creator_language"]
    display_name = (body.display_name or "AUREL listener").strip()[:80]
    try:
        room_task = asyncio.create_task(_ensure_translation_room(row))
        token = _translation_token(
            row,
            user_id=user.user_id,
            my_language=my_language,
            peer_language=peer_language,
            role=role,
            max_segments=quota["text_remaining"],
            display_name=display_name,
        )
        await room_task
    except HTTPException:
        raise
    except Exception as exc:
        log.exception("could not refresh interpreter token")
        raise HTTPException(status_code=502, detail="Could not reopen the interpreter room.") from exc
    return token


@app.post("/v1/translate/session/{session_id}/end")
async def end_translation_session(
    session_id: str,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    try:
        ended = await asyncio.to_thread(
            db.end_translation_session, session_id, user.user_id
        )
    except Exception as exc:
        log.exception("interpreter database unavailable")
        raise HTTPException(status_code=503, detail="Database unavailable.") from exc
    if ended is None:
        raise HTTPException(status_code=404, detail="Interpreter session not found.")
    await _delete_translation_room(ended["room_name"])
    return {
        "session_id": session_id,
        "status": ended["status"],
        "ended_at": ended["ended_at"].isoformat() if ended.get("ended_at") else None,
    }


# ---------------------------------------------------------------------------
# Text AI and tools
# ---------------------------------------------------------------------------


@app.post("/v1/chat")
async def chat(body: ChatBody, user: AuthContext = Depends(auth.resolve_auth)) -> dict[str, Any]:
    if not settings.sarvam_ready:
        raise HTTPException(status_code=503, detail="Sarvam is not configured.")
    try:
        usage = db.quota_status(user.user_id)
        _ensure_text_quota(usage)
        system = body.system or (
            "You are AUREL, a warm, concise audio-first assistant. "
            "Reply in at most two short sentences and ask at most one follow-up question. "
            "Never claim to have performed an action you did not perform. "
            "Do not mention being an AI unless directly asked."
        )
        messages = [{"role": "system", "content": system}]
        messages.extend(_clean_history(body.history))
        messages.append({"role": "user", "content": body.prompt.strip()})
        text = await providers.chat(messages, max_tokens=240, temperature=0.7)
        db.record_text_usage(user.user_id, "chat", {"model": settings.sarvam_chat_model})
        usage = db.quota_status(user.user_id)
    except HTTPException:
        raise
    except providers.ProviderError as exc:
        raise _provider_error(exc) from exc
    except Exception as exc:
        log.exception("chat failed")
        raise _provider_error(exc) from exc
    return {"reply": text, "model": settings.sarvam_chat_model, "usage": usage}


@app.post("/v1/translate")
async def translate(
    body: TranslateBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    if not settings.sarvam_ready:
        raise HTTPException(status_code=503, detail="Sarvam is not configured.")
    try:
        usage = db.quota_status(user.user_id)
        _ensure_text_quota(usage)
        translation = await providers.translate(
            body.text.strip(), body.target_language, body.source_language
        )
        db.record_text_usage(
            user.user_id,
            "translate",
            {"target": body.target_language, "source": body.source_language},
        )
        usage = db.quota_status(user.user_id)
    except HTTPException:
        raise
    except providers.ProviderError as exc:
        raise _provider_error(exc) from exc
    except Exception as exc:
        log.exception("translation failed")
        raise _provider_error(exc) from exc
    return {
        "translation": translation,
        "target_language": body.target_language,
        "source_language": body.source_language,
        "usage": usage,
    }


@app.post("/v1/summarize")
async def summarize(
    body: SummarizeBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    if not settings.sarvam_ready:
        raise HTTPException(status_code=503, detail="Sarvam is not configured.")
    length = body.length if body.length in {"brief", "standard", "detailed"} else "standard"
    try:
        usage = db.quota_status(user.user_id)
        _ensure_text_quota(usage)
        result = await providers.summarize(body.text.strip(), length)
        db.record_text_usage(user.user_id, "summarize", {"length": length})
        usage = db.quota_status(user.user_id)
    except HTTPException:
        raise
    except providers.ProviderError as exc:
        raise _provider_error(exc) from exc
    except Exception as exc:
        log.exception("summary failed")
        raise _provider_error(exc) from exc
    return {
        "summary": result["summary"],
        "key_points": result["key_points"],
        "action_items": result["action_items"],
        "length": length,
        "usage": usage,
    }


@app.post("/v1/briefing")
async def briefing(
    body: BriefingBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    if not settings.sarvam_ready:
        raise HTTPException(status_code=503, detail="Sarvam is not configured.")
    try:
        usage = db.quota_status(user.user_id)
        _ensure_text_quota(usage)
        script = await providers.briefing(
            reminders=body.reminders,
            notes=body.notes,
            length_seconds=body.length_seconds,
            include_reminders=body.include_reminders,
            include_notes=body.include_notes,
            include_weather=body.include_weather,
        )
        db.record_text_usage(
            user.user_id,
            "briefing",
            {"length_seconds": body.length_seconds},
        )
        usage = db.quota_status(user.user_id)
    except HTTPException:
        raise
    except providers.ProviderError as exc:
        raise _provider_error(exc) from exc
    except Exception as exc:
        log.exception("briefing failed")
        raise _provider_error(exc) from exc
    return {"script": script, "usage": usage}


@app.post("/v1/tts")
async def tts(body: TtsBody, user: AuthContext = Depends(auth.resolve_auth)) -> dict[str, Any]:
    if not settings.sarvam_ready:
        raise HTTPException(status_code=503, detail="Sarvam is not configured.")
    try:
        usage = db.quota_status(user.user_id)
        _ensure_text_quota(usage)
        audio, mime = await providers.synthesize(body.text.strip(), body.language)
        db.record_text_usage(user.user_id, "tts", {"language": body.language})
        usage = db.quota_status(user.user_id)
    except HTTPException:
        raise
    except providers.ProviderError as exc:
        raise _provider_error(exc) from exc
    except Exception as exc:
        log.exception("tts failed")
        raise _provider_error(exc) from exc
    return {
        "audio_base64": base64.b64encode(audio).decode("ascii"),
        "mime_type": mime,
        "usage": usage,
    }


@app.post("/v1/vision/tts")
async def vision_tts(
    body: TtsBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    """Sarvam speech for AUREL Eyes blind mode.

    Eyes speaks many short answers. Metering them as text-chat requests would
    exhaust the text allowance after fifty answers, so they consume the voice
    allowance instead. Camera frames and scene text still never leave the
    phone; only the sentence being spoken is sent to Sarvam TTS.
    """
    if not settings.sarvam_ready:
        raise HTTPException(status_code=503, detail="Sarvam is not configured.")
    try:
        usage = db.quota_status(user.user_id)
        if usage["voice_remaining_seconds"] <= 0:
            raise _quota_error(usage, "voice")
        text = body.text.strip()
        audio, mime = await providers.synthesize(text, body.language)
        estimated_seconds = max(1, min(90, round(len(text) / 14)))
        db.record_vision_voice_usage(
            user.user_id,
            estimated_seconds,
            {"language": body.language or settings.sarvam_tts_language},
        )
        usage = db.quota_status(user.user_id)
    except HTTPException:
        raise
    except providers.ProviderError as exc:
        raise _provider_error(exc) from exc
    except Exception as exc:
        log.exception("vision tts failed")
        raise _provider_error(exc) from exc
    return {
        "audio_base64": base64.b64encode(audio).decode("ascii"),
        "mime_type": mime,
        "usage": usage,
    }


@app.post("/v1/translate/tts")
async def interpreter_tts(
    body: TtsBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    """Speech for an already-metered interpreter segment.

    The translation segment is metered once when it is produced. Charging a
    second synchronous database round trip before every spoken reply would add
    seconds to the interpreter's most latency-sensitive step, so this endpoint
    deliberately does not write another usage row.
    """
    if not settings.sarvam_ready:
        raise HTTPException(status_code=503, detail="Sarvam is not configured.")
    _live_tts_rate_limit(user.user_id)
    try:
        audio, mime = await providers.synthesize(body.text.strip(), body.language)
    except providers.ProviderError as exc:
        raise _provider_error(exc) from exc
    except Exception as exc:
        log.exception("interpreter tts failed")
        raise _provider_error(exc) from exc
    return {
        "audio_base64": base64.b64encode(audio).decode("ascii"),
        "mime_type": mime,
    }


@app.post("/v1/transcribe")
async def transcribe(
    file: UploadFile = File(...),
    language: str = Form("en-IN"),
    duration_seconds: int = Form(0),
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    if not settings.sarvam_ready:
        raise HTTPException(status_code=503, detail="Sarvam is not configured.")
    try:
        audio = await file.read()
    except Exception as exc:
        raise HTTPException(status_code=400, detail="Could not read the uploaded audio.") from exc
    if not audio:
        raise HTTPException(status_code=400, detail="The uploaded audio was empty.")
    if len(audio) > 25 * 1024 * 1024:
        raise HTTPException(status_code=413, detail="The audio file is too large (25 MB max).")
    duration = duration_seconds if duration_seconds > 0 else _wav_duration_seconds(audio)
    try:
        usage = db.quota_status(user.user_id)
        if duration > usage["transcription_remaining_seconds"]:
            raise _quota_error(usage, "transcription")
        transcript = await providers.transcribe(
            audio, file.filename or "note.wav", language or "en-IN"
        )
        db.record_transcription_usage(
            user.user_id,
            duration,
            {"filename": file.filename, "language": language},
        )
        usage = db.quota_status(user.user_id)
    except HTTPException:
        raise
    except providers.ProviderError as exc:
        raise _provider_error(exc) from exc
    except Exception as exc:
        log.exception("transcription failed")
        raise _provider_error(exc) from exc
    return {
        "transcript": transcript,
        "language": language,
        "duration_seconds": duration,
        "usage": usage,
    }


# ---------------------------------------------------------------------------
# Billing and config
# ---------------------------------------------------------------------------


@app.post("/v1/billing/verify")
async def verify_billing(
    body: BillingBody,
    user: AuthContext = Depends(auth.resolve_auth),
) -> dict[str, Any]:
    if user.mode != "supabase":
        raise HTTPException(status_code=401, detail="Sign in to manage AI Plus.")
    try:
        verified = await billing.verify_google_play(body.product_id, body.purchase_token)
    except billing.BillingError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.message) from exc
    try:
        db.set_plan(
            user.user_id,
            "plus",
            verified["expires_at"],
            {
                "platform": body.platform,
                "product_id": verified["product_id"],
                "purchase_token": verified["purchase_token"],
                "raw": verified["raw"],
            },
        )
        usage = db.quota_status(user.user_id)
    except Exception as exc:
        log.exception("billing database update failed")
        raise HTTPException(status_code=503, detail="Could not activate the plan.") from exc
    return {
        "ok": True,
        "plan": "plus",
        "product_id": body.product_id,
        "expires_at": verified["expires_at"].isoformat(),
        "usage": usage,
    }


@app.get("/v1/billing/products")
async def billing_products() -> dict[str, Any]:
    return {
        "ready": settings.billing_ready,
        "package": settings.google_play_package_name,
        "products": settings.google_play_products,
    }


@app.get("/v1/config")
async def public_config() -> dict[str, Any]:
    """Non-secret configuration for the app debug screen."""
    return {
        "api_version": "0.3.0",
        "livekit_ready": settings.livekit_ready,
        "sarvam_ready": settings.sarvam_ready,
        "auth_ready": settings.auth_ready,
        "billing_ready": settings.billing_ready,
        "chat_model": settings.sarvam_chat_model,
        "stt_model": settings.sarvam_stt_model,
        "tts_model": settings.sarvam_tts_model,
        "products": settings.google_play_products,
        "limits": {
            "free": settings.limits_for("free"),
            "plus": settings.limits_for("plus"),
        },
    }
