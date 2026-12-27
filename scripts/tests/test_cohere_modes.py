"""No GPU or third-party packages needed. Exercise routing through the bundled worker."""
import importlib.util
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


def load_worker():
    source = Path(__file__).resolve().parents[2] / "native/Resources/cohere_asr.py"
    spec = importlib.util.spec_from_file_location("cohere_asr", source)
    module = importlib.util.module_from_spec(spec)
    with patch.object(sys, "stdout", sys.stdout):
        spec.loader.exec_module(module)
    return module


class CohereModeTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "nano").mkdir()
        self.worker = load_worker()
        self.mx = Mock()
        self.np = Mock()
        self.np.frombuffer.return_value.astype.return_value.__truediv__ = Mock(return_value=[0.] * 16000)
        self.loaded = {}

    def load(self, path, strict):
        self.assertTrue(strict)
        self.assertNotIn(path.name, self.loaded)
        model = self.loaded[path.name] = Mock()
        model.generate.return_value = SimpleNamespace(text=path.name)
        return model

    def decode(self, channels):
        model = self.worker.load_nano(self.root, self.load, self.mx, self.np)
        self.assertEqual(model.generate.call_count, 1)
        self.worker.emit = Mock()
        with patch.dict(sys.modules, {"numpy": self.np, "mlx": SimpleNamespace(core=self.mx), "mlx.core": self.mx}):
            for key in channels:
                stream = self.worker.Utterance(key, model)
                stream.audio = bytearray(32000)
                stream.offset = stream.speech = 32000
                stream.loudest = 1e6
                stream.decode(False)
                stream.finish()
        return [(call.args[0], call.args[1], call.kwargs["text"]) for call in self.worker.emit.call_args_list]

    def test_nano_redecodes_final_without_full_directory(self):
        self.assertEqual(self.decode(["system"]), [("system", "preview", "nano"), ("system", "final", "nano")])
        self.assertEqual(list(self.loaded), ["nano"])
        self.assertEqual(self.loaded["nano"].generate.call_count, 3)

    def test_both_streams_use_one_nano_even_with_legacy_weights(self):
        (self.root / "full").mkdir()
        keys = ["system", "microphone"]
        self.assertEqual(self.decode(keys), [(key, event, "nano") for key in keys for event in ("preview", "final")])
        self.assertEqual(list(self.loaded), ["nano"])
        self.assertEqual(self.loaded["nano"].generate.call_count, 5)

    def test_missing_nano_never_uses_full(self):
        (self.root / "nano").rename(self.root / "full")
        with self.assertRaises(FileNotFoundError):
            self.decode(["system"])
        self.assertFalse(self.loaded)

    def test_only_english_and_mandarin_are_requested_including_warmup(self):
        self.decode(["system", "microphone"])
        languages = [call.kwargs["language"] for call in self.loaded["nano"].generate.call_args_list]
        self.assertEqual(languages, ["en"] * 5)

    def test_each_channel_tracks_its_own_bilingual_context(self):
        model = Mock()
        model.generate.side_effect = [SimpleNamespace(text=t) for t in
                                      ["我们下周见", "See you soon", "预算是 USD 50", "Please confirm.", "Thanks"]]
        self.worker.emit = Mock()
        mic = self.worker.Utterance("mic", model)
        system = self.worker.Utterance("system", model)
        with patch.dict(sys.modules, {"numpy": self.np, "mlx": SimpleNamespace(core=self.mx), "mlx.core": self.mx}):
            for channel, final in [(mic, False), (system, False), (mic, True), (mic, False), (mic, True)]:
                channel.decode(final)
        self.assertEqual([call.kwargs["language"] for call in model.generate.call_args_list],
                         ["en", "en", "zh", "zh", "en"])
        self.assertEqual(self.worker.emit.call_args_list[2].kwargs["text"], "预算是 USD 50")

    def test_language_switch_ignores_stray_han_and_uses_both_hints(self):
        model = Mock()
        stream = self.worker.Utterance("mic", model)
        model.generate.side_effect = [SimpleNamespace(text=t) for t in
                                      ["Confirm 一", "好", "请确认", "请看 roadmap", "Please review 一", "OK"]]
        self.worker.emit = Mock()
        with patch.dict(sys.modules, {"numpy": self.np, "mlx": SimpleNamespace(core=self.mx), "mlx.core": self.mx}):
            for _ in range(6):
                stream.decode(False)
        self.assertEqual([c.kwargs["language"] for c in model.generate.call_args_list],
                         ["en", "en", "en", "zh", "zh", "en"])

    def test_empty_final_withdraws_only_its_preview_and_next_utterance_survives(self):
        model = Mock()
        model.generate.side_effect = [SimpleNamespace(text=t) for t in ["Wait", "...", "", "Approved"]]
        stream = self.worker.Utterance("mic", model)
        self.worker.emit = Mock()
        with patch.dict(sys.modules, {"numpy": self.np, "mlx": SimpleNamespace(core=self.mx), "mlx.core": self.mx}):
            stream.offset = 32000
            for index in range(3):
                stream.audio = bytearray(32000)
                stream.offset += 32000
                stream.speech = 32000
                stream.loudest = 1e6
                if index == 0:
                    stream.decode(False)
                stream.finish()
        self.assertEqual(self.worker.emit.call_args_list, [
            call("mic", "preview", text="Wait", start=1000, end=2000),
            call("mic", "withdraw", start=1000, end=2000),
            call("mic", "final", text="Approved", start=3000, end=4000),
        ])

    def test_backlog_skips_previews_but_never_a_final(self):
        import types
        class Samples(list):
            def astype(self, _): return self
        np = types.SimpleNamespace(frombuffer=lambda *a, **k: Samples([1000] * 320), dot=lambda a, b: 1e9, float32=float)
        for behind, previews in [(False, True), (True, False)]:
            stream = self.worker.Utterance("system", Mock())
            stream.behind = lambda value=behind: value
            calls = []
            stream.decode = lambda final, hold=False: calls.append(final)
            with patch.dict(sys.modules, {"numpy": np}):
                stream.feed(bytes(self.worker.Utterance.frame * 100))
            self.assertEqual(False in calls, previews)
            stream.finish()
            self.assertIn(True, calls)

    def endpoint_fixture(self, levels, origin=None):
        class Frame:
            def __init__(self, samples): self.samples = samples
            def __len__(self): return len(self.samples) // 2
            def astype(self, _): return self
        np = SimpleNamespace(frombuffer=lambda p, **kw: Frame(p),
                             dot=lambda a, b: int.from_bytes(a.samples[:2], "little") ** 2 * len(a),
                             float32=float)
        stream = self.worker.Utterance("system", Mock(), origin)
        finals = []
        def decode(final, hold=False):
            if final:
                finals.append((stream.offset, bytes(stream.audio)))
        stream.decode = decode
        raw = b"".join(level.to_bytes(2, "little") * 320 for level in levels)
        with patch.dict(sys.modules, {"numpy": np}):
            for pos in range(0, len(raw), 2560):
                stream.feed(raw[pos:pos + 2560])
            stream.finish()
        self.assertEqual(stream.offset, len(raw))
        return raw, finals

    def test_room_tone_separates_phrases_without_losing_quiet_speech(self):
        _, finals = self.endpoint_fixture([2100] * 150 + [160] * 35 + [2000] * 60)
        self.assertEqual(len(finals), 2)
        raw, finals = self.endpoint_fixture([135] * 300)
        self.assertEqual(finals, [(len(raw), raw)])
        raw, finals = self.endpoint_fixture([0] * 200 + [135] * 30)
        self.assertEqual(finals, [(len(raw), raw[-42 * 640:])])

    def test_continuous_speech_splits_on_a_dip_and_preserves_every_sample(self):
        raw, finals = self.endpoint_fixture([2000] * 855 + [400] * 4 + [2000] * 120)
        self.assertEqual([end for end, _ in finals], [857 * 640, len(raw)])
        self.assertEqual(b"".join(data for _, data in finals), raw)
        raw, finals = self.endpoint_fixture([2000] * 1840)
        self.assertEqual([end for end, _ in finals], [900 * 640, 1800 * 640, len(raw)])
        self.assertEqual(b"".join(data for _, data in finals), raw)

    def test_very_quiet_meeting_sound_is_heard_but_steady_noise_is_not(self):
        # About 2 % of a normal level, with the short gaps of real speech.
        speech = ([0] * 3 + [40] * 12) * 8
        raw, finals = self.endpoint_fixture([0] * 100 + speech + [0] * 40, "system")
        self.assertEqual(len(finals), 1)
        self.assertGreaterEqual(len(finals[0][1]), len(speech) * 640)
        # Loudspeaker residue in the microphone keeps the fixed floor.
        self.assertEqual(self.endpoint_fixture([0] * 100 + speech, "microphone")[1], [])
        self.assertEqual(self.endpoint_fixture([0] * 100 + speech)[1], [])
        # A hum from the start is never speech. One that begins suddenly stops
        # counting as soon as the window holds nothing quieter.
        self.assertEqual(self.endpoint_fixture([90] * 500, "system")[1], [])
        _, finals = self.endpoint_fixture([0] * 100 + [90] * 1000, "system")
        self.assertEqual(len(finals), 1)
        self.assertLess(len(finals[0][1]) // 640, 150)

    def test_adaptive_floor_never_hears_less_than_before(self):
        levels = [2100] * 150 + [160] * 35 + [2000] * 60 + [0] * 60 + [135] * 90
        fixed, adaptive = (self.endpoint_fixture(levels, origin)[1] for origin in (None, "system"))
        self.assertEqual(fixed, adaptive)
        self.assertEqual(self.endpoint_fixture([135] * 300, "system")[1], self.endpoint_fixture([135] * 300)[1])

    def test_faint_noise_shows_no_lone_word_before_its_end(self):
        model = Mock()
        stream = self.worker.Utterance("system", model, "system")
        self.worker.emit = Mock()
        with patch.dict(sys.modules, {"numpy": self.np, "mlx": SimpleNamespace(core=self.mx), "mlx.core": self.mx}):
            for loudest, final, text in [(80 ** 2, False, "Yeah."), (80 ** 2, False, "Yeah, we can hear"), (80 ** 2, False, "好的我们开始"),
                                         (120 ** 2, False, "Yeah."), (80 ** 2, True, "Yes.")]:
                stream.audio = bytearray(32000)
                stream.offset += 32000
                stream.loudest = loudest
                model.generate.return_value = SimpleNamespace(text=text, segments=None)
                stream.decode(final)
        self.assertEqual([(c.args[1], c.kwargs["text"]) for c in self.worker.emit.call_args_list],
                         [("preview", "Yeah, we can hear"), ("preview", "好的我们开始"), ("preview", "Yeah."), ("final", "Yes.")])

    def test_one_or_two_words_show_at_once_and_are_checked_again_soon(self):
        def previews(text):
            class Frame:
                def __init__(self, samples): self.samples = samples
                def __len__(self): return len(self.samples) // 2
                def astype(self, _): return self
                def __truediv__(self, _): return self
            np = SimpleNamespace(frombuffer=lambda p, **kw: Frame(bytes(p)), float32=float, dot=lambda a, b: 4e6 * len(a))
            model, ends = Mock(), []
            model.generate.side_effect = lambda samples, **_: (ends.append(len(samples) // 16), SimpleNamespace(text=text, segments=None))[1]
            self.worker.emit = Mock()
            stream = self.worker.Utterance("system", model, "system")
            with patch.dict(sys.modules, {"numpy": np, "mlx": SimpleNamespace(core=self.mx), "mlx.core": self.mx}):
                stream.feed((2000).to_bytes(2, "little") * 320 * 90)
            return ends, self.worker.emit.call_args_list
        ends, shown = previews("Amen.")
        self.assertEqual([b - a for a, b in zip(ends, ends[1:])], [240] * (len(ends) - 1))
        self.assertEqual([c.kwargs["text"] for c in shown], ["Amen."])
        ends, _ = previews("That seems totally great")
        self.assertEqual([b - a for a, b in zip(ends, ends[1:])], [480] * (len(ends) - 1))

    # MARK: Unfinished sentences

    def test_only_english_that_stops_midway_counts_as_unfinished(self):
        for text in ["We are running that as a pilot in the", "I want the designer to be part of.",
                     "And, um, that it was, uh.", "So,", "Will you add these to?",
                     "I just don't want to take, uh", "Nuclear is fine, um.", "The only, um..."]:
            self.assertEqual(self.worker.unfinished(text), 2, text)
        for text in ["It fell to 1.3% in the first quarter,", "We expect that this year", "And then..."]:
            self.assertEqual(self.worker.unfinished(text), 1, text)
        for text in ["We ship on Friday.", "Thanks, Tao. Um.", "Um.", "Is that right?", "我们下周再看", "好的，the", ""]:
            self.assertEqual(self.worker.unfinished(text), 0, text)

    def paused(self, levels, results, loudest=None):
        """Loud and silent 20 ms frames against prepared texts for each decode at a pause."""
        class Frame:
            def __init__(self, samples): self.samples = samples
            def __len__(self): return len(self.samples) // 2
            def astype(self, _): return self
            def __truediv__(self, _): return self
        np = SimpleNamespace(frombuffer=lambda p, **kw: Frame(bytes(p)), float32=float,
                             dot=lambda a, b: int.from_bytes(a.samples[:2], "little") ** 2 * len(a))
        model = Mock()
        model.generate.side_effect = [SimpleNamespace(text=t, segments=None) for t in results]
        self.worker.emit = Mock()
        stream = self.worker.Utterance("system", model, "system")
        stream.behind = lambda: True  # no previews while speaking
        with patch.dict(sys.modules, {"numpy": np, "mlx": SimpleNamespace(core=self.mx), "mlx.core": self.mx}):
            stream.feed(b"".join(level.to_bytes(2, "little") * 320 for level in levels))
        self.assertEqual(model.generate.call_count, len(results))
        return [(c.args[1], c.kwargs.get("text"), c.kwargs["start"], c.kwargs["end"]) for c in self.worker.emit.call_args_list]

    def test_pause_in_the_middle_of_a_sentence_keeps_it_whole(self):
        events = self.paused([2000] * 100 + [0] * 40 + [2000] * 100 + [0] * 40,
                             ["It is a pilot in the", "It is a pilot in the design team."])
        self.assertEqual(events, [("preview", "It is a pilot in the", 0, 2560),
                                  ("final", "It is a pilot in the design team.", 0, 5360)])

    def test_unfinished_sentence_ends_without_another_decode_when_nobody_goes_on(self):
        events = self.paused([2000] * 100 + [0] * 80, ["It is a pilot in the"])
        self.assertEqual(events, [("preview", "It is a pilot in the", 0, 2560),
                                  ("final", "It is a pilot in the", 0, 2560)])

    def test_a_later_result_replaces_the_one_that_was_waiting(self):
        stream = self.worker.Utterance("system", Mock(), "system")
        stream.held = ("old text in the", dict(start=0, end=1), 0)
        stream.audio, stream.offset, stream.speech = bytearray(32000), 32000, 0
        stream.model.generate.return_value = SimpleNamespace(text="Then we go on", segments=None)
        self.worker.emit = Mock()
        with patch.dict(sys.modules, {"numpy": self.np, "mlx": SimpleNamespace(core=self.mx), "mlx.core": self.mx}):
            stream.decode(False)
        self.assertIsNone(stream.held)

    def test_long_sentence_waits_only_after_a_dangling_word(self):
        long = [2000] * 420 + [0] * 30  # 8.4 s, then a normal pause
        self.assertEqual([e for e, *_ in self.paused(long, ["It fell in the first quarter,"])], ["final"])
        self.assertEqual([e for e, *_ in self.paused(long, ["It fell in the"])], ["preview"])

    def test_finished_sentence_does_not_wait(self):
        events = self.paused([2000] * 100 + [0] * 30, ["It is a pilot."])
        self.assertEqual(events, [("final", "It is a pilot.", 0, 2560)])

    # MARK: Finished sentences

    def committed(self, results):
        """Feed prepared (text, seconds per word) results to previews of six seconds of sound."""
        model = Mock()
        def generate(samples, word_timestamps, **_):
            text, pace = results.pop(0)
            words = [dict(word=" " + w, start=i * pace, end=(i + .5) * pace) for i, w in enumerate(text.split())]
            self.timed.append(word_timestamps)
            return SimpleNamespace(text=text, segments=[dict(words=words)] if word_timestamps else None)
        model.generate.side_effect = generate
        self.timed = []
        self.worker.emit = Mock()
        stream = self.worker.Utterance("system", model, "system")
        stream.audio = bytearray(6 * 32000)
        stream.offset = 10 * 32000
        stream.speech = 6 * 32000
        with patch.dict(sys.modules, {"numpy": self.np, "mlx": SimpleNamespace(core=self.mx), "mlx.core": self.mx}):
            while results:
                stream.decode(False)
        return stream, [(c.args[1], c.kwargs["text"], c.kwargs["start"], c.kwargs["end"])
                        for c in self.worker.emit.call_args_list]

    def test_sentence_is_finished_only_after_two_results_agree(self):
        first = "Prices rose again. We expect that"
        second = "Prices rose again. We expect that to change"
        stream, events = self.committed([(first, .5), (second, .5), (second + " soon", .5)])
        # The third word ends at 1.25 s and the next one starts at 1.5 s.
        cut = 4000 + 1375
        self.assertEqual(events, [
            ("preview", first, 4000, 10000),
            ("final", "Prices rose again.", 4000, cut),
            ("preview", "We expect that to change", cut, 10000),
            ("preview", second + " soon", cut, 10000),
        ])
        self.assertEqual(self.timed, [False, True, False])
        self.assertEqual(len(stream.audio), (10000 - cut) * 32)
        self.assertLessEqual(stream.speech, len(stream.audio))

    def test_changed_or_doubtful_sentence_ends_are_left_alone(self):
        cases = [
            # The full stop moved, so the recognizer was not sure about it.
            ("Growth was 2. Point seven percent", "Growth was 2.7 percent. That is what we"),
            # Titles, initials and abbreviations.
            ("I spoke with Dr. Smith about it", "I spoke with Dr. Smith about it today"),
            ("I spoke with J. Smith about it", "I spoke with J. Smith about it today"),
            ("It moved to the U.S. Market in May", "It moved to the U.S. Market in May too"),
            # Too little of the next sentence.
            ("It is done. We expect", "It is done. We expect"),
            # No word boundaries.
            ("预算已经确认。下午开会。", "预算已经确认。下午开会。请大家准时"),
        ]
        for before, after in cases:
            _, events = self.committed([(before, .5), (after, .5)])
            self.assertEqual({event for event, *_ in events}, {"preview"}, after)

    def test_unusable_word_times_fall_back_to_the_pause(self):
        text = "Prices rose again. We expect that to change"
        _, events = self.committed([(text, .5), (text + " soon", 5)])  # past the end of the sound
        self.assertEqual({event for event, *_ in events}, {"preview"})
        with patch.object(self.worker.Utterance, "commit", side_effect=lambda t, e, s: t) as commit:
            self.committed([(text, .5), (text + " soon", .5)])
            commit.assert_called_once()

    def test_worker_passes_the_origin_of_each_stream(self):
        self.worker.emit = Mock()
        self.worker.Utterance = Mock(return_value=Mock())
        model = Mock()
        self.worker.serve(model, iter([json.dumps(dict(id="a", op="open", origin="system")),
                                       json.dumps(dict(id="b", op="open", origin="microphone")),
                                       json.dumps(dict(id="c", op="open"))]))
        self.assertEqual(self.worker.Utterance.call_args_list,
                         [call("a", model, "system"), call("b", model, "microphone"), call("c", model, None)])

    def test_command_queue_reports_backlog(self):
        commands = self.worker.Commands([])
        self.assertFalse(commands.behind())
        for _ in range(self.worker.Commands.late + 1):
            commands.inbox.put("x")
        self.assertTrue(commands.behind())

    def test_delayed_packets_after_cancel_or_finish_leave_other_channel_intact(self):
        self.worker.emit = Mock()
        mic, system = Mock(), Mock()
        self.worker.Utterance = Mock(side_effect=[mic, system])
        commands = [("mic", "open"), ("system", "open"), ("mic", "cancel"),
                    ("mic", "pcm"), ("mic", "finish"), ("mic", "cancel"),
                    ("system", "pcm"), ("system", "finish"), ("system", "finish")]
        self.worker.serve(Mock(), (json.dumps(dict(id=k, op=op, data="AQI=")) for k, op in commands))
        self.assertEqual(mic.method_calls, [])
        self.assertEqual(system.method_calls, [call.feed(b"\x01\x02"), call.finish()])
        self.assertEqual(self.worker.emit.call_args_list, [
            call("mic", "ready"), call("system", "ready"), call("system", "done")
        ])

    def test_decode_error_is_isolated_and_does_not_disclose_raw_exception(self):
        self.worker.emit = Mock()
        mic, system = Mock(), Mock()
        mic.feed.side_effect = RuntimeError("do not echo private data")
        self.worker.Utterance = Mock(side_effect=[mic, system])
        commands = [("mic", "open"), ("system", "open"), ("mic", "pcm"), ("mic", "finish"),
                    ("system", "pcm"), ("system", "finish")]
        self.worker.serve(Mock(), (json.dumps(dict(id=k, op=op, data="AQI=")) for k, op in commands))
        self.assertEqual(self.worker.emit.call_args_list, [
            call("mic", "ready"), call("system", "ready"), call("mic", "error", reason="RuntimeError"),
            call("system", "done")
        ])
        mic.finish.assert_not_called()
        system.finish.assert_called_once()

    def test_reader_drains_pipe_during_inference_and_finish_follows_pcm(self):
        self.worker.emit = Mock()
        stream = Mock()
        self.worker.Utterance = Mock(return_value=stream)
        decoding = threading.Event()
        read_ahead = threading.Event()
        main_thread = threading.get_ident()

        def lines():
            yield json.dumps(dict(id="mic", op="open"))
            yield json.dumps(dict(id="mic", op="pcm", data="AQI="))
            if not decoding.wait(timeout=2):
                raise RuntimeError("decoder failed to consume the first packet")
            yield json.dumps(dict(id="mic", op="pcm", data="AwQ="))
            yield json.dumps(dict(id="mic", op="finish"))
            read_ahead.set()

        def decode(packet):
            self.assertEqual(threading.get_ident(), main_thread)
            decoding.set()
            self.assertTrue(read_ahead.wait(timeout=2))

        stream.feed.side_effect = decode
        self.worker.serve(Mock(), lines())
        self.assertEqual(stream.method_calls, [call.feed(b"\x01\x02"), call.feed(b"\x03\x04"), call.finish()])
        self.assertEqual(self.worker.emit.call_args_list, [call("mic", "ready"), call("mic", "done")])
