#!/usr/bin/env python3
"""Compile pypinyin's character & heteronym phrase dictionaries into assets/pinyin.bin."""
import json
import struct
import unicodedata
from pathlib import Path
import pypinyin


def strip_tone(s: str) -> str:
    s = unicodedata.normalize("NFKD", s).encode("ascii", "ignore").decode("ascii").lower()
    return "".join(c for c in s if "a" <= c <= "z")


def main() -> None:
    base = Path(pypinyin.__file__).resolve().parent
    pdict = json.loads((base / "pinyin_dict.json").read_text(encoding="utf-8"))
    phdict = json.loads((base / "phrases_dict.json").read_text(encoding="utf-8"))

    char_py: dict[int, str] = {}
    syl_set = {""}
    for k, v in pdict.items():
        cp = int(k)
        py = strip_tone(v.split(",")[0])
        char_py[cp] = py
        syl_set.add(py)

    diff_phrases: list[tuple[tuple[int, ...], list[str]]] = []
    for word, pys in phdict.items():
        if not (2 <= len(word) <= 8):
            continue
        if not all(0x3400 <= ord(c) <= 0x9FFF for c in word):
            continue
        want = [strip_tone(p[0]) for p in pys]
        default = [char_py.get(ord(c), "") for c in word]
        if want != default and all(want):
            cps = tuple(ord(c) for c in word)
            diff_phrases.append((cps, want))
            syl_set.update(want)

    syl_list = [""] + sorted(s for s in syl_set if s)
    syl_idx = {s: i for i, s in enumerate(syl_list)}
    diff_phrases.sort(key=lambda item: item[0])

    pool: list[int] = []
    index_entries: list[tuple[int, int, int]] = []
    for cps, want in diff_phrases:
        off = len(pool)
        pool.extend(cps)
        pool.extend(syl_idx[s] for s in want)
        index_entries.append((off, len(cps), 0))

    out = bytearray()
    out += struct.pack("<8sHHI", b"PYLUT001", len(syl_list), len(index_entries), len(pool))
    for s in syl_list:
        b = s.encode("ascii")[:7]
        out += struct.pack("<B7s", len(b), b.ljust(7, b"\x00"))
    for cp in range(0x3400, 0xA000):
        out += struct.pack("<H", syl_idx[char_py.get(cp, "")])
    for off, ln, pad in index_entries:
        out += struct.pack("<IHH", off, ln, pad)
    for val in pool:
        out += struct.pack("<H", val)

    target = Path(__file__).resolve().parent.parent / "assets" / "pinyin.bin"
    target.write_bytes(out)
    print(f"Wrote {target} ({len(out)} bytes)")


if __name__ == "__main__":
    main()
