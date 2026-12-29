"""A /loop task survives a compaction and a restart of the same session (`mare -c`)."""
import json
import pathlib
import queue
import subprocess
import sys
import threading
import time

binary, cwd, report_path = sys.argv[1:]


class Mare:
    def __init__(self, *args):
        self.process = subprocess.Popen([binary, "-C", cwd, "--rpc", "--yolo", *args], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8")
        self.messages, self.responses, self.errors, self.serial = [], queue.Queue(), [], 0
        threading.Thread(target=self.read, daemon=True).start()
        threading.Thread(target=lambda: self.errors.extend(self.process.stderr), daemon=True).start()
        self.rpc("initialize", {"protocol_version": "3.0", "capabilities": {"ui": True}})

    def read(self):
        for line in self.process.stdout:
            message = json.loads(line)
            self.messages.append(message)
            if "id" in message and "method" not in message:
                self.responses.put(message)

    def rpc(self, method, params=None):
        self.serial += 1
        request = {"jsonrpc": "2.0", "id": self.serial, "method": method, "params": params or {}}
        self.process.stdin.write(json.dumps(request) + "\n")
        self.process.stdin.flush()
        try:
            message = self.responses.get(timeout=30)
        except queue.Empty:
            raise AssertionError(f"RPC timeout: {method}; {''.join(self.errors)}") from None
        assert message["id"] == self.serial and "error" not in message, message
        return message.get("result")

    def run(self, line):
        return self.rpc("commands.run", {"line": line})

    def tasks(self):
        self.run("/schedule-probe list")
        return json.loads(pathlib.Path(report_path).read_text(encoding="utf-8"))["tasks"]

    def notices(self):
        return [m["params"].get("text", "") for m in self.messages if m.get("method") == "ui.notify"]

    def wait(self, what, check):
        deadline = time.monotonic() + 30
        while not check():
            assert time.monotonic() < deadline, f"timeout: {what}; {self.messages[-20:]}; {''.join(self.errors)}"
            time.sleep(0.1)

    def close(self):
        self.rpc("shutdown")
        self.process.wait(timeout=20)


def loop_rows(path, kind):
    entries = [json.loads(line) for line in pathlib.Path(path).read_text(encoding="utf-8").splitlines()]
    return [index for index, entry in enumerate(entries) if kind in (entry.get("type"), entry.get("kind"))]


mare = Mare()
try:
    session = mare.rpc("status.get")["session"]["session_id"]
    mare.run("/loop 30m check the deploy")
    before = mare.tasks()
    # Three turns that overflow the fixture's context window: the later ones compact.
    for word in ["first ", "second ", "third "]:
        turn = mare.rpc("agent.prompt", {"session_id": session, "input": word * 20000})["turn_id"]
        mare.rpc("agent.wait", {"session_id": session, "turn_id": turn})
    path = mare.rpc("session.get", {"session_id": session})["path"]
    mare.close()
    assert max(loop_rows(path, "compaction")) > loop_rows(path, "schedule/loop")[0], "no compaction after the loop"

    mare = Mare("-c")
    assert mare.tasks() == before, (before, mare.tasks())
    mare.wait("the restore notice", lambda: any("check the deploy" in text for text in mare.notices()))
    mare.run(f"/loop stop {before[0]['id']}")
    mare.close()

    mare = Mare("-c")
    assert mare.tasks() == [], mare.tasks()
    mare.close()
finally:
    if mare.process.poll() is None:
        mare.process.terminate()
        mare.process.wait(timeout=10)
