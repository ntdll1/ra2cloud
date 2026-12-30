#!/usr/bin/env python3
"""Offline checks for the solo scenario fixtures."""
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run_solo as rs  # noqa: E402
import run_solo_suite as su  # noqa: E402


class SoloSuite(unittest.TestCase):
    def test_scenarios(self):
        man, pts = su.load_manifest(), su.load_points()
        self.assertEqual(set(man["scenarios"]), {"ingame_menu", "diplomacy_menu", "score_screen",
                                                 "grizzly_fire", "end_audio", "h_key"})
        for name, sc in man["scenarios"].items():
            acts = rs.schedule(rs.load_actions(su.FIX / sc["actions"]))
            self.assertTrue(acts, name)
            for a in acts:
                for x in a["args"]:
                    if x.startswith("@"):
                        self.assertIn(x[1:], pts, f"{name}: {x}")
                if a["name"] == "wait_for":
                    k = a["args"][0]
                    self.assertIn(k, ("stats", "end", "nodialog", "frame", "menu", "dialog"))
                    self.assertEqual(len(a["args"]), 2 if k in ("stats", "end", "nodialog") else 3, a["raw"])
            for p in sc.get("needs_points", []):
                self.assertIn(p, pts)
            for kv in man["common_set"] + sc.get("set", []):
                self.assertIn("=", kv)

    def test_analyze_offline(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, "summary.json").write_text(json.dumps({"ok": True, "outcome": "exited",
                                                           "probe": {"attached": True, "dialogs_seen": []}}))
            Path(d, "timeline.jsonl").write_text("")
            for name in su.load_manifest()["scenarios"]:
                r = su.analyze(d, name)
                self.assertEqual(r["scenario"], name)
                self.assertTrue(r["checks"], name)
            self.assertTrue(su.analyze(d, "score_screen")["checks"]["exited_after_continue"])


if __name__ == "__main__":
    unittest.main()
