# tinyhex

Hold **Right ⌘**, speak Russian, English or both, release. The text is pasted into the focused app and stays on the clipboard. If the wrong field had focus, click the right one and press **⌘V**. In the history, click an entry to copy it or its trash icon to delete it. Everything runs on this Mac.

While you speak, the dot-matrix indicator of Hex moves with your voice at the top of the screen. **Change key** in the window takes a mouse button, any single modifier, an F-key or a combination. Click **Choose file**, or drop an audio or video file on the window, to transcribe it (anything macOS can open, including Telegram's `.ogg`).

A small [Blood](https://github.com/anomalyco/blood) app in the spirit of [Hex](https://github.com/anomalyco/hex/tree/blood), with Telegram's [TinyASR](https://github.com/dkaraush/tinyasr) as the model (40 MB with voice detection).

```sh
scripts/setup.sh             # once: builds TinyASR (needs Rust) and downloads the model
scripts/build.sh --install   # builds, signs, copies to /Applications and opens
blood test
/Applications/tinyhex.app/Contents/MacOS/tinyhex --login on   # opens at login, also in the menu bar menu
build/tinyhex voice.ogg      # transcribes an audio or video file to stdout
```

## iPhone keyboard

Switch to the tinyhex keyboard in any app, tap the big button, speak, tap again: the text appears at the cursor. Recording and recognition both happen inside the keyboard, offline. Needs iOS 26.

Touching the button starts opening the microphone without waiting for the finger to lift. The keyboard prepares the audio pipeline at the same time, and queues sound while the model loads. The vibration and **Recording** timer start with the first audio buffer. The timer counts audio received, not time since the tap. The same dot matrix as on the Mac follows your voice and turns blue during transcription. Tap anywhere on the waveform to stop. With Reduce Motion on, the timer and stop key remain without the animation. iOS can still take a moment to open the microphone; it isn't kept on between dictations.

```sh
scripts/ios.sh --test       # dictates a spoken phrase in the simulator
scripts/ios.sh --install    # builds for the connected iPhone and installs
```

Then open tinyhex on the iPhone and follow its three steps. With a free Apple account the app stops opening after 7 days; run `--install` again.

iOS refuses the microphone to keyboards, so an invisible web page inside the keyboard records, as in Raycast, Hex and others. Apple does not document this and could close it. Hiding the keyboard ends the recording; its text waits for the next time the keyboard opens.

A keyboard also gets little memory, so speech is cut at pauses into pieces of 6 to 12 seconds and decoded while you speak. On a Mac this keeps a minute of speech at 110 MB instead of 230.

## How it works

| File | Does |
|---|---|
| `merge.blood` | joins the English and Russian passes into one text |
| `app.blood` | key rules, state, the window and the indicator |
| `scope.blood` | the indicator animation, ported from Blood Hex (MIT) |
| `history.blood` | `~/Library/Application Support/tinyhex/history.jsonl` |
| `main.blood` | event loop and command line |
| `phone.blood` | iPhone: where to cut speech and how to join the pieces |
| `ios/Keyboard` | iPhone: the keyboard, its microphone and the model thread |
| `ios/App` | iPhone: permission, setup steps and a field to try it |
| `mac/host.m` | key, microphone, files, model threads, paste, menu bar icon |

TinyASR hears one language per pass, so each recording is decoded as English and as Russian at the same time. Cyrillic stretches come from the Russian pass and the rest from the English one. Word error rate on 40 Russian, 40 English and 30 joined FLEURS clips:

| | Russian | English | Both in one recording |
|---|---|---|---|
| Two passes, merged | 7.7% | 6.6% | 8.9% |
| Detect the language, then one pass | 7.7% | 6.5% | 31.6% |

English terms inside a Russian sentence usually come out in Cyrillic ("пул реквест").

## License

GPL-3.0-or-later, because TinyASR and its models are.
