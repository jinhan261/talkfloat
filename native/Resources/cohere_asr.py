"""Offline TalkFloat ASR. One MLX worker, independent clocks per audio stream."""
import base64
from collections import deque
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


# A dot after one of these does not end a sentence.
abbreviations = {
    "mr.", "mrs.", "ms.", "dr.", "prof.", "st.", "jr.", "sr.",
    "gen.", "sen.", "rep.", "gov.", "capt.", "lt.", "sgt.", "rev.",
    "vs.", "inc.", "ltd.", "corp.", "co.", "no.", "dept.", "approx.", "etc.",
    "u.s.", "u.k.", "e.g.", "i.e.", "a.m.", "p.m.",
}


def sentence_end(words):
    """Index of the last word of the newest sentence that is clearly over.

    Three more words must follow. The recognizer often puts a full stop after
    an unfinished sentence and takes it back as soon as it hears more.
    """
    for index in range(len(words) - 4, -1, -1):
        word, following = words[index], words[index + 1]
        initial = len(word) == 2 and word[0].isupper()
        if (word[-1] in ".?!" and not initial and word.lower() not in abbreviations
                and (following[0].isupper() or following[0].isdigit())):
            return index
    return None


# Nobody ends a sentence on one of these. The recognizer still puts a full stop
# after them when the speaker stops to think.
dangling = set("""a an the my our your their its and or but so because if that which who when while
    of to in on at for with from by about into than as is are was were be been i we they like just""".split())
hesitations = {"uh", "um", "uhm", "erm", "hmm"}


def unfinished(text):
    """How clearly English stops in the middle of a sentence: 0 no, 1 perhaps, 2 yes."""
    if sum("\u3400" <= c <= "\u9fff" for c in text) >= 2 or not text:
        return 0
    words = [word.strip(",.?!\u2026") for word in text.lower().split()]
    count = len(words)
    while words and words[-1] in hesitations:
        words.pop()
    if words and words[-1] in dangling:
        return 2
    # "It is fine, um." goes on. "Thanks, Tao. Um." starts something new.
    if 0 < len(words) < count and text.split()[len(words) - 1][-1] not in ".?!":
        return 2
    return int(text[-1] not in ".?!" or text.endswith("..."))


