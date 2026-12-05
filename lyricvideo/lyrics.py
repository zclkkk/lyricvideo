import json
import re
import ssl
from dataclasses import dataclass, field
from pathlib import Path
from urllib.parse import urlencode, urlsplit
from urllib.request import Request, urlopen

import certifi


@dataclass
class Lyrics:
    lines: list[tuple[float, str]]
    tags: dict[str, str] = field(default_factory=dict)


STAMP = re.compile(r"\[(\d+):([0-5]?\d)(?:[.:](\d+))?\]")
CREDIT = re.compile(
    r"^\s*(作词|作曲|编曲|制作人?|混音|录音|母带|和声编写|吉他|贝斯|鼓|统筹|出品|"
    r"词曲|词|曲|原唱|演唱|翻唱|监制|策划|封面|推广|发行|版权|制作统筹|"
    r"(?:执行)?音乐(?:制作)?总监|灯光(?:设计)?总监|舞台(?:创意)?总监|"
    r"(?:官方指定)?音乐合作伙伴|"
    r"lyrics(?: by)?|written by|compos(?:ed by|er)|arrang(?:ed by|er)|producer)\s*[:：]",
    re.I,
)


RIGHTS_NOTICE = re.compile(r"^[（(]?未经(?:著作权人|版权方|授权|许可).*(?:翻唱|翻录|使用|转载)")
GLOSS = re.compile(r"(?<=[A-Za-z])[（(]([㐀-鿿][㐀-鿿 ，、！。？]{0,32})[)）]")


def sung_line(text):
    if CREDIT.match(text) or RIGHTS_NOTICE.match(text):
        return ""
    # NetEase sometimes appends a Chinese gloss directly to an English word.
    # Keep standalone parentheticals and sung ad-libs.
    return GLOSS.sub("", text).strip()


def parse(text: str) -> Lyrics:
    tags, rows = {}, []
    for line in text.lstrip("\ufeff").splitlines():
        if tag := re.fullmatch(r"\s*\[([A-Za-z]+):([^\]]*)\]\s*", line):
            tags[tag[1].lower()] = tag[2].strip()
            continue
        matches = list(STAMP.finditer(line))
        if matches:
            words = line[matches[-1].end():].strip()
            for m in matches:
                t = int(m[1]) * 60 + int(m[2]) + float("0." + (m[3] or "0"))
                rows.append((t, words))
    try:
        offset = int(tags.get("offset", 0)) / 1000
    except ValueError:
        offset = 0
    rows.sort(key=lambda row: row[0])
    return Lyrics([(max(0, t - offset), words) for t, words in rows], tags)


def read_lrc(path: Path) -> Lyrics:
    data = path.read_bytes()
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        return parse(data.decode("utf-16"))
    try:
        return parse(data.decode("utf-8-sig"))
    except UnicodeDecodeError:
        return parse(data.decode("gb18030"))


def serialize(lyrics: Lyrics, title: str, artist: str) -> str:
    rows = [f"[ti:{title}]", f"[ar:{artist}]", ""]
    for time, words in lyrics.lines:
        minutes, cs = divmod(round(time * 100), 6000)
        rows.append(f"[{minutes:02}:{cs // 100:02}.{cs % 100:02}]{words}")
    return "\n".join(rows) + "\n"


def open_url(url, timeout=45):
    headers = {"User-Agent": "Mozilla/5.0", "Accept": "*/*"}
    if urlsplit(url).hostname == "music.163.com":
        headers["Referer"] = "https://music.163.com/"
    return urlopen(Request(url, headers=headers), timeout=timeout,
                   context=ssl.create_default_context(cafile=certifi.where()))


def api(route, **query):
    with open_url("https://music.163.com/api/" + route + "?" + urlencode(query)) as result:
        data = json.load(result)
    if data.get("code", 200) != 200:
        raise ValueError(f"网易云返回错误 {data.get('code')}，可以提供本地 LRC。")
    return data


def song_id(source):
    if source.isascii() and source.isdigit():
        return source
    url = urlsplit(source)
    if url.hostname in {"music.163.com", "y.music.163.com", "m.music.163.com"}:
        match = re.search(r"(?:[?&]id=|/song/)(\d+)(?:\D|$)", source)
        if match:
            return match[1]
    raise ValueError("--source 需要网易云歌曲数字 ID，或带歌曲 ID 的网易云链接。")


def fetch(title: str, source: str | None) -> Lyrics:
    if source:
        selected = song_id(source)
    else:
        songs = api("search/get", s=title, type=1, limit=8).get("result", {}).get("songs", [])
        if not songs:
            raise ValueError("网易云没有搜到歌曲，请指定 --source 或 --lrc。")
        matches = [s for s in songs if s["name"].casefold() == title.casefold()]
        choice = (matches or songs)[0]
        selected = choice["id"]
        singers = " / ".join(a["name"] for a in choice.get("artists", []))
        print(f"网易云选曲：{choice['name']} · {singers}（{selected}）", flush=True)
    data = api("song/lyric", id=selected, lv=-1, tv=-1, yv=-1)
    lyrics = parse((data.get("lrc") or {}).get("lyric", ""))
    lyrics.lines = [(t, clean) for t, s in lyrics.lines if (clean := sung_line(s))]
    if not lyrics.lines:
        raise ValueError(f"歌曲 {selected} 没有可用的逐行歌词，请指定 --lrc。")
    return lyrics
