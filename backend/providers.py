from __future__ import annotations

import base64
import json
import re
from typing import Any

import httpx
from openai import AsyncOpenAI

from config import settings


class ProviderError(Exception):
    pass


_client: AsyncOpenAI | None = None


def _openai() -> AsyncOpenAI:
    global _client
    if _client is None:
        _client = AsyncOpenAI(
            api_key=settings.sarvam_api_key,
            base_url=settings.sarvam_base_url,
            timeout=60,
        )
    return _client


async def chat(messages: list[dict[str, str]], max_tokens: int = 240, temperature: float = 0.6) -> str:
    if not settings.sarvam_ready:
        raise ProviderError("Sarvam is not configured.")
    try:
        result = await _openai().chat.completions.create(
            model=settings.sarvam_chat_model,
            messages=messages,
            max_tokens=max_tokens,
            temperature=temperature,
        )
        return (result.choices[0].message.content or "").strip()
    except Exception as exc:
        raise ProviderError(f"AI provider error: {str(exc)[:180]}") from exc


LANGUAGE_NAMES = {
    "en": "English",
    "en-in": "English",
    "hi": "Hindi",
    "hi-in": "Hindi",
    "bn": "Bengali",
    "bn-in": "Bengali",
    "gu": "Gujarati",
    "gu-in": "Gujarati",
    "kn": "Kannada",
    "kn-in": "Kannada",
    "ml": "Malayalam",
    "ml-in": "Malayalam",
    "mr": "Marathi",
    "mr-in": "Marathi",
    "od": "Odia",
    "od-in": "Odia",
    "or": "Odia",
    "or-in": "Odia",
    "pa": "Punjabi",
    "pa-in": "Punjabi",
    "ta": "Tamil",
    "ta-in": "Tamil",
    "te": "Telugu",
    "te-in": "Telugu",
    "es": "Spanish",
    "es-es": "Spanish",
    "fr": "French",
    "fr-fr": "French",
    "ja": "Japanese",
    "ja-jp": "Japanese",
    "de": "German",
    "de-de": "German",
}

INTERPRETER_LANGUAGES = {
    "en-IN": "English",
    "hi-IN": "Hindi",
    "bn-IN": "Bengali",
    "gu-IN": "Gujarati",
    "kn-IN": "Kannada",
    "ml-IN": "Malayalam",
    "mr-IN": "Marathi",
    "od-IN": "Odia",
    "pa-IN": "Punjabi",
    "ta-IN": "Tamil",
    "te-IN": "Telugu",
}


def normalize_language(value: str | None) -> str:
    """Map provider spellings to the BCP-47 codes used by the app."""
    raw = (value or "").strip().replace("_", "-")
    if not raw:
        return ""
    lower = raw.lower()
    aliases = {
        "or-in": "od-IN",
        "or": "od-IN",
        "od": "od-IN",
        "en": "en-IN",
        "hi": "hi-IN",
        "bn": "bn-IN",
        "gu": "gu-IN",
        "kn": "kn-IN",
        "ml": "ml-IN",
        "mr": "mr-IN",
        "pa": "pa-IN",
        "ta": "ta-IN",
        "te": "te-IN",
    }
    if lower in aliases:
        return aliases[lower]
    for code in INTERPRETER_LANGUAGES:
        if lower == code.lower():
            return code
    return raw


def language_name(value: str) -> str:
    normalized = normalize_language(value)
    return INTERPRETER_LANGUAGES.get(normalized) or LANGUAGE_NAMES.get(
        (value or "").strip().lower(), (value or "").strip() or "the requested language"
    )


# Languages the conversational Sarvam STT/TTS models can actually speak and
# understand. Keep this in sync with the shared client language catalog.
VOICE_LANGUAGES = frozenset(INTERPRETER_LANGUAGES)

_VOICE_LANGUAGE_NAMES = {
    "english": "en-IN",
    "hindi": "hi-IN",
    "bengali": "bn-IN",
    "bangla": "bn-IN",
    "gujarati": "gu-IN",
    "kannada": "kn-IN",
    "malayalam": "ml-IN",
    "marathi": "mr-IN",
    "odia": "od-IN",
    "oriya": "od-IN",
    "punjabi": "pa-IN",
    "tamil": "ta-IN",
    "telugu": "te-IN",
}


def is_voice_language(value: str | None) -> bool:
    if normalize_language(value) in VOICE_LANGUAGES:
        return True
    return (value or "").strip().lower() in _VOICE_LANGUAGE_NAMES


