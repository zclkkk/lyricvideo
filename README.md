# lyricvideo

用一份音频和一张封面制作 1080p60 滚动歌词视频（Zig 原生实现）。全屏封面连续缩小为播放页的圆角唱片卡，左侧展示专辑图、曲名与五频段动态电平，右侧歌词随演唱错峰滚动并带有连续景深模糊；支持中英日韩混排整形、双语翻译副行以及逐字卡拉 OK 扫光高亮（普通 LRC 自动回退整行高亮）。输出为 1920 × 1080、60 fps 的 BT.709 H.264 / AAC MP4（自动启用 NVENC / QSV / AMF / VideoToolbox 硬件编码并兼容 `libx264` 回退）。

从 [GitHub Releases](https://github.com/zclkkk/lyricvideo/releases/latest) 下载 Linux 或 Windows 的 x86-64 ZIP。解压后，把整个文件夹、录音和封面交给 agent，告诉它歌名、演唱者并让它读文件夹里的 `SKILL.md`。字体、多音字转写表、FFmpeg 与 ONNX Runtime 均已随压缩包内置，免安装、零临时目录解压秒启动。

也可以自己运行：

```sh
./lyricvideo "录音.wav" "封面.png" --title "歌名" --artist "演唱者"
```

Windows PowerShell 将开头换成 `.\lyricvideo.exe`。Linux 如果提示权限不足，先运行 `chmod +x ./lyricvideo ./lib/ffmpeg`。

- **输入格式**：支持 WAV、FLAC、MP3、M4A、OGG、OPUS 等常见音频，以及 PNG、JPEG（自动识别 EXIF 旋转）、WebP 封面；可用 `-o` 指定输出路径。
- **本地歌词与双语/逐字支持**：将 `.lrc` 放在音频旁并取同名，或用 `--lrc` 指定。支持标准 LRC、Enhanced LRC（`<mm:ss.xx>` 逐字轴）、网易云 YRC，以及同一时间戳双行双语歌词；若传入无时间轴的纯文本歌词，会自动按录音对齐并生成同名 `.lrc`。本地已有校时歌词时完全离线运行，甚至不会加载 ONNX Runtime。
- **在线取词与全局对齐**：没有本地歌词时，程序按歌名从网易云（优先拉取逐字 YRC 与官方翻译 `tlyric`，无结果时回退 LRCLIB）取词，并在本机通过子序列 CTC Viterbi 算法按实际录音全局对齐中/英/日/韩歌词，支持原曲连续片段、变速翻唱与句中截断。可用 `--source 123456` 或网易云歌曲链接指定版本。
- **模型缓存**：首次自动对齐从 Hugging Face 下载约 303 MiB 的量化模型（SHA-256 校验），之后复用用户缓存目录。

## 开发与构建

使用 Zig 0.17.1。FreeType、HarfBuzz 与 `stb_image` 通过 `build.zig.zon` 自动拉取并静态编译进单二进制：

```sh
zig build test               # 运行单元测试
zig build -Doptimize=fast    # 构建原生高性能可执行文件 (zig-out/bin/lyricvideo)
```

发布包由 GitHub Actions（`.github/workflows/release.yml`）统一构建并验证：推送形如 `v0.3.0` 的 tag（或在 Actions 页面手动触发 `Release` 工作流）后，CI 会针对 `x86_64-linux-gnu.2.28` 与 `x86_64-windows-gnu` 编译原生二进制，配齐静态 FFmpeg、ONNX Runtime 与 `SKILL.md`，在全新环境完成渲染冒烟测试后生成双端 ZIP。

画面使用 HarmonyOS Sans SC 和 Inter Variable。两款字体及其许可随源码与程序内嵌分发：[HarmonyOS Sans 字体许可](https://github.com/openharmony/global_system_resources/blob/master/LICENSE_Fonts) · [Inter 字体许可](https://github.com/rsms/inter/blob/master/LICENSE.txt)。可选的 [MMS 对齐模型](https://huggingface.co/onnx-community/mms-300m-1130-forced-aligner-ONNX) 按 CC BY-NC 4.0 提供，首次自动对齐时单独下载。
