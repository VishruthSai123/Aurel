from __future__ import annotations

import time
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Any
from uuid import uuid4

import psycopg
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb
from psycopg_pool import ConnectionPool

from config import settings

SCHEMA_PATH = Path(__file__).with_name("schema.sql")

TEXT_EVENT_TYPES = ("chat", "translate", "summarize", "briefing", "tts")

_pool: ConnectionPool | None = None

# Supabase's pooler can spend several seconds per round trip. Quotas change
# only when this backend records usage, so a short per-process cache removes
# the database from the realtime TTS path without weakening enforcement.
_QUOTA_CACHE: dict[str, tuple[float, dict[str, Any]]] = {}
_QUOTA_CACHE_SECONDS = 45.0
# Cache the full user row, never just the id. Returning a partial record here
# makes quota_status() raise KeyError("plan") and the API reports that as
# "Database unavailable" even though Postgres is healthy.
_ENSURE_CACHE: dict[str, tuple[float, dict[str, Any]]] = {}
_ENSURE_CACHE_SECONDS = 300.0


def _get_pool() -> ConnectionPool:
    global _pool
    if _pool is None:
        if not settings.supabase_db_url:
            raise RuntimeError("SUPABASE_DB_URL is not configured")
        _pool = ConnectionPool(
            settings.supabase_db_url,
            min_size=1,
            max_size=4,
            timeout=10,
            max_idle=300,
            max_lifetime=1800,
            kwargs={"connect_timeout": 15},
            open=True,
        )
    return _pool


def close_pool() -> None:
    global _pool
    if _pool is not None:
        _pool.close()
        _pool = None
    _QUOTA_CACHE.clear()
    _ENSURE_CACHE.clear()


@contextmanager
def connection():
    pool = _get_pool()
    with pool.connection() as conn:
        yield conn


def init_schema() -> None:
    sql = SCHEMA_PATH.read_text(encoding="utf-8")
    with connection() as conn:
        with conn.cursor() as cur:
            cur.execute(sql)
        conn.commit()


def _period() -> tuple[datetime, datetime]:
    now = datetime.now(timezone.utc)
    start = datetime(now.year, now.month, 1, tzinfo=timezone.utc)
    if start.month == 12:
        end = datetime(start.year + 1, 1, 1, tzinfo=timezone.utc)
    else:
        end = datetime(start.year, start.month + 1, 1, tzinfo=timezone.utc)
    return start, end


def ensure_user(
    user_id: str,
    display_name: str = "AUREL listener",
    email: str | None = None,
    auth_provider: str = "device",
    *,
    force: bool = False,
) -> dict[str, Any]:
    now = time.monotonic()
    cached = _ENSURE_CACHE.get(user_id)
    if not force and cached is not None and now - cached[0] < _ENSURE_CACHE_SECONDS:
        return dict(cached[1])
    with connection() as conn:
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute(
                """
                insert into aurel_users (id, display_name, email, auth_provider)
                values (%s, %s, %s, %s)
                on conflict (id) do update set
                  last_seen_at = now(),
                  display_name = case
                    when excluded.display_name <> 'AUREL listener'
                    then excluded.display_name
                    else aurel_users.display_name
                  end,
                  email = coalesce(excluded.email, aurel_users.email),
                  auth_provider = excluded.auth_provider
                returning *
                """,
                (user_id, display_name, email, auth_provider),
            )
            user = cur.fetchone()
            if user is None:
                # A write should always return its row. If it does not, read it
                # back before falling back to a synthetic record so callers
                # never receive a dict without the quota columns.
                cur.execute("select * from aurel_users where id = %s", (user_id,))
                user = cur.fetchone()
        conn.commit()
    if user is None:
        return {
            "id": user_id,
            "display_name": display_name,
            "email": email,
            "auth_provider": auth_provider,
            "plan": "free",
            "plan_expires_at": None,
        }
    _ENSURE_CACHE[user_id] = (time.monotonic(), user)
    return dict(user)