def normalize_voice_language(value: str | None) -> str:
    """Resolve app/provider spellings to a language Sarvam can speak.

    Unsupported languages intentionally fall back to Indian English instead of
    sending an invalid language code to a provider. Use ``is_voice_language``
    when the caller needs to report that fallback.
    """
    code = normalize_language(value)
    if code in VOICE_LANGUAGES:
        return code
    named = _VOICE_LANGUAGE_NAMES.get((value or "").strip().lower())
    if named:
        return named
    return "en-IN"


def voice_language_name(value: str | None) -> str:
    return language_name(normalize_voice_language(value))


def _clean_translation(raw: str) -> str:
    text = (raw or "").strip()
    text = re.sub(r"^```(?:json|text|markdown)?\s*", "", text, flags=re.IGNORECASE)
    text = re.sub(r"\s*```$", "", text).strip()
    text = re.sub(
        r"^(?:translation|translated text|translated utterance|output)\s*[:：]\s*",
        "",
        text,
        flags=re.IGNORECASE,
    )
    if len(text) >= 2 and text[0] == text[-1] and text[0] in {'"', "'", "“", "”"}:
        text = text[1:-1].strip()
    return text.strip()


def _has_expected_script(text: str, language: str) -> bool:
    language = normalize_language(language)
    if language == "en-IN":
        return bool(re.search(r"[A-Za-z]", text))
    ranges = {
        "hi-IN": ("\u0900", "\u097f"),
        "mr-IN": ("\u0900", "\u097f"),
        "bn-IN": ("\u0980", "\u09ff"),
        "gu-IN": ("\u0a80", "\u0aff"),
        "pa-IN": ("\u0a00", "\u0a7f"),
        "ta-IN": ("\u0b80", "\u0bff"),
        "te-IN": ("\u0c00", "\u0c7f"),
        "kn-IN": ("\u0c80", "\u0cff"),
        "ml-IN": ("\u0d00", "\u0d7f"),
        "od-IN": ("\u0b00", "\u0b7f"),
    }
    bounds = ranges.get(language)
    if bounds is None:
        return True
    return any(bounds[0] <= char <= bounds[1] for char in text)


async def _mayura_translate(
    text: str, target_language: str, source_language: str | None
) -> str:
    """Fast, deterministic translation fallback that handles auto-detect."""
    if not settings.sarvam_ready:
        raise ProviderError("Sarvam is not configured.")
    target = normalize_language(target_language) or "en-IN"
    source = normalize_language(source_language)
    if source not in INTERPRETER_LANGUAGES:
        source = "auto"
    headers = {
        "api-subscription-key": settings.sarvam_api_key,
        "Content-Type": "application/json",
    }
    payload = {
        "input": text,
        "source_language_code": source,
        "target_language_code": target,
        "model": "mayura:v1",
        "mode": "modern-colloquial",
    }
    try:
        async with httpx.AsyncClient(timeout=25) as client:
            response = await client.post(
                "https://api.sarvam.ai/translate", headers=headers, json=payload
            )
        if response.status_code >= 400:
            raise ProviderError(
                f"Translation failed ({response.status_code}): {response.text[:180]}"
            )
        translated = _clean_translation(
            str(response.json().get("translated_text") or "")
        )
        if not translated:
            raise ProviderError("The translation provider returned an empty result.")
        return translated
    except ProviderError:
        raise
    except Exception as exc:
        raise ProviderError(f"Translation error: {str(exc)[:180]}") from exc


