# LiteScribe

**English** | [繁體中文](README.zh-TW.md)

Record lectures, meetings or your own voice on your Mac, transcribe them **on-device** with Whisper, and keep every recording as a note you can read, fix, annotate and translate — in a calm, Notion-like app. Audio and text never leave your Mac.

## Features

**Record**
- Press the record button (or the global shortcut, ⌥ \` by default) and the **mini recorder** pops up: a small floating panel with the timer, a live level meter, **pause / resume**, stop and save. Hide it any time; recording continues. Opening it never starts recording by itself.
- Recordings are saved the moment you stop and transcribed in the background, so you can start the next one right away.

**Transcribe**
- Whisper runs locally. The language is **detected automatically** (Chinese or English speech keeps both languages as spoken; other languages are transcribed as detected). Tuned for **mixed Mandarin/English** lectures with a tested built-in prompt and **Traditional Chinese** output.
- Choose, download, switch and delete speech models in Settings → Speech Model, with disk usage shown.

**Read and edit**
- Notes on the left (grouped by date, searchable with ⌘K), the open note on the right as a clean page: a readable centred text column, adjustable text size (⌘+ / ⌘− / ⌘0), word count at the bottom. Works in full screen.
- **Find & Replace** (⌘F / ⌥⌘F) with highlighted matches, undoable Replace All, and one-click clean-ups (Traditional/Simplified, Chinese–English spacing, paragraphs).
- Listen while you fix: play/pause, ±5 s, scrubbing, 0.75–3× speed. **Right-click any word → Jump Audio to Here.**
- Select a wrong passage → **Transcribe This Part Again**: only those sentences are heard again and replaced (⌘Z undoes it).
- **Highlight** (⇧⌘H) and **bold** (⌘B) work as in a word processor: select words and they are marked, select them again to take the mark off. In the transcript and in the sentence-by-sentence translation alike. You see the highlight and the bold, never the symbols; in the Markdown file they are plain `==text==` and `**text**`.

**Translate**
- macOS's on-device translation (free, no API key, macOS 15+). The source language is detected per sentence, so **mixed Chinese/English transcripts are translated in full**. Each translation sits on a tinted line under its sentence. The sentences are the transcript itself: select, type and highlight there as in the Transcript tab, and only a sentence you change is translated again.

**Organise**
- Edit mode (Apple-style): check notes, then delete. Deleting can be **undone** from the toast; Markdown files go to the Trash.
- Every note is also saved as a `.md` file in your notes folder (default `~/Documents/LiteScribe`) for Obsidian, Bear, Typora or any editor.
- Import audio (mp3, m4a, wav…), `.txt` transcripts or whole folders (⌘O or drag & drop). An audio file and a `.txt` with the same name become one note.
- English and Traditional Chinese interface; light (default), dark or system appearance.

> LiteScribe is the source of truth for note content: edits made directly to the `.md` aren't read back, and are overwritten the next time you edit or re-transcribe that note in the app.

## Install

Apple Silicon (M1 or later), macOS 14 or later (translation needs macOS 15). In Terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/Gary0302/LiteScribe/main/install.sh | zsh
```

Or download **LiteScribe.dmg** from the latest release and drag the app to Applications. The app isn't notarized, so macOS blocks the first launch: open System Settings → Privacy & Security and click **Open Anyway**. The Terminal install skips this step.

On first launch a short guide asks for microphone access and downloads a speech model — choose **Whisper V3 Large** (1.6 GB). In testing it kept English passages in long mixed recordings better than the smaller variants, at about the same speed on Apple Silicon (~20× real time). After that everything works offline.

## Build

Requires Xcode 16.2+, cmake, Homebrew `libomp`, and rustup (`rust-toolchain.toml` pins the Rust version for this repo only).

```sh
git submodule update --init --recursive
./run.sh            # Debug build and run
./run.sh build      # build only
./package.sh        # release artifacts: dist/LiteScribe.dmg and dist/LiteScribe.zip
```

To build with Xcode 16.2 (Swift 6.0), packages are pinned to GRDB 7.8.0, KeyboardShortcuts 2.3.0 and FluidAudio 0.15.6.

## License

MIT — see [LICENSE](LICENSE). LiteScribe started from [OpenSuperWhisper](https://github.com/Starmel/OpenSuperWhisper) (MIT); third-party notices are in Settings → Open-Source Licenses.
