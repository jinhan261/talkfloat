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
            stream.decode = calls.append
            with patch.dict(sys.modules, {"numpy": np}):
                stream.feed(bytes(self.worker.Utterance.frame * 100))
            self.assertEqual(False in calls, previews)
            stream.finish()
            self.assertIn(True, calls)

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
