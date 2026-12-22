"""Offline TalkFloat ASR. One MLX worker, independent clocks per audio stream."""
import base64
import json
import os
from pathlib import Path
import queue
import sys
import threading

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"

# Third-party status output must never be mistaken for the JSON reply stream.
replies = sys.stdout
sys.stdout = sys.stderr


def emit(stream, event, **fields):
    print(json.dumps(dict(id=stream, event=event, **fields), ensure_ascii=False),
          file=replies, flush=True)


class Utterance:
    # 16 kHz signed PCM. Pre-roll protects the first consonant after a pause.
    frame = 640
    pre_roll = 240 * 32

    def __init__(self, stream, model):
        self.stream = stream
        # Replaced by serve. Previews are skipped while audio is waiting.
        self.behind = lambda: False
        self.model = model
        self.offset = 0
        # MLX accepts one language hint, not a list. Keep the last hint on
        # this channel only. Both prompts can still produce code-switched text.
        self.language = "en"
        self.reset()

    def reset(self):
        self.audio = bytearray()
        self.speech = 0
        self.silence = 0
        self.next_preview = 800
        self.previous = ""

    def decode(self, final):
        import numpy as np
        import mlx.core as mx

        samples = np.frombuffer(self.audio, dtype="<i2").astype(np.float32) / 32768
        result = self.model.generate(samples, sample_rate=16000, language=self.language,
                                     transcript_mode="verbatim", word_timestamps=False,
                                     max_tokens=min(400, 48 + len(samples) // 520))
        mx.synchronize()
        text = result.text.strip()
        timing = dict(start=(self.offset - len(self.audio)) // 32, end=self.offset // 32)
        if not any(c.isalnum() for c in text):
            if final and self.previous:
                # A tentative caption for noise should disappear without
                # discarding the surrounding conversation.
                emit(self.stream, "withdraw", **timing)
            return
        # A stray character or an English name alone is weak evidence for
        # switching a mixed utterance. Keep the last hint near the boundary.
        han = sum("\u3400" <= c <= "\u9fff" for c in text)
        latin = sum(c.isascii() and c.isalpha() for c in text)
        if han >= 2 and latin <= 3 * han:
            self.language = "zh"
        elif latin > 4 * han:
            self.language = "en"
        if not final and text == self.previous:
            return
        self.previous = text
        emit(self.stream, "final" if final else "preview", text=text, **timing)

    def finish(self):
        if self.speech >= 120 * 32:
            self.decode(True)
        self.reset()

    def feed(self, packet):
        import numpy as np

        for index in range(0, len(packet), self.frame):
            part = packet[index:index + self.frame]
            samples = np.frombuffer(part, dtype="<i2").astype(np.float32)
            voiced = np.dot(samples, samples) > 100 ** 2 * len(samples)
            self.offset += len(part)
            self.audio.extend(part)
            if voiced:
                self.speech += len(part)
                self.silence = 0
            else:
                self.silence += len(part)
            if not self.speech:
                del self.audio[:-self.pre_roll]
                continue
            duration = len(self.audio) // 32
            # Bound decoding cost during continuous speech. Prefer a short pause
            # near the limit, even when it is too short for a normal endpoint.
            if self.silence >= 480 * 32 or duration >= 12000 or (
                    duration >= 8000 and self.silence >= 160 * 32):
                self.finish()
            elif duration >= self.next_preview and self.speech >= 220 * 32 and voiced:
                # Finals always run. Skipping a preview is how a slow Mac catches up.
                if not self.behind():
                    self.decode(False)
                self.next_preview = duration + (640 if duration < 4000 else 800)


def load_nano(root, load, mx, np):
    model = load((root / "nano").resolve(strict=True), strict=True)
    mx.eval(model.parameters())
    mx.synchronize()
    silence = np.zeros(16000, dtype=np.float32)
    model.generate(silence, sample_rate=16000, language="en",
                   transcript_mode="verbatim", word_timestamps=False, max_tokens=4)
    mx.synchronize()
    return model


class Commands:
    # About one second of one-channel audio waiting behind the decoder.
    late = 12

    def __init__(self, lines):
        self.inbox = queue.Queue(maxsize=64)
        self.lines = lines

    def behind(self):
        return self.inbox.qsize() > self.late

    def __iter__(self):
        return read_commands(self.lines, self.inbox)


def read_commands(lines, inbox):
    # Keep draining the pipe during a slow decode. The queue holds at most
    # 2.56 s of two-channel 80 ms packets, then backpressure reaches Swift.
    def read():
        try:
            for line in lines:
                inbox.put(line)
        except Exception as error:
            inbox.put(error)
        finally:
            inbox.put(None)

    reader = threading.Thread(target=read, name="TalkFloat-input", daemon=True)
    reader.start()
    while True:
        item = inbox.get()
        if item is None:
            reader.join()
            return
        if isinstance(item, Exception):
            raise item
        yield json.loads(item)


def serve(model, lines):
    # The main thread remains the only owner of the MLX model. Read commands
    # in order so finish drains all earlier PCM even after a slow generation.
    streams = {}
    commands = Commands(lines)
    for request in commands:
        key, op = request["id"], request["op"]
        if op == "open":
            streams[key] = Utterance(key, model)
            streams[key].behind = commands.behind
            emit(key, "ready")
        elif op == "cancel":
            streams.pop(key, None)
        elif op in ("pcm", "finish"):
            stream = streams.get(key)
            if stream is None:
                continue  # delayed PCM/finish for a cancelled channel
            try:
                if op == "finish":
                    streams.pop(key).finish()
                    emit(key, "done")
                else:
                    stream.feed(base64.b64decode(request["data"], validate=True))
            except Exception as error:
                streams.pop(key, None)
                emit(key, "error", reason=type(error).__name__)
        else:
            raise ValueError("Unknown command")


def run(root):
    import mlx.core as mx
    from mlx_audio.stt import load

    if mx.default_device() != mx.gpu:
        raise RuntimeError("Metal unavailable")
    mx.set_cache_limit(384 * 1024 * 1024)
    import numpy as np
    model = load_nano(root, load, mx, np)
    serve(model, sys.stdin.buffer)


if __name__ == "__main__":
    try:
        run(Path(sys.argv[1]))
    except Exception as error:
        emit("", "error", reason=type(error).__name__)
        sys.exit(1)
