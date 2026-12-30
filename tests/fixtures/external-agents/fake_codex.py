#!/usr/bin/env python3
"""A scripted `codex` for the external-agents specs. It never contacts a model.

FAKE_CODEX_DIR holds `scenario.json` (what to do) and `log.jsonl` (what happened: argv, chosen
environment variables, every received frame, and the pids to check for leaks). The scenario's keys
are read below; every one is optional.
"""

import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

HOME = Path(os.environ["FAKE_CODEX_DIR"])
SCENARIO = json.loads((HOME / "scenario.json").read_text())
THREAD = "thread-1"
TURN = "turn-1"


def record(**entry):
    with (HOME / "log.jsonl").open("a") as log:
        log.write(json.dumps({"pid": os.getpid(), **entry}) + "\n")


def send(frame):
    sys.stdout.write(json.dumps(frame) + "\n")
    sys.stdout.flush()


def answer(text):
    item = {"type": "agentMessage", "id": "item", "text": text, "phase": "final_answer"}
    return {"method": "item/completed", "params": {"threadId": THREAD, "turnId": TURN, "item": item}}


def ended(status):
    return {"method": "turn/completed", "params": {"threadId": THREAD, "turn": {"id": TURN, "status": status}}}


def finish():
    for event in SCENARIO.get("events", [answer("done"), ended("completed")]):
        send(event)


def finish_when_released():
    while not (HOME / "release").exists():
        time.sleep(0.02)
    finish()


def resolve_when_triggered():
    trigger = HOME / "resolve"
    while not trigger.exists():
        time.sleep(0.02)
    for req_id in json.loads(trigger.read_text()):
        send({"method": "serverRequest/resolved", "params": {"threadId": THREAD, "requestId": req_id}})


def main():
    record(argv=sys.argv[1:], cwd=os.getcwd(), env={name: os.environ.get(name) for name in SCENARIO.get("env", [])})
    if "--version" in sys.argv:
        print(SCENARIO.get("version", "codex-cli 0.181.0"))
        return SCENARIO.get("version_exit", 0)
    if SCENARIO.get("ignore_term"):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    for line in sys.stdin:
        frame = json.loads(line)
        record(frame=frame)
        method, reply = frame.get("method"), {}
        if method == "account/read":
            reply = SCENARIO.get("account", {"account": {"type": "chatgpt"}, "requiresOpenaiAuth": True})
        elif method == "initialize" and SCENARIO.get("close_stdin"):
            os.close(0)
            send({"id": frame["id"], "result": reply})
            signal.pause()
        elif method == "thread/start":
            if "thread_error" in SCENARIO:
                send({"id": frame["id"], "error": SCENARIO["thread_error"]})
                continue
            if SCENARIO.get("exit_on_thread"):
                return 7
            if SCENARIO.get("hold_thread_start"):
                while not (HOME / "release_thread").exists():
                    time.sleep(0.02)
            reply = {"thread": {"id": SCENARIO.get("thread_id", THREAD)}}
        elif method == "thread/resume":
            if "resume_error" in SCENARIO:
                send({"id": frame["id"], "error": SCENARIO["resume_error"]})
                continue
            resumed = SCENARIO.get("resume_thread_id", (frame.get("params") or {}).get("threadId", THREAD))
            reply = {"thread": {"id": resumed}}
        elif method == "turn/start":
            if SCENARIO.get("grandchild"):
                record(grandchild=subprocess.Popen(["sleep", "300"]).pid)
            for early in SCENARIO.get("early", []):
                send(early)
            reply = {"turn": {"id": TURN, "status": "inProgress"}}
        elif method == "turn/steer":
            reply = {"turnId": TURN}
        elif method == "turn/interrupt" and SCENARIO.get("ignore_interrupt"):
            continue
        if "id" in frame and method:
            send({"id": frame["id"], "result": reply})
        if method == "turn/start":
            for event in SCENARIO.get("paced", []):
                send(event)
                time.sleep(0.005)
            if SCENARIO.get("hold"):
                threading.Thread(target=resolve_when_triggered, daemon=True).start()
                threading.Thread(target=finish_when_released, daemon=True).start()
            else:
                finish()
        elif method == "turn/interrupt":
            send(ended("interrupted"))
        elif not method and (frame.get("result") or {}).get("decision") == "cancel":
            send(ended("interrupted"))
    if SCENARIO.get("ignore_eof"):
        signal.pause()
    return 0


sys.exit(main())
