# tinyhex

Hold **Right ⌘**, speak Russian, English or both, release. The text is pasted into the focused app and kept in a history you can click to copy. Everything runs on this Mac.

A small [Blood](https://github.com/anomalyco/blood) app in the spirit of [Hex](https://github.com/anomalyco/hex/tree/blood), with Telegram's [TinyASR](https://github.com/dkaraush/tinyasr) as the model (40 MB with voice detection).

```sh
scripts/setup.sh             # once: builds TinyASR (needs Rust) and downloads the model
scripts/build.sh --install   # builds, signs, copies to /Applications and opens
blood test
build/tinyhex clip.f32       # transcribes raw 16 kHz mono f32 audio to stdout
```

## How it works

| File | Does |
|---|---|
| `merge.blood` | joins the English and Russian passes into one text |
| `app.blood` | key rules, state and the window |
| `history.blood` | `~/Library/Application Support/tinyhex/history.jsonl` |
| `main.blood` | event loop and command line |
| `mac/host.m` | key, microphone, model thread, paste, menu bar icon |

TinyASR hears one language per pass, so each recording is decoded as English and as Russian at the same time. Cyrillic stretches come from the Russian pass and the rest from the English one. Word error rate on 40 Russian, 40 English and 30 joined FLEURS clips:

| | Russian | English | Both in one recording |
|---|---|---|---|
| Two passes, merged | 7.7% | 6.6% | 8.9% |
| Detect the language, then one pass | 7.7% | 6.5% | 31.6% |

English terms inside a Russian sentence usually come out in Cyrillic ("пул реквест").

## License

GPL-3.0-or-later, because TinyASR and its models are.
