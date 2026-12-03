"""Exercise the app's bundled runner without a provider login or a source checkout."""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from threading import Timer


@contextmanager
def runner(script, home, extra_env=None):
    env = {
        "HOME": str(home),
        "PATH": os.environ["PATH"],
        "BUN_INSTALL_AUTO": "disable",
        **(extra_env or {}),
    }
    with subprocess.Popen(
        [shutil.which("bun"), script], cwd=home, env=env,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
    ) as child:
        # Bound deadlocks including a partial JSON line. Closing the host's pipes
        # also gives the app-server child EOF.
        timeout = Timer(30, child.kill)
        timeout.start()
        sequence = 0
        events = []

        def read():
            line = child.stdout.readline()
            if not line:
                raise RuntimeError("Runner exited or exceeded its 30-second deadline")
            item = json.loads(line)
            if item["type"] == "event":
                events.append(item["event"])
            return item

        def request(op, expect_ok=True, **fields):
            nonlocal sequence
            sequence += 1
            child.stdin.write(json.dumps(dict(op=op, id=sequence, **fields)) + "\n")
            child.stdin.flush()
            while True:
                item = read()
                if item["type"] == "response":
                    assert (item["op"], item["id"]) == (op, sequence), item
                    assert item["ok"] is expect_ok, item
                    return item

        def wait_event(name):
            while not any(e["event"] == name for e in events):
                read()
            return next(e for e in events if e["event"] == name)

        def turn(session, text):
            events.clear()
            request("prompt", sessionId=session, text=text)
            assert wait_event("turn:end")["status"] == "completed"
            assert all(e.get("sessionId", session) == session for e in events)
            blocks = {e["block"]["id"]: e["block"]["type"] for e in events if e["event"] == "block:start"}
            reply = "".join(e["text"] for e in events
                            if e["event"] == "block:delta" and blocks[e["blockId"]] == "text")
            assert reply == "Echo: " + text, reply

        try:
            yield request, turn, wait_event
            request("shutdown")
            assert child.wait(timeout=5) == 0
        finally:
            timeout.cancel()
            if child.poll() is None:
                child.kill()


def verify_chat(script, home):
    # Exercise the actual Pi adapter's process-exit path with a local stand-in.
    pi = home / "pi"
    pi.write_text("""#!/bin/sh
while IFS= read -r line; do
  case "$line" in
    *'"type":"prompt"'*) exit 7 ;;
  esac
done
""")
    pi.chmod(0o755)
    env = {"PATH": str(home) + os.pathsep + os.environ["PATH"]}
    with runner(script, home, env) as (request, turn, wait_event):
        assert any(h["id"] == "echo" and h["available"] for h in request("catalog")["harnesses"])
        request("prompt", sessionId="missing", text="orphan", expect_ok=False)
        session = request("start", harness="echo", sessionId="chat", cwd=str(home))["sessionId"]
        turn(session, "first")
        turn(session, "second")
        request("start", harness="pi", sessionId="exiting", cwd=str(home))
        request("prompt", sessionId="exiting", text="trigger exit")
        error = wait_event("turn:error")
        assert error["sessionId"] == "exiting" and "code 7" in error["message"], error
        turn(session, "after adapter exit")


def verify_codex(script, home, codex, scenario, config):
    # Observe arguments at the actual executable boundary and let Codex parse
    # the configuration and initialize a thread. No model turn is submitted.
    settings = home / "config.toml"
    settings.write_text(config)
    wrapper = home / "codex"
    wrapper.write_text('#!/bin/sh\nif [ "$1" = app-server ]; then printf "%s\\n" "$@" > "$ARGV_LOG"; fi\nexec "$REAL_CODEX" "$@"\n')
    wrapper.chmod(0o755)
    log = home / "args"
    env = {"OPENSCOUT_CODEX_BIN": str(wrapper), "CODEX_HOME": str(home),
           "REAL_CODEX": codex, "ARGV_LOG": str(log), "OPENSCOUT_CLI_BIN": "/usr/bin/true"}
    with runner(script, home, env) as (request, _, _):
        response = request("start", harness="codex", sessionId="probe", cwd=str(home),
                           options={"launchArgs": ["--model", "gpt-5.4", "--reasoning-effort", "high"],
                                    "approvalPolicy": "on-request", "sandbox": "read-only"},
                           expect_ok=scenario != "invalid")
        if scenario == "invalid":
            assert response["error"] and not log.exists(), response
            return
        args = log.read_text().splitlines()
        assert "--model" not in args and "--reasoning-effort" not in args, args
        overrides = [args[i+1] for i, arg in enumerate(args) if arg == "-c"]
        for key, value in [("model", "gpt-5.4"), ("model_reasoning_effort", "high")]:
            assert any(arg.split("=", 1)[0] == key and arg.split("=", 1)[1].strip('"') == value
                       for arg in overrides), args
        scout = {arg.split("=", 1)[0] for arg in overrides if arg.startswith("mcp_servers.scout.")}
        expected = {"mcp_servers.scout." + key for key in ("command", "args", "cwd")}
        assert scout == (expected if scenario == "missing" else set()), args


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runner", type=Path)
    parser.add_argument("--codex", help="Also verify startup with this Codex executable")
    options = parser.parse_args()
    script = options.runner.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="lattices-assistant-chat-") as directory:
        verify_chat(script, Path(directory))
        print("Bundled runner streamed replies and recovered after request and adapter failures.", flush=True)
    if options.codex:
        for name, config in {
            "http": '[mcp_servers.scout]\nenabled = false\nurl = "http://127.0.0.1:1/mcp"\n',
            "stdio": '[mcp_servers.scout]\nenabled = false\ncommand = "/usr/bin/true"\n',
            "missing": "",
            "invalid": '[mcp_servers.scout\n',
        }.items():
            with tempfile.TemporaryDirectory(prefix="lattices-assistant-codex-") as directory:
                verify_codex(script, Path(directory), os.path.abspath(options.codex), name, config)
                print(f"Codex startup verified with {name} Scout configuration.", flush=True)
