#!/usr/bin/env python3
"""Faux-model E2E for plugins/usage-stats: `/stats` over real saved sessions, read through RPC
`commands.run`. Every expectation is recomputed from the session files on disk: each assistant
message usage and each `usage/side-v1` record, counted once per entry_id.

Ported from opencode packages/core/test/session-stats.test.ts:49-260 (sessions of two projects,
a fork whose copied messages count once, a child session and side usage records counted, per-model
split, project filter); behaviour pins from claude-code CHANGELOG.md:98 (each response counts
once), :99 and :11509 (sub-agent usage included), :2567 (local days), :2252 and :12143 (damaged
lines do not fail the stats).
"""

import json
import os
import pathlib
import queue
import subprocess
import sys
import threading
import time

BINARY, ROOT = sys.argv[1], pathlib.Path(sys.argv[2])
A, B = ROOT / "A", ROOT / "B"
SESSIONS = ROOT / "home" / "state" / "sessions"
PRICE = {
    "input": 3,
    "output": 15,
}  # faux/echo's price in the fixture init.lua (USD per 1M tokens)
TOKENS = ("input", "output", "cache_read", "cache_write")
# Local days must differ from UTC days so a UTC bucket fails (CHANGELOG.md:2567): every mare
# process of the run uses a zone 14 h ahead of or 12 h behind UTC (POSIX sign: UTC-14 is ahead).
OFFSET_H = 14 if time.gmtime().tm_hour >= 10 else -12
os.environ["TZ"] = f"UTC{-OFFSET_H:+d}"


def local_day(ms):
    return time.strftime("%Y-%m-%d", time.gmtime(ms / 1000 + OFFSET_H * 3600))


def script(name, steps):
    path = ROOT / f"{name}.json"
    path.write_text(json.dumps(steps), encoding="utf-8")
    return dict(os.environ, MARE_FAUX_SCRIPT=str(path))


def mare(cwd, *args, env=None):
    res = subprocess.run(
        [BINARY, "-C", str(cwd), *args],
        env=env or os.environ,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=180,
    )
    assert res.returncode == 0, f"mare {args} failed: {res.stdout}{res.stderr}"
    return res.stdout


class Rpc:
    def __init__(self, cwd, args, env=None):
        self.p = subprocess.Popen(
            [BINARY, "-C", str(cwd), "--rpc", *args],
            env=env or os.environ,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
        )
        self.messages = queue.Queue()
        self.notifications = []
        self.errors = []
        threading.Thread(target=self._read, daemon=True).start()
        threading.Thread(
            target=lambda: self.errors.extend(self.p.stderr.readlines()), daemon=True
        ).start()
        self.seq = 0

    def _read(self):
        for line in self.p.stdout:
            msg = json.loads(line)
            if "method" in msg:
                self.notifications.append(msg)
            self.messages.put(msg)
        self.messages.put(None)

    def call_raw(self, method, params=None, timeout=60.0):
        self.seq += 1
        req_id = self.seq
        self.p.stdin.write(
            json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "method": method,
                    "params": params or {},
                }
            )
            + "\n"
        )
        self.p.stdin.flush()
        deadline = time.monotonic() + timeout
        while True:
            try:
                msg = self.messages.get(timeout=max(0.05, deadline - time.monotonic()))
            except queue.Empty:
                raise AssertionError(
                    f"RPC {method} timed out; stderr: {''.join(self.errors)}"
                )
            assert msg is not None, f"RPC closed; stderr: {''.join(self.errors)}"
            if msg.get("id") == req_id and "method" not in msg:
                return msg

    def call(self, method, params=None):
        msg = self.call_raw(method, params)
        assert "error" not in msg, f"RPC {method} failed: {msg}"
        return msg.get("result")

    def close(self):
        try:
            self.call("shutdown")
        finally:
            self.p.wait(timeout=20)


def stats(line, cwd=A, ui=False):
    rpc = Rpc(cwd, ["--no-session"])
    try:
        rpc.call("initialize", {"protocol_version": "3.0", "capabilities": {"ui": ui}})
        res = rpc.call("commands.run", {"line": line})["result"]
        return res, rpc.notifications
    finally:
        rpc.close()


def session_files():
    return [
        p for p in SESSIONS.rglob("*.jsonl") if not p.parent.name.endswith(".snapshots")
    ]


