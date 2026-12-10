from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import time
from collections import deque
from dataclasses import dataclass, field
from difflib import SequenceMatcher
from pathlib import Path
from typing import Any

from dotenv import load_dotenv
from livekit import rtc
from livekit.agents import AutoSubscribe, JobContext, WorkerOptions, cli, stt
from livekit.plugins import sarvam

ROOT = Path(__file__).resolve().parents[1]
load_dotenv(ROOT / ".secrets" / "aurel.env")
load_dotenv(ROOT / ".env", override=False)

import db  # noqa: E402
import providers  # noqa: E402
from config import settings  # noqa: E402
from log_privacy import install_privacy_log_filter  # noqa: E402

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
# Provider debug logs can contain raw transcript text. Keep production logs at
# INFO and redact provider payload extras so conversation content never lands in
# a log file.
install_privacy_log_filter()
log = logging.getLogger("aurel.translate")

DATA_TOPIC = "aurel.translate"
CONTROL_TOPIC = "aurel.translate.control"
PROTOCOL_VERSION = 1
MAX_TRANSCRIPT_CHARS = 2400
MAX_QUEUE = 16
# Sarvam can emit the same final transcript twice, or split one sentence into
# two finals. The translator must not speak either twice.
DUPLICATE_FINAL_WINDOW = 4.0
PLAYBACK_GUARD_SECONDS = 45.0
STALE_JOB_SECONDS = 20.0

SCRIPT_LANGUAGES: tuple[tuple[str, tuple[str, str], set[str]], ...] = (
    ("Devanagari", ("\u0900", "\u097f"), {"hi-IN", "mr-IN"}),
    ("Bengali", ("\u0980", "\u09ff"), {"bn-IN"}),
    ("Gurmukhi", ("\u0a00", "\u0a7f"), {"pa-IN"}),
    ("Gujarati", ("\u0a80", "\u0aff"), {"gu-IN"}),
    ("Odia", ("\u0b00", "\u0b7f"), {"od-IN"}),
    ("Tamil", ("\u0b80", "\u0bff"), {"ta-IN"}),
    ("Telugu", ("\u0c00", "\u0c7f"), {"te-IN"}),
    ("Kannada", ("\u0c80", "\u0cff"), {"kn-IN"}),
    ("Malayalam", ("\u0d00", "\u0d7f"), {"ml-IN"}),
    ("Latin", ("A", "z"), {"en-IN"}),
)


def _clean_transcript(value: str | None) -> str:
    text = re.sub(r"\s+", " ", (value or "").replace("\x00", " ")).strip()
    text = text[:MAX_TRANSCRIPT_CHARS]
    if not re.search(r"[A-Za-z0-9\u0900-\u0dff]", text):
        return ""
    return text


def _normalise_language(value: str | None) -> str:
    return providers.normalize_language(value)


def _match_key(value: str) -> str:
    """Normalise text for duplicate detection without changing the displayed text."""
    return re.sub(r"[^\w\u0900-\u0dff]+", " ", (value or "").lower()).strip()


def _is_repeated_transcript(previous: str, current: str) -> bool:
    """Return True when a final is the same utterance Sarvam just emitted.

    Exact repeats are always rejected inside the window. Prefix/suffix and
    high-ratio matches catch the common ``interim -> final`` duplication where
    one of the two results contains the other with punctuation differences.
    """
    a = _match_key(previous)
    b = _match_key(current)
    if not a or not b:
        return False
    if a == b:
        return True
    if len(a) >= 10 and len(b) >= 10 and (a in b or b in a):
        shorter, longer = sorted((len(a), len(b)))
        if longer and shorter / longer >= 0.85:
            return True
    return SequenceMatcher(None, a, b).ratio() >= 0.92


def solo_play_for(direction: str, ambiguous: bool) -> str:
    """Solo mode only plays incoming peer speech.

    The AUREL user's own turn is display-only. Keeping the rule in one pure
    function makes the protocol explicit and prevents a future routing change
    from accidentally sending the user's reply to TTS.
    """
    if ambiguous or direction != "inbound":
        return "none"
    return "receive"


def _language_from_script(
    text: str, candidates: set[str]
) -> str | None:
    if not text:
        return None
    for _name, (start, end), languages in SCRIPT_LANGUAGES:
        if any(start <= char <= end for char in text):
            matches = languages & candidates
            if len(matches) == 1:
                return next(iter(matches))
            if languages == {"en-IN"} and "en-IN" in candidates:
                return "en-IN"
    return None