def close_stale_sessions(user_id: str) -> None:
    _QUOTA_CACHE.pop(user_id, None)
    with connection() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                update aurel_voice_sessions
                set status = 'abandoned',
                    ended_at = now(),
                    duration_seconds = greatest(0, extract(epoch from (now() - started_at))::int)
                where user_id = %s
                  and ended_at is null
                  and started_at < now() - interval '30 minutes'
                """,
                (user_id,),
            )
        conn.commit()


def active_session(user_id: str) -> dict[str, Any] | None:
    with connection() as conn:
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute(
                """
                select * from aurel_voice_sessions
                where user_id = %s and ended_at is null
                order by started_at desc limit 1
                """,
                (user_id,),
            )
            row = cur.fetchone()
    return row


def start_session(user_id: str, room_name: str) -> dict[str, Any]:
    _QUOTA_CACHE.pop(user_id, None)
    session_id = f"vs_{uuid4().hex}"
    with connection() as conn:
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute(
                """
                insert into aurel_voice_sessions (id, user_id, room_name, status)
                values (%s, %s, %s, 'active')
                returning *
                """,
                (session_id, user_id, room_name),
            )
            row = cur.fetchone()
        conn.commit()
    return row


def end_session(user_id: str, session_id: str) -> dict[str, Any] | None:
    _QUOTA_CACHE.pop(user_id, None)
    with connection() as conn:
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute(
                """
                update aurel_voice_sessions
                set status = 'ended',
                    ended_at = now(),
                    duration_seconds = greatest(
                      0,
                      extract(epoch from (now() - started_at))::int
                    )
                where id = %s and user_id = %s
                returning *
                """,
                (session_id, user_id),
            )
            row = cur.fetchone()
        if row is None:
            conn.rollback()
            return None
        with conn.cursor() as cur:
            cur.execute(
                """
                insert into aurel_usage_events
                  (user_id, event_type, quantity, unit, metadata)
                values (%s, 'voice_session', %s, 'seconds', %s)
                """,
                (
                    user_id,
                    row["duration_seconds"],
                    Jsonb({"session_id": session_id}),
                ),
            )
        conn.commit()
    return row


def record_text_usage(
    user_id: str,
    event_type: str,
    metadata: dict[str, Any] | None = None,
) -> None:
    if event_type not in TEXT_EVENT_TYPES:
        raise ValueError(f"Unknown text event type: {event_type}")
    with connection() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                insert into aurel_usage_events
                  (user_id, event_type, quantity, unit, metadata)
                values (%s, %s, 1, 'request', %s)
                """,
                (user_id, event_type, Jsonb(metadata or {})),
            )
        conn.commit()
    cached = _QUOTA_CACHE.get(user_id)
    if cached is not None:
        usage = dict(cached[1])
        usage["text_messages_used"] = int(usage.get("text_messages_used", 0)) + 1
        usage["text_remaining"] = max(0, int(usage.get("text_remaining", 0)) - 1)
        _QUOTA_CACHE[user_id] = (cached[0], usage)


