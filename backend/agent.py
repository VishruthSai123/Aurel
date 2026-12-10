from __future__ import annotations

import asyncio
import json
import logging
import os
from pathlib import Path
from typing import Any

from dotenv import load_dotenv
from livekit import rtc
from livekit.agents import (
    Agent,
    AgentSession,
    JobContext,
    TurnHandlingOptions,
    WorkerOptions,
    cli,
)
from livekit.agents.voice.room_io import AudioInputOptions, AudioOutputOptions, RoomOptions
from livekit.plugins import openai, sarvam, silero

ROOT = Path(__file__).resolve().parents[1]
load_dotenv(ROOT / ".secrets" / "aurel.env")
load_dotenv(ROOT / ".env", override=False)

import providers  # noqa: E402
from config import settings  # noqa: E402
from log_privacy import install_privacy_log_filter  # noqa: E402

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
# Do not persist transcript text through provider DEBUG logs.
install_privacy_log_filter()
log = logging.getLogger("aurel.agent")

AUREL_INSTRUCTIONS = """
You are AUREL, an audio-first personal companion speaking through the user's
earbuds. You are warm, calm and concise.

Rules:
- Keep every spoken answer to at most two short sentences unless the user asks
  for more detail.
- Ask at most one follow-up question at a time.
- Never mention being an AI or a language model unless directly asked.
- Never claim to have saved a memory, created a reminder, sent a message or
  performed an action unless a tool actually succeeded.
- If you are uncertain, say so plainly.
- Do not invent live news, weather, prices or other external facts.
- If the user says stop, stop speaking immediately.
- Prefer natural, conversational language. Do not read out bullet points or
  Markdown formatting.
""".strip()

CONTROL_TOPIC = "aurel.control"


def build_instructions(language_code: str) -> str:
    """Build instructions that pin the conversation to the selected language."""
    name = providers.voice_language_name(language_code)
    return (
        f"{AUREL_INSTRUCTIONS}\n\n"
        "Spoken language:\n"
        f"- The active conversation language is {name} ({language_code}).\n"
        f"- Always answer in {name}, even when the user mixes in English words or "
        "codeswitches mid-sentence.\n"
        "- Do not silently switch languages. The spoken language only changes when "
        "the listener explicitly changes it with the language control in the app.\n"
        "- If the user asks to change languages, tell them briefly to use the "
        "language control, then continue in the current language.\n"
        "- Do not translate the user's words unless they ask for a translation; "
        "answer the meaning directly.\n"
        "- Keep names, numbers and technical terms natural for the language.\n"
        "- Use the same language for greetings, confirmations, errors and recovery "
        "messages so a language change never happens by accident.\n"
    )


def build_turn_handling() -> TurnHandlingOptions:
    """Production turn policy shared by the live agent and its diagnostics.

    Adaptive interruption is intentionally combined with a real speech floor:
    the model decides whether overlapping audio is directed at AUREL, while the
    duration/word thresholds reject clicks, traffic and brief noise bursts.
    """
    return TurnHandlingOptions(
        turn_detection="vad",
        endpointing={
            "mode": "fixed",
            "min_delay": settings.voice_endpointing_min_delay,
            "max_delay": settings.voice_endpointing_max_delay,
        },
        interruption={
            "enabled": True,
            "mode": "adaptive",
            "discard_audio_if_uninterruptible": True,
            "min_duration": settings.voice_interruption_min_duration,
            "min_words": settings.voice_interruption_min_words,
            "resume_false_interruption": True,
            "false_interruption_timeout": settings.voice_false_interruption_timeout,
            "backchannel_boundary": (1.0, 1.0),
        },
        # Preemptive LLM work lowers latency without pre-generating audio that
        # could overlap the current answer.
        preemptive_generation={"enabled": True, "preemptive_tts": False},
    )


def build_vad():
    return silero.VAD.load(
        min_speech_duration=settings.voice_vad_min_speech_duration,
        min_silence_duration=settings.voice_vad_min_silence_duration,
        prefix_padding_duration=settings.voice_vad_prefix_padding_duration,
        activation_threshold=settings.voice_vad_activation_threshold,
        deactivation_threshold=settings.voice_vad_deactivation_threshold,
        sample_rate=16000,
    )