class Utterance:
    # 16 kHz signed PCM. Pre-roll protects the first consonant after a pause.
    frame = 640
    pre_roll = 240 * 32
    floor = 100 ** 2

    def __init__(self, stream, model, origin=None):
        self.stream = stream
        # Meeting sound is digital and can be very quiet, for example when the
        # volume inside a player is almost at zero. A microphone keeps the
        # fixed floor, or the rest of the loudspeaker sound becomes captions.
        self.adaptive = origin == "system"
        self.room = deque(maxlen=100)  # last 2 s, kept across utterances
        # Replaced by serve. Previews are skipped while audio is waiting.
        self.behind = lambda: False
        self.model = model
        self.offset = 0
        # MLX accepts one language hint, not a list. Keep the last hint on
        # this channel only. Both prompts can still produce code-switched text.
        self.language = "en"
        self.peak = 0.0
        self.reset()

    def reset(self):
        self.audio = bytearray()
        self.speech = 0
        self.loudest = 0.0
        self.quiet = 0
        self.next_preview = 560
        self.previous = ""
        self.recent_power = deque(maxlen=60)  # last 1.2 s of 20 ms frames
        self.held = None  # an unfinished sentence, waiting for its speaker
        self.short = False  # the last draft had only a word or two

    def decode(self, final, hold=False):
        """Returns True when a pause turned out to be in the middle of a sentence."""
        import numpy as np
        import mlx.core as mx

        self.held = None  # more was said, or this result replaces it
        samples = np.frombuffer(self.audio, dtype="<i2").astype(np.float32) / 32768
        # Word times cost extra. Only a sentence end that was already there in
        # the last result needs them.
        earlier = self.previous.split()
        timed = not final and sentence_end(earlier) is not None
        result = self.model.generate(samples, sample_rate=16000, language=self.language,
                                     transcript_mode="verbatim", word_timestamps=timed,
                                     max_tokens=min(400, 48 + len(samples) // 520))
        mx.synchronize()
        text = result.text.strip()
        timing = dict(start=(self.offset - len(self.audio)) // 32, end=self.offset // 32)
        if not any(c.isalnum() for c in text):
            if final and self.previous:
                # A tentative caption for noise should disappear without
                # discarding the surrounding conversation.
                emit(self.stream, "withdraw", **timing)
            return False
        # A stray character or an English name alone is weak evidence for
        # switching a mixed utterance. Keep the last hint near the boundary.
        han = sum("\u3400" <= c <= "\u9fff" for c in text)
        latin = sum(c.isascii() and c.isalpha() for c in text)
        if han >= 2 and latin <= 3 * han:
            self.language = "zh"
        elif latin > 4 * han:
            self.language = "en"
        # Faint noise often looks like a lone "Yeah." until its end is known.
        self.short = han < 3 and len(text.split()) < 3
        faint = self.short and self.loudest <= self.floor
        if not final and faint:
            return False
        # A long sentence that only lacks its full stop has been read by now.
        # Waiting for more would run it into the limit instead.
        if hold and not faint and unfinished(text) > (len(self.audio) >= 8000 * 32):
            self.held = (text, timing, self.speech)
            if text != self.previous:
                self.previous = text
                emit(self.stream, "preview", text=text, **timing)
            return True
        if timed:
            text = self.commit(text, earlier, result.segments or [])
            timing["start"] = (self.offset - len(self.audio)) // 32
        if not final and text == self.previous:
            return False
        self.previous = text
        emit(self.stream, "final" if final else "preview", text=text, **timing)
        return False

    def commit(self, text, earlier, segments):
        """Finish the sentences that two results in a row agree on, so people who
        speak without a pause are not cut in the middle of one. Returns the rest."""
        words = text.split()
        last = sentence_end(words)
        if last is None or words[:last + 1] != earlier[:last + 1]:
            return text
        times = [word for segment in segments for word in segment.get("words", [])]
        if len(times) != len(words):
            return text
        cut = int((times[last]["end"] + times[last + 1]["start"]) / 2 * 16000) * 2
        if not 0 < cut < len(self.audio):
            return text
        start = self.offset - len(self.audio)
        emit(self.stream, "final", text=" ".join(words[:last + 1]),
             start=start // 32, end=(start + cut) // 32)
        del self.audio[:cut]
        self.speech = min(self.speech, len(self.audio))
        self.previous = ""
        return " ".join(words[last + 1:])

    def finish(self, hold=False):
        """End the utterance. With hold, wait if its last sentence is unfinished."""
        if self.held and self.speech - self.held[2] < 120 * 32:
            if hold:
                return
            # Only silence has come in since. The text is still right.
            text, timing, _ = self.held
            emit(self.stream, "final", text=text, **timing)
        elif self.speech >= 120 * 32 and self.decode(True, hold):
            return
        self.reset()

    def split_at_limit(self):
        # When a speaker does not pause, cut at the quietest 80 ms in
        # the last 1.2 s. Re-feed the suffix once on the original clock.
        frames = list(self.recent_power)
        if len(frames) < 4:
            self.finish()
            return
        cut = min(range(len(frames) - 4, -1, -1),
                  key=lambda i: sum(v for v, _ in frames[i:i + 4]))
        energy = sum(v for v, _ in frames[cut:cut + 4])
        if energy >= sum(v for v, _ in frames) * 2 / len(frames):
            self.finish()
            return
        trailing = sum(n for _, n in frames[cut + 2:])
        suffix = self.audio[-trailing:]
        del self.audio[-trailing:]
        self.offset -= trailing
        self.finish()
        self.feed(suffix)

    def feed(self, packet):
        import numpy as np

        for index in range(0, len(packet), self.frame):
            part = packet[index:index + self.frame]
            samples = np.frombuffer(part, dtype="<i2").astype(np.float32)
            power = float(np.dot(samples, samples)) / len(samples)
            # The room tone in a compressed call can exceed the fixed gate.
            # Track each stream independently and limit the effect of a click.
            self.peak = max(self.peak * 0.99, min(power, 2400 ** 2))
            floor = self.floor
            if self.adaptive:
                # Quiet speech rises well above the quietest moment nearby. A
                # steady hum does not, however loud it is.
                self.room.append(power)
                floor = min(floor, max(8 ** 2, 9 * min(self.room)))
            gate = max(floor, self.peak / 64)
            voiced = power > gate
            self.recent_power.append((power, len(part)))
            # Very short fluctuations over room tone need not reset a pause.
            if not self.speech:
                self.quiet = 0
            elif not voiced:
                self.quiet += len(part)
            elif power < 2.5 * gate:
                self.quiet = max(0, self.quiet - len(part))
            else:
                self.quiet = 0
            self.offset += len(part)
            self.audio.extend(part)
            if voiced:
                self.speech += len(part)
                self.loudest = max(self.loudest, power)
            if not self.speech:
                del self.audio[:-self.pre_roll]
                continue
            duration = len(self.audio) // 32
            # Bound decoding cost during continuous speech. Prefer a short pause
            # near the limit, even when it is too short for a normal endpoint.
            pause_ms, patience_ms = ((220, 220) if duration >= 15000 else
                                     (300, 560) if duration >= 12000 else (560, 1200))
            if self.quiet >= pause_ms * 32:
                self.finish(hold=self.quiet < patience_ms * 32)
            elif duration >= 18000:
                self.split_at_limit()
            elif duration >= self.next_preview and self.speech >= 220 * 32 and voiced:
                # Finals always run. Skipping a preview is how a slow Mac catches up.
                if not self.behind():
                    self.decode(False)
                    duration = len(self.audio) // 32  # a finished sentence may be gone
                # Half a second of speech is often heard as an unrelated word.
                # Show it at once, but check it again soon.
                self.next_preview = duration + (240 if self.short and duration < 2000 else
                                                480 if duration < 4000 else 640)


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
            streams[key] = Utterance(key, model, request.get("origin"))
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