def record_vision_voice_usage(
    user_id: str,
    seconds: int,
    metadata: dict[str, Any] | None = None,
) -> None:
    """Meter short Sarvam spoken answers from AUREL Eyes.

    Blind-mode answers are not a LiveKit session, so they cannot use
    ``aurel_voice_sessions``. They still consume the same voice allowance and
    are recorded as a separate event type so they never exhaust the text-chat
    quota.
    """
    elapsed = max(1, min(120, seconds))
    with connection() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                insert into aurel_usage_events
                  (user_id, event_type, quantity, unit, metadata)
                values (%s, 'vision_tts', %s, 'seconds', %s)
                """,
                (user_id, elapsed, Jsonb(metadata or {})),
            )
        conn.commit()
    cached = _QUOTA_CACHE.get(user_id)
    if cached is not None:
        usage = dict(cached[1])
        usage["voice_seconds_used"] = int(usage.get("voice_seconds_used", 0)) + elapsed
        usage["voice_remaining_seconds"] = max(
            0, int(usage.get("voice_remaining_seconds", 0)) - elapsed
        )
        usage["can_start_voice"] = (
            usage.get("active_voice_session_id") is None
            and usage["voice_remaining_seconds"] > 0
        )
        _QUOTA_CACHE[user_id] = (cached[0], usage)


def record_transcription_usage(
    user_id: str,
    seconds: int,
    metadata: dict[str, Any] | None = None,
) -> None:
    with connection() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                insert into aurel_usage_events
                  (user_id, event_type, quantity, unit, metadata)
                values (%s, 'transcription', %s, 'seconds', %s)
                """,
                (user_id, max(0, seconds), Jsonb(metadata or {})),
            )
        conn.commit()
    cached = _QUOTA_CACHE.get(user_id)
    if cached is not None:
        usage = dict(cached[1])
        used = int(usage.get("transcription_seconds_used", 0)) + max(0, seconds)
        usage["transcription_seconds_used"] = used
        usage["transcription_remaining_seconds"] = max(
            0, int(usage.get("transcription_limit_seconds", 0)) - used
        )
        _QUOTA_CACHE[user_id] = (cached[0], usage)


def _effective_plan(plan: str, expires_at: datetime | None) -> str:
    if plan == "plus":
        if expires_at is not None and expires_at <= datetime.now(timezone.utc):
            return "free"
        return "plus"
    return "free"


def quota_status(user_id: str) -> dict[str, Any]:
    cached = _QUOTA_CACHE.get(user_id)
    if cached is not None and time.monotonic() - cached[0] < _QUOTA_CACHE_SECONDS:
        return dict(cached[1])
    start, end = _period()
    with connection() as conn:
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute("select * from aurel_users where id = %s", (user_id,))
            user = cur.fetchone()
            if user is None:
                # Bypass the ensure cache here: the row must really exist before
                # start_session() inserts a foreign key that references it.
                user = ensure_user(user_id, force=True)
                cur.execute("select * from aurel_users where id = %s", (user_id,))
                refreshed = cur.fetchone()
                if refreshed is not None:
                    user = refreshed
            cur.execute(
                """
                select
                  (
                    coalesce((
                      select sum(duration_seconds) from aurel_voice_sessions
                      where user_id = %s and ended_at is not null and started_at >= %s
                    ), 0)
                    + coalesce((
                      select sum(quantity) from aurel_usage_events
                      where user_id = %s and event_type = 'vision_tts'
                        and created_at >= %s
                    ), 0)
                  )::int as voice_seconds_used,
                  coalesce((
                    select sum(quantity) from aurel_usage_events
                    where user_id = %s
                      and event_type in ('chat', 'translate', 'summarize', 'briefing', 'tts')
                      and created_at >= %s
                  ), 0)::int as text_messages_used,
                  coalesce((
                    select sum(quantity) from aurel_usage_events
                    where user_id = %s and event_type = 'transcription'
                      and created_at >= %s
                  ), 0)::int as transcription_seconds_used
                """,
                (user_id, start, user_id, start, user_id, start, user_id, start),
            )
            used = cur.fetchone()
            cur.execute(
                """
                select id, started_at from aurel_voice_sessions
                where user_id = %s and ended_at is null
                order by started_at desc limit 1
                """,
                (user_id,),
            )
            active = cur.fetchone()

    plan_expires_at = user.get("plan_expires_at")
    plan = _effective_plan(user.get("plan") or "free", plan_expires_at)
    limits = settings.limits_for(plan)
    voice_used = used["voice_seconds_used"] or 0
    text_used = used["text_messages_used"] or 0
    transcription_used = used["transcription_seconds_used"] or 0
    result = {
        "user_id": user_id,
        "display_name": user.get("display_name") or "AUREL listener",
        "email": user.get("email"),
        "auth_provider": user.get("auth_provider") or "device",
        "plan": plan,
        "plan_expires_at": plan_expires_at.isoformat() if plan_expires_at else None,
        "period_start": start.isoformat(),
        "period_end": end.isoformat(),
        "voice_seconds_used": voice_used,
        "voice_limit_seconds": limits["voice_seconds"],
        "voice_remaining_seconds": max(0, limits["voice_seconds"] - voice_used),
        "text_messages_used": text_used,
        "text_limit": limits["text_messages"],
        "text_remaining": max(0, limits["text_messages"] - text_used),
        "transcription_seconds_used": transcription_used,
        "transcription_limit_seconds": limits["transcription_seconds"],
        "transcription_remaining_seconds": max(
            0, limits["transcription_seconds"] - transcription_used
        ),
        "active_voice_session_id": active["id"] if active else None,
        "can_start_voice": active is None and voice_used < limits["voice_seconds"],
    }
    _QUOTA_CACHE[user_id] = (time.monotonic(), result)
    return dict(result)


