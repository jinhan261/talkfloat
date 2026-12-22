#!/usr/bin/env python3
"""Fixed meeting regression set. Standard library; reuses TalkFloat's opt-in harness.

Quality requires an explicit evidence-backed review, never an LLM self-score or
substring 'accuracy'. Timing is playback-launch-to-model-event, not pixel latency.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import plistlib
import re
import signal
import statistics
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CORPUS = ROOT / "native/Tests/Fixtures/meeting-eval-v1/corpus.json"
PROTOCOL = {
    "version": "talkfloat-meeting-playback-v1",
    "source": "system", "microphone": False, "cloud_preview": False,
    "order": "manifest", "fresh_app_per_case": True,
    "pre_playback_seconds": 2.0, "post_playback_seconds": 8.0,
    "harness_finish_grace_seconds": 5.0, "afplay_gain": 1.0,
    "first_text": "first system translation event containing at least four Han characters",
    "clock": "event wall time minus bracketed afplay process-launch wall time",
    "last_final": "last nonempty finalized system translation event minus fixed PCM end",
    "timing_limit": "Launch is a proxy for acoustic onset; output-device delay is not calibrated. Not screen latency.",
}
VERDICTS = {"correct", "incorrect", "omitted", "pending"}


def read_json(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def write_json(path, value):
    Path(path).write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def canonical_digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def audio_info(path):
    with wave.open(str(path), "rb") as wav:
        if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getcomptype()) != (1, 2, 16000, "NONE"):
            raise ValueError(f"Expected mono PCM16 / 16 kHz: {Path(path).name}")
        frames = wav.getnframes()
        pcm = wav.readframes(frames)
    return {"frames": frames, "seconds": frames / 16000, "pcm_sha256": hashlib.sha256(pcm).hexdigest()}


def load_corpus(path, audio=True):
    path = Path(path).resolve()
    corpus = read_json(path)
    if corpus.get("schema_version") != 1 or len(corpus.get("cases", [])) != 5:
        raise ValueError("This version requires exactly five fixed cases")
    ids, facts = set(), set()
    for case in corpus["cases"]:
        cid = case["id"]
        if not re.fullmatch(r"[a-z0-9_-]+", cid) or cid in ids:
            raise ValueError("Duplicate or unsafe case ID")
        ids.add(cid)
        clip = (path.parent / case["audio"]).resolve()
        if not clip.is_relative_to(path.parent):
            raise ValueError("Audio path escapes corpus")
        if case["end_seconds"] <= case["start_seconds"] or not case["checks"]:
            raise ValueError("Invalid clip range or empty rubric")
        for check in case["checks"]:
            if check["id"] in facts or not check["expected_zh"] or not check["reference_en"]:
                raise ValueError("Duplicate or incomplete reference fact")
            if not check["categories"] or set(check["categories"]) - {"numbers", "names", "meaning"}:
                raise ValueError("Unknown rubric category")
            facts.add(check["id"])
        if audio:
            actual = audio_info(clip)
            if actual["frames"] != case["frames"] or actual["pcm_sha256"] != case["pcm_sha256"]:
                raise ValueError(f"Audio changed: {cid}; do not silently replace a frozen corpus")
    return corpus


def fetch(url, headers=()):
    args = ["curl", "--fail", "--silent", "--show-error", "--location", "--max-time", "60", "-A", "Mozilla/5.0"]
    for header in headers:
        args += ["-H", header]
    result = subprocess.run(args + [url], capture_output=True)
    if result.returncode:
        raise RuntimeError("Public source download failed; existing fixtures were not replaced")
    return result.stdout


def prepare(corpus_path, source_wav=None):
    corpus_path = Path(corpus_path).resolve()
    corpus = load_corpus(corpus_path, audio=False)
    folder = corpus_path.parent
    # Prepare all five before installing any. Downloaded URL tokens never enter the manifest.
    with tempfile.TemporaryDirectory(prefix=".meeting-eval-prepare-", dir=folder) as tmp:
        tmp = Path(tmp)
        if source_wav:
            source = Path(source_wav).resolve()
        else:
            provenance = corpus["provenance"]
            account, video = provenance["brightcove_account"], provenance["brightcove_video"]
            config = json.loads(fetch(f"https://players.brightcove.net/{account}/default_default/config.json"))
            policy = config["video_cloud"]["policy_key"]
            media = json.loads(fetch(f"https://edge.api.brightcove.com/playback/v1/accounts/{account}/videos/{video}",
                                     ["Accept: application/json;pk=" + policy]))
            sources = [s for s in media["sources"] if s.get("container") == "MP4" and s.get("src", "").startswith("https://")]
            remote = min(sources, key=lambda s: s["height"])["src"]
            source = tmp / "source.wav"
            command = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", remote,
                       "-t", str(max(c["end_seconds"] for c in corpus["cases"]) + 1),
                       "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
                       "-fflags", "+bitexact", "-flags:a", "+bitexact", "-map_metadata", "-1", str(source)]
            result = subprocess.run(command, capture_output=True)
            if result.returncode:
                raise RuntimeError("ffmpeg source decode failed; no fixture was replaced")
        with wave.open(str(source), "rb") as wav:
            if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) != (1, 2, 16000):
                raise ValueError("Source WAV must be mono PCM16 / 16 kHz")
            for case in corpus["cases"]:
                wav.setpos(round(case["start_seconds"] * 16000))
                pcm = wav.readframes(case["frames"])
                if len(pcm) != case["frames"] * 2 or hashlib.sha256(pcm).hexdigest() != case["pcm_sha256"]:
                    raise ValueError(f"Source PCM differs for {case['id']}; preserve v1 and investigate")
                with wave.open(str(tmp / (case["id"] + ".wav")), "wb") as clip:
                    clip.setparams((1, 2, 16000, 0, "NONE", "not compressed")); clip.writeframes(pcm)
        for case in corpus["cases"]:
            destination = folder / case["audio"]
            if destination.exists():
                if audio_info(destination)["pcm_sha256"] != case["pcm_sha256"]:
                    raise ValueError(f"Refusing to overwrite modified fixture: {case['id']}")
        for case in corpus["cases"]:
            destination = folder / case["audio"]
            if not destination.exists():
                destination.parent.mkdir(parents=True, exist_ok=True)
                (tmp / (case["id"] + ".wav")).replace(destination)
    load_corpus(corpus_path)
    print("Five frozen audio fixtures verified")


def app_processes():
    result = subprocess.run(["/bin/ps", "-axo", "pid=,command="], capture_output=True, text=True, check=True)
    found = []
    for row in result.stdout.splitlines():
        pid, _, command = row.strip().partition(" ")
        if re.match(r".*?/TalkFloat\.app/Contents/MacOS/TalkFloat(?:\s|$)", command):
            found.append((int(pid), command))
    return found


def wait_stage(out, wanted, timeout):
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        try:
            status = read_json(out / "status.json")
        except (FileNotFoundError, json.JSONDecodeError):
            time.sleep(.1); continue
        if status.get("stage") in wanted:
            return status
        if status.get("stage") in {"failed", "timeout", "cancelled"}:
            raise RuntimeError(f"Harness {status['stage']}: {status.get('error', 'unknown')}")
        time.sleep(.1)
    raise TimeoutError(f"Harness did not reach {sorted(wanted)} within {timeout} s")


def run_case(app, case, corpus_path, out, engine):
    if app_processes():
        raise RuntimeError("TalkFloat is already running; finish/quit it normally before evaluating")
    out.mkdir()
    args = ["--meeting-test", str(out), "--engine", engine, "--system-test", "--no-cloud-preview"]
    launch = ["/usr/bin/open", "-n", "-a", str(app), "--stdout", str(out / "app-console.log"),
              "--stderr", str(out / "app-console.log"), "--args", *args]
    subprocess.run(launch, check=True)
    pid, player, completed = None, None, False
    playback = {}
    try:
        for _ in range(100):
            match = [(p, cmd) for p, cmd in app_processes() if str(out) in cmd and "--meeting-test" in cmd]
            if len(match) == 1:
                pid = match[0][0]; break
            time.sleep(.1)
        if pid is None:
            raise RuntimeError("Could not identify the owned test process")
        wait_stage(out, {"armed"}, 75)
        (out / "start").touch()
        wait_stage(out, {"listening"}, 40)
        time.sleep(PROTOCOL["pre_playback_seconds"])
        wall, mono = time.time(), time.monotonic()
        player = subprocess.Popen(["/usr/bin/afplay", "-v", str(PROTOCOL["afplay_gain"]),
                                   str(Path(corpus_path).parent / case["audio"])],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        playback.update(start_wall=wall, start_monotonic=mono, launch_return_wall=time.time(),
                        launch_bracket_ms=1000 * (time.monotonic() - mono), duration_seconds=case["frames"] / 16000)
        if player.wait(timeout=case["frames"] / 16000 + 20):
            raise RuntimeError("Fixture playback failed")
        playback.update(finished_wall=time.time(), finished_monotonic=time.monotonic())
        playback["wall_clock_drift_seconds"] = ((playback["finished_wall"] - wall) -
                                                (playback["finished_monotonic"] - mono))
        if abs(playback["wall_clock_drift_seconds"]) > .1:
            raise RuntimeError("Wall clock changed; latency is not comparable")
        time.sleep(PROTOCOL["post_playback_seconds"])
        playback["finish_marker_wall"] = time.time()
        (out / "finish").touch()
        status = wait_stage(out, {"completed"}, 60)
        time.sleep(1.5)  # wait for diagnostics flush and harness preference-restoration defer
        if not status.get("resourcesReleased"):
            raise RuntimeError("Harness did not release capture/engine resources")
        write_json(out / "playback.json", playback)
        for script in ("analyze-engine-test.py", "check-meeting-archive.py"):
            result = subprocess.run([sys.executable, str(ROOT / "scripts" / script), str(out)], capture_output=True, text=True)
            (out / (script + ".log")).write_text(result.stdout + result.stderr)
            if result.returncode:
                raise RuntimeError(f"Existing analyzer failed: {script}")
        archive_path = Path(status["archivePath"])
        (out / "archive.md").write_bytes(archive_path.read_bytes())
        completed = True
    finally:
        if player is not None and player.poll() is None:
            player.terminate(); player.wait(timeout=5)
        if not completed and pid is not None:
            (out / "finish").touch()
            try:
                wait_stage(out, {"completed", "failed", "timeout", "cancelled"}, 25)
                time.sleep(1)
            except (RuntimeError, TimeoutError):
                pass
        if playback:
            write_json(out / "playback.json", playback)
        # Never terminate a pre-existing app or an unverified PID.
        if pid is not None and any(p == pid and str(out) in cmd for p, cmd in app_processes()):
            os.kill(pid, signal.SIGTERM)
            for _ in range(30):
                if not any(p == pid for p, _ in app_processes()): break
                time.sleep(.1)


def run_suite(args):
    corpus = load_corpus(args.corpus)
    app = Path(args.app).expanduser().resolve()
    binary = app / "Contents/MacOS/TalkFloat"
    if not binary.is_file(): raise ValueError("Missing TalkFloat app executable")
    if args.engine == "doubao" and not args.accept_cloud_cost:
        raise ValueError("Doubao sends these public clips to the configured service and incurs usage; add --accept-cloud-cost")
    if app_processes(): raise RuntimeError("TalkFloat is running; do not interrupt an existing session")
    out = Path(args.output).expanduser().resolve()
    out.mkdir(parents=True, exist_ok=False)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    git = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True)
    metadata = {
        "corpus_sha256": digest(args.corpus), "protocol": PROTOCOL, "variant": args.variant,
        "engine": args.engine, "app_version": info.get("CFBundleShortVersionString"),
        "app_build": info.get("CFBundleVersion"), "app_sha256": digest(binary),
        "os": platform.mac_ver()[0], "machine": platform.machine(),
        "os_build": subprocess.check_output(["sw_vers", "-buildVersion"], text=True).strip(),
        "hardware": subprocess.check_output(["sysctl", "-n", "hw.model"], text=True).strip(),
        "source_commit": git.stdout.strip(), "started_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "configuration_sha256": digest(args.config) if args.config else None,
        "configuration_label": Path(args.config).name if args.config else "app defaults; Apple assets identified by OS, exact model revision not exposed",
        "cases": [],
    }
    write_json(out / "run.json", metadata)
    for case in corpus["cases"]:
        print(f"Running {case['id']}: {case['title']} ({case['frames']/16000:.2f} s)", flush=True)
        row = {"id": case["id"], "status": "failed"}
        try:
            run_case(app, case, args.corpus, out / case["id"], args.engine)
            row["status"] = "completed"
        except Exception as exc:
            row["error"] = str(exc)
            metadata["cases"].append(row); write_json(out / "run.json", metadata)
            # No dropped failures or retries within the same baseline run.
            raise
        metadata["cases"].append(row); write_json(out / "run.json", metadata)
        print(f"Completed {case['id']}", flush=True)
    make_review(args.corpus, out)
    print(f"Run captured. Complete the evidence review: {out / 'review.json'}", flush=True)


def result_rows(out):
    record = plistlib.loads((out / "archive.plist").read_bytes())
    segments = [s for s in record["segments"] if s.get("origin", "system") == "system"]
    source = "\n".join(s["source"] for s in segments if s["source"])
    target = "\n".join(s["translation"] for s in segments if s["translation"])
    return source, target


def evidence_fingerprint(out, corpus):
    files = {"run.json": digest(out / "run.json")}
    for case in corpus["cases"]:
        for name in ("archive.plist", "archive.md", "events.ndjson", "status.json", "playback.json", "archive-audit.json"):
            path = out / case["id"] / name
            files[f"{case['id']}/{name}"] = digest(path)
    return canonical_digest(files)


def make_review(corpus_path, out):
    corpus = load_corpus(corpus_path, audio=False)
    review = {"corpus_sha256": digest(corpus_path), "evidence_sha256": evidence_fingerprint(out, corpus),
              "reviewer": "", "reviewed_utc": "", "cases": []}
    for case in corpus["cases"]:
        source, target = result_rows(out / case["id"])
        review["cases"].append({"id": case["id"], "recognized_source": source, "translation": target,
                               "unsupported_additions": [],
                               "checks": [{"id": f["id"], "expected_zh": f["expected_zh"], "reference_en": f["reference_en"],
                                           "verdict": "pending", "evidence": "", "note": ""} for f in case["checks"]]})
    if (out / "review.json").exists(): raise ValueError("Review exists; do not overwrite completed judgments")
    write_json(out / "review.json", review)


def timings(out):
    events = [json.loads(line) for line in (out / "events.ndjson").read_text().splitlines()]
    playback = read_json(out / "playback.json")
    finals = []
    for event in events:
        if event.get("origin") != "system" or not event.get("text"): continue
        if event.get("kind") == "caption-update":
            if event.get("translationFinal"): finals.append(event)
        elif event.get("kind") == "event" and event.get("type") in (654, 655):
            if event["type"] == 655: finals.append(event)
    # Cloud deltas are cumulative inside each 653..655 turn, not across sentences.
    first = None; accumulated = ""
    for event in events:
        if event.get("origin") != "system": continue
        if event.get("kind") == "event":
            if event.get("type") == 653: accumulated = ""
            if event.get("type") == 654: accumulated += event.get("text", "")
            if event.get("type") == 655: accumulated = event.get("text", "")
            text = accumulated if event.get("type") in (654, 655) else ""
        else:
            text = event.get("text", "") if event.get("kind") == "caption-update" else ""
        if len(re.findall(r"[\u4e00-\u9fff]", text)) >= 4:
            first = event["time"]; break
    final = max((e["time"] for e in finals), default=None)
    return {
        "first_chinese_seconds": round(first - playback["start_wall"], 3) if first is not None else None,
        "last_final_after_clip_end_seconds": round(final - playback["start_wall"] - playback["duration_seconds"], 3) if final is not None else None,
        "finalization_after_stop_marker": final > playback["finish_marker_wall"] if final is not None else None,
        "playback_launch_bracket_ms": playback["launch_bracket_ms"],
        "wall_clock_drift_seconds": playback["wall_clock_drift_seconds"],
    }


def rewrites(out):
    """How often visible Chinese changed other than by growing. Lower reads better.

    Newer builds record what the window displayed. Older runs only have raw
    drafts, so `basis` must match before two runs are compared.
    """
    events = [json.loads(line) for line in (out / "events.ndjson").read_text().splitlines()]
    basis = "displayed" if any(e.get("kind") == "caption-display" for e in events) else "drafts"
    kind = "caption-display" if basis == "displayed" else "caption-update"
    last, changes, rewritten, erased = {}, 0, 0, 0
    for event in events:
        if event.get("kind") != kind or event.get("origin") != "system" or not event.get("text") or "id" not in event: continue
        text = re.sub(r"[\W_]+", "", event["text"])
        before = last.get(event["id"])
        last[event["id"]] = text
        if before is None or before == text: continue
        changes += 1
        kept = len(os.path.commonprefix([before, text]))
        if kept < len(before):
            rewritten += 1
            erased += len(before) - kept
    return {"basis": basis, "changes": changes, "rewrites": rewritten, "erased_characters": erased}


def score_run(corpus_path, out):
    out = Path(out).resolve(); corpus = load_corpus(corpus_path, audio=False)
    run, review = read_json(out / "run.json"), read_json(out / "review.json")
    if run["corpus_sha256"] != digest(corpus_path) or review["corpus_sha256"] != digest(corpus_path):
        raise ValueError("Corpus changed; scores from different references cannot be compared")
    if review["evidence_sha256"] != evidence_fingerprint(out, corpus):
        raise ValueError("Run evidence changed since review creation")
    expected_ids = [c["id"] for c in corpus["cases"]]
    if [c["id"] for c in run["cases"]] != expected_ids or [c["id"] for c in review["cases"]] != expected_ids:
        raise ValueError("Missing, duplicate or reordered samples; all five remain in the denominator")
    totals = {cat: {v: 0 for v in VERDICTS} for cat in ("all", "numbers", "names", "meaning")}
    result = {"corpus_sha256": digest(corpus_path), "protocol": run["protocol"], "variant": run["variant"],
              "engine": run["engine"], "environment": {k: run[k] for k in ("os", "os_build", "machine", "hardware")},
              "app_version": run["app_version"], "app_build": run["app_build"],
              "reviewer": review["reviewer"], "cases": [], "infrastructure_pass": True}
    for case, judgment, recorded in zip(corpus["cases"], review["cases"], run["cases"]):
        folder = out / case["id"]; source, target = result_rows(folder)
        if judgment["recognized_source"] != source or judgment["translation"] != target:
            raise ValueError("Review text does not match immutable archive")
        if [f["id"] for f in judgment["checks"]] != [f["id"] for f in case["checks"]]:
            raise ValueError("Review must retain every reference fact in order")
        additions = judgment["unsupported_additions"]
        if not isinstance(additions, list):
            raise ValueError("Unsupported additions must be an evidence/note list")
        for addition in additions:
            if (not isinstance(addition, dict) or not addition.get("evidence")
                or addition["evidence"] not in target or not addition.get("note", "").strip()):
                raise ValueError("Unsupported addition needs verbatim evidence and a rationale")
        counts = {v: 0 for v in VERDICTS}
        for fact, assessed in zip(case["checks"], judgment["checks"]):
            verdict = assessed["verdict"]
            if verdict not in VERDICTS: raise ValueError("Unknown review verdict")
            if assessed["expected_zh"] != fact["expected_zh"] or assessed["reference_en"] != fact["reference_en"]:
                raise ValueError("Review cannot edit the frozen expected answer")
            if verdict != "pending" and not assessed.get("note", "").strip():
                raise ValueError("Every scored fact requires a review rationale")
            if verdict in {"correct", "incorrect"} and (not assessed["evidence"] or assessed["evidence"] not in target):
                raise ValueError("Correct/incorrect verdict needs a verbatim archive evidence span")
            counts[verdict] += 1
            for cat in ["all", *fact["categories"]]: totals[cat][verdict] += 1
        audit = read_json(folder / "archive-audit.json")
        status = read_json(folder / "status.json")
        valid = (recorded["status"] == "completed" and status.get("stage") == "completed" and status.get("resourcesReleased")
                 and audit.get("ended") and audit.get("mdHasEverySourceAndTranslation")
                 and audit["system"]["sourceEventsEqualArchive"] and audit["system"]["translationEventsEqualArchive"]
                 and status.get("sentFrames", 0) > 0
                 and audit["microphone"]["segments"] == 0)
        latency = timings(folder)
        if abs(latency["wall_clock_drift_seconds"]) > .1: valid = False
        if latency["first_chinese_seconds"] is not None and latency["first_chinese_seconds"] < 0: valid = False
        result["infrastructure_pass"] = bool(result["infrastructure_pass"] and valid)
        result["cases"].append({"id": case["id"], "title": case["title"], "counts": counts, "latency": latency, "stability": rewrites(folder),
                                "infrastructure_pass": bool(valid),
                                "partial_segments": audit["system"]["partial"],
                                "unsupported_additions": judgment["unsupported_additions"]})
    result["review_complete"] = totals["all"]["pending"] == 0 and bool(review["reviewer"].strip()) and bool(review["reviewed_utc"])
    result["quality"] = {}
    for category, counts in totals.items():
        total = sum(counts.values())
        result["quality"][category] = dict(counts, total=total,
            correct_rate=round(counts["correct"] / total, 4) if total and result["review_complete"] else None,
            omission_rate=round(counts["omitted"] / total, 4) if total and result["review_complete"] else None)
    result["latency_summary"] = {}
    for key in ("first_chinese_seconds", "last_final_after_clip_end_seconds"):
        values = [c["latency"][key] for c in result["cases"]]
        result["latency_summary"][key] = {"expected": 5, "measured": sum(v is not None for v in values),
            "median": round(statistics.median(values), 3) if all(v is not None for v in values) else None,
            "max": max(values) if all(v is not None for v in values) else None}
    parts = [c["stability"] for c in result["cases"]]
    result["stability_summary"] = {"basis": parts[0]["basis"], **{k: sum(p[k] for p in parts) for k in ("changes", "rewrites", "erased_characters")}}
    result["scope"] = "Fixed reference-fact review; not general translation accuracy. Five excerpts from one public event. Timing is an uncalibrated launch/event proxy."
    return result


def compare(corpus_path, baseline, candidate):
    a, b = score_run(corpus_path, baseline), score_run(corpus_path, candidate)
    if a["protocol"] != b["protocol"]: raise ValueError("Playback protocols differ")
    if not all(r["review_complete"] and r["infrastructure_pass"] for r in (a, b)):
        raise ValueError("Both runs need all five successful cases and complete evidence reviews")
    result = {"baseline": a["variant"], "candidate": b["variant"],
              "same_environment": a["environment"] == b["environment"], "cases": [], "quality_delta": {},
              "fact_changes": [], "regressions": [], "improvements": []}
    for category in a["quality"]:
        result["quality_delta"][category] = {"correct": b["quality"][category]["correct"] - a["quality"][category]["correct"],
                                             "omitted": b["quality"][category]["omitted"] - a["quality"][category]["omitted"]}
    left_review = read_json(Path(baseline) / "review.json")
    right_review = read_json(Path(candidate) / "review.json")
    for left_case, right_case in zip(left_review["cases"], right_review["cases"]):
        for left_fact, right_fact in zip(left_case["checks"], right_case["checks"]):
            before, after = left_fact["verdict"], right_fact["verdict"]
            if before == after: continue
            change = {"case_id": left_case["id"], "fact_id": left_fact["id"],
                      "before": before, "after": after,
                      "expected_zh": left_fact["expected_zh"],
                      "baseline_evidence": left_fact["evidence"], "candidate_evidence": right_fact["evidence"]}
            result["fact_changes"].append(change)
            if before == "correct": result["regressions"].append(left_fact["id"])
            if after == "correct": result["improvements"].append(left_fact["id"])
    for x, y in zip(a["cases"], b["cases"]):
        latency = {}
        for key in ("first_chinese_seconds", "last_final_after_clip_end_seconds"):
            left, right = x["latency"][key], y["latency"][key]
            latency[key] = round(right - left, 3) if left is not None and right is not None else None
        result["cases"].append({"id": x["id"], "latency_delta_seconds": latency,
            "both_fully_correct": all(z["counts"]["incorrect"] == 0 and z["counts"]["omitted"] == 0 and not z["unsupported_additions"] for z in (x, y))})
    left, right = a["stability_summary"], b["stability_summary"]
    result["stability"] = {"baseline": left, "candidate": right, "comparable": left["basis"] == right["basis"]}
    result["interpretation"] = "Negative latency delta is faster. Evaluate quality first; lower latency with wrong/missing facts is not a quality-preserving improvement. No automatic release verdict. Repeat at least three runs per variant for timing decisions."
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--corpus", type=Path, default=DEFAULT_CORPUS)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("validate")
    prep = commands.add_parser("prepare"); prep.add_argument("--source-wav", type=Path)
    run = commands.add_parser("run")
    run.add_argument("output", type=Path); run.add_argument("--app", default="/Applications/TalkFloat.app")
    run.add_argument("--engine", choices=["local", "doubao"], default="local")
    run.add_argument("--variant", required=True); run.add_argument("--config", type=Path)
    run.add_argument("--accept-cloud-cost", action="store_true")
    review = commands.add_parser("review"); review.add_argument("output", type=Path)
    score = commands.add_parser("score"); score.add_argument("output", type=Path)
    comp = commands.add_parser("compare")
    comp.add_argument("baseline", type=Path); comp.add_argument("candidate", type=Path); comp.add_argument("--output", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "validate":
            corpus = load_corpus(args.corpus); print(f"Verified five cases / {sum(len(c['checks']) for c in corpus['cases'])} reference facts")
        elif args.command == "prepare": prepare(args.corpus, args.source_wav)
        elif args.command == "run": run_suite(args)
        elif args.command == "review": make_review(args.corpus, args.output.resolve())
        elif args.command == "score":
            report = score_run(args.corpus, args.output); write_json(args.output / "score.json", report)
            print(json.dumps({k: report[k] for k in ("review_complete", "infrastructure_pass", "quality", "latency_summary")}, ensure_ascii=False, indent=2))
            return 0 if report["review_complete"] and report["infrastructure_pass"] else 1
        else:
            report = compare(args.corpus, args.baseline, args.candidate)
            if args.output: write_json(args.output, report)
            print(json.dumps(report, ensure_ascii=False, indent=2))
        return 0
    except (ValueError, KeyError, OSError, RuntimeError, TimeoutError, subprocess.SubprocessError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr); return 2


if __name__ == "__main__":
    sys.exit(main())
