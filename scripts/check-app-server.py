#!/usr/bin/python3
"""Exercise Relay's --probe against a local, offline app-server stand-in."""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile


def server(case):
    incoming = os.fdopen(sys.stdin.fileno(), "rb", buffering=0, closefd=False)

    def receive(method):
        message = json.loads(incoming.readline())
        assert message["method"] == method, message
        return message

    def send(**payload):
        print(json.dumps(payload), flush=True)

    def reject(request_id):
        send(id=request_id, error={"code": -32602, "message": "test rejection"})

    init = receive("initialize")
    assert init["id"] == 0
    # A server may take time to initialize. No other messages should be queued.
    assert not select.select([incoming], [], [], 0.05)[0]
    if case == "init-error":
        reject(0)
    else:
        send(method="server/notice", params={})
        send(id=0, result={"userAgent": "fixture"})
        receive("initialized")
        account = receive("account/read")
        assert account["params"]["refreshToken"] is False
        send(id=account["id"], result={
            "account": None if case == "signed-out" else {"type": "chatgpt", "planType": "plus"},
            "requiresOpenaiAuth": True,
        })
        if case != "signed-out":
            limits = receive("account/rateLimits/read")
            assert limits["params"]["excludeResetCreditDetails"] is True
            legacy = {"primary": {"usedPercent": 30, "windowDurationMins": 300}}
            if case == "legacy":
                reject(limits["id"])
                retry = receive("account/rateLimits/read")
                assert "params" not in retry
                send(id=retry["id"], result={"rateLimits": legacy})
            else:
                send(id=limits["id"], result={
                    "rateLimits": legacy,
                    "ordinaryUsageAllowed": True,
                    "rateLimitsByLimitId": {
                        "other": {"primary": {"futureFormat": True}},
                        "codex": {
                            "limitId": None,
                            "primary": {"windowDurationMins": None, "usedPercent": 20},
                            "secondary": {"windowDurationMins": 10080, "usedPercent": 10},
                        },
                    },
                })
    # Keep the process alive until the client closes its input.
    assert incoming.readline() == b""


def check(binary):
    with tempfile.TemporaryDirectory() as tmp:
        executable = Path(tmp) / "codex"
        executable.write_text('#!/bin/sh\nexec "$PYTHON" "$FIXTURE" "$@"\n')
        executable.chmod(0o700)
        for case, expected in [
            ("modern", "plan=plus windows=10080m:90%,unknown:80%"),
            ("legacy", "plan=plus windows=300m:70%"),
            ("init-error", "test rejection"),
            ("signed-out", "Signed out"),
        ]:
            env = dict(os.environ, CODEX_HOME=tmp, CODEX_BINARY_PATH=str(executable),
                       PYTHON=sys.executable, FIXTURE=str(Path(__file__).resolve()), CASE=case)
            result = subprocess.run([binary, "--probe", "-AppleLanguages", "(en)"], env=env,
                                    capture_output=True, text=True, timeout=8)
            if case in ("modern", "legacy"):
                assert result.returncode == 0 and result.stdout.strip() == expected, (case, result)
            else:
                assert result.returncode == 1 and expected in result.stderr, (case, result)
            print(f"{case}: passed")


if __name__ == "__main__":
    if sys.argv[1:] == ["app-server", "--stdio"]:
        server(os.environ["CASE"])
    else:
        check(sys.argv[1] if len(sys.argv) > 1 else ".build/release/CodexRelay")