def _language_confidence(alternative: stt.SpeechData) -> float | None:
    raw = None
    metadata = getattr(alternative, "metadata", None)
    if isinstance(metadata, dict):
        raw = metadata.get("language_confidence")
        if raw is None:
            raw = metadata.get("confidence")
    if isinstance(raw, bool):
        return None
    if isinstance(raw, (int, float)):
        return max(0.0, min(1.0, float(raw)))
    if isinstance(raw, str):
        try:
            return max(0.0, min(1.0, float(raw)))
        except ValueError:
            return None
    return None


@dataclass
class ParticipantRuntime:
    identity: str
    name: str
    my_language: str
    peer_language: str | None
    user_id: str
    role: str
    max_segments: int
    segments_used: int = 0
    segment_counter: int = 0
    current_segment: str | None = None
    partial_text: str = ""
    detected_language: str | None = None
    confidence: float | None = None
    track_sid: str | None = None
    task: asyncio.Task[Any] | None = None
    ready_sent: bool = False
    last_final_text: str = ""
    last_final_at: float = 0.0
    last_final_index: int = 0
    playback_token: str = ""
    playback_until: float = 0.0
    cancelled_at: float = 0.0

    @property
    def playback_active(self) -> bool:
        return time.monotonic() < self.playback_until

    def begin_segment(self) -> str:
        self.segment_counter += 1
        self.current_segment = (
            f"seg_{self.identity[-8:]}_{int(time.time() * 1000)}_{self.segment_counter}"
        )
        self.partial_text = ""
        self.detected_language = None
        self.confidence = None
        return self.current_segment


@dataclass
class TranslationJob:
    identity: str
    segment_id: str
    segment_index: int
    original: str
    source_language: str
    confidence: float | None
    created_at: float = field(default_factory=time.monotonic)