def build_stt(language_code: str) -> sarvam.STT:
    return sarvam.STT(
        language=language_code,
        model=settings.sarvam_stt_model,
        mode="transcribe",
        api_key=settings.sarvam_api_key,
        # A high-sensitivity provider VAD lets too much non-speech into the
        # transcript. The local Silero VAD and adaptive interruption model are
        # the authoritative speech gates.
        high_vad_sensitivity=False,
        sample_rate=16000,
    )


def build_tts(language_code: str) -> sarvam.TTS:
    return sarvam.TTS(
        target_language_code=language_code,
        model=settings.sarvam_tts_model,
        speaker=settings.sarvam_tts_speaker or None,
        speech_sample_rate=24000,
        output_audio_codec="linear16",
        pace=settings.sarvam_tts_pace,
        min_buffer_size=30,
        max_chunk_length=150,
    )


def build_llm() -> openai.LLM:
    # Sarvam Token Factory exposes an OpenAI-compatible endpoint. Keeping the
    # OpenAI-compatible client here avoids a second conversational provider:
    # STT, LLM, TTS and translation all use the same Sarvam account and models.
    return openai.LLM(
        model=settings.sarvam_chat_model,
        api_key=settings.sarvam_api_key,
        base_url=settings.sarvam_base_url,
        temperature=0.55,
        max_completion_tokens=settings.sarvam_max_completion_tokens,
    )


def _metadata_language(raw: str | None) -> str | None:
    if not raw:
        return None
    try:
        payload: Any = json.loads(raw)
    except (TypeError, ValueError):
        return None
    if not isinstance(payload, dict):
        return None
    candidate = payload.get("language") or payload.get("language_code")
    if not candidate:
        return None
    return str(candidate)


def resolve_conversation_language(ctx: JobContext) -> str:
    """Resolve the language once, then treat it as the session's authority."""
    candidates: list[str | None] = [
        _metadata_language(getattr(ctx.job, "metadata", None)),
        _metadata_language(getattr(ctx.room, "metadata", None)),
    ]
    for participant in ctx.room.remote_participants.values():
        candidates.append(participant.attributes.get("aurel.language"))

    for candidate in candidates:
        if not candidate:
            continue
        resolved = providers.normalize_voice_language(candidate)
        if not providers.is_voice_language(candidate):
            log.warning(
                "unsupported voice language %r; using %s",
                candidate,
                resolved,
            )
        return resolved

    return providers.normalize_voice_language(settings.sarvam_tts_language)


def _wire_session_events(session: AgentSession) -> None:
    """Log lifecycle decisions without ever writing transcript text."""

    @session.on("agent_state_changed")
    def _on_agent_state(ev) -> None:
        log.info("lifecycle agent_state %s -> %s", ev.old_state, ev.new_state)

    @session.on("user_state_changed")
    def _on_user_state(ev) -> None:
        log.info("lifecycle user_state %s -> %s", ev.old_state, ev.new_state)

    @session.on("user_input_transcribed")
    def _on_transcript(ev) -> None:
        if ev.is_final:
            log.info(
                "stt final chars=%d language=%s speaker=%s",
                len(ev.transcript or ""),
                ev.language or "unknown",
                ev.speaker_id or "local",
            )

    @session.on("agent_false_interruption")
    def _on_false_interruption(ev) -> None:
        log.info("interruption rejected resumed=%s", ev.resumed)

    @session.on("speech_created")
    def _on_speech_created(ev) -> None:
        log.info(
            "speech created source=%s user_initiated=%s",
            ev.source,
            ev.user_initiated,
        )

    @session.on("close")
    def _on_close(ev) -> None:
        log.info("session closed reason=%s error=%s", ev.reason, ev.error)


async def _publish_runtime_attributes(
    room: rtc.Room,
    *,
    language_code: str,
) -> None:
    await room.local_participant.set_attributes(
        {
            "aurel.language": language_code,
            "aurel.provider": "sarvam",
            "aurel.interruption": "adaptive",
            "aurel.protocol": "1",
        }
    )


