# TinyASR Dictation

Hold **Fn** to dictate into the focused editor on macOS. Speech recognition runs on your Mac using [TinyASR](https://github.com/dkaraush/tinyasr). The app shows partial results as you speak and revises them in place. It never presses Return to submit a message.

This independent SwiftUI and AppKit project is available as source and as a community macOS build. It is not affiliated with TinyASR, Apple, OpenAI or T3 Code.

## Install on Apple silicon

Download the **macOS-arm64.zip** from [GitHub Releases](https://github.com/guftall/tinyasr-dictation/releases/latest) for macOS 15 or later. Extract it and move TinyASR Dictation to Applications. Use the accompanying SHA256SUMS to check the download with `shasum -a 256`.

These automated builds use an ad hoc signature and are not notarized by Apple. Gatekeeper may block the app and Accessibility permission may need renewal after updates. For a stable local identity, build from source. Never upload personal signing keys to this repository.

## Build from source

Tested on Apple silicon with macOS 27.2.1 and Swift 6.4. Other macOS versions and Intel Macs are unverified. Install the Xcode command line tools, Git with sparse checkout support, Rust with Cargo and edition 2024 support, and Python 3 for the optional tests.

From the project directory, list available signing identities and use your own stable code signing identity. If none is available, create a local self-signed Code Signing identity in Keychain Access or use an Apple Development identity. Keep the same identity across upgrades to help preserve Accessibility access.

```sh
security find-identity -v -p codesigning
# Quit an existing copy before replacing it.
SIGNING_IDENTITY="Your code signing identity" ./build.sh
open "$HOME/Applications/TinyASR Dictation.app"
```

The build installs into `~/Applications` by default. Change the destination with `APP_DIR`. The first build needs internet access. [prepare.sh](prepare.sh) fetches a sparse checkout of the pinned engine and verifies SHA-256 digests for the two compressed model resources before building. Run `./prepare.sh` alone to fetch dependencies. Use `TINYASR_ENGINE` to point to a clean checkout at the pinned revision. The source checkout includes no developer credentials or signing files.

## Use the app

Open `~/Applications/TinyASR Dictation.app`. The app appears in the Dock and opens its model library. Closing the window removes TinyASR from the Dock and keeps Fn dictation running. Restore the window and Dock icon from **ASR → Open TinyASR**. Use **Command Q** to quit.

For hands-free dictation, press **Fn + Shift** in either order and release both keys. While holding Fn, tap Shift to toggle hands-free mode on or off. Release Fn with the lock on to keep recording or with it off to finish. Press **Fn** again or tap a key such as **Space** or **Return** to finish. Only Fn is consumed. Other keys reach the focused app immediately, so Return can send the live draft. When a typing key stops external dictation, final corrections go to the clipboard to avoid editing the changed draft. This also works in **Test**. The recording time limit still applies.

Allow Microphone and Accessibility access in the **Permissions** page. Focus a composer, hold **Fn**, speak, and release Fn to finish. The app inserts words as you speak and revises its own text. It never submits the message. Typing, clicking, changing focus, or moving the cursor in a readable editor interrupts insertion. The final transcript is also copied to the clipboard.

ChatGPT and Codex use keyboard insertion because their Accessibility values do not reliably reflect visible content. Other inputs use readable text and cursor positions when available. Fn's normal Globe action is suppressed while the app runs.

## Test transcription

Open **Test**, type a draft, place the cursor or select text, then hold **Fn** or click **Start test**. Speak, watch the live text change, then release **Fn** or click **Stop** to finalize. The test uses the selected model, language, decoding settings and recording limit. The button needs microphone access only. Fn also requires Accessibility. Test mode never types into other applications or automatically changes the clipboard. **Copy** copies the displayed text. **Clear** removes it. Each test inserts at the caret or replaces the selection. The draft is read-only while recording. Silence preserves the draft. Leaving the page, minimizing or closing the window, or hiding the app stops the test.

## Import a local model

Choose **Models → Import…** and select one or more trusted TinyASR `.tzf` or `.tzf.gz` files. The app validates each file and keeps an independent, unpacked copy in `~/Library/Application Support/TinyASR Dictation/models/Imported`. You can move or delete the original after import. A generic .tgz archive is unsupported.

Imported models appear first with an **Imported** label. Click **Select** to switch. Importing the same name and contents again reuses the copy. A different model with the same name receives a numbered suffix. GitHub updates leave imported models alone.

Click the pencil on an imported model card, enter a title, then choose **Save**. GitHub models always use their original titles. Custom titles are stored locally and searchable. Renaming leaves filenames, active selection and update tracking intact. Choose **Use default** and **Save** to reset a title.

## Choose and update models

The **Models** page lists recognizer files from `dkaraush/tinyasr/models`. Installed models appear first, including when searching by language or filename.

- **Download & select** downloads a missing model, verifies it, loads it, and selects it.
- **Select** loads an installed model without downloading it again.
- **Check for updates** fetches GitHub's current model catalog. Changed files show **Update available** and an **Update** button.
- **Update** downloads and validates the new file before replacing the installed file, then selects the updated model.

A progress bar shows received bytes, total size, and percentage across all pages. **Cancel** stops the transfer and keeps your installed model and selection. Cancellation ends when verification begins.

The library checks GitHub when opened. Installed models remain usable offline. The catalog is cached for offline browsing. Model changes are disabled during dictation. Each model starts on Automatic and remembers its own language selection across switches and restarts.

Downloads use an immutable repository revision and are verified against GitHub's blob hash and size. Decompression and engine validation happen before replacement. A corrupted download or an unsupported model format leaves the working model file intact. If a future model needs a newer TinyASR engine, the app reports the load error rather than installing it.

The original English/Russian/Ukrainian model is migrated from the app bundle into Application Support. Downloaded models, their installed revisions, and the cached catalog live in `~/Library/Application Support/TinyASR Dictation/models`. The bundled VAD remains available without an additional download.

## Configure dictation

During microphone capture, a blue-to-violet waveform with 12 rounded bars appears to the left of the MacBook notch or at the top center on Macs without a notch. Turn off **Dictation → Show waveform beside the notch** to use a dot beside ASR instead. The indicator ignores clicks, expands when recording starts and collapses when recording ends. It respects Reduce Motion.

The **Dictation** page configures the next recording:

- Language: automatic or a language supported by the selected model.
- Recognition quality: greedy, beam 4, or beam 8.
- Fn hold delay: 50 to 600 milliseconds.
- Recording limit: 2, 5, 10, or 30 minutes.

Audio is processed locally in memory. Model catalog requests and model downloads contact GitHub. Audio and transcripts are not uploaded.

## Privacy and limitations

Accessibility allows this app to monitor keyboard and mouse events, read focused editor text when available and simulate input. Live insertion overwrites the clipboard during dictation. Clipboard managers and Universal Clipboard may retain or sync text. Avoid sensitive fields. See [SECURITY.md](SECURITY.md). Try your editor with a disposable draft first. Keyboard-only mode cannot reliably detect cursor or text changes in every app.

## Verification

Install the Samantha, Milena and Lesya system voices. Run `python3 verify.py` with the English/Russian/Ukrainian model selected to test streaming recognition against generated audio in all three languages and silence.

To test rejection of a corrupt download without changing an installed model, first install English/Persian through the library. Fetch GitHub's recursive tree JSON, then run:

```sh
"$HOME/Applications/TinyASR Dictation.app/Contents/MacOS/TinyASRDictation" --test-model-integrity /path/to/tree.json
```

This downloads English/Persian with an intentionally wrong expected hash, checks rejection, compares the installed bytes before and after, and loads the preserved model.

`--stream-file AUDIO [LANGUAGES]` emits changed partial transcripts and the final result as JSON. `--transcribe AUDIO [LANGUAGES]` prints the final result. Both use the selected model.

`--test-focused-insertion` tests initial insertion, a correction, and restoration of the original T3 draft. Focus the T3 input before starting this mode. It never submits the draft.

The running app writes readiness and permission status, without transcript text, to `~/Library/Application Support/TinyASR Dictation/status.json`.


### Test download cancellation

With English/Persian installed and the GitHub catalog cached, run `"$HOME/Applications/TinyASR Dictation.app/Contents/MacOS/TinyASRDictation" --test-download-cancel`. This starts a real download with a deliberately invalid hash, cancels after observing partial progress, and compares the installed file and manifest with their original bytes.

## Continuous integration and releases

Pull requests, pushes to main and manual runs build the arm64 app and test streaming speech recognition from the extracted ZIP. Only pushing a version tag matching the bundle version (for example `v2.0.0`) publishes a release. The workflow uses the repository token with write access only in the release job.

The corresponding-source tarball includes the app source, a snapshot of the pinned engine in `engine/`, its revision in `ENGINE_REVISION`, and the two original compressed model inputs. The standard build fetches the same engine revision from GitHub. GitHub’s automatically generated source archives contain only the app repository.

## License and credits

TinyASR Dictation is licensed under the [GNU General Public License, version 3 or later](LICENSE) (SPDX `GPL-3.0-or-later`), without warranty. The application icon was generated with OpenAI image generation and is included under the same terms to the extent rights are held.

The [TinyASR engine and recognizer models](https://github.com/dkaraush/tinyasr/blob/70ba462fabf7683f1da0252f8223a94396aca4f6/README.md#license) use GPL-3.0-or-later. Silero VAD includes the [MIT notice](LICENSE-SILERO). See [third-party notices](THIRD_PARTY_NOTICES.md) for attribution and provenance.