async def translate_interpreter(
    text: str,
    target_language: str,
    source_language: str | None = None,
    context: list[dict[str, str]] | None = None,
    speaker_name: str | None = None,
) -> str:
    """Context-aware final-utterance translation for the live interpreter.

    DeepSeek is asked for a strict translation with a small bounded context
    window. Because reasoning tokens share its completion budget, a length
    finish is treated as an incomplete answer and falls back to the fast
    deterministic Mayura translator instead of showing truncated text.
    """
    clean = (text or "").strip()
    if not clean:
        raise ProviderError("There is no text to translate.")
    target = normalize_language(target_language)
    target_name = language_name(target)
    source = normalize_language(source_language)
    source_name = language_name(source) if source else "the detected language"
    context_lines: list[str] = []
    turns = max(1, min(12, settings.translation_context_turns))
    for turn in (context or [])[-turns:]:
        original = str(turn.get("original") or "").strip()[:420]
        translation = str(turn.get("translation") or "").strip()[:420]
        if not original:
            continue
        label = str(turn.get("speaker") or "Speaker")[:40]
        src = language_name(str(turn.get("source_language") or ""))
        line = f"{label} ({src}): {original}"
        if translation and str(turn.get("target_language") or "") != src:
            line += f"  ->  {translation}"
        context_lines.append(line)
    while context_lines and sum(len(line) + 1 for line in context_lines) > settings.translation_max_context_chars:
        context_lines.pop(0)
    context_block = "\n".join(context_lines) or "(no previous turns)"
    prompt = (
        "You are a real-time professional interpreter between two people. "
        f"Translate the FINAL UTTERANCE from {source_name} into {target_name}. "
        "Use the conversation context only to resolve references, pronouns, names, "
        "ellipsis, terminology and implied meaning. Do not answer the utterance, "
        "summarise it, explain it or add any note. Preserve names, numbers, tone, "
        "politeness and meaning. If the utterance is already in the target language, "
        "return it unchanged. Output only the translation, with no quotes or Markdown.\n\n"
        f"Conversation context (oldest first):\n{context_block}\n\n"
        f"Speaker: {speaker_name or 'Unknown'}\n"
        f"FINAL UTTERANCE ({source_name}):\n{clean}"
    )
    if settings.sarvam_ready:
        try:
            result = await _openai().chat.completions.create(
                model=settings.sarvam_chat_model,
                messages=[
                    {
                        "role": "system",
                        "content": (
                            "You are a precise live interpreter. Return only the "
                            "translated final utterance."
                        ),
                    },
                    {"role": "user", "content": prompt},
                ],
                max_completion_tokens=1200,
                temperature=0.1,
            )
            choice = result.choices[0]
            translated = _clean_translation(choice.message.content or "")
            finished = str(choice.finish_reason or "").lower()
            if (
                translated
                and finished != "length"
                and (
                    source == target
                    or source not in INTERPRETER_LANGUAGES
                    or _has_expected_script(translated, target)
                )
                and translated.strip() != clean.strip()
            ):
                return translated
            if source == target and translated:
                return translated
        except Exception:
            pass
    return await _mayura_translate(clean, target, source or None)


async def translate(
    text: str, target_language: str, source_language: str | None = None
) -> str:
    """Context-free translation for typed text."""
    clean = (text or "").strip()
    if not clean:
        raise ProviderError("There is no text to translate.")
    return await translate_interpreter(clean, target_language, source_language)


def _extract_json(raw: str) -> dict[str, Any] | None:
    text = raw.strip()
    fenced = re.search(r"```(?:json)?\s*(.*?)```", text, re.DOTALL | re.IGNORECASE)
    if fenced:
        text = fenced.group(1).strip()
    start = text.find("{")
    end = text.rfind("}")
    if start == -1 or end == -1 or end <= start:
        return None
    try:
        parsed = json.loads(text[start : end + 1])
        return parsed if isinstance(parsed, dict) else None
    except Exception:
        return None


async def summarize(text: str, length: str) -> dict[str, Any]:
    sentence_count = {"brief": 2, "standard": 3, "detailed": 5}.get(length, 3)
    clipped = text.strip()[:16000]
    messages = [
        {
            "role": "system",
            "content": (
                "You summarise a source without inventing facts. Return strict JSON only with "
                'the keys "summary" (a string of at most '
                f"{sentence_count} sentences), \"key_points\" (0-4 short strings) and "
                '"action_items" (0-3 short strings, only when the source clearly asks for action). '
                "Do not use Markdown. If the source is too short, say so honestly."
            ),
        },
        {"role": "user", "content": clipped},
    ]
    raw = await chat(messages, max_tokens=650, temperature=0.35)
    parsed = _extract_json(raw)
    if not parsed:
        return {"summary": raw, "key_points": [], "action_items": []}
    summary = str(parsed.get("summary") or "").strip()
    key_points = [str(x).strip() for x in parsed.get("key_points") or [] if str(x).strip()]
    action_items = [str(x).strip() for x in parsed.get("action_items") or [] if str(x).strip()]
    return {
        "summary": summary or raw,
        "key_points": key_points[:4],
        "action_items": action_items[:3],
    }


async def briefing(
    reminders: list[dict[str, Any]],
    notes: list[dict[str, Any]],
    length_seconds: int,
    include_reminders: bool,
    include_notes: bool,
    include_weather: bool,
) -> str:
    sources: dict[str, Any] = {}
    if include_reminders:
        sources["reminders"] = [
            {
                "title": str(r.get("title", ""))[:200],
                "due_at": str(r.get("due_at", ""))[:40] or None,
                "done": bool(r.get("done", False)),
            }
            for r in reminders[:20]
        ]
    if include_notes:
        sources["notes"] = [
            {
                "title": str(n.get("title", ""))[:120],
                "transcript": str(n.get("transcript", ""))[:900],
            }
            for n in notes[:8]
        ]
    weather_note = (
        "Weather is not connected. Do not invent weather; briefly say it is unavailable."
        if include_weather
        else "Do not mention weather."
    )
    messages = [
        {
            "role": "system",
            "content": (
                "You are AUREL, an audio-first companion. Write a natural spoken briefing that "
                "the user will hear through earbuds. Do not use Markdown, bullet points, headings "
                "or stage directions. Use only the supplied sources. Never invent a reminder, "
                "note, calendar event or fact. Keep it within roughly "
                f"{max(60, min(length_seconds, 300))} seconds when spoken. {weather_note} "
                "End with one short, useful question."
            ),
        },
        {
            "role": "user",
            "content": json.dumps(
                {
                    "display_name": "the listener",
                    "sources": sources,
                },
                ensure_ascii=False,
            ),
        },
    ]
    result = await chat(messages, max_tokens=700, temperature=0.5)
    if not result:
        raise ProviderError("The briefing provider returned an empty result.")
    return result


