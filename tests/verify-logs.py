#!/usr/bin/env python3
"""vault-logs and the dashboard: recording on or off, how long logs are kept, and what is never deleted."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parent.parent
TOOL = ROOT / "bin/ai_vault_activity.py"
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "bin"))
folder = tempfile.TemporaryDirectory(prefix="ai-logs.")
tmp = Path(folder.name).resolve()
volume, logs, settings = tmp / "vault", tmp / "vault/activity", tmp / "config/settings.json"
os.environ.update(AI_VAULT_VOL=str(volume), AI_VAULT_SETTINGS=str(settings))
os.environ.pop("AI_VAULT_ACTIVITY", None)
import ai_vault_actions as actions  # noqa: E402
import ai_vault_activity as activity  # noqa: E402

DAY = 24 * 3600
ended = subprocess.Popen(["true"])
ended.wait()


def run(*args, answer="", code=0):
    result = subprocess.run([sys.executable, "-I", str(TOOL), *args], input=answer, capture_output=True, text=True,
                            check=False)
    assert result.returncode == code, (args, result)
    return result.stdout + result.stderr


def start(*command):
    return run("start", "--where", "vault", "--mode", "copy", "--dir", str(tmp), "--pid", str(os.getpid()), "--",
               *command).strip()


def make(number, days, pid=ended.pid, end=True, text=None):
    path = logs / f"20260101-000000-{number:06x}.jsonl"
    lines = [{"t": 1, "k": "start", "pid": pid}] + ([{"t": 2, "k": "end", "status": 0}] if end else [])
    path.write_text(text if text is not None else
                    "".join(json.dumps(line, separators=(",", ":")) + "\n" for line in lines))
    os.utime(path, (time.time() - days * DAY,) * 2)
    return path


def names():
    return sorted(os.listdir(logs))


# Without settings nothing changes: sessions are recorded and nothing is deleted.
volume.mkdir()
first = start("true")
assert os.path.exists(first) and not settings.exists()
os.unlink(first)
ancient = make(1, 4000)
os.unlink(start("true"))
assert ancient.exists() and "Keep logs: forever" in run("logs") and "Recording: on" in run("logs")
assert "kept forever" in run("logs", "clean", code=1) and ancient.exists()

# Off and on again. Other settings in the file stay.
settings.parent.mkdir(exist_ok=True)
settings.write_text('{"network_isolation": true}')
run("logs", "off")
assert start("true") == "" and names() == [ancient.name]
run("logs", "on")
os.unlink(start("true"))
assert json.loads(settings.read_text()) == {"network_isolation": True, "activity_log": True}

# A shorter time is saved only after a confirmation, and deletes nothing by itself.
for answer in ("", "n\n"):
    assert "1 session log " in run("logs", "keep", "1", answer=answer, code=1)
    assert "activity_keep_days" not in json.loads(settings.read_text())
run("logs", "keep", "30", answer="y\n")
assert ancient.exists()
os.unlink(start("true"))
assert not ancient.exists(), "expired logs go when a session starts"
for wrong in ("0", "2", "-1", "soon"):
    run("logs", "keep", wrong, code=1)

# Each period deletes only what is older. Preview deletes nothing.
for days in (1, 7, 30):
    old, young = make(2, days + 0.1), make(3, days - 0.1)
    run("logs", "keep", str(days), answer="y\n")
    before = names()
    assert old.name in run("logs", "preview") and names() == before
    run("logs", "clean")
    assert names() == [young.name], names()
    young.unlink()
run("logs", "keep", "forever")
kept = make(4, 4000)
os.unlink(start("true"))
assert kept.exists()
kept.unlink()

# Whatever is not a finished session log stays, also with --all.
outside = tmp / "outside"
outside.mkdir()
target = outside / "20260101-000000-00000a.jsonl"
target.write_text("mine")
link = logs / "20260101-000000-00000b.jsonl"
link.symlink_to(target)
odd = [logs / name for name in ("notes.txt", "20260101-000000-00000c.jsonl.bak", "2026-000000-00000c.jsonl",
                                "20260101-000000-00000c.jsonl\n")]
for path in odd:
    path.write_text("mine")
directory = logs / "20260101-000000-00000d.jsonl"
directory.mkdir()
running = make(0xE, 90, pid=os.getpid(), end=False)
starting = make(0xF, 0, text="")
future = make(0x10, -400)
gone = [make(0x11, 90), make(0x12, 90, end=False), make(0x13, 90, text="not json\n"),
        make(0x14, 90, pid=os.getpid())]  # the last one ended, and its Terminal is still open
files = logs / (gone[1].name + ".files")
files.write_text("{}")
orphan = logs / "20260101-000000-000015.jsonl.files"
orphan.write_text("{}")
for path in (files, orphan):
    os.utime(path, (time.time() - 90 * DAY,) * 2)
stay = sorted(path.name for path in [link, *odd, directory, running, starting])
run("logs", "keep", "1", answer="y\n")
os.unlink(start("true"))
assert names() == sorted([*stay, future.name]), names()
assert "Nothing was deleted" in run("logs", "clean", "--all", answer="n\n", code=1) and future.exists()
run("logs", "clean", "--all", answer="y\n")
assert names() == stay and target.read_text() == "mine"

# A process that may not be asked can still be the session.
def forbidden(_pid, _signal):
    raise PermissionError


ask_process, os.kill = os.kill, forbidden
foreign = make(0x1A, 90, end=False)
assert foreign.name not in [name for name, _, _ in activity.old_logs(str(volume), None)]
os.kill = ask_process
foreign.unlink()

# A log that disappears meanwhile, and a session that writes while another process deletes.
found = [(make(0x16, 90).name, 1, 1), ("20260101-000000-000017.jsonl", 1, 1)]
activity.delete_logs(str(volume), found)
assert names() == stay
live = make(0x18, 90, pid=os.getpid(), end=False)
writers = [threading.Thread(target=lambda: [activity.append(str(live), "tool", n=n) for n in range(200)])
           for _ in range(2)]
for writer in writers:
    writer.start()
for _ in range(20):
    activity.delete_logs(str(volume), activity.old_logs(str(volume), None))
for writer in writers:
    writer.join()
assert len(live.read_text().splitlines()) == 401
live.unlink()
# An event that comes after the deletion does not create the file again.
try:
    activity.append(str(live), "tool")
    raise AssertionError("the log came back")
except FileNotFoundError:
    pass

# The folder itself may not be a link.
real = logs.rename(tmp / "moved")
make_dir = outside / "20260101-000000-00000a.jsonl"
os.utime(make_dir, (time.time() - 90 * DAY,) * 2)
logs.symlink_to(outside)
run("logs", "clean", "--all", answer="y\n", code=1)
assert make_dir.exists()
logs.unlink()
real.rename(logs)

# Damaged settings: nothing is recorded or deleted, and the session goes on.
expired = make(0x19, 90)
for damaged in ("{", "[]", '{"activity_log": "off"}', '{"activity_keep_days": 2}', '{"activity_keep_days": true}',
                '{"activity_keep_days": -1}'):
    settings.write_text(damaged)
    assert "damaged" in start("true") + run("logs", code=1) and expired.exists()
    run("logs", "off", code=1)
    assert settings.read_text() == damaged

# The dashboard uses the same rules. Hiding or deleting needs an answer in a macOS window.
settings.write_text("{}")
buttons = actions.Actions(str(volume), "", str(tmp / "none"), lambda: [])
asked, reply = [], [None]


def ask(_script, text, *_):
    asked.append(text)
    if reply[0] is None:
        raise actions.Cancelled


buttons._ask = ask


def press(name, value, state="done"):
    buttons.start(name, value)
    while buttons.busy:
        time.sleep(0.01)
    assert buttons.view()["state"] == state, buttons.view()
    return buttons.view()["message"]


for name, value in (("log", "off"), ("log-keep", "7"), ("log-clean", "all")):
    before = settings.read_text(), names()
    press(name, value, "cancelled")
    assert (settings.read_text(), names()) == before, name
assert len(asked) == 3
press("log-clean", "old", "failed")
for name, value in (("log", "maybe"), ("log-keep", "2"), ("log-preview", "../x"), ("log-clean", "")):
    press(name, value, "failed")
reply[0] = "yes"
press("log", "off")
press("log-keep", "7")
assert buttons._log_settings() == {"on": False, "keep": 7}
assert "1 session log" in press("log-preview", "old") and expired.exists()
press("log-clean", "old")
assert not expired.exists() and names() == stay
asked.clear()
press("log", "on")
press("log-keep", "forever")
assert not asked and buttons._log_settings() == {"on": True, "keep": None}
settings.write_text("{")
assert buttons._log_settings() is None
press("log", "on", "failed")

# A locked vault is never unlocked, and nothing is created in its place.
settings.write_text('{"activity_keep_days": 30}')
volume.rename(tmp / "locked")
for args in (("clean",), ("clean", "--all"), ("preview",)):
    assert "locked" in run("logs", *args, answer="y\n", code=1)
assert "locked" in run("logs")
assert "locked" in run("logs", "keep", "1", answer="n\n", code=1)
press("log-clean", "all", "failed")
assert not volume.exists()
print("PASS: activity log settings, retention and deletion")
