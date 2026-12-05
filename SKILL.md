---
name: lyricvideo
description: 用录音（WAV/FLAC/MP3/M4A 等）、封面和同步歌词制作 1080p60 滚动歌词视频，支持双语副行与逐字卡拉 OK 高亮。适用于整曲、变速翻唱、录音片段或原创纯文本歌词。
---

在本文件同目录找到 Linux 的 `lyricvideo` 或 Windows 的 `lyricvideo.exe`（请保持同目录下的 `lib/` 文件夹原位不动）。使用可执行文件、录音和封面的绝对路径，带空格的路径用引号包住。Linux 解压后若丢失执行权限，先对 `lyricvideo` 和 `lib/ffmpeg` 执行 `chmod +x`。

1. 从用户指定的素材选取音频（支持 WAV / FLAC / MP3 / M4A / OGG / OPUS）和封面（PNG / JPEG / WebP）。歌名和演唱者以用户给的为准。文件名里含日期、版本、录制序号时，传入干净的 `--title`。翻唱者用 `--artist`，原曲用 `--source`。
2. 已有校时歌词（标准 LRC、带 `<mm:ss.xx>` 逐字轴的 Enhanced LRC 或网易云 YRC）时，同目录同名 `.lrc` 会被自动使用，或通过 `--lrc` 指定；同一时间戳出现两行时会自动排版为“主歌词 + 双语翻译副行”，有逐字标签时启用逐字扫光高亮，普通 LRC 自动回退整行高亮。
3. 若只有无时间轴的纯文本歌词文件，也可直接传 `--lrc "歌词.txt"`，程序会按实际录音自动对齐并保存同名 `.lrc`。若完全没有本地歌词，程序优先从网易云（含逐字 YRC 与官方翻译，失败时自动回退 LRCLIB）取词，并在本地通过子序列 CTC Viterbi 对齐（支持变速翻唱与连续片段）。首次自动对齐会下载约 303 MiB 模型。
4. 运行一次，从输出读取 MP4 路径（也可通过 `-o` 指定输出路径），交给用户。已有同名 MP4 会被原子替换；保留已生成的同名 `.lrc` 可供直接微调重出。

Linux 示例（当前目录含可执行文件）：

```sh
./lyricvideo "/音乐/录音.wav" "/音乐/封面.png" --title "歌名" --artist "演唱者"
```

Windows PowerShell 示例：

```powershell
& ".\lyricvideo.exe" "D:\音乐\录音.wav" "D:\音乐\封面.png" --title "歌名" --artist "演唱者"
```

结果默认是音频旁的同名 MP4。在线取词或纯文本对齐还会保存同名 Enhanced LRC（保留逐字时间与双语行），可直接编辑重出。下载或匹配失败时，说明具体原因，需要时向用户索取原曲链接或已校时的 LRC。