async def transcribe(audio: bytes, filename: str, language: str = "en-IN") -> str:
    if not settings.sarvam_ready:
        raise ProviderError("Sarvam is not configured.")
    headers = {"api-subscription-key": settings.sarvam_api_key}
    data = {
        "language_code": language or "en-IN",
        "model": settings.sarvam_stt_model,
        "mode": "transcribe",
    }
    try:
        async with httpx.AsyncClient(timeout=120) as client:
            response = await client.post(
                "https://api.sarvam.ai/speech-to-text",
                headers=headers,
                files={"file": (filename or "note.wav", audio, "audio/wav")},
                data=data,
            )
        if response.status_code >= 400:
            raise ProviderError(
                f"Transcription failed ({response.status_code}): {response.text[:180]}"
            )
        payload = response.json()
        transcript = str(payload.get("transcript") or "").strip()
        if not transcript:
            raise ProviderError("The transcription provider returned an empty transcript.")
        return transcript
    except ProviderError:
        raise
    except Exception as exc:
        raise ProviderError(f"Transcription error: {str(exc)[:180]}") from exc


def _tts_chunks(text: str, size: int = 450) -> list[str]:
    # Strip Markdown/URLs before the provider speaks. This keeps model output
    # from being read as literal asterisks, hashes or links in every feature.
    clean = re.sub(r"```.*?```", " ", text, flags=re.DOTALL)
    clean = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", clean)
    clean = re.sub(r"https?://\S+", " ", clean)
    clean = re.sub(r"[*_#>`~|]+", " ", clean)
    clean = re.sub(r"\s+", " ", clean).strip()
    if not clean:
        return []
    sentences = re.split(r"(?<=[.!?])\s+", clean)
    chunks: list[str] = []
    current = ""
    for sentence in sentences:
        if len(sentence) > size:
            if current:
                chunks.append(current)
                current = ""
            chunks.extend(sentence[i : i + size] for i in range(0, len(sentence), size))
        elif len(current) + len(sentence) + 1 <= size:
            current = f"{current} {sentence}".strip()
        else:
            if current:
                chunks.append(current)
            current = sentence
    if current:
        chunks.append(current)
    return chunks


async def synthesize(text: str, language: str | None = None) -> tuple[bytes, str]:
    if not settings.sarvam_ready:
        raise ProviderError("Sarvam is not configured.")
    chunks = _tts_chunks(text, 450)
    if not chunks:
        raise ProviderError("There is no text to speak.")
    headers = {"api-subscription-key": settings.sarvam_api_key}
    language_code = normalize_language(language) or settings.sarvam_tts_language
    audio_parts: list[bytes] = []
    try:
        async with httpx.AsyncClient(timeout=120) as client:
            for chunk in chunks:
                response = await client.post(
                    "https://api.sarvam.ai/text-to-speech",
                    headers=headers,
                    json={
                        "text": chunk,
                        # Sarvam's REST contract has used both names across
                        # revisions. Sending both keeps TTS working for Telugu
                        # and the other Indic voices on the deployed endpoint.
                        "language_code": language_code,
                        "target_language_code": language_code,
                        "speaker": settings.sarvam_tts_speaker,
                        "model": settings.sarvam_tts_model,
                        "pace": settings.sarvam_tts_pace,
                        "speech_sample_rate": 24000,
                        "output_audio_codec": "mp3",
                    },
                )
                if response.status_code >= 400:
                    raise ProviderError(
                        f"Speech synthesis failed ({response.status_code}): {response.text[:180]}"
                    )
                payload = response.json()
                audios = payload.get("audios") or []
                if not audios:
                    raise ProviderError("Speech synthesis returned no audio.")
                audio_parts.append(base64.b64decode(audios[0]))
    except ProviderError:
        raise
    except Exception as exc:
        raise ProviderError(f"Speech synthesis error: {str(exc)[:180]}") from exc
    return b"".join(audio_parts), "audio/mpeg"
