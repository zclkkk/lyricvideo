# lyricvideo

用一份 WAV 和一张封面制作滚动歌词视频。全屏封面连续缩小为播放页的圆角唱片卡，左边是专辑图和曲名，右边的歌词随演唱滚动，最后停在播放页。输出为 1920 × 1080、60 fps 的 H.264 / AAC MP4。

从 [GitHub Releases](https://github.com/zclkkk/lyricvideo/releases/latest) 下载 Linux 或 Windows 的 x86-64 ZIP。解压后，把整个文件夹、录音和封面交给 agent，告诉它歌名、演唱者并让它读文件夹里的 `SKILL.md`。Python、FFmpeg 和中文字体都在可执行文件里。

也可以自己运行：

```sh
./lyricvideo "录音.wav" "封面.png" --title "歌名" --artist "演唱者"
```

Windows PowerShell 将开头换成 `.\lyricvideo.exe`。Linux 如果提示权限不足，先运行 `chmod +x ./lyricvideo`。

- 有校好的歌词时，把它放在录音旁边并取同名，例如 `录音.lrc`，或用 `--lrc "歌词.lrc"` 指定文件。这条路径可完全离线使用。
- 没有本地歌词时，程序按歌名从网易云取词，在本机按实际录音对齐中英文歌词，也可处理原曲中的连续片段。可以用 `--source 123456` 或带歌曲 ID 的网易云歌曲链接指定版本。`--artist` 只控制画面上的演唱者。
- 自动对齐首次从 Hugging Face 下载约 303 MiB 的模型，之后复用用户缓存。录音和封面都在本地处理。伴奏盖过人声、即兴改词或改变段落顺序时，个别行可能要手调。
- MP4 写在 WAV 旁边，生成成功后替换原有同名 MP4。自动取回的歌词会存成同名 LRC，下次直接沿用。需要重新自动取词时，先移走这份 LRC。

## 开发与打包

使用 Python 3.12。Linux 源码构建需要 Cairo 开发文件和 pkg-config。在项目目录运行 `python -m pip install . "pyinstaller>=6.14,<7"`。源码入口为 `python run.py`，本机打包运行 `python build_release.py`。推送形如 `v0.1.0` 的 tag 后，GitHub Actions 分别在 Linux 和 Windows 构建并将两个 ZIP 附到同一 Release。

画面使用 HarmonyOS Sans SC 和 Inter。两款字体及其许可随程序打包。[HarmonyOS Sans 字体许可](https://github.com/openharmony/global_system_resources/blob/master/LICENSE_Fonts) · [Inter 字体许可](https://github.com/rsms/inter/blob/master/LICENSE.txt)。FFmpeg 来自 [imageio-ffmpeg](https://github.com/imageio/imageio-ffmpeg) 的平台发行包。可选的 [MMS 对齐模型](https://huggingface.co/onnx-community/mms-300m-1130-forced-aligner-ONNX) 按 CC BY-NC 4.0 提供，模型在首次自动对齐时单独下载。
