#!/usr/bin/env python3
"""Confirm refresh preservation in a pseudo-terminal, using synthetic guests only."""
import os
from pathlib import Path
import pty
import select
import subprocess
import time

master, slave = pty.openpty()
process = subprocess.Popen(['zsh', str(Path(__file__).with_name('verify-copy.zsh')), '--refresh'],
                           stdin=slave, stdout=slave, stderr=slave)
os.close(slave)
output = b''
confirmed = False
deadline = time.monotonic() + 30
try:
    while time.monotonic() < deadline:
        ready, _, _ = select.select([master], [], [], 0.2)
        if ready:
            try:
                data = os.read(master, 65536)
            except OSError:
                break
            if not data:
                break
            output += data
            if b'Type REPLACE:' in output and not confirmed:
                os.write(master, b'REPLACE\n')
                confirmed = True
        if process.poll() is not None:
            break
    if process.poll() is None:
        process.terminate()
    process.wait(timeout=5)
finally:
    os.close(master)
print(output.decode(errors='replace'))
assert process.returncode == 0 and confirmed, 'Refresh regression failed or timed out'
assert b'PASS: confirmed refresh archives' in output
