from __future__ import annotations

import sys
import unittest
from pathlib import Path

BACKEND = Path(__file__).resolve().parent
if str(BACKEND) not in sys.path:
    sys.path.insert(0, str(BACKEND))

import providers  # noqa: E402
import translation_agent as agent  # noqa: E402


class LanguageTests(unittest.TestCase):
    def test_normalises_odia_and_short_codes(self) -> None:
        self.assertEqual(providers.normalize_language("or-IN"), "od-IN")
        self.assertEqual(providers.normalize_language("te"), "te-IN")
        self.assertEqual(providers.normalize_language("EN-in"), "en-IN")
        self.assertEqual(providers.normalize_language(""), "")

    def test_expected_script_accepts_real_translation(self) -> None:
        self.assertTrue(providers._has_expected_script("మార్కెట్ దగ్గర", "te-IN"))
        self.assertTrue(providers._has_expected_script("The market is nearby.", "en-IN"))
        self.assertFalse(providers._has_expected_script("The market is nearby.", "te-IN"))

    def test_script_fallback_only_resolves_unambiguous_pairs(self) -> None:
        telugu = "మార్కెట్ ఎక్కడ?"
        self.assertEqual(
            agent._language_from_script(telugu, {"te-IN", "en-IN"}),
            "te-IN",
        )
        # Hindi and Marathi share Devanagari; the script alone cannot choose.
        self.assertIsNone(
            agent._language_from_script("बाज़ार कहाँ है?", {"hi-IN", "mr-IN"})
        )
        self.assertEqual(
            agent._language_from_script("Where is it?", {"te-IN", "en-IN"}),
            "en-IN",
        )

    def test_transcript_cleaner_rejects_non_speech(self) -> None:
        self.assertEqual(agent._clean_transcript("  hello   world  "), "hello world")
        self.assertEqual(agent._clean_transcript("..."), "")
        self.assertEqual(agent._clean_transcript(None), "")

    def test_repeated_final_is_detected(self) -> None:
        self.assertTrue(
            agent._is_repeated_transcript(
                "Where is the market?", "where is the market"
            )
        )
        self.assertTrue(
            agent._is_repeated_transcript(
                "The market is near the station.",
                "market is near the station",
            )
        )

    def test_a_longer_continuation_is_not_swallowed(self) -> None:
        self.assertFalse(
            agent._is_repeated_transcript(
                "I want to go",
                "I want to go to the market",
            )
        )
        self.assertFalse(
            agent._is_repeated_transcript(
                "We should meet tomorrow",
                "We should meet tomorrow at ten",
            )
        )


class SoloRoutingTests(unittest.TestCase):
    def setUp(self) -> None:
        self.session = object.__new__(agent.InterpreterSession)
        self.session.last_solo_direction = None
        self.runtime = agent.ParticipantRuntime(
            identity="u_test",
            name="Vishruth",
            my_language="te-IN",
            peer_language="en-IN",
            user_id="user",
            role="solo",
            max_segments=20,
        )

    def test_detected_owner_language_routes_outbound(self) -> None:
        direction, target, ambiguous, source = self.session._route_solo(
            self.runtime, "మార్కెట్ ఎక్కడ?", "te-IN", 0.91
        )
        self.assertEqual((direction, target, source), ("outbound", "en-IN", "te-IN"))
        self.assertFalse(ambiguous)

    def test_detected_guest_language_routes_inbound(self) -> None:
        direction, target, ambiguous, source = self.session._route_solo(
            self.runtime, "Where is the market?", "en-IN", 0.88
        )
        self.assertEqual((direction, target, source), ("inbound", "te-IN", "en-IN"))
        self.assertFalse(ambiguous)

    def test_script_fallback_marks_uncertain(self) -> None:
        direction, target, ambiguous, _ = self.session._route_solo(
            self.runtime, "Where is the market?", "auto", None
        )
        self.assertEqual((direction, target), ("inbound", "te-IN"))
        self.assertTrue(ambiguous)

    def test_unknown_text_alternates_and_is_never_confident(self) -> None:
        direction, target, ambiguous, _ = self.session._route_solo(
            self.runtime, "12345", "auto", None
        )
        self.assertEqual((direction, target), ("outbound", "en-IN"))
        self.assertTrue(ambiguous)
        self.session.last_solo_direction = "outbound"
        direction, target, ambiguous, _ = self.session._route_solo(
            self.runtime, "67890", "auto", None
        )
        self.assertEqual((direction, target), ("inbound", "te-IN"))
        self.assertTrue(ambiguous)

    def test_solo_play_only_receives_incoming_speech(self) -> None:
        self.assertEqual(agent.solo_play_for("inbound", False), "receive")
        self.assertEqual(agent.solo_play_for("outbound", False), "none")
        self.assertEqual(agent.solo_play_for("inbound", True), "none")
        self.assertEqual(agent.solo_play_for("outbound", True), "none")


if __name__ == "__main__":
    unittest.main()
