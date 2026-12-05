import hashlib
import os
import tempfile
import unicodedata
from pathlib import Path

import numpy as np

from .lyrics import Lyrics, open_url

MODEL_URL = ("https://huggingface.co/onnx-community/mms-300m-1130-forced-aligner-ONNX/"
             "resolve/2100fb247d8e43962eef24491597fbeb8b469531/onnx/model_quantized.onnx")
MODEL_SHA = "dc79e3bd48bffa9b4fb850d6195710d4eeb13e2fdf1f521eccbca512ab530254"
# Use the published indices explicitly; the classifier order is frequency-based.
VOCAB = dict(zip("abcdefghijklmnopqrstuvwxyz'", (
    4, 20, 23, 16, 6, 27, 17, 18, 5, 25, 14, 15, 13, 7, 8, 21, 29,
    12, 11, 10, 9, 24, 22, 30, 19, 26, 28), strict=True))


def model_path():
    base = os.environ.get("LOCALAPPDATA" if os.name == "nt" else "XDG_CACHE_HOME")
    cache = (Path(base) if base else Path.home() / ".cache") / "lyricvideo"
    cache.mkdir(parents=True, exist_ok=True)
    model = cache / f"mms-{MODEL_SHA[:8]}.onnx"
    if model.is_file() and model.stat().st_size == 317341762:
        return model
    print("首次自动对齐正在下载模型（303 MiB）…", flush=True)
    digest = hashlib.sha256()
    with tempfile.NamedTemporaryFile(dir=cache, delete=False) as temp:
        path = Path(temp.name)
    try:
        with open_url(MODEL_URL + "?download=true", timeout=90) as src, path.open("wb") as dst:
            while chunk := src.read(1024 * 1024):
                dst.write(chunk)
                digest.update(chunk)
        if digest.hexdigest() != MODEL_SHA:
            raise ValueError("模型下载不完整，请重新运行。")
        os.replace(path, model)
    finally:
        path.unlink(missing_ok=True)
    return model


def tokenize(line):
    from pypinyin import lazy_pinyin

    line = unicodedata.normalize("NFKC", line).lower().replace("’", "'")
    letters = unicodedata.normalize("NFKD", "".join(lazy_pinyin(line)))
    return [VOCAB[ch] for ch in letters if ch in VOCAB]


def emissions(samples):
    import onnxruntime as ort

    ort.disable_telemetry_events()
    opts = ort.SessionOptions()
    opts.intra_op_num_threads = min(6, os.cpu_count() or 1)
    session = ort.InferenceSession(str(model_path()), sess_options=opts,
                                   providers=["CPUExecutionProvider"])
    chunks = []
    length = len(samples)
    # A clip can stop mid-phrase. Give the last phoneme some right context,
    # then keep only frames that correspond to the original recording.
    samples = np.pad(samples, (0, 16000))
    # 20 ms per output frame, with context at both edges of each 12 s window.
    for start in range(0, length, 192000):
        end = min(start + 192000, length)
        left, right = max(0, start - 32000), min(len(samples), end + 32000)
        clip = samples[left:right]
        clip = (clip - clip.mean()) / np.sqrt(clip.var() + 1e-7)
        clip = np.pad(clip, (0, 400))
        logits = session.run(["logits"], {"input_values": clip[None, :]})[0][0]
        logits -= logits.max(axis=1, keepdims=True)
        logits -= np.log(np.exp(logits).sum(axis=1, keepdims=True))
        chunks.append(logits[(start-left)//320:(end-left+319)//320])
    return np.concatenate(chunks)


def matches(probs, ids):
    """Score the line at every possible ending frame, carrying its onset along."""
    axis = np.arange(len(probs))
    # Penalize long gaps while allowing a sung syllable to span many frames.
    wait = .12
    score = probs[:, ids[0]].copy()
    onset = axis.copy()
    for token in ids[1:]:
        shifted = score + wait * axis
        maxima = np.maximum.accumulate(shifted)
        best = np.maximum.accumulate(np.where(shifted == maxima, axis, 0))
        score[1:] = probs[1:, token] + maxima[:-1] - wait * axis[:-1]
        score[0] = -np.inf
        onset[1:] = onset[best[:-1]]
    return onset * .02, score / len(ids)


def align(samples, lyrics):
    """Vote for the clip's position, then refine each line around that position."""
    print("正在按录音对齐歌词…", flush=True)
    probs = emissions(samples)
    duration = len(samples) / 16000
    rows, votes = [], {}
    for t, words in lyrics.lines:
        ids = tokenize(words)
        if not ids:
            continue
        starts, scores = matches(probs, ids)
        rows.append((t, words, ids, starts, scores))
        if len(ids) < 4 or len(ids) > len(probs):
            continue
        remaining = scores.copy()
        # Multiple good occurrences are normal for a chorus.
        for _ in range(4):
            best = remaining.argmax()
            quality = remaining[best]
            if not np.isfinite(quality) or quality < -4:
                break
            shift = round(starts[best] - t)
            weight = min(18, len(ids)) * np.exp(quality)
            for delta, factor in [(-1, .65), (0, 1), (1, .65)]:
                bucket = shift + delta
                votes[bucket] = votes.get(bucket, 0) + weight * factor
            remaining[np.abs(starts - starts[best]) < 1.5] = -np.inf
    if not rows or not votes:
        raise ValueError("无法在录音中定位歌词，请检查 --source 或提供校时 LRC。")
    offset = max(votes, key=lambda k: votes[k] / (1 + .001 * abs(k)))
    selected = []
    for t, words, ids, starts, scores in rows:
        expected = t + offset
        if expected < -1.5 or expected >= duration:
            continue
        if duration - expected < 2.5 and len(ids) > 5:
            # The end of a clip can cut a line before its final syllables.
            starts, scores = matches(probs, ids[:max(3, len(ids) // 2)])
        residual = np.abs(starts - expected)
        best = int(np.argmax(np.where(residual < 3.25, scores - .33 * residual, -np.inf)))
        quality = scores[best] if residual[best] < 3.25 else -np.inf
        if quality < -5.25 and (expected < 1.5 or expected > duration - 8):
            continue
        onset = starts[best] if quality >= -3.5 else expected
        selected.append((expected, float(onset), float(quality), words))
    if not selected or max(r[2] for r in selected) < -3:
        raise ValueError("录音与歌词未能可靠匹配，请检查 --source 或提供本地 LRC。")
    result = []
    for i, (expected, onset, _, words) in enumerate(selected):
        # Neighboring cues bound weak/ambiguous onsets and preserve line order.
        left = (selected[i-1][0] + expected) / 2 if i else 0
        right = (selected[i+1][0] + expected) / 2 if i+1 < len(selected) else duration
        time = max(0, max(left, min(onset - .46, right - .02)))
        result.append((time, words))
    return Lyrics(result, lyrics.tags)
