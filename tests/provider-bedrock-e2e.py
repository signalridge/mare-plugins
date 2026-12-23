#!/usr/bin/env python3
"""provider-bedrock E2E: real `mare -p` runs against a loopback Bedrock (no AWS account).

The server checks every SigV4 signature itself (Python hmac over the raw received body), so the
plugin's signer is verified independently of its own code. Covered: SigV4 from the AWS_*
environment, the default `aws configure export-credentials` command (with the EKS/ECS token
variables passed through), a Bedrock API key as a bearer token with no SigV4 headers, the
provider-level `fine_grained_tool_streaming = false` dropping the beta header, and a missing
region failing before anything is sent.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MARE = os.environ["MARE_BIN"]
MODEL = "global.anthropic.claude-sonnet-5-5"
REQUESTS: list[dict] = []


def sse() -> bytes:
    events = [
        (
            "message_start",
            {
                "type": "message_start",
                "message": {
                    "id": "msg_1",
                    "type": "message",
                    "role": "assistant",
                    "content": [],
                    "model": MODEL,
                    "usage": {"input_tokens": 1, "output_tokens": 0},
                },
            },
        ),
        (
            "content_block_start",
            {
                "type": "content_block_start",
                "index": 0,
                "content_block": {"type": "text", "text": ""},
            },
        ),
        (
            "content_block_delta",
            {
                "type": "content_block_delta",
                "index": 0,
                "delta": {"type": "text_delta", "text": "bedrock pong"},
            },
        ),
        ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        (
            "message_delta",
            {
                "type": "message_delta",
                "delta": {"stop_reason": "end_turn"},
                "usage": {"output_tokens": 2},
            },
        ),
        ("message_stop", {"type": "message_stop"}),
    ]
    return "".join(
        f"event: {name}\ndata: {json.dumps(data)}\n\n" for name, data in events
    ).encode()


class Bedrock(BaseHTTPRequestHandler):
    def do_POST(self) -> None:
        body = self.rfile.read(int(self.headers.get("content-length", "0")))
        REQUESTS.append(
            {
                "method": "POST",
                "path": self.path,
                "headers": {k.lower(): v for k, v in self.headers.items()},
                "body": body,
            }
        )
        payload = sse()
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("content-length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *_args) -> None:
        pass


def hmac256(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


AUTH_RE = re.compile(
    r"AWS4-HMAC-SHA256 Credential=([^/]+)/(\d{8})/([^/]+)/([^/]+)/aws4_request, "
    r"SignedHeaders=([^,]+), Signature=([0-9a-f]{64})"
)


def verify_sigv4(
    req: dict, access_key: str, secret: str, token: str | None, region: str
) -> None:
    """Recompute the signature from what arrived (AWS "create a canonical request")."""
    h = req["headers"]
    m = AUTH_RE.fullmatch(h.get("authorization", ""))
    assert m, h
    key_id, day, scope_region, service, signed, signature = m.groups()
    assert (key_id, scope_region, service) == (access_key, region, "bedrock"), (
        m.groups()
    )
    expected = ["host", "x-amz-content-sha256", "x-amz-date"] + (
        ["x-amz-security-token"] if token else []
    )
    assert signed.split(";") == expected, signed
    assert h.get("x-amz-security-token") == token, h
    body_hash = hashlib.sha256(req["body"]).hexdigest()
    assert h["x-amz-content-sha256"] == body_hash, (
        "signed hash is not the hash of the bytes sent"
    )
    assert day == h["x-amz-date"][:8]
    canonical = "\n".join(
        [
            req["method"],
            req["path"],
            "",
            "".join(f"{n}:{h[n]}\n" for n in expected),
            signed,
            body_hash,
        ]
    )
    scope = f"{day}/{region}/bedrock/aws4_request"
    to_sign = "\n".join(
        [
            "AWS4-HMAC-SHA256",
            h["x-amz-date"],
            scope,
            hashlib.sha256(canonical.encode()).hexdigest(),
        ]
    )
    k = hmac256(("AWS4" + secret).encode(), day)
    for part in (region, "bedrock", "aws4_request"):
        k = hmac256(k, part)
    assert hmac.new(k, to_sign.encode(), hashlib.sha256).hexdigest() == signature, (
        "signature mismatch"
    )


def mare_version() -> str:
    out = subprocess.run(
        [MARE, "--version"], capture_output=True, text=True, check=True
    ).stdout
    return out.split()[1]


def main() -> None:
    server = ThreadingHTTPServer(("127.0.0.1", 0), Bedrock)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base_url = f"http://127.0.0.1:{server.server_port}/anthropic"
    tmp = Path(
        tempfile.mkdtemp(prefix="mare-bedrock-e2e.", dir=os.environ.get("TMPDIR"))
    )
    try:
        package, home, work, fakebin = (
            tmp / "package",
            tmp / "home",
            tmp / "work",
            tmp / "bin",
        )
        for d in (package / "plugins", home / "config", work, fakebin):
            d.mkdir(parents=True)
        shutil.copy(REPO / "mare-plugin.toml", package)
        shutil.copytree(
            REPO / "plugins" / "provider-bedrock",
            package / "plugins" / "provider-bedrock",
        )
        # A development build of the core that already has the endpoint sign hook still reports
        # the previous release number; let it load the copy under test (signing is checked below).
        manifest = package / "plugins" / "provider-bedrock" / "mare-plugin.toml"
        manifest.write_text(
            re.sub(
                r"(?m)^requires = .*$",
                f'requires = ">={mare_version()}"',
                manifest.read_text(),
            ),
            encoding="utf-8",
        )
        git = [
            "git",
            "-C",
            str(package),
            "-c",
            "user.name=mare test",
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "commit.gpgsign=false",
        ]
        subprocess.run(["git", "init", "-q", "-b", "main", str(package)], check=True)
        subprocess.run(git + ["add", "-A"], check=True)
        subprocess.run(git + ["commit", "-qm", "fixture"], check=True)
        (home / "config" / "init.lua").write_text(
            f'mare.setup {{ model = "bedrock/{MODEL}" }}\n'
            f'mare.plugins.add {{ {{ "test/provider-bedrock", url = "file://{package}" }} }}\n'
            f'mare.plugin("provider-bedrock", {{ base_url = "{base_url}" }})\n'
            'mare.provider("bedrock", { fine_grained_tool_streaming = false })\n',
            encoding="utf-8",
        )
        clean = {k: v for k, v in os.environ.items() if not k.startswith("AWS_")}
        clean["MARE_HOME"] = str(home)
        subprocess.run(
            [MARE, "-C", str(work), "plugin", "sync"],
            env=clean,
            check=True,
            capture_output=True,
        )

        def run(env: dict, *, ok: bool = True) -> subprocess.CompletedProcess:
            REQUESTS.clear()
            r = subprocess.run(
                [MARE, "-C", str(work), "-p", "hi"],
                env={**clean, **env},
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=120,
            )
            assert (r.returncode == 0) == ok, (r.returncode, r.stdout, r.stderr)
            if ok:
                assert "bedrock pong" in r.stdout, r.stdout + r.stderr
            return r

        # SigV4 from the mare process's own AWS_* variables (a child would not see them).
        run(
            {
                "AWS_REGION": "eu-central-1",
                "AWS_ACCESS_KEY_ID": "AKIDE2EENV",
                "AWS_SECRET_ACCESS_KEY": "e2e-env-secret",
                "AWS_SESSION_TOKEN": "e2e-env-session",
            }
        )
        assert len(REQUESTS) == 1 and REQUESTS[0]["path"] == "/anthropic/v1/messages", (
            REQUESTS
        )
        verify_sigv4(
            REQUESTS[0],
            "AKIDE2EENV",
            "e2e-env-secret",
            "e2e-env-session",
            "eu-central-1",
        )

        # No keys at all: the default `aws configure export-credentials --format process`, which
        # still sees the web-identity token file name the child environment would otherwise drop.
        seen = tmp / "aws-saw"
        aws = fakebin / "aws"
        aws.write_text(
            "#!/bin/sh\n"
            f'printf "%s|%s\\n" "$*" "$AWS_WEB_IDENTITY_TOKEN_FILE" > "{seen}"\n'
            'printf \'{"Version":1,"AccessKeyId":"AKIDE2ECLI","SecretAccessKey":"e2e-cli-secret"}\'\n',
            encoding="utf-8",
        )
        aws.chmod(0o755)
        run(
            {
                "AWS_DEFAULT_REGION": "ap-northeast-1",
                "PATH": f"{fakebin}{os.pathsep}{os.environ['PATH']}",
                "AWS_WEB_IDENTITY_TOKEN_FILE": "/var/run/secrets/eks/token",
            }
        )
        assert (
            seen.read_text().strip()
            == "configure export-credentials --format process|/var/run/secrets/eks/token"
        ), seen.read_text()
        verify_sigv4(
            REQUESTS[0], "AKIDE2ECLI", "e2e-cli-secret", None, "ap-northeast-1"
        )

        # A Bedrock API key wins over AWS credentials and is the only authentication sent.
        run(
            {
                "AWS_REGION": "us-east-1",
                "AWS_BEARER_TOKEN_BEDROCK": "e2e-bedrock-key",
                "AWS_ACCESS_KEY_ID": "AKIDE2EENV",
                "AWS_SECRET_ACCESS_KEY": "e2e-env-secret",
            }
        )
        h = REQUESTS[0]["headers"]
        assert h.get("authorization") == "Bearer e2e-bedrock-key", h
        assert not [k for k in h if k.startswith("x-amz-") or k == "x-api-key"], h
        # The provider-level `fine_grained_tool_streaming = false` reaches the wire, for Bedrock
        # routes or proxies that refuse the beta header (design of signalridge/mare#1171, R1;
        # behaviour seen in Claude Code CHANGELOG.md:705).
        assert json.loads(REQUESTS[0]["body"]).get("tools"), (
            "an agent turn carries tools"
        )
        assert "fine-grained-tool-streaming" not in h.get("anthropic-beta", ""), h

        # No region: the request fails before anything is sent.
        r = run(
            {
                "AWS_ACCESS_KEY_ID": "AKIDE2EENV",
                "AWS_SECRET_ACCESS_KEY": "e2e-env-secret",
            },
            ok=False,
        )
        assert "region" in (r.stdout + r.stderr), r.stdout + r.stderr
        assert REQUESTS == [], REQUESTS
        print(
            "provider-bedrock: env SigV4, default aws export command, bearer key, beta switch and missing region passed"
        )
    finally:
        server.shutdown()
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
