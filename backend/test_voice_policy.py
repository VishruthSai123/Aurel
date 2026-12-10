from __future__ import annotations

import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

BACKEND = Path(__file__).resolve().parent
if str(BACKEND) not in sys.path:
    sys.path.insert(0, str(BACKEND))

import agent  # noqa: E402
import providers  # noqa: E402


class VoiceLanguageTests(unittest.TestCase):
    def test_display_names_resolve_to_sarvam_codes(self) -> None:
        self.assertEqual(providers.normalize_voice_language("English"), "en-IN")
        self.assertEqual(providers.normalize_voice_language("Hindi"), "hi-IN")
        self.assertEqual(providers.normalize_voice_language("Tamil"), "ta-IN")
        self.assertEqual(providers.normalize_voice_language("Oriya"), "od-IN")
        self.assertEqual(providers.normalize_voice_language("hi"), "hi-IN")
        self.assertEqual(providers.normalize_voice_language("EN_in"), "en-IN")

    def test_unsupported_languages_fall_back_to_indian_english(self) -> None:
        self.assertFalse(providers.is_voice_language("Spanish"))
        self.assertFalse(providers.is_voice_language("de-DE"))
        self.assertEqual(providers.normalize_voice_language("Spanish"), "en-IN")
        self.assertEqual(providers.normalize_voice_language(None), "en-IN")

    def test_all_conversation_languages_are_sarvam_supported(self) -> None:
        expected = {
            "en-IN",
            "hi-IN",
            "bn-IN",
            "gu-IN",
            "kn-IN",
            "ml-IN",
            "mr-IN",
            "od-IN",
            "pa-IN",
            "ta-IN",
            "te-IN",
        }
        self.assertEqual(set(providers.VOICE_LANGUAGES), expected)
        for code in expected:
            self.assertEqual(providers.normalize_voice_language(code), code)


class InstructionTests(unittest.TestCase):
    def test_instructions_pin_the_selected_language(self) -> None:
        text = agent.build_instructions("hi-IN")
        self.assertIn("Hindi", text)
        self.assertIn("hi-IN", text)
        self.assertIn("Do not silently switch languages", text)
        self.assertIn("language control", text)

    def test_metadata_language_parser_accepts_short_payloads(self) -> None:
        self.assertEqual(
            agent._metadata_language('{"language":"ta-IN"}'),
            "ta-IN",
        )
        self.assertEqual(
            agent._metadata_language('{"language_code":"Hindi"}'),
            "Hindi",
        )
        self.assertIsNone(agent._metadata_language(""))
        self.assertIsNone(agent._metadata_language("not json"))

    def test_dispatch_metadata_wins_over_room_metadata(self) -> None:
        job = SimpleNamespace(metadata='{"language":"hi-IN"}')
        room = SimpleNamespace(
            metadata='{"language":"ta-IN"}',
            remote_participants={},
        )
        ctx = SimpleNamespace(job=job, room=room)
        self.assertEqual(agent.resolve_conversation_language(ctx), "hi-IN")

    def test_participant_attribute_is_used_when_room_metadata_is_missing(self) -> None:
        participant = SimpleNamespace(attributes={"aurel.language": "te-IN"})
        job = SimpleNamespace(metadata="")
        room = SimpleNamespace(metadata="", remote_participants={"u": participant})
        ctx = SimpleNamespace(job=job, room=room)
        self.assertEqual(agent.resolve_conversation_language(ctx), "te-IN")


class TurnPolicyTests(unittest.TestCase):
    def test_interruption_policy_is_noise_resistant_but_responsive(self) -> None:
        policy = agent.build_turn_handling()
        interruption = policy["interruption"]
        self.assertTrue(interruption["enabled"])
        self.assertEqual(interruption["mode"], "adaptive")
        self.assertGreaterEqual(interruption["min_duration"], 0.6)
        self.assertLessEqual(interruption["min_duration"], 1.2)
        self.assertGreaterEqual(interruption["min_words"], 1)
        self.assertTrue(interruption["resume_false_interruption"])
        self.assertTrue(interruption["discard_audio_if_uninterruptible"])
        self.assertGreaterEqual(interruption["false_interruption_timeout"], 2.0)

    def test_endpointing_has_a_bounded_turn_end(self) -> None:
        endpointing = agent.build_turn_handling()["endpointing"]
        self.assertEqual(endpointing["mode"], "fixed")
        self.assertGreater(endpointing["max_delay"], endpointing["min_delay"])
        self.assertLessEqual(endpointing["max_delay"], 3.0)

    def test_aec_warmup_suppresses_echo_on_the_first_answer(self) -> None:
        from config import settings

        self.assertGreaterEqual(settings.voice_aec_warmup_duration, 2.0)
        self.assertLessEqual(settings.voice_aec_warmup_duration, 6.0)


class SpeechTextTests(unittest.TestCase):
    def test_tts_strips_markdown_and_links(self) -> None:
        chunks = providers._tts_chunks(
            "**Hello** there. [Read this](https://example.com) and `wait`."
        )
        spoken = " ".join(chunks)
        self.assertNotIn("*", spoken)
        self.assertNotIn("https://", spoken)
        self.assertNotIn("`", spoken)
        self.assertIn("Read this", spoken)


if __name__ == "__main__":
    unittest.main(verbosity=2)
