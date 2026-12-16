# Local transcription and chat API

TinyASR Dictation can expose a local, OpenAI-compatible transcription API. The server binds to `127.0.0.1`, requires a key stored in the macOS Keychain, and does not send audio to a cloud service. The client supplies the audio. The API cannot control dictation, capture the microphone, insert text, read history, or access the clipboard.

> Build this branch if your installed version lacks Developer API. See the [chat quickstart](README.md#connect-to-the-local-chat-api) for a complete client example.

## Enable the server

1. Open **Developer API** in a build that includes the feature.
2. Choose a port from `1024` through `65535`, or keep the default `17890`.
3. Enable the server and click **Copy key**.
4. Keep the key in a password manager or a process environment. Do not put it in source code, a URL, a log, or a shell command.

The server accepts requests only from the same Mac. It rejects requests with a browser `Origin` header. It accepts `127.0.0.1` and `localhost` in the `Host` header, but the examples use `127.0.0.1`.

Set the connection values in the current shell. The `read` command does not echo the key or place it in shell history.

```sh
export TINYASR_ROOT_URL="http://127.0.0.1:17890"
export TINYASR_BASE_URL="$TINYASR_ROOT_URL/v1"
export TINYASR_WS_URL="ws://127.0.0.1:17890/v1/realtime"
printf 'Paste the copied TinyASR key, then press Return: '
read -r -s TINYASR_KEY
printf '\n'
export TINYASR_KEY
```

Replace `17890` in all three values if you chose another port. Unset the values when the client exits:

```sh
unset TINYASR_KEY TINYASR_ROOT_URL TINYASR_BASE_URL TINYASR_WS_URL
```

Regenerating the key disconnects current clients and invalidates the old key. Quit TinyASR or disable the server to stop listening.

## Discover models

Every HTTP request, including `GET /health`, needs this header:

```http
Authorization: Bearer <local key>
```

Check the server and list installed models:

```sh
curl --fail --silent --show-error \
  -H "Authorization: Bearer $TINYASR_KEY" \
  "$TINYASR_ROOT_URL/health"

curl --fail --silent --show-error \
  -H "Authorization: Bearer $TINYASR_KEY" \
  "$TINYASR_BASE_URL/models"
```

`GET /v1/models` returns each installed model with its API ID, display name, loading state, default aliases, and supported language codes when the model is loaded. Retrieve one entry with `GET /v1/models/{id}`. An unloaded model loads briefly when you retrieve its details or use it for recognition.

Use the model values as follows:

| Value | Meaning |
| --- | --- |
| `default` | The model selected as the primary dictation model. |
| `secondary` | The model selected as the second-language model. |
| An installed ID | A specific model from `GET /v1/models`. Imported models use IDs that start with `imported-`. |

Display titles for imported models can change without changing their API IDs. Do not construct an imported ID from its display title. Read the ID from the model list.

Use a language code returned by the model entry. Omit `language` or send `auto` for automatic selection. A code that the model does not support returns `400`. Dictation language preferences do not change API requests.

## Transcribe a file

`POST /v1/audio/transcriptions` accepts a `multipart/form-data` body with these fields:

| Field | Required | Values |
| --- | --- | --- |
| `file` | Yes | One macOS-decodable audio file. |
| `model` | Yes | `default`, `secondary`, or an installed model ID. |
| `language` | No | A supported code or `auto`. |
| `response_format` | No | `json` by default, or `text`. |
| `stream` | No | `false` by default, or `true`. Streaming requires `response_format=json`. |

The file must be no larger than 25 MiB, no longer than 30 minutes, and have a sample rate from 8 kHz through 192 kHz and 1 through 8 channels. The server stages the upload in a temporary owner-only file, removes it after opening the audio, and performs recognition locally.

Use `curl` for a JSON response:

```sh
curl --fail --silent --show-error \
  -H "Authorization: Bearer $TINYASR_KEY" \
  -F "file=@speech.wav" \
  --form-string "model=default" \
  --form-string "language=auto" \
  "$TINYASR_BASE_URL/audio/transcriptions"
```

Request plain text by setting `response_format=text`:

```sh
curl --fail --silent --show-error \
  -H "Authorization: Bearer $TINYASR_KEY" \
  -F "file=@speech.wav" \
  --form-string "model=default" \
  --form-string "response_format=text" \
  "$TINYASR_BASE_URL/audio/transcriptions"
```

Set `stream=true` to receive server-sent events. Use `curl -N` so it prints each event as it arrives:

```sh
curl -N --fail --silent --show-error \
  -H "Authorization: Bearer $TINYASR_KEY" \
  -F "file=@speech.wav" \
  --form-string "model=default" \
  --form-string "language=auto" \
  --form-string "stream=true" \
  "$TINYASR_BASE_URL/audio/transcriptions"
```

The stream contains `transcript.text.delta` events, one `transcript.text.done` event with the full `text`, and `data: [DONE]`. A recognition error is an `error` event. The server closes the stream after the final event.

Install the Python dependencies before running the SDK or live-capture examples:

```sh
python3 -m pip install 'openai[realtime]==2.48.0' sounddevice
```

The OpenAI Python SDK works with the same endpoint. Keep the key in the environment and set the local base URL explicitly:

```python
import os
from pathlib import Path

from openai import OpenAI

client = OpenAI(
    base_url=os.environ["TINYASR_BASE_URL"],
    api_key=os.environ["TINYASR_KEY"],
)

models = client.models.list().data
print([(model.id, model.name) for model in models])

model = "default"
details = client.models.retrieve(model)
print(details.id, details.languages)

result = client.audio.transcriptions.create(
    file=Path("speech.wav"),
    model=model,
    language="auto",
)
print(result.text)
```

Stream the same request with the SDK:

```python
events = client.audio.transcriptions.create(
    file=Path("speech.wav"),
    model="default",
    language="auto",
    stream=True,
)

for event in events:
    if event.type == "transcript.text.delta":
        print(event.delta, end="", flush=True)
    elif event.type == "transcript.text.done":
        print("\nFinal:", event.text)
    elif event.type == "error":
        raise RuntimeError(event.error.message)
```

## Transcribe live audio

The Realtime endpoint is:

```text
ws://127.0.0.1:17890/v1/realtime?intent=transcription
```

Send the same Bearer header during the WebSocket handshake. Send 24 kHz mono signed 16-bit little-endian PCM without a WAV header. The client controls the microphone and must commit each turn. The server does not detect turns or capture audio by itself.

This example sends one turn with the OpenAI SDK. Replace `model` and `language` with values returned by model discovery when the selected model does not support English.

```python
import base64
import wave

model = "default"
language = "en"

with client.realtime.connect(extra_query={"intent": "transcription"}) as ws:
    assert ws.recv().type == "session.created"
    ws.session.update(session={
        "type": "transcription",
        "audio": {
            "input": {
                "format": {"type": "audio/pcm", "rate": 24000},
                "transcription": {"model": model, "language": language},
                "turn_detection": None,
            }
        },
    })
    updated = ws.recv()
    if updated.type == "error":
        raise RuntimeError(updated.error.message)

    with wave.open("speech-24k-mono.wav") as audio:
        while chunk := audio.readframes(2400):
            ws.input_audio_buffer.append(
                audio=base64.b64encode(chunk).decode("ascii")
            )

    ws.input_audio_buffer.commit()
    for event in ws:
        if event.type == "error":
            raise RuntimeError(event.error.message)
        if event.type == "conversation.item.input_audio_transcription.delta":
            print(event.delta, end="", flush=True)
        if event.type == "conversation.item.input_audio_transcription.completed":
            print("\nFinal:", event.transcript)
            break
```

For live capture, read WebSocket events in a thread that is separate from the audio sender. The server sends standard transcription deltas while audio is arriving when successive drafts agree on whole words. Short utterances may produce text only at commit. Append deltas for display, then replace the entire turn with the completed transcript, which can correct earlier words. The following example uses `sounddevice` for 100 ms microphone chunks and uses the raw WebSocket client so the two directions are visible:

```python
import base64
import json
import os
import queue
import sys
import threading
import time

import sounddevice as sd
from websockets.sync.client import connect


CHUNK_FRAMES = 2400
RECV_TIMEOUT = 0.5


def microphone_chunks(seconds, stop):
    chunks = queue.Queue()

    def callback(indata, frames, time_info, status):
        if status:
            print(status, file=sys.stderr)
        chunks.put(bytes(indata))

    with sd.RawInputStream(
        samplerate=24000,
        blocksize=CHUNK_FRAMES,
        channels=1,
        dtype="int16",
        callback=callback,
    ):
        deadline = time.monotonic() + seconds
        while not stop.is_set() and time.monotonic() < deadline:
            try:
                yield chunks.get(timeout=0.5)
            except queue.Empty:
                pass


def transcribe_live(seconds=10):
    state = {"error": None, "transcript": ""}
    state_lock = threading.Lock()
    stop = threading.Event()
    committed = []
    latest_preview = None
    ws_url = os.environ["TINYASR_WS_URL"] + "?intent=transcription&preview=1"
    headers = {"Authorization": f"Bearer {os.environ['TINYASR_KEY']}"}

    with connect(ws_url, additional_headers=headers) as ws:
        def remember_error(error):
            with state_lock:
                if state["error"] is None:
                    state["error"] = error
            stop.set()
            try:
                ws.close()
            except BaseException:
                pass

        def receive_json():
            while not stop.is_set():
                try:
                    return json.loads(ws.recv(timeout=RECV_TIMEOUT))
                except TimeoutError:
                    pass
            return None

        created = receive_json()
        if created is None:
            raise RuntimeError("WebSocket stopped before session creation")
        if created["type"] != "session.created":
            raise RuntimeError(created)
        ws.send(json.dumps({
            "type": "session.update",
            "session": {
                "type": "transcription",
                "audio": {
                    "input": {
                        "format": {"type": "audio/pcm", "rate": 24000},
                        "transcription": {"model": "default", "language": None},
                        "turn_detection": None,
                    }
                },
            },
        }))
        updated = receive_json()
        if updated is None:
            raise RuntimeError("WebSocket stopped before session update")
        if updated["type"] == "error":
            raise RuntimeError(updated)

        def send_audio():
            try:
                for chunk in microphone_chunks(seconds, stop):
                    if stop.is_set():
                        return
                    ws.send(json.dumps({
                        "type": "input_audio_buffer.append",
                        "audio": base64.b64encode(chunk).decode("ascii"),
                    }))
                if not stop.is_set():
                    ws.send(json.dumps({"type": "input_audio_buffer.commit"}))
            except BaseException as error:
                remember_error(error)

        def receive_events():
            nonlocal latest_preview
            try:
                while not stop.is_set():
                    event = receive_json()
                    if event is None:
                        return
                    event_type = event["type"]
                    if event_type == "error":
                        raise RuntimeError(event)
                    if event_type == "tinyasr.preview":
                        latest_preview = event["text"]
                        print("\r" + latest_preview, end="", flush=True)
                    elif event_type == "conversation.item.input_audio_transcription.delta":
                        committed.append(event["delta"])
                        if latest_preview is None:
                            print("\r" + "".join(committed), end="", flush=True)
                    elif event_type == "conversation.item.input_audio_transcription.completed":
                        state["transcript"] = event["transcript"]
                        print("\r" + state["transcript"])
                        stop.set()
                        return
            except BaseException as error:
                if not stop.is_set():
                    remember_error(error)

        sender = threading.Thread(target=send_audio)
        receiver = threading.Thread(target=receive_events)
        receiver.start()
        sender.start()
        sender.join()
        receiver.join()

    with state_lock:
        error = state["error"]
    if error is not None:
        raise error
    return state["transcript"]


print(transcribe_live())
```

The `tinyasr.preview` event is available only when the URL contains `preview=1`. Its `text` is a revisable full draft. Replace the displayed draft with that value. Do not append a preview to transcription deltas. Keep stable deltas and the preview as separate state, then replace the entire turn with `conversation.item.input_audio_transcription.completed.transcript`.

Use `input_audio_buffer.clear` to discard a turn. Send another `session.update` after a commit or clear to select a different model or language. Send chunks near 100 ms so the client can update the UI without creating unnecessary WebSocket messages.

## Errors and limits

HTTP errors use this shape when the request reaches the API:

```json
{
  "error": {
    "message": "Model unavailable. Use an installed ID from GET /v1/models.",
    "type": "invalid_request_error",
    "code": "tinyasr_404"
  }
}
```

Common statuses are:

| Status | Cause |
| --- | --- |
| `401` | Missing or invalid key, a browser `Origin`, or a host that is not loopback. |
| `400` | Invalid multipart data, an unsupported language, or an invalid audio file. |
| `404` | Unknown endpoint or unavailable model. |
| `413` | Audio exceeds 25 MiB, or an HTTP request exceeds 26 MiB. |
| `429` | Another API transcription already owns the recognition slot. |
| `500` | The server could not stage or process the request. |

Realtime errors arrive as `error` events. A WebSocket handshake still needs the Bearer header and can fail with `401` before any event is sent.

The API supports transcription only. It does not provide chat completions, translation, WebRTC, server-side turn detection, prompts, timestamps, temperature controls, speaker labels, or browser access. It accepts up to eight connected clients, but only one API recognition stream runs at a time. HTTP streaming and Realtime connections close after 120 seconds without traffic. A Realtime audio message is limited to 4 MiB, pending messages to 12 MiB, and each turn to 30 minutes.

## Give an agent an integration brief

Paste this prompt into a coding agent that must integrate the API:

```text
Integrate TinyASR's local transcription API without adding a cloud transcription path.

First verify that the selected TinyASR build has a Developer API page and exposes
GET /health. If the feature is missing, stop and report that the public main or
release build does not contain the local API implementation.

Use TINYASR_ROOT_URL, TINYASR_BASE_URL, TINYASR_WS_URL, and TINYASR_KEY from the
environment. Never hardcode or log the key. Never send audio to a non-loopback
host. Discover models with GET /v1/models and select a returned ID or the
default/secondary alias. Discover languages from the selected model instead of
assuming one.

For files, send multipart file and model fields to
POST /v1/audio/transcriptions. Use response_format=json for stream=true and
handle transcript.text.delta, transcript.text.done, [DONE], and error events.

For live audio, send mono PCM16 little-endian audio at 24000 Hz without a WAV
header to /v1/realtime. Send a transcription session.update, read events in a
thread concurrent with audio capture and sends, and commit each turn. If using
preview=1, replace the draft with each tinyasr.preview text. Do not concatenate
preview text with stable deltas. Replace the turn with the completed transcript.

Run only loopback smoke tests. Do not modify the installed TinyASR app, its
Keychain key, or persistent model data. Report the chosen model, language,
endpoint, and every verification failure.
```

## Run the isolated smoke test

The full verifier is present only in the source snapshot that includes the local API implementation. It starts the app with `--test-api` on a random loopback port, creates a disposable key, synthesizes temporary speech with the macOS Samantha voice, and removes the temporary process and audio. It does not use a fixed port or a real API key.

Run it only when you have both `verify_api.py` and a binary that supports `--test-api`:

```sh
python3 -m venv .build/api-env
.build/api-env/bin/python -m pip install 'openai[realtime]==2.48.0'
.build/api-env/bin/python verify_api.py "/path/to/TinyASR Dictation.app/Contents/MacOS/TinyASRDictation"
```

The test needs the macOS `Samantha` voice and the bundled English model. It verifies authentication, browser-Origin rejection, model discovery, request validation, JSON and text file responses, SSE, two committed Realtime turns, previews, the busy `429` response, and recovery after clearing a live turn. A clean public checkout cannot run this command because the verifier and server sources are absent there.

## Optional ChatGPT chat API

Sign in through **Open ChatGPT Chat…**. In **Developer API**, enable
**Allow local clients to send chat to ChatGPT**. Copy the existing API key.
Every client with that key can now send chat messages to OpenAI using your
ChatGPT plan. Disable chat to remove that access. The same key continues to
authorize speech. Previous separate chat keys no longer authorize requests.

Use `GET /v1/models` for speech and cached chat models when chat is enabled.
Speech discovery works without a cloud connection. After a restart, the
combined list contains only speech until `GET /v1/chat/models` or the native
chat window loads the signed-in account's catalog. The chat endpoint refreshes
that catalog and fills the in-memory cache used by the combined list. Speech entries have
`owned_by: tinyasr`; chat entries have `owned_by: openai`.

Send JSON to `POST /v1/chat/completions` with `model`, `messages` and optional
boolean `stream`. Text messages may use system, user or assistant roles.
Include conversation history in each request. Other options, tools and nontext
content are rejected. Streaming returns SSE chunks and a final `[DONE]`
marker; interrupted streams may contain an error event instead.

For the local tester, run `cd api-tester && npm ci && npm start` and open
http://127.0.0.1:17892. Paste the shared key and load models in each section.
Keys remain in page memory. The relay accepts only loopback targets and its own
browser origin.
