from __future__ import annotations

import os
from pathlib import Path

from dotenv import load_dotenv

ROOT = Path(__file__).resolve().parents[1]
load_dotenv(ROOT / ".secrets" / "aurel.env")
load_dotenv(ROOT / ".env", override=False)


def _env(name: str, default: str = "") -> str:
    return os.getenv(name, default).strip().strip('"').strip("'")


class Settings:
    livekit_url = _env("LIVEKIT_URL")
    livekit_api_key = _env("LIVEKIT_API_KEY")
    livekit_api_secret = _env("LIVEKIT_API_SECRET")
    livekit_agent_name = _env("LIVEKIT_AGENT_NAME", "aurel")
    livekit_translate_agent_name = _env("LIVEKIT_TRANSLATE_AGENT_NAME", "aurel-translate")

    sarvam_api_key = _env("SARVAM_API_KEY")
    sarvam_base_url = _env("SARVAM_BASE_URL", "https://api.sarvam.ai/v2")
    sarvam_chat_model = _env("SARVAM_CHAT_MODEL", "deepseekv4.1-flash-1017")
    sarvam_stt_model = _env("SARVAM_STT_MODEL", "saaras:v4")
    sarvam_tts_model = _env("SARVAM_TTS_MODEL", "bulbul:v3")
    sarvam_tts_speaker = _env("SARVAM_TTS_SPEAKER", "shubh")
    sarvam_tts_language = _env("SARVAM_TTS_LANGUAGE", "en-IN")
    sarvam_tts_pace = float(_env("SARVAM_TTS_PACE", "1.0"))
    sarvam_max_completion_tokens = int(_env("SARVAM_MAX_COMPLETION_TOKENS", "220"))

    # Live conversation audio policy. These defaults favour clean turn taking on
    # a phone speaker/earbud microphone: short clicks and keyboard noise fall
    # below the VAD speech floor, while a real spoken sentence still passes the
    # interruption confirmation window.
    voice_aec_warmup_duration = float(_env("VOICE_AEC_WARMUP_DURATION", "3.0"))
    voice_vad_activation_threshold = float(
        _env("VOICE_VAD_ACTIVATION_THRESHOLD", "0.55")
    )
    voice_vad_deactivation_threshold = float(
        _env("VOICE_VAD_DEACTIVATION_THRESHOLD", "0.32")
    )
    voice_vad_min_speech_duration = float(
        _env("VOICE_VAD_MIN_SPEECH_DURATION", "0.25")
    )
    voice_vad_min_silence_duration = float(
        _env("VOICE_VAD_MIN_SILENCE_DURATION", "0.55")
    )
    voice_vad_prefix_padding_duration = float(
        _env("VOICE_VAD_PREFIX_PADDING_DURATION", "0.35")
    )
    voice_endpointing_min_delay = float(_env("VOICE_ENDPOINTING_MIN_DELAY", "0.45"))
    voice_endpointing_max_delay = float(_env("VOICE_ENDPOINTING_MAX_DELAY", "2.5"))
    voice_interruption_min_duration = float(
        _env("VOICE_INTERRUPTION_MIN_DURATION", "0.8")
    )
    voice_interruption_min_words = int(_env("VOICE_INTERRUPTION_MIN_WORDS", "1"))
    voice_false_interruption_timeout = float(
        _env("VOICE_FALSE_INTERRUPTION_TIMEOUT", "2.5")
    )
    voice_min_consecutive_speech_delay = float(
        _env("VOICE_MIN_CONSECUTIVE_SPEECH_DELAY", "0.1")
    )

    translation_stt_stream_type = _env("TRANSLATION_STT_STREAM_TYPE", "balanced")
    translation_stt_silence_ms = int(_env("TRANSLATION_STT_SILENCE_MS", "650"))
    translation_stt_vad_threshold = float(
        _env("TRANSLATION_STT_VAD_THRESHOLD", "0.35")
    )
    translation_context_turns = int(_env("TRANSLATION_CONTEXT_TURNS", "8"))
    translation_max_context_chars = int(_env("TRANSLATION_MAX_CONTEXT_CHARS", "3200"))

    supabase_url = _env("SUPABASE_URL").rstrip("/")
    supabase_anon_key = _env("SUPABASE_ANON_KEY")
    supabase_db_url = _env("SUPABASE_DB_URL")
    supabase_service_role_key = _env("SUPABASE_SERVICE_ROLE_KEY")

    google_play_package_name = _env("GOOGLE_PLAY_PACKAGE_NAME", "ai.aurel.aurel")
    google_play_product_ids = _env(
        "GOOGLE_PLAY_PRODUCT_IDS", "aurel_plus_monthly,aurel_plus_yearly"
    )
    google_play_service_account_json = _env("GOOGLE_PLAY_SERVICE_ACCOUNT_JSON")
    google_play_service_account_file = _env("GOOGLE_PLAY_SERVICE_ACCOUNT_FILE")

    free_voice_seconds = int(_env("AUREL_FREE_VOICE_SECONDS", "1800"))
    free_text_messages = int(_env("AUREL_FREE_TEXT_MESSAGES", "50"))
    free_transcription_seconds = int(_env("AUREL_FREE_TRANSCRIPTION_SECONDS", "600"))
    plus_voice_seconds = int(_env("AUREL_PLUS_VOICE_SECONDS", "36000"))
    plus_text_messages = int(_env("AUREL_PLUS_TEXT_MESSAGES", "1000"))
    plus_transcription_seconds = int(_env("AUREL_PLUS_TRANSCRIPTION_SECONDS", "3600"))

    api_host = _env("AUREL_API_HOST", "0.0.0.0")
    api_port = int(_env("AUREL_API_PORT", "8000"))
    allowed_origins = [
        value.strip()
        for value in _env("AUREL_ALLOWED_ORIGINS", "*").split(",")
        if value.strip()
    ]
    allowed_hosts = [
        value.strip()
        for value in _env("AUREL_ALLOWED_HOSTS", "*").split(",")
        if value.strip()
    ]

    @property
    def livekit_ready(self) -> bool:
        return bool(self.livekit_url and self.livekit_api_key and self.livekit_api_secret)

    @property
    def sarvam_ready(self) -> bool:
        return bool(self.sarvam_api_key)

    @property
    def db_ready(self) -> bool:
        return bool(self.supabase_db_url)

    @property
    def auth_ready(self) -> bool:
        return bool(self.supabase_url and self.supabase_anon_key)

    @property
    def billing_ready(self) -> bool:
        return bool(
            self.google_play_package_name
            and (self.google_play_service_account_json or self.google_play_service_account_file)
        )

    @property
    def google_play_products(self) -> list[str]:
        return [p.strip() for p in self.google_play_product_ids.split(",") if p.strip()]

    def limits_for(self, plan: str) -> dict[str, int]:
        if plan == "plus":
            return {
                "voice_seconds": self.plus_voice_seconds,
                "text_messages": self.plus_text_messages,
                "transcription_seconds": self.plus_transcription_seconds,
            }
        return {
            "voice_seconds": self.free_voice_seconds,
            "text_messages": self.free_text_messages,
            "transcription_seconds": self.free_transcription_seconds,
        }


settings = Settings()