def usage_summary(user_id: str) -> dict[str, Any]:
    """Backward-compatible alias used by older scripts."""
    return quota_status(user_id)


def text_quota_status(user_id: str) -> dict[str, Any]:
    """Single-query text allowance check for latency-sensitive endpoints."""
    start, _end = _period()
    with connection() as conn:
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute(
                """
                select
                  u.plan,
                  u.plan_expires_at,
                  coalesce(sum(e.quantity), 0)::int as text_messages_used
                from aurel_users u
                left join aurel_usage_events e
                  on e.user_id = u.id
                 and e.event_type in ('chat', 'translate', 'summarize', 'briefing', 'tts')
                 and e.created_at >= %s
                where u.id = %s
                group by u.plan, u.plan_expires_at
                """,
                (start, user_id),
            )
            row = cur.fetchone()
    if row is None:
        raise RuntimeError("User record is missing")
    plan = _effective_plan(row["plan"] or "free", row["plan_expires_at"])
    limit = settings.limits_for(plan)["text_messages"]
    used = int(row["text_messages_used"] or 0)
    return {
        "plan": plan,
        "text_messages_used": used,
        "text_limit": limit,
        "text_remaining": max(0, limit - used),
    }


# ---------------------------------------------------------------------------
# Live interpreter sessions
# ---------------------------------------------------------------------------


class TranslationCodeConflict(Exception):
    pass


def expire_translation_sessions() -> None:
    """Mark timed-out interpreter sessions closed.

    Rooms are deleted by the caller when it knows their names. This lazy sweep
    keeps stale join codes from ever becoming usable again even after a process
    restart or a client crash.
    """
    with connection() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                update aurel_translation_sessions
                set status = 'expired', ended_at = now(), updated_at = now()
                where ended_at is null and expires_at <= now()
                """
            )
        conn.commit()


def close_open_translation_sessions(user_id: str) -> list[str]:
    """Close any previous interpreter rooms for a user and return their rooms."""
    with connection() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                update aurel_translation_sessions
                set status = 'abandoned', ended_at = now(), updated_at = now()
                where ended_at is null
                  and (creator_user_id = %s or joiner_user_id = %s)
                returning room_name
                """,
                (user_id, user_id),
            )
            rooms = [row[0] for row in cur.fetchall()]
        conn.commit()
    return rooms


