"""Run with the app executable path. Requires openai and websockets."""
import base64
import json
import os
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path

import httpx
from openai import OpenAI
from websockets.sync.client import connect
from websockets.exceptions import InvalidStatus


def check(port, key, audio):
    url = f"http://127.0.0.1:{port}"
    auth = {"Authorization": f"Bearer {key}"}
    with httpx.Client(base_url=url, trust_env=False) as http:
        for _ in range(100):
            try:
                assert http.get("/health").status_code == 401
                break
            except httpx.ConnectError:
                time.sleep(.05)
        assert http.get("/health", headers=auth).status_code == 200
        assert http.get("/health", headers={**auth, "Origin":"https://example.org"}).status_code == 401
        ws = f"ws://127.0.0.1:{port}/v1/realtime"
        try:
            with connect(ws):
                raise AssertionError("unauthorized WebSocket")
        except InvalidStatus as e:
            assert e.response.status_code == 401
        print("PASS authentication and origin checks")
        client = OpenAI(api_key=key, base_url=url+"/v1", max_retries=0, timeout=15)
        models = client.models.list().data
        model = "en-ru-uk"
        assert model in [m.id for m in models]
        assert "en" in client.models.retrieve(model).languages
        assert client.models.retrieve("default").id in [m.id for m in models]
        for m in models:
            if m.id.startswith("imported-"):
                assert client.models.retrieve(m.id).languages
                break
        for fields,code in [({"model":"missing"},404),({"model":model,"language":"fa"},400),({"model":model,"prompt":"no"},400)]:
            r = http.post("/v1/audio/transcriptions",headers=auth,data=fields,files={"file":audio.read_bytes()})
            assert r.status_code == code, r.text
        print("PASS models and request validation")
        def file_request(**opts):
            return client.audio.transcriptions.create(model=model,language="en",file=audio,**opts)
        assert "search" in file_request().text.lower()
        assert "search" in file_request(response_format="text").lower()
        events=list(file_request(stream=True))
        assert events[-1].type=="transcript.text.done"
        assert "search" in events[-1].text.lower()
        assert "".join(e.delta for e in events[:-1])==events[-1].text
        print("PASS file upload, text, JSON and SSE")
        with wave.open(str(audio)) as f:
            chunks = [base64.b64encode(b).decode() for b in iter(lambda:f.readframes(2400),b"")]
        with client.realtime.connect(extra_query={"intent":"transcription"}) as conn:
            assert conn.recv().type=="session.created"
            conn.session.update(session={"type":"transcription","audio":{"input":{
                "format":{"type":"audio/pcm","rate":24000},"transcription":{"model":model,"language":"en"},"turn_detection":None}}})
            assert conn.recv().type=="session.updated"
            conn.input_audio_buffer.append(audio=chunks[0])
            conn.input_audio_buffer.clear()
            assert conn.recv().type=="input_audio_buffer.cleared"
            last=None
            for _ in range(2):
                for chunk in chunks:
                    conn.input_audio_buffer.append(audio=chunk)
                conn.input_audio_buffer.commit()
                parts=[]
                for event in conn:
                    assert event.type!="error",event
                    if event.type=="input_audio_buffer.committed":
                        assert event.previous_item_id==last
                        last=event.item_id
                    elif event.type.endswith(".delta"):
                        parts.append(event.delta)
                    elif event.type.endswith(".completed"):
                        assert event.item_id==last
                        assert "search" in event.transcript.lower()
                        assert "".join(parts)==event.transcript
                        break
                else:
                    raise AssertionError("no completion")
        print("PASS Realtime SDK session, clear and two audio turns")
        with connect(ws+"?intent=transcription", additional_headers=auth) as live:
            assert json.loads(live.recv(timeout=5))["type"]=="session.created"
            live.send(json.dumps({"type":"session.update","session":{"type":"transcription","audio":{"input":{"transcription":{"model":model,"language":"en"}}}}}))
            assert json.loads(live.recv(timeout=5))["type"]=="session.updated"
            for chunk in chunks:
                live.send(json.dumps({"type":"input_audio_buffer.append","audio":chunk}))
            first = json.loads(live.recv(timeout=5))
            assert first["type"]=="conversation.item.input_audio_transcription.delta" and first["delta"].strip(), first
            live.send(json.dumps({"type":"input_audio_buffer.commit"}))
            while True:
                result = json.loads(live.recv(timeout=5))
                assert result["type"]!="error",result
                if result["type"].endswith(".completed"):
                    assert "search" in result["transcript"].lower()
                    break
        print("PASS standard Realtime delta before commit")
        with connect(ws+"?preview=1", additional_headers=auth) as live:
            assert json.loads(live.recv(timeout=5))["type"]=="session.created"
            live.send(json.dumps({"type":"session.update","session":{"type":"transcription","audio":{"input":{"transcription":{"model":model,"language":"en"}}}}}))
            assert json.loads(live.recv(timeout=5))["type"]=="session.updated"
            for chunk in chunks:
                live.send(json.dumps({"type":"input_audio_buffer.append","audio":chunk}))
            while True:
                result=json.loads(live.recv(timeout=5))
                assert result["type"]!="error",result
                if result["type"]=="tinyasr.preview" and result["text"]:
                    break
            assert http.post("/v1/audio/transcriptions",headers=auth,data={"model":model},files={"file":audio.read_bytes()}).status_code==429
            live.send(json.dumps({"type":"input_audio_buffer.clear"}))
            while json.loads(live.recv(timeout=5))["type"]!="input_audio_buffer.cleared":
                pass
        assert "search" in file_request().text.lower()
        print("PASS live text before commit, busy response and recovery")
        client.close()


if __name__=="__main__":
    with tempfile.TemporaryDirectory() as tmp:
        audio=Path(tmp)/"test.wav"
        subprocess.run(["say","-v","Samantha","-o",str(audio),"--data-format=LEI16@24000","Please add a search button to the dashboard."],check=True)
        with socket.socket() as s:
            s.bind(("127.0.0.1",0))
            port=s.getsockname()[1]
        key=secrets.token_hex(32)
        proc=subprocess.Popen([sys.argv[1],"--test-api",str(port)],env={**os.environ,"TINYASR_TEST_KEY":key})
        try:
            check(port,key,audio)
        finally:
            proc.terminate()
            proc.wait()
