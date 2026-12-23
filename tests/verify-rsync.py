#!/usr/bin/env python3
import os
from pathlib import Path
import subprocess
import tempfile

cli = Path(__file__).resolve().parents[1] / 'bin/ai-sandbox'
with tempfile.TemporaryDirectory() as directory:
    fake = Path(directory) / 'rsync'
    for version, expected in [('3.3.0', False), ('3.4.0', False), ('3.5.1', False),
                              ('3.5.2', True), ('3.6.0', True), ('4.0.0', True),
                              ('openrsync', False)]:
        text = ('openrsync: protocol version 29\nrsync version 2.6.9 compatible'
                if version == 'openrsync' else 'rsync  version '+version+'  protocol version 32')
        fake.write_text('#!/bin/sh\ncat <<\'VERSION\'\n'+text+'\nVERSION\n')
        fake.chmod(0o700)
        result = subprocess.run([str(cli), 'check-rsync'],
            env={**os.environ, 'AI_VAULT_RSYNC': str(fake), 'PATH': directory+':'+os.environ['PATH']}, capture_output=True)
        assert (result.returncode == 0) == expected, version
print('PASS: rsync gate rejects openrsync/outdated releases and accepts current upstream')
