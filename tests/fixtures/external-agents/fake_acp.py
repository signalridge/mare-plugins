#!/usr/bin/env python3
"""A scripted ACP v1 agent (and optional Gemini CLI `--version` / `--policy`) for specs.

FAKE_ACP_DIR holds `scenario.json` (what to do) and `log.jsonl` (what happened: argv, chosen env
vars, copied policy TOML files, every received JSON-RPC frame, and pids to check for leaks).
It never contacts a model.
"""

import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

HOME = Path(os.environ["FAKE_ACP_DIR"])
SCENARIO = json.loads((HOME / "scenario.json").read_text())
SESSION = SCENARIO.get("session_id", "acp-session-1")


def record(**entry):
    with (HOME / "log.jsonl").open("a") as log:
        log.write(json.dumps({"pid": os.getpid(), **entry}) + "\n")


def send(frame):
    frame = {"jsonrpc": "2.0", **frame}
    sys.stdout.write(json.dumps(frame) + "\n")
    sys.stdout.flush()


def snapshot_policy_dir(argv):
    policies = {}
    for i, arg in enumerate(argv):
        if arg == "--policy" and i + 1 < len(argv):
            pdir = Path(argv[i + 1])
            if pdir.is_dir():
                for path in sorted(pdir.iterdir()):
                    if path.is_file():
                        policies[path.name] = path.read_text()
    return policies


def finish_prompt(req_id):
    for event in SCENARIO.get("events", []):
        send(event)
    if "prompt_error" in SCENARIO:
        send({"id": req_id, "error": SCENARIO["prompt_error"]})
        return
    result = {"stopReason": SCENARIO.get("stop_reason", "end_turn")}
    if "prompt_session_id" in SCENARIO:
        result["sessionId"] = SCENARIO["prompt_session_id"]
    if "usage" in SCENARIO:
        result["usage"] = SCENARIO["usage"]
    if SCENARIO.get("omit_stop_reason"):
        result.pop("stopReason", None)
    send({"id": req_id, "result": result})


def finish_when_released(req_id, cancelled_flag):
    while not (HOME / "release").exists() and not cancelled_flag.is_set():
        time.sleep(0.02)
    if not cancelled_flag.is_set():
        finish_prompt(req_id)


def main():
    argv = sys.argv[1:]
    policies = snapshot_policy_dir(argv)
    record(
        argv=argv,
        cwd=os.getcwd(),
        env={name: os.environ.get(name) for name in SCENARIO.get("env", [])},
        policies=policies if policies else None,
    )
    if "--version" in argv:
        if "version_output" in SCENARIO:
            print(SCENARIO["version_output"])
        else:
            print(SCENARIO.get("version", "0.35.0"))
        return SCENARIO.get("version_exit", 0)
    if SCENARIO.get("ignore_term"):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)

    prompt_req_id = None
    cancelled_flag = threading.Event()
    mode_thread = None

    for line in sys.stdin:
        frame = json.loads(line)
        record(frame=frame)
        method = frame.get("method")
        req_id = frame.get("id")
        params = frame.get("params") or {}

        if method == "initialize":
            if SCENARIO.get("close_stdin"):
                os.close(0)
                send({"id": req_id, "result": {"protocolVersion": 1}})
                signal.pause()
            if SCENARIO.get("exit_on_init"):
                return 7
            if "init_error" in SCENARIO:
                send({"id": req_id, "error": SCENARIO["init_error"]})
                continue
            init_result = {"protocolVersion": SCENARIO.get("protocol_version", 1)}
            if "agent_info" in SCENARIO:
                init_result["agentInfo"] = SCENARIO["agent_info"]
            if "capabilities" in SCENARIO:
                init_result["agentCapabilities"] = SCENARIO["capabilities"]
            send({"id": req_id, "result": init_result})

        elif method == "session/new":
            if "new_error" in SCENARIO:
                send({"id": req_id, "error": SCENARIO["new_error"]})
                continue
            res = {"sessionId": SESSION}
            if "modes" in SCENARIO:
                res["modes"] = SCENARIO["modes"]
            send({"id": req_id, "result": res})

        elif method == "session/load":
            if "load_error" in SCENARIO:
                send({"id": req_id, "error": SCENARIO["load_error"]})
                continue
            res = {}
            if "load_session_id" in SCENARIO:
                res["sessionId"] = SCENARIO["load_session_id"]
            if "modes" in SCENARIO:
                res["modes"] = SCENARIO["modes"]
            send({"id": req_id, "result": res})

        elif method == "session/set_mode":
            if "set_mode_error" in SCENARIO:
                send({"id": req_id, "error": SCENARIO["set_mode_error"]})
                continue
            target = params.get("modeId")
            behavior = SCENARIO.get("set_mode_behavior", "update")
            if behavior == "reply_mode":
                send({"id": req_id, "result": {"currentModeId": target}})
            elif behavior == "mismatch":
                send({"id": req_id, "result": {"currentModeId": "other"}})
            elif behavior == "silent":
                send({"id": req_id, "result": {}})
            elif behavior == "drift_after_reply":
                drift_mode = SCENARIO.get("drift_mode", "default")
                payload = (
                    json.dumps({"jsonrpc": "2.0", "id": req_id, "result": {}})
                    + "\n"
                    + json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": {
                                "sessionId": SESSION,
                                "update": {"sessionUpdate": "current_mode_update", "currentModeId": drift_mode},
                            },
                        }
                    )
                    + "\n"
                )
                sys.stdout.write(payload)
                sys.stdout.flush()
            else:
                send(
                    {
                        "method": "session/update",
                        "params": {
                            "sessionId": SESSION,
                            "update": {"sessionUpdate": "current_mode_update", "currentModeId": target},
                        },
                    }
                )
                send({"id": req_id, "result": {}})

        elif method == "session/prompt":
            prompt_req_id = req_id
            if SCENARIO.get("grandchild"):
                record(grandchild=subprocess.Popen(["sleep", "300"]).pid)
            for early in SCENARIO.get("early", []):
                send(early)
            if SCENARIO.get("mode_change_during_turn"):
                new_mode = SCENARIO["mode_change_during_turn"]

                def emit_mode_change():
                    time.sleep(SCENARIO.get("mode_change_delay", 0.05))
                    if not cancelled_flag.is_set():
                        send(
                            {
                                "method": "session/update",
                                "params": {
                                    "sessionId": SESSION,
                                    "update": {"sessionUpdate": "current_mode_update", "currentModeId": new_mode},
                                },
                            }
                        )

                mode_thread = threading.Thread(target=emit_mode_change, daemon=True)
                mode_thread.start()
            if SCENARIO.get("hold"):
                threading.Thread(target=finish_when_released, args=(req_id, cancelled_flag), daemon=True).start()
            else:
                finish_prompt(req_id)

        elif method == "session/cancel":
            if SCENARIO.get("ignore_interrupt"):
                continue
            cancelled_flag.set()
            if prompt_req_id is not None:
                send({"id": prompt_req_id, "result": {"stopReason": "cancelled"}})
                prompt_req_id = None

    if SCENARIO.get("ignore_eof"):
        signal.pause()
    return 0


sys.exit(main())
