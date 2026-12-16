# TinyASR Dictation


## ChatGPT chat

Open **ASR → Open ChatGPT Chat…**, then choose **Continue with ChatGPT** and authorize plan usage in the system browser. Eligible accounts can select an available model, send messages, stream replies, continue the conversation, stop a response, or start a new chat. Usage is subject to your ChatGPT plan limits. Sign out from the chat window to revoke the renewable session and remove local tokens.

Dictation remains offline by default. **Use last transcript in chat…** copies the last transcript into the editable chat draft; review it and press **Send** to transmit it. Chat messages and conversation context are sent to OpenAI when you send a message. Audio is never sent. Chat history is held in memory and is cleared by New chat or app exit.

This integration uses the official [open source sign-in flow](https://developers.openai.com/siwc/token-sharing-open-source/sign-in) and [Responses API](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference). It requires an eligible ChatGPT account and an internet connection. No API key is required.

Hold **Fn** to dictate into the focused text field on an Apple silicon Mac running macOS 15 or later. [TinyASR](https://github.com/dkaraush/tinyasr) transcribes speech locally and revises the text as you speak. The bundled model supports English, Russian and Ukrainian.

## Install

Download the **macOS-arm64.zip** from [the latest release](https://github.com/guftall/tinyasr-dictation/releases/latest), unzip it and move **TinyASR Dictation** to Applications. The release is ad hoc signed and unnotarized. Gatekeeper may block it.

Open **Permissions** and allow Microphone and Accessibility for Fn dictation. To try it with microphone access alone, open **Test → Start test**.

## Persian dictation (فارسی)

TinyASR Dictation offers an **English · Persian** model directly in the app. You can set up Persian without downloading files from Hugging Face.

1. Open **Models**, search for **Persian**, and click **Download & select** on **English · Persian**. If it’s already installed, click **Select**.
2. Choose **Dictation → Language → Persian**.
3. Open **Test** and hold **Fn** to try it.

### Optional alternative — Persian Lombalo

If you want to compare accuracy, try [Persian Lombalo on Hugging Face](https://huggingface.co/lombalo/persian-lombalo). It may work better for your voice or vocabulary. You can keep both models installed.

1. [Download `en-fa.tzf`](https://huggingface.co/lombalo/persian-lombalo/resolve/main/en-fa.tzf?download=true), then open **Models → Import…** and choose the file.
2. Click **Select** on the **Imported** card. Use the pencil to rename it **Persian Lombalo** so it’s easy to tell the two models apart.
3. Choose **Dictation → Language → Persian** for the imported model. Try the same phrase with both models in **Test**.

## Connect to the local chat API

1. Build this branch if your installed version lacks **Developer API**. Open **ASR → Open ChatGPT Chat…** and sign in with an eligible ChatGPT account.
2. In **Developer API**, enable the server and **Allow local clients to send chat to ChatGPT**. Click **Copy key**. Speech and chat share one local bearer key. Anyone with that key can use your plan while chat is enabled. Requests send the supplied conversation to OpenAI.
3. Run your client on the same Mac. The default base URL is `http://127.0.0.1:17890/v1`. Change the port if you configured another one. Keep the key in a backend secret or enter it at the prompt below. Never give clients your ChatGPT OAuth tokens.

### Python example

Save this as `chat.py` and run `python3 chat.py`. It uses the standard library, prompts privately for the local key unless `TINYASR_KEY` is set, and sends one test message.

```python
import getpass, json, os, urllib.request

base = os.getenv("TINYASR_BASE_URL", "http://127.0.0.1:17890/v1").rstrip("/")
key = os.getenv("TINYASR_KEY") or getpass.getpass("TinyASR key: ")
client = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def request(path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    headers = {"Authorization": "Bearer " + key, "Content-Type": "application/json"}
    req = urllib.request.Request(base + path, data=data, headers=headers)
    with client.open(req, timeout=120) as response:
        return json.load(response)

models = request("/chat/models")["data"]
if not models:
    raise SystemExit("No chat models available. Check ChatGPT sign-in and plan access.")
reply = request("/chat/completions", {
    "model": models[0]["id"],
    "messages": [{"role": "user", "content": "Reply with hello."}],
    "stream": False,
})
print(reply["choices"][0]["message"]["content"])
```

### Integration notes for agents

- Send `Authorization: Bearer <local key>` on every request. Use `GET /v1/chat/models` to discover current model IDs. After restart, `GET /v1/models` lists speech models until the chat catalog loads.
- Use the text subset of OpenAI Chat Completions at `POST /v1/chat/completions`. Send only `model`, `messages` and optional boolean `stream`. Each message has a `system`, `user` or `assistant` role and nonempty string content. Include prior turns yourself. Limit requests to 100 messages and 1 MiB. Tools, images and extra options such as `temperature` and `response_format` are rejected.
- For streaming, set `stream` to true and append each SSE chunk’s `choices[0].delta.content` when present. Check for errors and require `[DONE]` before accepting the result. For JSON replies, check HTTP status and `finish_reason` before using the content.
- Direct browser requests with an Origin header are rejected. To try the included local relay, run `cd api-tester && npm ci && npm start` with Node.js installed. Open [the tester](http://127.0.0.1:17892/), paste the key, choose **Load chat models**, select a model and send a message. Keep the relay and API on loopback.

## Local transcription API

See the [local API guide](API.md) for file transcription, streaming, live WebSocket transcription and chat. Speech recognition runs locally without a ChatGPT account. Leave chat disabled for speech-only access.

## Build with a coding agent

Give your agent this prompt on your Mac.

> Clone https://github.com/guftall/tinyasr-dictation or use the existing checkout. Follow the README’s “Build from source” section. Check prerequisites, build locally and run the listed checks. Report the app path and any failures. Leave existing installations and signing keys untouched. I’ll grant macOS permissions myself.

## Build from source

You need Xcode Command Line Tools, Git with sparse checkout, Rust and Cargo with edition 2024 support, and internet access for the first build. From the repository root, run this in one shell. It builds in the checkout without replacing an installed app.

```sh
set -e
xcode-select -p
swiftc --version
git --version
rustc --version
cargo --version

export APP_DIR="$PWD/.build/output"
SIGNING_IDENTITY=- ./build.sh
app="$APP_DIR/TinyASR Dictation.app"
bin="$app/Contents/MacOS/TinyASRDictation"
codesign --verify --strict "$app"
"$bin" --test-fn
"$bin" --test-tools
"$bin" --test-composer
"$bin" --test-model-import models/en-ru-uk.tzf.gz
```

[build.sh](build.sh) fetches the pinned engine and verifies both bundled model files. The dash requests ad hoc signing without a personal certificate. For a stable signature across updates, use your own signing identity instead. Never commit signing keys.

After the checks pass, quit any running copy and open `.build/output/TinyASR Dictation.app` or move it to Applications. Rebuilding may require granting Accessibility again. See [development and verification](DEVELOPMENT.md) for audio tests, build options and releases.

## Dictate

- **Hold Fn** to speak. Release to finish. TinyASR suppresses the usual Globe action.
- **Dictation → Use mouse Forward as Fn** lets the selected side button act like Fn, including Shift and Control. It takes over that button globally until disabled. Choose a different button number if your mouse uses a different mapping.
- **Fn + Shift** in either order starts hands-free recording. While holding Fn, tap Shift to toggle the notch lock. After releasing Fn, tap Fn or either Shift key to finish hands-free recording.
- **Switch apps** with ⌘Tab or the Dock while recording. In T3 Code (Beta), TinyASR continues writing to the original composer in the background while it can verify the window, field and selection. If T3 is temporarily unavailable when recording ends, TinyASR retries for up to two minutes while the draft remains unchanged. Starting another recording cancels the retry. Other apps catch up when you return to the original field. The full transcript is copied to the clipboard when you finish.
- **Dictation → Show transcript** previews your latest words below the notch. Choose Always, Only when away from the composer (default), or Off. This setting is independent of the waveform.
- **Typing** stops recording. Keys reach the focused app immediately. **Return can send the live draft** before final corrections finish.
- **Models** lists installed models first. Import trusted `.tzf` or `.tzf.gz` files, then click **Select**. TinyASR keeps its own copy. Only imported models can be renamed.
- **Dictation** remembers a language per model, initially Automatic. Adjust quality, hold delay, recording limit and waveform here.
- Closing the window keeps dictation running. Use **ASR → Open TinyASR** to reopen it or **⌘Q** to quit.

## Dictation tools

- **Control + Fn** uses a second model without changing your normal Fn selection. Hold Control first. Choose an installed model and language in **Dictation → Second language**. The default is English/Persian in Persian mode when installed. Choose Off to free the extra model memory.
- **Hover at the top center** during recording for the destination, language, timer, pause, finish and cancel controls. The time limit includes pauses. Cancel skips history and attempts to restore the original draft. Check for partial text in apps that cannot verify edits.
- **Recovery** offers Copy, Retry insertion and Dismiss after a failed edit. Return to the original unchanged field before retrying. Use Copy for editors that cannot verify their text and cursor.
- **Dictionary** replaces whole words and phrases in live and final transcripts, including Test. Rules are local spelling substitutions applied after recognition.
- **History** is off by default. Choose 24 hours, 7 days or 30 days to save completed external dictations. Search, copy or delete entries here. Test drafts and cancelled recordings are excluded.

## Privacy

Audio stays in memory on your Mac. GitHub handles model catalog requests and downloads. External dictation reads focused text when available and overwrites the clipboard, which may sync across devices. Use **Test** for a draft that stays inside the app without automatic clipboard changes. See [security and limitations](SECURITY.md).

## License and credits

TinyASR Dictation is licensed under the [GNU General Public License, version 3 or later](LICENSE) (SPDX `GPL-3.0-or-later`), without warranty. The application icon was generated with OpenAI image generation and is included under the same terms to the extent rights are held.

The [TinyASR engine and recognizer models](https://github.com/dkaraush/tinyasr/blob/70ba462fabf7683f1da0252f8223a94396aca4f6/README.md#license) use GPL-3.0-or-later. Silero VAD includes the [MIT notice](LICENSE-SILERO). See [third-party notices](THIRD_PARTY_NOTICES.md) for attribution and provenance.
