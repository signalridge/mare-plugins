#!/usr/bin/env python3
"""A scripted `claude` CLI for the external-agents specs. It never contacts a model.

FAKE_CLAUDE_DIR holds `scenario.json` (what to do) and `log.jsonl` (what happened: argv, chosen
environment variables, every received frame, and pids to check for leaks). Every key is optional.
"""

import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

HOME = Path(os.environ["FAKE_CLAUDE_DIR"])
SCENARIO = json.loads((HOME / "scenario.json").read_text())
SESSION = SCENARIO.get("session_id", "claude-session-1")


def record(**entry):
    with (HOME / "log.jsonl").open("a") as log:
        log.write(json.dumps({"pid": os.getpid(), **entry}) + "\n")


def send(frame):
    sys.stdout.write(json.dumps(frame) + "\n")
    sys.stdout.flush()


def result_frame(text="done", is_error=False, **extra):
    frame = {
        "type": "result",
        "subtype": "error_during_execution" if is_error else "success",
        "is_error": is_error,
        "session_id": SESSION,
        "result": text,
    }
    frame.update(extra)
    return frame


def finish():
    events = SCENARIO.get(
        "events",
        [
            {"type": "system", "subtype": "init", "session_id": SESSION},
            result_frame("done"),
        ],
    )
    for event in events:
        send(event)


def finish_when_released():
    while not (HOME / "release").exists():
        time.sleep(0.02)
    finish()


def cancel_when_triggered():
    trigger = HOME / "cancel"
    while not trigger.exists():
        time.sleep(0.02)
    for req_id in json.loads(trigger.read_text()):
        send({"type": "control_cancel_request", "request_id": req_id})


def main():
    argv = sys.argv[1:]
    record(argv=argv, cwd=os.getcwd(), env={name: os.environ.get(name) for name in SCENARIO.get("env", [])})
    if "--version" in argv:
        print(SCENARIO.get("version", "2.1.352 (Claude Code)"))
        return SCENARIO.get("version_exit", 0)
    if argv[:2] == ["auth", "status"]:
        auth = SCENARIO.get("auth", {"loggedIn": True, "authMethod": "claude.ai"})
        print(json.dumps(auth))
        return SCENARIO.get("auth_exit", 0 if auth.get("loggedIn") else 1)
    if SCENARIO.get("ignore_term"):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    for line in sys.stdin:
        frame = json.loads(line)
        record(frame=frame)
        kind = frame.get("type")
        if kind == "control_request":
            req_id = frame["request_id"]
            subtype = (frame.get("request") or {}).get("subtype")
            if subtype == "initialize":
                if SCENARIO.get("close_stdin"):
                    os.close(0)
                    send(
                        {
                            "type": "control_response",
                            "response": {"subtype": "success", "request_id": req_id, "response": {}},
                        }
                    )
                    signal.pause()
                if SCENARIO.get("exit_on_init"):
                    return 7
                if "init_error" in SCENARIO:
                    send(
                        {
                            "type": "control_response",
                            "response": {"subtype": "error", "request_id": req_id, "error": SCENARIO["init_error"]},
                        }
                    )
                    continue
                if SCENARIO.get("hold_init"):
                    while not (HOME / "release_init").exists():
                        time.sleep(0.02)
                init_resp = {"claude_code_version": "2.1.352"}
                if "init_session_id" in SCENARIO:
                    init_resp["session_id"] = SCENARIO["init_session_id"]
                send(
                    {
                        "type": "control_response",
                        "response": {
                            "subtype": "success",
                            "request_id": req_id,
                            "response": init_resp,
                        },
                    }
                )
            elif subtype == "interrupt":
                if SCENARIO.get("ignore_interrupt"):
                    continue
                send(
                    {
                        "type": "control_response",
                        "response": {"subtype": "success", "request_id": req_id, "response": {}},
                    }
                )
                send(result_frame("", terminal_reason="interrupted"))
        elif kind == "user":
            if SCENARIO.get("grandchild"):
                record(grandchild=subprocess.Popen(["sleep", "300"]).pid)
            for early in SCENARIO.get("early", []):
                send(early)
            for event in SCENARIO.get("paced", []):
                send(event)
                time.sleep(0.005)
            if SCENARIO.get("hold"):
                threading.Thread(target=cancel_when_triggered, daemon=True).start()
                threading.Thread(target=finish_when_released, daemon=True).start()
            else:
                finish()
        elif kind == "control_response":
            resp = (frame.get("response") or {}).get("response") or {}
            if resp.get("interrupt") is True and not SCENARIO.get("ignore_interrupt"):
                send(result_frame("", terminal_reason="interrupted"))
    if SCENARIO.get("ignore_eof"):
        signal.pause()
    return 0


sys.exit(main())
