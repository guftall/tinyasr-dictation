#!/usr/bin/env python3
"""Exercise the installed app's audio conversion and real TinyASR inference."""
import pathlib
import json
import subprocess
import tempfile
import wave

binary = pathlib.Path.home() / "Applications/TinyASR Dictation.app/Contents/MacOS/TinyASRDictation"
cases = [
    ("Samantha", "The quick brown fox jumps over the lazy dog. Please add a search button to the dashboard.", "search button"),
    ("Milena", "Привет, это проверка распознавания речи. Добавь кнопку поиска на страницу.", "кнопку поиска"),
    ("Lesya", "Привіт, це перевірка розпізнавання мовлення. Додай кнопку пошуку на сторінку.", "кнопку пошуку"),
]
with tempfile.TemporaryDirectory(prefix="tinyasr-verify-") as temp:
    directory = pathlib.Path(temp)
    for voice, spoken, expected in cases:
        audio = directory / f"{voice}.aiff"
        subprocess.run(["say", "-v", voice, "-o", str(audio), spoken], check=True)
        output = subprocess.run([str(binary), "--stream-file", str(audio)], check=True, text=True, capture_output=True).stdout
        updates = [json.loads(line) for line in output.splitlines()]
        result = updates[-1]["text"]
        assert updates[-1]["final"] is True
        partials = [update for update in updates if not update["final"] and update["text"]]
        assert len(partials) >= 2, (voice, updates)
        assert any(update["audioSeconds"] < 0.8 * updates[-1]["audioSeconds"] for update in partials), (voice, updates)
        assert expected in result, (voice, result)
        print(f"PASS {voice}: {len(partials)} live updates; final: {result}")
    silence = directory / "silence.wav"
    with wave.open(str(silence), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(16000)
        audio.writeframes(bytes(16000 * 2 * 3))
    result = subprocess.run([str(binary), "--transcribe", str(silence)], check=True, text=True, capture_output=True).stdout.strip()
    assert result == "", result
    print("PASS silence: no transcript")