async def entrypoint(ctx: JobContext) -> None:
    install_privacy_log_filter()
    await ctx.connect()

    language_code = resolve_conversation_language(ctx)
    log.info(
        "joining room %s language=%s stt=%s tts=%s interruption=adaptive",
        ctx.room.name,
        language_code,
        settings.sarvam_stt_model,
        settings.sarvam_tts_model,
    )
    await _publish_runtime_attributes(ctx.room, language_code=language_code)

    agent = Agent(instructions=build_instructions(language_code))
    session = AgentSession(
        vad=build_vad(),
        stt=build_stt(language_code),
        llm=build_llm(),
        tts=build_tts(language_code),
        turn_handling=build_turn_handling(),
        # Ignore barge-in candidates for the first few seconds of the first
        # answer while the phone's acoustic echo canceller converges. This is a
        # real adaptation window, not a general delay on every turn.
        aec_warmup_duration=settings.voice_aec_warmup_duration,
        min_consecutive_speech_delay=settings.voice_min_consecutive_speech_delay,
        use_tts_aligned_transcript=True,
    )
    _wire_session_events(session)

    await session.start(
        room=ctx.room,
        agent=agent,
        room_options=RoomOptions(
            audio_input=AudioInputOptions(
                sample_rate=24000,
                num_channels=1,
                frame_size_ms=50,
                # Echo cancellation/noise suppression run in the phone's WebRTC
                # audio engine. Server-side AGC keeps quiet earbud microphones
                # usable without amplifying the phone speaker's echo.
                auto_gain_control=True,
                pre_connect_audio=False,
            ),
            audio_output=AudioOutputOptions(
                sample_rate=24000,
                num_channels=1,
            ),
        ),
    )

    async def _switch_language(requested: str) -> None:
        nonlocal language_code
        target = providers.normalize_voice_language(requested)
        if not providers.is_voice_language(requested):
            log.warning("unsupported language switch %r -> %s", requested, target)
        if target == language_code:
            await _publish_runtime_attributes(ctx.room, language_code=language_code)
            return
        log.info("language switch %s -> %s", language_code, target)
        # Stop any buffered/streaming answer before swapping voice models so the
        # previous language can never bleed into the confirmation.
        await session.interrupt(force=True)
        old_stt = agent.stt
        old_tts = agent.tts
        agent.update_options(stt=build_stt(target), tts=build_tts(target))
        await agent.update_instructions(build_instructions(target))
        for old_model in (old_stt, old_tts):
            close = getattr(old_model, "aclose", None)
            if close is None:
                continue
            try:
                await close()
            except Exception as exc:  # pragma: no cover - provider cleanup
                log.debug("old voice model close failed: %s", exc)
        language_code = target
        await _publish_runtime_attributes(ctx.room, language_code=language_code)
        session.generate_reply(
            instructions=(
                f"Briefly confirm in {providers.voice_language_name(target)} that "
                "you will continue in that language, then wait for the listener."
            )
        )

    async def _handle_control(payload: dict[str, Any]) -> None:
        message_type = str(payload.get("type") or "").lower()
        if message_type in {"interrupt", "stop"}:
            log.info("client interrupt requested state=%s", session.agent_state)
            await session.interrupt(force=True)
            return
        if message_type in {"set_language", "language"}:
            requested = str(payload.get("language") or "").strip()
            if requested:
                await _switch_language(requested)

    @ctx.room.on("data_received")
    def on_data_received(packet: rtc.DataPacket) -> None:
        if packet.topic != CONTROL_TOPIC:
            return
        try:
            payload = json.loads(packet.data.decode("utf-8"))
        except Exception:
            log.warning("ignoring malformed voice control packet")
            return
        if isinstance(payload, dict):
            asyncio.create_task(_handle_control(payload))

    @ctx.room.on("participant_attributes_changed")
    def on_attributes_changed(changed: dict[str, str], participant: rtc.Participant) -> None:
        # A client can move the language into the room attributes after joining
        # (e.g. a transport reconnect). Treat it as an explicit switch request.
        requested = changed.get("aurel.language")
        if requested and requested != language_code:
            asyncio.create_task(_switch_language(requested))

    await session.generate_reply(
        instructions=(
            f"Greet the listener warmly in one short sentence in "
            f"{providers.voice_language_name(language_code)} and ask what they "
            "would like to talk about. Do not describe your capabilities."
        )
    )


if __name__ == "__main__":
    if not settings.livekit_ready or not settings.sarvam_ready:
        raise SystemExit("LiveKit and Sarvam credentials are required for the agent.")
    cli.run_app(
        WorkerOptions(
            entrypoint_fnc=entrypoint,
            ws_url=settings.livekit_url,
            api_key=settings.livekit_api_key,
            api_secret=settings.livekit_api_secret,
            agent_name=settings.livekit_agent_name,
            port=int(os.getenv("AUREL_AGENT_PORT", "8081")),
        )
    )
