#!/usr/bin/env python3
"""Install the actual provider-vertex plugin through file:// and run real `mare -p` turns against a
local mock Vertex AI server (no cloud account, no live model).

Proves the wire contract of both routes (URL, API version, Bearer token, Claude body rewrite),
the gcloud ADC default with its in-process cache and 401 refresh, the user's api_key helper taking
precedence, and that a failed token command sends nothing and leaks nothing.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MARE = os.environ.get("MARE_BIN", str(ROOT.parent / "mare/target/debug/mare"))
PROJECT, LOCATION = "test-project", "us-east5"


def sse(events):
    return "".join(f"data: {json.dumps(e)}\n\n" for e in events).encode()


def gemini_text(text):
    return 200, sse(
        [
            {
                "candidates": [
                    {
                        "content": {"role": "model", "parts": [{"text": text}]},
                        "finishReason": "STOP",
                        "index": 0,
                    }
                ],
                "usageMetadata": {
                    "promptTokenCount": 5,
                    "candidatesTokenCount": 3,
                    "totalTokenCount": 8,
                },
            }
        ]
    )


def gemini_call(name):
    return 200, sse(
        [
            {
                "candidates": [
                    {
                        "content": {
                            "role": "model",
                            "parts": [{"functionCall": {"name": name, "args": {}}}],
                        },
                        "finishReason": "STOP",
                        "index": 0,
                    }
                ],
                "usageMetadata": {
                    "promptTokenCount": 5,
                    "candidatesTokenCount": 3,
                    "totalTokenCount": 8,
                },
            }
        ]
    )


def claude_text(text):
    usage = {"input_tokens": 5, "output_tokens": 3}
    return 200, sse(
        [
            {
                "type": "message_start",
                "message": {
                    "id": "msg_1",
                    "type": "message",
                    "role": "assistant",
                    "model": "claude",
                    "content": [],
                    "stop_reason": None,
                    "usage": usage,
                },
            },
            {
                "type": "content_block_start",
                "index": 0,
                "content_block": {"type": "text", "text": ""},
            },
            {
                "type": "content_block_delta",
                "index": 0,
                "delta": {"type": "text_delta", "text": text},
            },
            {"type": "content_block_stop", "index": 0},
            {
                "type": "message_delta",
                "delta": {"stop_reason": "end_turn"},
                "usage": usage,
            },
            {"type": "message_stop"},
        ]
    )


UNAUTHORIZED = (
    401,
    json.dumps(
        {
            "error": {
                "code": 401,
                "message": "token expired",
                "status": "UNAUTHENTICATED",
            }
        }
    ).encode(),
)


class Mock:
    """Records every request; answers from the scripted queue of the current scenario."""

    def __init__(self):
        self.requests, self.replies, self.lock = [], [], threading.Lock()
        mock = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("content-length") or 0))
                with mock.lock:
                    mock.requests.append(
                        {
                            "path": self.path,
                            "headers": {k.lower(): v for k, v in self.headers.items()},
                            "body": json.loads(raw or b"null"),
                        }
                    )
                    status, body = (
                        mock.replies.pop(0)
                        if mock.replies
                        else (500, b'{"error":{"message":"unscripted"}}')
                    )
                self.send_response(status)
                self.send_header(
                    "content-type",
                    "text/event-stream" if status == 200 else "application/json",
                )
                self.send_header("content-length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.origin = f"http://127.0.0.1:{self.server.server_address[1]}"

    def script(self, *replies):
        with self.lock:
            self.requests, self.replies = [], list(replies)


def counting_command(path, counter, prefix):
    """A token command printing <prefix>-<n> (n counts its runs); while <counter>.fail exists it
    prints a would-be secret and fails. (A flag file, not a variable: mare drops variables named
    like *TOKEN* from a child's environment.) On Windows it is a `.cmd` batch file, the name the
    plugin runs there (gcloud.cmd); returns the path written."""
    if os.name == "nt":
        path = path.with_suffix(".cmd")
        path.write_text(
            "@echo off\n"
            "set n=0\n"
            f'if exist "{counter}" set /p n=<"{counter}"\n'
            "set /a n=n+1\n"
            f'>"{counter}" echo %n%\n'
            f'if exist "{counter}.fail" (\n  echo leaked-secret-output\n  exit /b 3\n)\n'
            f"echo {prefix}-%n%\n",
            encoding="utf-8",
        )
        return path
    path.write_text(
        "#!/bin/sh\n"
        f'n=$(( $(cat "{counter}" 2>/dev/null || echo 0) + 1 )); echo "$n" > "{counter}"\n'
        f'if [ -e "{counter}.fail" ]; then echo leaked-secret-output; exit 3; fi\n'
        f'echo "{prefix}-$n"\n',
        encoding="utf-8",
    )
    path.chmod(0o755)
    return path


def runs(counter):
    return int(counter.read_text().strip()) if counter.exists() else 0


def check(cond, what, detail=""):
    if not cond:
        sys.exit(f"FAIL: {what}\n{detail}")


def main():
    tmp = Path(
        tempfile.mkdtemp(
            prefix="mare-provider-vertex-e2e.", dir=os.environ.get("TMPDIR")
        )
    )
    mock = Mock()
    try:
        package, home, work, bindir = (
            tmp / "package",
            tmp / "home",
            tmp / "work",
            tmp / "bin",
        )
        for d in (package / "plugins", home / "config", work, bindir):
            d.mkdir(parents=True)
        shutil.copy(ROOT / "mare-plugin.toml", package)
        shutil.copytree(
            ROOT / "plugins/provider-vertex", package / "plugins/provider-vertex"
        )
        git = ["git", "-C", str(package)]
        subprocess.run([*git, "init", "-q", "-b", "main"], check=True)
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run(
            [
                *git,
                "-c",
                "user.name=mare test",
                "-c",
                "user.email=test@example.invalid",
                "-c",
                "commit.gpgsign=false",
                "commit",
                "-qm",
                "fixture",
            ],
            check=True,
        )
        gcloud_runs, user_runs = tmp / "gcloud.count", tmp / "user.count"
        counting_command(bindir / "gcloud", gcloud_runs, "adc-token")
        user_token = counting_command(bindir / "user-token", user_runs, "user-token")
        env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith(("GOOGLE_", "GCLOUD_", "MARE_FAUX"))
        }
        env.update(
            MARE_HOME=str(home), PATH=f"{bindir}{os.pathsep}{env.get('PATH', '')}"
        )

        def configure(extra=""):
            opts = {"project": PROJECT, "location": LOCATION, "base_url": mock.origin}
            lua_opts = ", ".join(f'{k} = "{v}"' for k, v in opts.items())
            (home / "config/init.lua").write_text(
                f'mare.plugins.add {{ {{ "test/provider-vertex", url = "{package.as_uri()}",'
                f' opts = {{ ["provider-vertex"] = {{ {lua_opts} }} }} }} }}\n{extra}',
                encoding="utf-8",
            )
            for counter in (gcloud_runs, user_runs):
                counter.unlink(missing_ok=True)

        def mare(model):
            return subprocess.run(
                [MARE, "-C", str(work), "-p", "--no-session", "-m", model, "say hi"],
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=120,
            )

        configure()
        subprocess.run(
            [MARE, "-C", str(work), "plugin", "sync"],
            env=env,
            check=True,
            capture_output=True,
        )
        base = f"/projects/{PROJECT}/locations/{LOCATION}/publishers"

        # Gemini route: v1beta1 publishers/google path, ADC token as Bearer, the reply decoded.
        # Ported: goose providers/gcpvertexai.rs:1012-1025 (Gemini streamGenerateContent URL, v1beta1);
        # dim crates/dim-agent-aimux/tests/model_flow/native.rs:3409-3427 (access token, streamed reply).
        mock.script(gemini_text("vertex gemini ok"))
        r = mare("vertex/gemini-4-argon")
        check(
            r.returncode == 0 and "vertex gemini ok" in r.stdout,
            "gemini reply",
            r.stdout + r.stderr,
        )
        req = mock.requests[0]
        check(
            req["path"]
            == f"/v1beta1{base}/google/models/gemini-4-argon:streamGenerateContent?alt=sse",
            "gemini path",
            req["path"],
        )
        check(
            req["headers"].get("authorization") == "Bearer adc-token-1",
            "gemini bearer",
            req["headers"],
        )
        check(
            "x-goog-api-key" not in req["headers"],
            "no API-key header on Vertex",
            req["headers"],
        )

        # Claude route: v1 rawPredict path; the body names anthropic_version and not the model.
        # Ported: goose gcpvertexai.rs:996-1010 (streamRawPredict URL, v1);
        # vercel packages/google-vertex/src/anthropic/google-vertex-anthropic-provider.ts:265-277.
        configure()
        mock.script(claude_text("vertex claude ok"))
        r = mare("vertex/claude-sonnet-5-5")
        check(
            r.returncode == 0 and "vertex claude ok" in r.stdout,
            "claude reply",
            r.stdout + r.stderr,
        )
        req = mock.requests[0]
        check(
            req["path"]
            == f"/v1{base}/anthropic/models/claude-sonnet-5-5:streamRawPredict",
            "claude path",
            req["path"],
        )
        check(
            req["body"].get("anthropic_version") == "vertex-2023-10-16",
            "anthropic_version",
            req["body"],
        )
        check(
            "model" not in req["body"] and req["body"].get("messages"),
            "claude body without model",
            req["body"],
        )
        check(
            req["headers"].get("authorization") == "Bearer adc-token-1",
            "claude bearer",
            req["headers"],
        )

        # A 401 runs gcloud once more and resends once; the next request of the same process reuses
        # the cached token (Codex refresh_interval_ms, config/src/model_provider_defaults.rs:23).
        configure()
        mock.script(
            UNAUTHORIZED, gemini_call("no_such_tool"), gemini_text("after refresh")
        )
        r = mare("vertex/gemini-4-argon")
        check(
            r.returncode == 0 and "after refresh" in r.stdout,
            "401 refresh reply",
            r.stdout + r.stderr,
        )
        tokens = [q["headers"].get("authorization") for q in mock.requests]
        check(
            tokens
            == ["Bearer adc-token-1", "Bearer adc-token-2", "Bearer adc-token-2"],
            "401 refresh tokens",
            tokens,
        )
        check(
            runs(gcloud_runs) == 2,
            "gcloud runs: once, once more after the 401",
            runs(gcloud_runs),
        )

        # The user's api_key helper wins over the ADC default; gcloud never runs.
        configure(
            f'mare.provider("vertex", {{ api_key = {{ cmd = {{ {json.dumps(str(user_token), ensure_ascii=False)} }} }} }})\n'
        )
        mock.script(gemini_text("user token ok"))
        r = mare("vertex/gemini-4-argon")
        check(
            r.returncode == 0 and "user token ok" in r.stdout,
            "user helper reply",
            r.stdout + r.stderr,
        )
        check(
            mock.requests[0]["headers"].get("authorization") == "Bearer user-token-1",
            "user helper bearer",
            mock.requests[0]["headers"],
        )
        check(
            runs(gcloud_runs) == 0,
            "gcloud not run with a configured api_key",
            runs(gcloud_runs),
        )

        # A failing token command: the turn fails with the login hint, nothing reaches the server
        # and the command's output is not echoed. Ported: Codex
        # model-provider/src/amazon_bedrock/credential_export_tests.rs:185-235 ("fail" case).
        configure()
        mock.script(gemini_text("must not be sent"))
        Path(f"{gcloud_runs}.fail").touch()
        r = mare("vertex/gemini-4-argon")
        out = r.stdout + r.stderr
        check(
            r.returncode != 0 and "gcloud auth application-default login" in out,
            "token failure reported",
            out,
        )
        check("leaked-secret-output" not in out, "token command output not echoed", out)
        check(mock.requests == [], "no request without a token", mock.requests)
        print(
            "provider-vertex file:// install, gemini/claude wire, ADC cache + 401 refresh, user helper and token failure passed"
        )
    finally:
        mock.server.shutdown()
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
