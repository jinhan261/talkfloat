"""Regression tests for denominators, evidence binding and independent timing clocks."""
import importlib.util
import json
import plistlib
import tempfile
import unittest
import wave
from pathlib import Path

SPEC = importlib.util.spec_from_file_location("meeting_eval", Path(__file__).parents[1] / "meeting_eval.py")
ev = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ev)


class MeetingEvalTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.corpus_path = self.root / "corpus.json"
        cases = []
        for i in range(5):
            cid = f"case-{i}"
            with wave.open(str(self.root / f"{cid}.wav"), "wb") as wav:
                wav.setparams((1, 2, 16000, 0, "NONE", "not compressed")); wav.writeframes(b"\0\0" * 16000)
            audio = ev.audio_info(self.root / f"{cid}.wav")
            cases.append({"id": cid, "title": cid, "audio": f"{cid}.wav", "start_seconds": 0,
                          "end_seconds": 1, "frames": audio["frames"], "pcm_sha256": audio["pcm_sha256"],
                          "checks": [{"id": f"{cid}-fact", "categories": ["numbers"],
                                      "expected_zh": "今年为 2.6%", "reference_en": "2.6 percent this year"}]})
        self.corpus = {"schema_version": 1, "cases": cases}
        ev.write_json(self.corpus_path, self.corpus)

    def run_fixture(self, name="baseline", delta=0, final=True):
        out = self.root / name; out.mkdir()
        run = {"corpus_sha256": ev.digest(self.corpus_path), "protocol": ev.PROTOCOL,
               "variant": name, "engine": "local", "app_version": "test", "app_build": "1",
               "os": "test", "os_build": "1", "machine": "arm64", "hardware": "test",
               "cases": [{"id": c["id"], "status": "completed"} for c in self.corpus["cases"]]}
        ev.write_json(out / "run.json", run)
        for case in self.corpus["cases"]:
            folder = out / case["id"]; folder.mkdir()
            text = "今年通胀为 2.6%"
            segment = {"origin": "system", "source": "2.6 percent this year", "translation": text}
            (folder / "archive.plist").write_bytes(plistlib.dumps({"segments": [segment]}))
            (folder / "archive.md").write_text(text)
            ev.write_json(folder / "status.json", {"stage": "completed", "resourcesReleased": True, "sentFrames": 25})
            audit = {"ended": True, "mdHasEverySourceAndTranslation": True,
                     "system": {"sourceEventsEqualArchive": True, "translationEventsEqualArchive": True,
                                "segments": 1, "partial": 0}, "microphone": {"segments": 0}}
            ev.write_json(folder / "archive-audit.json", audit)
            playback = {"start_wall": 100, "duration_seconds": 1, "launch_bracket_ms": 2,
                        "wall_clock_drift_seconds": 0, "finish_marker_wall": 109}
            ev.write_json(folder / "playback.json", playback)
            event = {"kind": "caption-update", "origin": "system", "time": 102 + delta,
                     "text": text, "translationFinal": final}
            (folder / "events.ndjson").write_text(json.dumps(event) + "\n")
        ev.make_review(self.corpus_path, out)
        return out

    def finish_review(self, out, verdict="correct", evidence="今年通胀为 2.6%"):
        review = ev.read_json(out / "review.json")
        review.update(reviewer="test reviewer", reviewed_utc="2026-11-13T00:00:00Z")
        for case in review["cases"]:
            case["checks"][0].update(verdict=verdict, evidence=evidence, note="Checked reference relation")
        ev.write_json(out / "review.json", review)

    def rebind(self, out):
        review = ev.read_json(out / "review.json")
        review["evidence_sha256"] = ev.evidence_fingerprint(out, self.corpus)
        ev.write_json(out / "review.json", review)

    def test_exact_audio_hash_required(self):
        ev.load_corpus(self.corpus_path)
        path = self.root / "case-0.wav"
        with wave.open(str(path), "wb") as wav:
            wav.setparams((1, 2, 16000, 0, "NONE", "not compressed")); wav.writeframes(b"\1\0" * 16000)
        with self.assertRaisesRegex(ValueError, "Audio changed"):
            ev.load_corpus(self.corpus_path)

    def test_missing_fifth_sample_rejected(self):
        self.corpus["cases"].pop(); ev.write_json(self.corpus_path, self.corpus)
        with self.assertRaisesRegex(ValueError, "five"):
            ev.load_corpus(self.corpus_path, audio=False)

    def test_unreviewed_is_not_zero_error_score(self):
        out = self.run_fixture()
        report = ev.score_run(self.corpus_path, out)
        self.assertFalse(report["review_complete"])
        self.assertEqual(report["quality"]["all"]["pending"], 5)
        self.assertIsNone(report["quality"]["all"]["correct_rate"])

    def test_omitted_facts_keep_fixed_denominator(self):
        out = self.run_fixture(); self.finish_review(out, "omitted", "")
        report = ev.score_run(self.corpus_path, out)
        self.assertEqual(report["quality"]["all"]["total"], 5)
        self.assertEqual(report["quality"]["numbers"]["omission_rate"], 1)
        self.assertEqual(report["quality"]["all"]["correct_rate"], 0)

    def test_rewrites_ignore_growth_and_prefer_displayed_text(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            def write(kind, texts):
                rows = [dict(kind=kind, origin="system", id="a", text=t) for t in texts]
                (out / "events.ndjson").write_text("\n".join(json.dumps(r) for r in rows))
            write("caption-update", ["我们需要。", "我们需要数据", "他们需要数据"])
            self.assertEqual(ev.rewrites(out), {"basis": "drafts", "changes": 2, "rewrites": 1, "erased_characters": 6})
            write("caption-display", ["我们需要", "我们需要数据"])
            self.assertEqual(ev.rewrites(out), {"basis": "displayed", "changes": 1, "rewrites": 0, "erased_characters": 0})

    def test_wrong_number_is_incorrect_not_omitted(self):
        out = self.run_fixture(); self.finish_review(out, "incorrect")
        report = ev.score_run(self.corpus_path, out)
        self.assertEqual(report["quality"]["numbers"]["incorrect"], 5)
        self.assertEqual(report["quality"]["numbers"]["omitted"], 0)

    def test_evidence_must_be_verbatim(self):
        out = self.run_fixture(); self.finish_review(out, evidence="今年通胀为 26%")
        with self.assertRaisesRegex(ValueError, "verbatim"):
            ev.score_run(self.corpus_path, out)

    def test_cannot_rewrite_reference_in_review(self):
        out = self.run_fixture(); self.finish_review(out)
        review = ev.read_json(out / "review.json")
        review["cases"][0]["checks"][0]["expected_zh"] = "26%"
        ev.write_json(out / "review.json", review)
        with self.assertRaisesRegex(ValueError, "frozen"):
            ev.score_run(self.corpus_path, out)

    def test_unsupported_addition_requires_real_output_evidence(self):
        out = self.run_fixture(); self.finish_review(out)
        review = ev.read_json(out / "review.json")
        review["cases"][0]["unsupported_additions"] = [{"evidence": "invented quote", "note": "unsupported"}]
        ev.write_json(out / "review.json", review)
        with self.assertRaisesRegex(ValueError, "Unsupported addition"):
            ev.score_run(self.corpus_path, out)

    def test_modified_evidence_invalidates_review(self):
        out = self.run_fixture(); self.finish_review(out)
        (out / "case-0/archive.md").write_text("changed")
        with self.assertRaisesRegex(ValueError, "evidence changed"):
            ev.score_run(self.corpus_path, out)

    def test_missing_run_is_not_dropped(self):
        out = self.run_fixture(); self.finish_review(out)
        run = ev.read_json(out / "run.json"); run["cases"].pop(); ev.write_json(out / "run.json", run)
        self.rebind(out)
        with self.assertRaisesRegex(ValueError, "all five"):
            ev.score_run(self.corpus_path, out)

    def test_empty_final_latency_is_null_not_zero(self):
        out = self.run_fixture(final=False)
        report = ev.score_run(self.corpus_path, out)
        metric = report["latency_summary"]["last_final_after_clip_end_seconds"]
        self.assertEqual(metric["measured"], 0); self.assertIsNone(metric["median"])

    def test_timing_uses_fixed_media_clock(self):
        out = self.run_fixture()
        timing = ev.timings(out / "case-0")
        self.assertEqual(timing["first_chinese_seconds"], 2)
        self.assertEqual(timing["last_final_after_clip_end_seconds"], 1)

    def test_first_chinese_skips_short_and_other_channel_text(self):
        out = self.run_fixture(); folder = out / "case-0"
        events = [dict(kind="caption-update", origin=origin, text=text, time=clock, translationFinal=False)
                  for origin, text, clock in [("system", "", 100), ("microphone", "我有一个问题", 101),
                                              ("system", "你好", 102), ("system", "你好世界和平", 103)]]
        (folder / "events.ndjson").write_text("\n".join(json.dumps(e) for e in events))
        self.assertEqual(ev.timings(folder)["first_chinese_seconds"], 3)

    def test_comparison_requires_complete_reviews(self):
        left, right = self.run_fixture(), self.run_fixture("candidate")
        self.finish_review(left)
        with self.assertRaisesRegex(ValueError, "complete evidence"):
            ev.compare(self.corpus_path, left, right)

    def test_comparison_preserves_quality_and_reports_delta(self):
        left, right = self.run_fixture(), self.run_fixture("candidate", delta=.5)
        self.finish_review(left); self.finish_review(right, "incorrect")
        report = ev.compare(self.corpus_path, left, right)
        self.assertEqual(report["quality_delta"]["all"]["correct"], -5)
        self.assertEqual(report["cases"][0]["latency_delta_seconds"]["first_chinese_seconds"], .5)
        self.assertFalse(report["cases"][0]["both_fully_correct"])

    def test_net_zero_score_still_exposes_fact_regression(self):
        left, right = self.run_fixture(), self.run_fixture("candidate")
        self.finish_review(left); self.finish_review(right)
        for folder, index in ((left, 0), (right, 1)):
            review = ev.read_json(folder / "review.json")
            review["cases"][index]["checks"][0]["verdict"] = "incorrect"
            ev.write_json(folder / "review.json", review)
        report = ev.compare(self.corpus_path, left, right)
        self.assertEqual(report["quality_delta"]["all"]["correct"], 0)
        self.assertEqual(report["regressions"], ["case-1-fact"])
        self.assertEqual(report["improvements"], ["case-0-fact"])
        self.assertEqual(len(report["fact_changes"]), 2)

    def test_different_playback_protocol_blocks_comparison(self):
        left, right = self.run_fixture(), self.run_fixture("candidate")
        self.finish_review(left); self.finish_review(right)
        run = ev.read_json(right / "run.json")
        run["protocol"]["post_playback_seconds"] = 20
        ev.write_json(right / "run.json", run); self.rebind(right)
        with self.assertRaisesRegex(ValueError, "protocols differ"):
            ev.compare(self.corpus_path, left, right)

    def test_archive_failure_blocks_comparison(self):
        left, right = self.run_fixture(), self.run_fixture("candidate")
        self.finish_review(left); self.finish_review(right)
        path = right / "case-0/archive-audit.json"
        audit = ev.read_json(path); audit["mdHasEverySourceAndTranslation"] = False; ev.write_json(path, audit)
        self.rebind(right)
        with self.assertRaisesRegex(ValueError, "successful cases"):
            ev.compare(self.corpus_path, left, right)

    def test_partial_translation_is_quality_evidence_not_dropped(self):
        out = self.run_fixture(); self.finish_review(out, "omitted", "")
        path = out / "case-0/archive-audit.json"
        audit = ev.read_json(path); audit["system"]["partial"] = 1; ev.write_json(path, audit)
        self.rebind(out)
        report = ev.score_run(self.corpus_path, out)
        self.assertTrue(report["infrastructure_pass"])
        self.assertEqual(report["cases"][0]["partial_segments"], 1)
        self.assertEqual(report["quality"]["all"]["total"], 5)

    def test_caption_before_playback_marks_contaminated_run(self):
        out = self.run_fixture(delta=-4); self.finish_review(out)
        report = ev.score_run(self.corpus_path, out)
        self.assertFalse(report["infrastructure_pass"])

    def test_no_capture_frames_cannot_pass(self):
        out = self.run_fixture(); self.finish_review(out)
        path = out / "case-0/status.json"
        status = ev.read_json(path); status["sentFrames"] = 0; ev.write_json(path, status)
        self.rebind(out)
        self.assertFalse(ev.score_run(self.corpus_path, out)["infrastructure_pass"])


if __name__ == "__main__":
    unittest.main()