def records_of(path):
    """(header, [record]) of one session file; a record is one counted request."""
    lines = path.read_text(encoding="utf-8").splitlines()
    header, out = json.loads(lines[0]), []
    for line in lines[1:]:
        try:
            e = json.loads(line)
        except json.JSONDecodeError:
            continue
        src = None
        if (
            e.get("type") == "message"
            and (e.get("message") or {}).get("role") == "assistant"
        ):
            src = e["message"]
        elif e.get("type") == "custom" and e.get("kind") == "usage/side-v1":
            src = e.get("data")
        if isinstance(src, dict) and isinstance(src.get("usage"), dict):
            out.append(
                {
                    "id": e["entry_id"],
                    "at": e["created_at_ms"],
                    "usage": src["usage"],
                    "model": f"{src.get('provider_id')}/{src.get('model_id')}",
                    "side": e.get("type") == "custom",
                    "agent": "agents" in path.parts,
                    "cwd": header["cwd"],
                }
            )
    return header, out


def ledger():
    """Every request on disk, once per entry_id."""
    seen = {}
    for path in session_files():
        for r in records_of(path)[1]:
            seen.setdefault(r["id"], r)
    return list(seen.values())


def totals(records):
    t = {"requests": len(records)}
    for k in TOKENS:
        t[k] = sum(r["usage"].get(k, 0) for r in records)
    return t


def observed(bucket):
    return {"requests": bucket["requests"], **{k: bucket["tokens"][k] for k in TOKENS}}


def find(name):
    return next(p for p in session_files() if p.name.endswith(f"_{name}.jsonl"))


def seed_sessions():
    mare(
        A,
        "-p",
        "--session-id",
        "stats-a1",
        "first question in A",
        env=script("a1", [{"text": "a1 answer"}]),
    )
    # a /btw side request records usage/side-v1 in the session it was asked from
    rpc = Rpc(
        A,
        ["--session-id", "stats-a2"],
        env=script("a2", [{"text": "main answer"}, {"text": "side answer"}]),
    )
    try:
        rpc.call("initialize", {"protocol_version": "3.0", "capabilities": {}})
        sid = rpc.call("status.get")["session"]["session_id"]
        turn = rpc.call("agent.prompt", {"session_id": sid, "input": "main question"})
        rpc.call("agent.wait", {"session_id": sid, "turn_id": turn["turn_id"]})
        rpc.call("commands.run", {"line": "/btw side question"})
        deadline = time.monotonic() + 30
        while not any(r["side"] for r in records_of(find("stats-a2"))[1]):
            assert time.monotonic() < deadline, (
                "the /btw side request recorded no usage/side-v1"
            )
            time.sleep(0.1)
    finally:
        rpc.close()
    # a sub-agent run: the child session is its own file under agents/ (kind "agent")
    sub = [
        {
            "tool_calls": [
                {
                    "name": "subagent",
                    "arguments": {
                        "prompt": "child task",
                        "wait": True,
                        "tools": ["read"],
                    },
                }
            ]
        },
        {"text": "child done"},
        {"text": "parent done"},
    ]
    mare(A, "-p", "--session-id", "stats-a3", "delegate a task", env=script("a3", sub))
    mare(
        B,
        "-p",
        "-m",
        "faux/echo2",
        "--session-id",
        "stats-b1",
        "question in B",
        env=script("b1", [{"text": "b1"}]),
    )
    # the fork copies a2's messages and its side record verbatim, then adds a turn of its own
    mare(
        A,
        "-p",
        "--resume",
        "stats-a2",
        "--fork-session",
        "forked turn",
        env=script("fork", [{"text": "fork answer"}]),
    )
    mare(A, "session", "archive", "stats-a1")


def seed_old_session():
    """A session of three days ago: stats-b1's entries under new ids, 72 h earlier."""
    shift = 72 * 3600 * 1000

    def moved(v, key=""):
        if isinstance(v, dict):
            return {k: moved(x, k) for k, x in v.items()}
        if isinstance(v, list):
            return [moved(x) for x in v]
        if key in ("created_at_ms", "timestamp") and isinstance(v, (int, float)):
            return v - shift
        if key == "session_id":
            return "stats-old1"
        if key.endswith("entry_id") and isinstance(v, str):
            return "old-" + v
        return v

    src = find("stats-b1")
    lines = [json.dumps(moved(json.loads(line))) for line in src.read_text(encoding="utf-8").splitlines()]
    (src.parent / "2026-01-01T00-00-00_stats-old1.jsonl").write_text("\n".join(lines) + "\n", encoding="utf-8")