def create_translation_session(
    *,
    session_id: str,
    code: str,
    mode: str,
    room_name: str,
    creator_user_id: str,
    creator_language: str,
    peer_language: str,
    expires_at: datetime,
) -> dict[str, Any]:
    try:
        with connection() as conn:
            with conn.cursor(row_factory=dict_row) as cur:
                cur.execute(
                    """
                    insert into aurel_translation_sessions
                      (id, code, mode, status, room_name, creator_user_id,
                       creator_language, peer_language, expires_at)
                    values (%s, %s, %s, %s, %s, %s, %s, %s, %s)
                    returning *
                    """,
                    (
                        session_id,
                        code,
                        mode,
                        "active" if mode == "solo" else "waiting",
                        room_name,
                        creator_user_id,
                        creator_language,
                        peer_language,
                        expires_at,
                    ),
                )
                row = cur.fetchone()
            conn.commit()
    except psycopg.errors.UniqueViolation as exc:
        raise TranslationCodeConflict("That interpreter code is already in use.") from exc
    return row


def translation_session_by_code(code: str) -> dict[str, Any] | None:
    with connection() as conn:
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute(
                "select * from aurel_translation_sessions where code = %s",
                (code.strip().upper(),),
            )
            row = cur.fetchone()
    return row


def translation_session_for_user(session_id: str, user_id: str) -> dict[str, Any] | None:
    with connection() as conn:
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute(
                """
                select * from aurel_translation_sessions
                where id = %s
                  and (creator_user_id = %s or joiner_user_id = %s)
                """,
                (session_id, user_id, user_id),
            )
            row = cur.fetchone()
    return row


def join_translation_session(
    *,
    code: str,
    user_id: str,
    language: str,
) -> dict[str, Any] | None:
    """Atomically join a waiting session.

    The update is the lock: two devices racing with the same code cannot both
    become the joiner. A missing row is intentionally indistinguishable from an
    expired or already-used code to the client.
    """
    with connection() as conn:
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute(
                """
                update aurel_translation_sessions
                set joiner_user_id = %s,
                    joiner_language = %s,
                    status = 'active',
                    join_attempts = join_attempts + 1,
                    updated_at = now()
                where code = %s
                  and status = 'waiting'
                  and joiner_user_id is null
                  and expires_at > now()
                  and creator_user_id <> %s
                  and creator_language <> %s
                returning *
                """,
                (user_id, language, code.strip().upper(), user_id, language),
            )
            row = cur.fetchone()
        if row is None:
            with conn.cursor() as cur:
                cur.execute(
                    """
                    update aurel_translation_sessions
                    set join_attempts = join_attempts + 1, updated_at = now()
                    where code = %s
                    """,
                    (code.strip().upper(),),
                )
        conn.commit()
    return row


def end_translation_session(session_id: str, user_id: str) -> dict[str, Any] | None:
    with connection() as conn:
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute(
                """
                update aurel_translation_sessions
                set status = 'ended', ended_at = now(), updated_at = now()
                where id = %s
                  and ended_at is null
                  and (creator_user_id = %s or joiner_user_id = %s)
                returning *
                """,
                (session_id, user_id, user_id),
            )
            row = cur.fetchone()
        conn.commit()
    return row


def set_plan(
    user_id: str,
    plan: str,
    expires_at: datetime | None,
    purchase: dict[str, Any] | None = None,
) -> None:
    _QUOTA_CACHE.pop(user_id, None)
    with connection() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                update aurel_users
                set plan = %s, plan_expires_at = %s
                where id = %s
                """,
                (plan, expires_at, user_id),
            )
            if purchase:
                cur.execute(
                    """
                    insert into aurel_purchases
                      (id, user_id, platform, product_id, purchase_token, status, expires_at, raw)
                    values (%s, %s, %s, %s, %s, 'active', %s, %s)
                    on conflict (purchase_token) do update set
                      status = 'active',
                      expires_at = excluded.expires_at,
                      raw = excluded.raw,
                      updated_at = now()
                    """,
                    (
                        f"buy_{uuid4().hex}",
                        user_id,
                        purchase.get("platform", "google_play"),
                        purchase.get("product_id", ""),
                        purchase.get("purchase_token", ""),
                        expires_at,
                        Jsonb(purchase.get("raw", {})),
                    ),
                )
        conn.commit()