class InterpreterSession:
    """Routes one microphone track per person into Sarvam streaming STT.

    The agent deliberately never subscribes to or plays room audio. Each client
    publishes its microphone and receives text/data; translated speech is
    generated by the client so it stays on that person's own audio route.
    """

    def __init__(self, ctx: JobContext) -> None:
        self.ctx = ctx
        self.room = ctx.room
        self.session_id = ""
        self.mode = "solo"
        self.creator_language = ""
        self.peer_language = ""
        self.participants: dict[str, ParticipantRuntime] = {}
        self.context: deque[dict[str, Any]] = deque(maxlen=12)
        self.last_solo_direction: str | None = None
        self._seq = 0
        self._closed = asyncio.Event()
        self._closing = False
        self._translation_queue: asyncio.Queue[TranslationJob] = asyncio.Queue(
            maxsize=MAX_QUEUE
        )
        self._worker: asyncio.Task[Any] | None = None
        self._usage_tasks: set[asyncio.Task[Any]] = set()
        self._playback_deadlines: dict[str, float] = {}
        self._playback_tokens: dict[str, str] = {}
        self._parse_room_metadata()

    # ------------------------------------------------------------------
    # Lifecycle
    # ------------------------------------------------------------------

    def _parse_room_metadata(self) -> None:
        # Dispatch metadata is part of the job and is the most reliable place
        # for the session config. Room metadata is a fallback; participant
        # metadata is the last fallback and is applied in _register().
        raw = getattr(getattr(self.ctx, "job", None), "metadata", None)
        if not raw:
            raw = self.room.metadata
        try:
            metadata = json.loads(raw or "{}")
        except Exception:
            metadata = {}
        if not isinstance(metadata, dict):
            metadata = {}
        self.session_id = str(metadata.get("session_id") or "")
        self.mode = str(metadata.get("mode") or "solo")
        self.creator_language = _normalise_language(
            str(metadata.get("creator_language") or "")
        )
        self.peer_language = _normalise_language(
            str(metadata.get("peer_language") or "")
        )
        if metadata.get("kind") != "aurel_translation":
            log.warning("interpreter dispatch had no room metadata; using participant metadata")

    async def start(self) -> None:
        self._worker = asyncio.create_task(self._translation_worker())
        self.room.on("participant_connected")(
            lambda participant: asyncio.create_task(
                self._on_participant_connected(participant)
            )
        )
        self.room.on("participant_disconnected")(
            lambda participant: asyncio.create_task(
                self._on_participant_disconnected(participant)
            )
        )
        self.room.on("track_published")(self._on_track_published)
        self.room.on("track_subscribed")(self._on_track_subscribed)
        self.room.on("track_unsubscribed")(self._on_track_unsubscribed)
        self.room.on("data_received")(self._on_data_received)
        self.room.on("disconnected")(self._on_room_disconnected)
        for participant in list(self.room.remote_participants.values()):
            self._register(participant)
            for publication in participant.track_publications.values():
                if publication.kind == rtc.TrackKind.KIND_AUDIO:
                    try:
                        publication.set_subscribed(True)
                    except Exception:
                        log.exception("could not subscribe to %s", participant.identity)
        if self.participants:
            await self._send_ready()
        log.info(
            "interpreter agent ready room=%s mode=%s people=%d",
            self.room.name,
            self.mode,
            len(self.participants),
        )

    async def run_until_closed(self) -> None:
        try:
            await self._closed.wait()
        finally:
            await self.close()

    async def close(self) -> None:
        if self._closing:
            return
        self._closing = True
        self._closed.set()
        for runtime in list(self.participants.values()):
            await self._stop_runtime(runtime)
        self.participants.clear()
        if self._worker is not None:
            self._worker.cancel()
            try:
                await self._worker
            except (asyncio.CancelledError, Exception):
                pass
            self._worker = None
        for task in list(self._usage_tasks):
            task.cancel()
        self._usage_tasks.clear()

    def _on_room_disconnected(self, *_args: Any) -> None:
        log.info("interpreter room disconnected")
        self._closed.set()

    # ------------------------------------------------------------------
    # Participant and track lifecycle
    # ------------------------------------------------------------------

    def _metadata(self, participant: rtc.RemoteParticipant) -> dict[str, Any]:
        try:
            outer = json.loads(participant.metadata or "{}")
            inner = outer.get("aurel_translate") if isinstance(outer, dict) else None
            return inner if isinstance(inner, dict) else {}
        except Exception:
            return {}

    def _register(self, participant: rtc.RemoteParticipant) -> ParticipantRuntime:
        meta = self._metadata(participant)
        # The dispatch metadata path is primary, but participant metadata is a
        # complete fallback if a provider omits room/job metadata. That keeps a
        # missing metadata field from silently dropping every ready packet.
        if not self.session_id:
            self.session_id = str(meta.get("session_id") or "")
        meta_mode = str(meta.get("mode") or "")
        if meta_mode in {"solo", "duo"}:
            self.mode = meta_mode
        name = str(meta.get("name") or participant.name or "AUREL listener")[:80]
        my_language = _normalise_language(str(meta.get("my_language") or ""))
        peer_language = _normalise_language(str(meta.get("peer_language") or "")) or None
        if not self.creator_language and my_language and (
            self.mode == "solo" or str(meta.get("role") or "") == "creator"
        ):
            self.creator_language = my_language
        if not self.peer_language and peer_language and self.mode == "solo":
            self.peer_language = peer_language
        if not my_language and self.mode == "solo":
            my_language = self.creator_language
        if not peer_language and self.mode == "solo":
            peer_language = self.peer_language or None
        if not my_language:
            log.warning("participant %s has no interpreter language", participant.identity)
        max_segments = meta.get("max_segments")
        try:
            max_segments_int = max(0, int(max_segments))
        except (TypeError, ValueError):
            max_segments_int = 0
        existing = self.participants.get(participant.identity)
        if existing is not None:
            existing.name = name or existing.name
            existing.my_language = my_language or existing.my_language
            existing.peer_language = peer_language or existing.peer_language
            existing.user_id = str(meta.get("user_id") or existing.user_id)
            existing.role = str(meta.get("role") or existing.role)
            existing.max_segments = max_segments_int or existing.max_segments
            return existing
        runtime = ParticipantRuntime(
            identity=participant.identity,
            name=name or "AUREL listener",
            my_language=my_language,
            peer_language=peer_language,
            user_id=str(meta.get("user_id") or ""),
            role=str(meta.get("role") or "participant"),
            max_segments=max_segments_int,
        )
        self.participants[participant.identity] = runtime
        log.info(
            "participant ready identity=%s language=%s role=%s",
            runtime.identity,
            runtime.my_language,
            runtime.role,
        )
        return runtime

    async def _on_participant_connected(self, participant: rtc.RemoteParticipant) -> None:
        self._register(participant)
        await self._send_ready()
        for publication in participant.track_publications.values():
            if publication.kind == rtc.TrackKind.KIND_AUDIO:
                try:
                    publication.set_subscribed(True)
                except Exception:
                    log.exception("could not subscribe to new participant audio")
        # A participant can publish before the connected callback is delivered.
        for publication in participant.track_publications.values():
            if (
                publication.kind == rtc.TrackKind.KIND_AUDIO
                and publication.subscribed
                and publication.track is not None
            ):
                self._start_track(participant, publication.track, publication.sid)

    async def _on_participant_disconnected(
        self, participant: rtc.RemoteParticipant
    ) -> None:
        runtime = self.participants.pop(participant.identity, None)
        self._playback_deadlines.pop(participant.identity, None)
        self._playback_tokens.pop(participant.identity, None)
        if runtime is not None:
            await self._stop_runtime(runtime)
        await self._send_ready()
        await self._send(
            {
                "type": "peer_left",
                "participant_count": len(self.participants),
                "message": "The other person left the conversation.",
            },
            destinations=[p.identity for p in self.participants.values()],
            reliable=True,
        )

    def _on_track_published(
        self,
        publication: rtc.RemoteTrackPublication,
        participant: rtc.RemoteParticipant,
    ) -> None:
        if publication.kind != rtc.TrackKind.KIND_AUDIO:
            return
        self._register(participant)
        try:
            publication.set_subscribed(True)
        except Exception:
            log.exception("could not subscribe to published audio")

    def _on_track_subscribed(
        self,
        track: rtc.Track,
        publication: rtc.RemoteTrackPublication,
        participant: rtc.RemoteParticipant,
    ) -> None:
        if track.kind != rtc.TrackKind.KIND_AUDIO:
            return
        self._start_track(participant, track, publication.sid)

    def _on_track_unsubscribed(
        self,
        track: rtc.Track,
        publication: rtc.RemoteTrackPublication,
        participant: rtc.RemoteParticipant,
    ) -> None:
        runtime = self.participants.get(participant.identity)
        if runtime is None:
            return
        if runtime.track_sid in {publication.sid, None}:
            asyncio.create_task(self._stop_runtime(runtime))

    def _start_track(
        self,
        participant: rtc.RemoteParticipant,
        track: rtc.Track,
        track_sid: str,
    ) -> None:
        runtime = self._register(participant)
        if runtime.task is not None and not runtime.task.done():
            if runtime.track_sid == track_sid:
                return
            runtime.task.cancel()
        runtime.track_sid = track_sid
        runtime.task = asyncio.create_task(
            self._supervise_track(runtime, track, track_sid)
        )

    async def _stop_runtime(self, runtime: ParticipantRuntime) -> None:
        if runtime.task is not None:
            task = runtime.task
            runtime.task = None
            task.cancel()
            try:
                await task
            except (asyncio.CancelledError, Exception):
                pass
        runtime.track_sid = None
        runtime.current_segment = None
        runtime.partial_text = ""

    # ------------------------------------------------------------------
    # Audio -> Sarvam realtime STT
    # ------------------------------------------------------------------

    async def _supervise_track(
        self, runtime: ParticipantRuntime, track: rtc.Track, track_sid: str
    ) -> None:
        attempt = 0
        while not self._closing and runtime.track_sid == track_sid:
            try:
                await self._run_stt_once(runtime, track)
                if self._closing or runtime.track_sid != track_sid:
                    return
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                attempt += 1
                log.warning(
                    "STT stream failed identity=%s attempt=%d: %s",
                    runtime.identity,
                    attempt,
                    str(exc)[:240],
                )
                if attempt >= 3:
                    await self._send_error(
                        runtime.identity,
                        "Speech recognition is unavailable. Reconnect to continue.",
                        code="stt_unavailable",
                        retryable=True,
                    )
                    return
                await self._send_error(
                    runtime.identity,
                    "Speech recognition paused for a moment. Reconnecting…",
                    code="stt_retry",
                    retryable=True,
                )
                await asyncio.sleep(min(4.0, 0.8 * (2**attempt)))
                continue
            else:
                # A clean stream exit while the track is still live means the
                # provider ended the socket. Reopen it without losing the room.
                if not self._closing and runtime.track_sid == track_sid:
                    attempt += 1
                    if attempt >= 3:
                        await self._send_error(
                            runtime.identity,
                            "Speech recognition stopped. Reconnect to continue.",
                            code="stt_unavailable",
                            retryable=True,
                        )
                        return
                    await asyncio.sleep(0.6 * attempt)

    async def _run_stt_once(
        self, runtime: ParticipantRuntime, track: rtc.Track
    ) -> None:
        # In two-phone mode the speaker's language is declared by their own
        # token, so a fixed recognizer is both faster and more accurate. The
        # shared one-phone microphone needs auto-LID, which Sarvam keeps
        # "sticky"; config.update re-arms it at every utterance boundary.
        stt_language = (
            runtime.my_language
            if self.mode == "duo"
            and runtime.my_language in providers.INTERPRETER_LANGUAGES
            else "auto"
        )
        stt_client = sarvam.STTRealtime(
            language=stt_language,
            model=settings.sarvam_stt_model,
            stream_type=settings.translation_stt_stream_type,
            mode="transcribe",
            endpointing="vad",
            sample_rate=16000,
            return_timestamps=True,
            api_key=settings.sarvam_api_key,
            vad_sot_threshold=settings.translation_stt_vad_threshold,
            vad_min_silence_ms=settings.translation_stt_silence_ms,
        )
        stream = stt_client.stream()
        audio_stream = rtc.AudioStream(
            track,
            sample_rate=16000,
            num_channels=1,
            frame_size_ms=20,
        )
        pump_task = asyncio.create_task(
            self._pump_audio(runtime, stream, audio_stream)
        )
        events_task = asyncio.create_task(
            self._consume_events(runtime, stream, stt_language)
        )
        try:
            done, pending = await asyncio.wait(
                {pump_task, events_task}, return_when=asyncio.FIRST_EXCEPTION
            )
            for task in done:
                exc = task.exception()
                if exc is not None:
                    raise exc
            if events_task in pending and pump_task in done:
                # The microphone ended; give Sarvam a moment to flush its final
                # transcript before closing the session.
                try:
                    await asyncio.wait_for(events_task, timeout=3.0)
                except asyncio.TimeoutError:
                    pass
        finally:
            for task in (pump_task, events_task):
                if not task.done():
                    task.cancel()
            await asyncio.gather(pump_task, events_task, return_exceptions=True)
            try:
                stream.end_input()
            except Exception:
                pass
            try:
                await stream.aclose()
            except Exception:
                pass
            try:
                await stt_client.aclose()
            except Exception:
                pass
            try:
                await audio_stream.aclose()
            except Exception:
                pass

    async def _pump_audio(
        self,
        runtime: ParticipantRuntime,
        stream: stt.SpeechStream,
        audio_stream: rtc.AudioStream,
    ) -> None:
        async for event in audio_stream:
            if self._closing:
                break
            # The client plays translated speech through this participant's
            # phone speaker. Keep our own TTS out of STT, but push digital
            # silence instead of starving the provider socket: a long playback
            # must not look like a dead audio track and force a reconnect.
            if runtime.playback_active or self._room_playback_active():
                stream.push_frame(
                    rtc.AudioFrame.create(
                        16000,
                        1,
                        event.frame.samples_per_channel,
                    )
                )
                continue
            stream.push_frame(event.frame)
        try:
            stream.end_input()
        except Exception:
            pass

    async def _consume_events(
        self,
        runtime: ParticipantRuntime,
        stream: stt.SpeechStream,
        stt_language: str,
    ) -> None:
        async for event in stream:
            if self._closing:
                break
            if runtime.playback_active or self._room_playback_active():
                # Ignore every recognizer event while this phone is speaking.
                # The client also mutes its track; this is the server-side
                # guard for the few frames that race the mute.
                continue
            if event.type == stt.SpeechEventType.START_OF_SPEECH:
                runtime.begin_segment()
                await self._send(
                    {
                        "type": "activity",
                        "state": "speaking",
                        "speaker_identity": runtime.identity,
                        "speaker_name": runtime.name,
                    },
                    destinations=[p.identity for p in self.participants.values()],
                    reliable=False,
                )
                continue
            if not event.alternatives:
                continue
            alternative = event.alternatives[0]
            text = _clean_transcript(alternative.text)
            if not text:
                continue
            language = _normalise_language(alternative.language)
            confidence = _language_confidence(alternative)
            if event.type == stt.SpeechEventType.INTERIM_TRANSCRIPT:
                if text == runtime.partial_text:
                    continue
                runtime.partial_text = text
                runtime.detected_language = language or runtime.detected_language
                runtime.confidence = confidence
                await self._send(
                    {
                        "type": "partial",
                        "segment_id": runtime.current_segment,
                        "segment_index": runtime.segment_counter,
                        "speaker_identity": runtime.identity,
                        "speaker_name": runtime.name,
                        "original": text,
                        "source_language": language or None,
                        "confidence": confidence,
                    },
                    destinations=[runtime.identity],
                    reliable=False,
                )
            elif event.type == stt.SpeechEventType.FINAL_TRANSCRIPT:
                now = time.monotonic()
                if (
                    runtime.last_final_text
                    and now - runtime.last_final_at <= DUPLICATE_FINAL_WINDOW
                    and _is_repeated_transcript(runtime.last_final_text, text)
                ):
                    log.info(
                        "duplicate final dropped identity=%s chars=%d",
                        runtime.identity,
                        len(text),
                    )
                    runtime.partial_text = ""
                    runtime.current_segment = None
                    continue
                if runtime.current_segment is None:
                    runtime.begin_segment()
                segment_id = runtime.current_segment
                segment_index = runtime.segment_counter
                runtime.detected_language = language or runtime.detected_language
                runtime.confidence = confidence
                runtime.partial_text = ""
                runtime.current_segment = None
                runtime.last_final_text = text
                runtime.last_final_at = now
                runtime.last_final_index = segment_index
                source_language = language or runtime.my_language
                try:
                    self._translation_queue.put_nowait(
                        TranslationJob(
                            identity=runtime.identity,
                            segment_id=segment_id or "",
                            segment_index=segment_index,
                            original=text,
                            source_language=source_language,
                            confidence=confidence,
                        )
                    )
                except asyncio.QueueFull:
                    await self._send_error(
                        runtime.identity,
                        "The interpreter is behind. Finish this thought and try again.",
                        code="translation_queue_full",
                        retryable=True,
                    )
                if stt_language == "auto":
                    await self._rearm_auto_language(stream)

    async def _rearm_auto_language(self, stream: stt.SpeechStream) -> None:
        """Reset Sarvam's sticky auto-LID for the next utterance.

        The pinned plugin does not expose a "same value" config update, so this
        uses the provider's documented in-band boundary-gated control message.
        If the plugin internals change, the stream keeps working with sticky
        language detection instead of failing the conversation.
        """
        ws = getattr(stream, "_ws", None)
        sender = getattr(stream, "_safe_send_str", None)
        if ws is None or sender is None or getattr(ws, "closed", True):
            return
        try:
            await sender(
                ws,
                {"event": "config.update", "language_code": "auto", "mode": "transcribe"},
            )
        except Exception:
            log.debug("could not re-arm Sarvam auto language detection")

    # ------------------------------------------------------------------
    # Translation queue and routing
    # ------------------------------------------------------------------

    async def _translation_worker(self) -> None:
        while True:
            job = await self._translation_queue.get()
            try:
                await self._translate_job(job)
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                log.warning(
                    "translation failed identity=%s segment=%s: %s",
                    job.identity,
                    job.segment_id,
                    str(exc)[:240],
                )
                await self._send_error(
                    job.identity,
                    "I couldn't translate that turn. Please repeat it.",
                    code="translation_failed",
                    retryable=True,
                )
            finally:
                self._translation_queue.task_done()

    def _peer(self, identity: str) -> ParticipantRuntime | None:
        for participant in self.participants.values():
            if participant.identity != identity:
                return participant
        return None

    def _room_playback_active(self) -> bool:
        """True while any phone in the room is playing translated speech.

        Both microphones pause for the clip. This blocks self-echo on the
        speaking phone and cross-phone echo when the two devices are close
        enough for one speaker to reach the other microphone.
        """
        now = time.monotonic()
        for identity, deadline in list(self._playback_deadlines.items()):
            if deadline <= now:
                self._playback_deadlines.pop(identity, None)
                self._playback_tokens.pop(identity, None)
        return bool(self._playback_deadlines)

    def _route_solo(
        self,
        runtime: ParticipantRuntime,
        text: str,
        detected: str,
        confidence: float | None,
    ) -> tuple[str, str, bool, str]:
        my = _normalise_language(runtime.my_language or self.creator_language)
        peer = _normalise_language(runtime.peer_language or self.peer_language)
        if not my or not peer:
            raise ValueError("The one-phone language pair is not configured.")
        detected = _normalise_language(detected)
        candidates = {my, peer}
        ambiguous = confidence is not None and confidence < 0.55
        if detected in candidates:
            direction = "outbound" if detected == my else "inbound"
            target = peer if direction == "outbound" else my
            return direction, target, ambiguous, detected
        scripted = _language_from_script(text, candidates)
        if scripted is not None:
            direction = "outbound" if scripted == my else "inbound"
            target = peer if direction == "outbound" else my
            return direction, target, True, scripted
        # The language was genuinely ambiguous. Alternate turns rather than
        # repeatedly translating the other person's speech back to themselves.
        direction = "inbound" if self.last_solo_direction == "outbound" else "outbound"
        target = peer if direction == "outbound" else my
        source = my if direction == "outbound" else peer
        return direction, target, True, source

    async def _translate_job(self, job: TranslationJob) -> None:
        runtime = self.participants.get(job.identity)
        if runtime is None:
            return
        if (
            job.created_at < runtime.cancelled_at
            or time.monotonic() - job.created_at > STALE_JOB_SECONDS
        ):
            log.info(
                "cancelled translation dropped identity=%s segment=%s",
                job.identity,
                job.segment_id,
            )
            return
        if runtime.max_segments > 0 and runtime.segments_used >= runtime.max_segments:
            await self._send_error(
                runtime.identity,
                "This month's translation allowance is used up. Visit Plans to continue.",
                code="quota_exceeded",
                retryable=False,
            )
            return
        if not runtime.my_language:
            await self._send_error(
                runtime.identity,
                "Your language was not included in this session. Rejoin to choose it.",
                code="language_missing",
                retryable=False,
            )
            return
        source = _normalise_language(job.source_language) or runtime.my_language
        if source not in providers.INTERPRETER_LANGUAGES:
            source = runtime.my_language

        if self.mode == "solo":
            direction, target, ambiguous, source = self._route_solo(
                runtime, job.original, source, job.confidence
            )
            if direction == "inbound":
                label = "Other person"
                play = solo_play_for(direction, ambiguous)
                role = "peer"
            else:
                label = runtime.name
                play = solo_play_for(direction, ambiguous)
                role = "self"
            destinations = [runtime.identity]
        else:
            peer = self._peer(runtime.identity)
            if peer is None or not peer.my_language:
                await self._send_error(
                    runtime.identity,
                    "Waiting for the other person to join before translating.",
                    code="peer_missing",
                    retryable=True,
                )
                return
            target = _normalise_language(peer.my_language)
            direction = "outbound"
            ambiguous = False
            label = runtime.name
            play = "none"
            role = "self"
            destinations = [runtime.identity]

        translation = job.original
        if _normalise_language(target) != _normalise_language(source):
            translation = await providers.translate_interpreter(
                job.original,
                target,
                source,
                context=list(self.context),
                speaker_name=label,
            )
        if job.created_at < runtime.cancelled_at:
            log.info(
                "translation finished after an interrupt identity=%s segment=%s",
                job.identity,
                job.segment_id,
            )
            return
        translation = _clean_transcript(translation) or translation.strip()
        if not translation:
            raise providers.ProviderError("Empty translation")

        base = {
            "type": "segment",
            "segment_id": job.segment_id,
            "segment_index": job.segment_index,
            "speaker_identity": runtime.identity,
            "speaker_name": label,
            "source_language": source,
            "target_language": target,
            "original": job.original,
            "translation": translation,
            "direction": direction,
            "ambiguous": ambiguous,
            "confidence": job.confidence,
            "latency_ms": int((time.monotonic() - job.created_at) * 1000),
        }
        if self.mode == "solo":
            await self._send(
                {**base, "role": role, "play": play},
                destinations=destinations,
                reliable=True,
            )
            self.last_solo_direction = direction
        else:
            peer = self._peer(runtime.identity)
            await self._send(
                {**base, "role": "self", "play": "none"},
                destinations=[runtime.identity],
                reliable=True,
            )
            if peer is not None:
                await self._send(
                    {
                        **base,
                        "role": "peer",
                        "play": "receive",
                        "direction": "inbound",
                        "speaker_name": runtime.name,
                        "target_language": peer.my_language,
                    },
                    destinations=[peer.identity],
                    reliable=True,
                )
        runtime.segments_used += 1
        self.context.append(
            {
                "speaker": label,
                "source_language": source,
                "original": job.original,
                "translation": translation,
                "target_language": target,
            }
        )
        if runtime.user_id:
            task = asyncio.create_task(
                self._record_usage(runtime, job, target)
            )
            self._usage_tasks.add(task)
            task.add_done_callback(self._usage_tasks.discard)

    async def _record_usage(
        self, runtime: ParticipantRuntime, job: TranslationJob, target: str
    ) -> None:
        if not settings.db_ready:
            return
        try:
            await asyncio.to_thread(
                db.record_text_usage,
                runtime.user_id,
                "translate",
                {
                    "session_id": self.session_id,
                    "mode": self.mode,
                    "source": job.source_language,
                    "target": target,
                    "segment_id": job.segment_id,
                    "live": True,
                },
            )
        except Exception:
            log.warning("could not record interpreter usage for %s", runtime.user_id)

    # ------------------------------------------------------------------
    # Data channel
    # ------------------------------------------------------------------

    def _next_seq(self) -> int:
        self._seq += 1
        return self._seq

    async def _send(
        self,
        payload: dict[str, Any],
        *,
        destinations: list[str],
        reliable: bool = True,
    ) -> None:
        if self._closing or not destinations:
            return
        packet = {
            "v": PROTOCOL_VERSION,
            "seq": self._next_seq(),
            "ts": int(time.time() * 1000),
            "session_id": self.session_id,
            **payload,
        }
        try:
            await self.room.local_participant.publish_data(
                json.dumps(packet, ensure_ascii=False).encode("utf-8"),
                reliable=reliable,
                destination_identities=destinations,
                topic=DATA_TOPIC,
            )
        except Exception:
            log.warning("could not publish interpreter packet type=%s", packet.get("type"))

    async def _send_ready(self) -> None:
        people = list(self.participants.values())
        for runtime in people:
            peer = self._peer(runtime.identity)
            if self.mode == "solo":
                peer_language = runtime.peer_language or self.peer_language or None
            else:
                peer_language = (
                    peer.my_language if peer is not None and peer.my_language else None
                )
            await self._send(
                {
                    "type": "ready",
                    "mode": self.mode,
                    "agent": True,
                    "my_language": runtime.my_language or None,
                    "peer_language": peer_language,
                    "target_language": peer_language,
                    "participant_count": len(people),
                    "max_segments": runtime.max_segments,
                },
                destinations=[runtime.identity],
                reliable=True,
            )
            runtime.ready_sent = True

    async def _send_error(
        self,
        identity: str,
        message: str,
        *,
        code: str,
        retryable: bool,
    ) -> None:
        await self._send(
            {
                "type": "error",
                "code": code,
                "message": message,
                "retryable": retryable,
            },
            destinations=[identity],
            reliable=True,
        )

    def _on_data_received(self, packet: rtc.DataPacket) -> None:
        if packet.topic != CONTROL_TOPIC:
            return
        try:
            payload = json.loads(packet.data.decode("utf-8"))
        except Exception:
            return
        if not isinstance(payload, dict):
            return
        sender = packet.participant.identity if packet.participant else ""
        kind = str(payload.get("type") or "")
        if kind == "ping" and sender:
            asyncio.create_task(self._send_ready())
        elif kind in {"playback_started", "playback_start"} and sender:
            runtime = self.participants.get(sender)
            if runtime is not None:
                token = str(payload.get("token") or "")
                runtime.playback_token = token
                runtime.playback_until = time.monotonic() + PLAYBACK_GUARD_SECONDS
                runtime.current_segment = None
                runtime.partial_text = ""
                self._playback_tokens[sender] = token
                self._playback_deadlines[sender] = (
                    time.monotonic() + PLAYBACK_GUARD_SECONDS
                )
                log.info(
                    "interpreter playback gate closed identity=%s segment=%s",
                    sender,
                    str(payload.get("segment_id") or "?")[:40],
                )
        elif kind in {"playback_finished", "playback_stopped"} and sender:
            runtime = self.participants.get(sender)
            if runtime is not None:
                token = str(payload.get("token") or "")
                active_token = self._playback_tokens.get(sender, "")
                if not token or not active_token or token == active_token:
                    runtime.playback_until = 0.0
                    runtime.playback_token = ""
                    self._playback_deadlines.pop(sender, None)
                    self._playback_tokens.pop(sender, None)
                    log.info("interpreter playback gate opened identity=%s", sender)
        elif kind == "interrupt" and sender:
            runtime = self.participants.get(sender)
            if runtime is not None:
                # Invalidate any translation already in flight so it cannot
                # arrive after the user has taken the floor.
                runtime.cancelled_at = time.monotonic()
                runtime.current_segment = None
                runtime.partial_text = ""
                runtime.playback_until = 0.0
                runtime.playback_token = ""
                self._playback_deadlines.pop(sender, None)
                self._playback_tokens.pop(sender, None)
            dropped = 0
            while not self._translation_queue.empty():
                try:
                    job = self._translation_queue.get_nowait()
                    if job.identity == sender:
                        dropped += 1
                    else:
                        self._translation_queue.put_nowait(job)
                except asyncio.QueueEmpty:
                    break
                finally:
                    self._translation_queue.task_done()
            if dropped:
                log.info("interpreter queue interrupted by %s dropped=%d", sender, dropped)
            asyncio.create_task(
                self._send(
                    {"type": "interrupted", "dropped": dropped},
                    destinations=[sender],
                    reliable=True,
                )
            )


async def entrypoint(ctx: JobContext) -> None:
    install_privacy_log_filter()
    await ctx.connect(auto_subscribe=AutoSubscribe.SUBSCRIBE_NONE)
    session = InterpreterSession(ctx)
    ctx.add_shutdown_callback(session.close)
    await session.start()
    await session.run_until_closed()


if __name__ == "__main__":
    if not settings.livekit_ready or not settings.sarvam_ready:
        raise SystemExit("LiveKit and Sarvam credentials are required for the agent.")
    cli.run_app(
        WorkerOptions(
            entrypoint_fnc=entrypoint,
            ws_url=settings.livekit_url,
            api_key=settings.livekit_api_key,
            api_secret=settings.livekit_api_secret,
            agent_name=settings.livekit_translate_agent_name,
            port=int(os.getenv("AUREL_AGENT_PORT", "8081")),
        )
    )