def check_preconditions(records):
    a2 = {r["id"] for r in records_of(find("stats-a2"))[1]}
    fork = next(
        p
        for p in session_files()
        if records_of(p)[0].get("parent_session_id") == "stats-a2"
    )
    copied = [r for r in records_of(fork)[1] if r["id"] in a2]
    assert copied and any(r["side"] for r in copied), (
        "the fork must hold copies of a2's records"
    )
    assert any(r["agent"] for r in records), "the sub-agent run wrote no child session"
    assert len({r["cwd"] for r in records}) == 2, records
    return fork


def test_totals_projects_side_and_subagents(records):
    res, _ = stats("/stats --all")
    # every request once: forked copies are not counted again (CHANGELOG.md:98), side requests,
    # the sub-agent's and the archived session's are counted (CHANGELOG.md:99, :11509)
    assert observed(res) == totals(records), (observed(res), totals(records))
    assert res["sessions"] == len({p for p in session_files() if records_of(p)[1]}), res
    by_root = {p["root"]: observed(p) for p in res["projects"]}
    expected = {
        cwd: totals([r for r in records if r["cwd"] == cwd])
        for cwd in {r["cwd"] for r in records}
    }
    assert by_root == expected, (by_root, expected)

    mine, _ = stats("/stats --all --project", cwd=A)
    a_records = [r for r in records if r["cwd"] == str(A)]
    assert [p["root"] for p in mine["projects"]] == [str(A)], mine["projects"]
    assert observed(mine) == totals(a_records), (observed(mine), totals(a_records))
    return res


def test_days_and_window(res, records):
    # one bucket per local calendar day (CHANGELOG.md:2567), newest first; --days 1 is today only
    by_day = {}
    for r in records:
        by_day.setdefault(local_day(r["at"]), []).append(r)
    expected = {day: totals(rs) for day, rs in by_day.items()}
    assert len(expected) == 2, expected
    assert [d["date"] for d in res["days"]] == sorted(expected, reverse=True), res["days"]
    assert {d["date"]: observed(d) for d in res["days"]} == expected, res["days"]
    today, _ = stats("/stats --days 1")
    assert observed(today) == expected[local_day(time.time() * 1000)], (observed(today), expected)


def test_cost(res, records):
    models = {m["ref"]: m for m in res["models"]}
    assert set(models) == {"faux/echo", "faux/echo2"}, models
    echo = [r for r in records if r["model"] == "faux/echo"]
    usd = (
        sum(
            r["usage"].get("input", 0) * PRICE["input"]
            + r["usage"].get("output", 0) * PRICE["output"]
            for r in echo
        )
        / 1e6
    )
    assert (
        abs(models["faux/echo"]["cost"]["usd"] - usd) < 1e-9
        and models["faux/echo"]["cost"]["incomplete"] is False
    ), models
    # echo2 has no price: its cost is unknown, and so the overall cost is incomplete
    assert models["faux/echo2"]["cost"]["incomplete"] is True, models
    assert res["cost"]["incomplete"] is True and abs(res["cost"]["usd"] - usd) < 1e-9, (
        res["cost"]
    )
    mine, _ = stats("/stats --all --project", cwd=A)
    assert (
        mine["cost"]["incomplete"] is False and abs(mine["cost"]["usd"] - usd) < 1e-9
    ), mine["cost"]


def test_deleted_source_keeps_forked_usage(fork):
    copied = [
        r for r in records_of(fork)[1] if r["at"] < records_of(fork)[0]["created_at_ms"]
    ]
    assert copied, "the fork must hold entries older than itself"
    mare(A, "session", "delete", "stats-a2", "--yes")
    after = ledger()
    assert set(r["id"] for r in copied) <= set(r["id"] for r in after)
    res, _ = stats("/stats --all")
    assert observed(res) == totals(after), (observed(res), totals(after))


def test_damaged_line_is_skipped():
    before, _ = stats("/stats --all")
    path = find("stats-b1")
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    lines.insert(2, "{not json\n")
    path.write_text("".join(lines), encoding="utf-8")
    # the overlay path too: a UI client gets the same result
    after, notes = stats("/stats --all", ui=True)
    assert observed(after) == observed(before), (observed(after), observed(before))
    assert after["skipped_entries"] >= 1 and after["skipped_sessions"] == [], after
    assert any("Usage stats" in json.dumps(n) for n in notes), notes


def main():
    seed_sessions()
    seed_old_session()
    records = ledger()
    fork = check_preconditions(records)
    res = test_totals_projects_side_and_subagents(records)
    test_days_and_window(res, records)
    test_cost(res, records)
    test_deleted_source_keeps_forked_usage(fork)
    test_damaged_line_is_skipped()
    print("usage-stats RPC E2E passed")


if __name__ == "__main__":
    main()
