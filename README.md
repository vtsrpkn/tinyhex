# tinyhex

Hold **Right ⌘**, speak Russian, English or both, release. The text is pasted into the focused app and kept in a history: click an entry to copy it, or its trash icon to delete it. Everything runs on this Mac.

While you speak, the dot-matrix indicator of Hex moves with your voice at the top of the screen. **Change key** in the window takes a mouse button, any single modifier, an F-key or a combination. Click **Choose file**, or drop an audio or video file on the window, to transcribe it (anything macOS can open, including Telegram's `.ogg`).

A small [Blood](https://github.com/anomalyco/blood) app in the spirit of [Hex](https://github.com/anomalyco/hex/tree/blood), with Telegram's [TinyASR](https://github.com/dkaraush/tinyasr) as the model (40 MB with voice detection).

```sh
scripts/setup.sh             # once: builds TinyASR (needs Rust) and downloads the model
scripts/build.sh --install   # builds, signs, copies to /Applications and opens
blood test
/Applications/tinyhex.app/Contents/MacOS/tinyhex --login on   # opens at login, also in the menu bar menu
build/tinyhex voice.ogg      # transcribes an audio or video file to stdout
```

## How it works

| File | Does |
|---|---|
| `merge.blood` | joins the English and Russian passes into one text |
| `app.blood` | key rules, state, the window and the indicator |
| `scope.blood` | the indicator animation, ported from Blood Hex (MIT) |
| `history.blood` | `~/Library/Application Support/tinyhex/history.jsonl` |
| `main.blood` | event loop and command line |
| `mac/host.m` | key, microphone, files, model threads, paste, menu bar icon |

TinyASR hears one language per pass, so each recording is decoded as English and as Russian at the same time. Cyrillic stretches come from the Russian pass and the rest from the English one. Word error rate on 40 Russian, 40 English and 30 joined FLEURS clips:

| | Russian | English | Both in one recording |
|---|---|---|---|
| Two passes, merged | 7.7% | 6.6% | 8.9% |
| Detect the language, then one pass | 7.7% | 6.5% | 31.6% |

English terms inside a Russian sentence usually come out in Cyrillic ("пул реквест").

## License

GPL-3.0-or-later, because TinyASR and its models are.
