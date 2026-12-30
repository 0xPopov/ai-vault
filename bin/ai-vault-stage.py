#!/usr/bin/env python3
"""Bind a reviewed guest snapshot to a host-owned copy baseline."""
import hashlib
import json
import os
from pathlib import Path
import stat
import secrets
import tempfile
import sys
import unicodedata


def normalize_name(name):
    return ''.join(c for c in unicodedata.normalize('NFD', name).casefold()
                   if unicodedata.category(c) != 'Cf').rstrip(' .')


def check_symlink_target(root, parent_path, path):
    content = os.readlink(path)
    for component in Path(content).parts:
        if normalize_name(component) == '.git':
            raise ValueError('Git metadata symlink target: ' + str(path.relative_to(root)))
    resolved = os.path.normpath(os.path.join(str(parent_path), content)) if not os.path.isabs(content) else os.path.normpath(content)
    if os.path.dirname(resolved) == str(root) and normalize_name(os.path.basename(resolved)) == '.vaultignore':
        raise ValueError('Control file symlink target: ' + str(path.relative_to(root)))
    return content


def check_copy_stage(stage_arg):
    root = Path(stage_arg).resolve()
    if not root.is_dir() or root.is_symlink():
        raise ValueError('Invalid copy staging directory')
    for parent, dirs, files in os.walk(root, followlinks=False):
        parent_path = Path(parent)
        kept_dirs = []
        for name in sorted(dirs):
            if name.lower() == '.git':
                continue
            normalized = normalize_name(name)
            if normalized == '.git' or (parent_path == root and normalized == '.vaultignore'):
                raise ValueError('Git metadata or guest control file is forbidden in a copy stage')
            kept_dirs.append(name)
        dirs[:] = kept_dirs
        for name in sorted(dirs + files):
            if name.lower() == '.git' or (parent_path == root and name.lower() == '.vaultignore'):
                continue
            normalized = normalize_name(name)
            if normalized == '.git' or (parent_path == root and normalized == '.vaultignore'):
                raise ValueError('Git metadata or guest control file is forbidden in a copy stage')
            path = parent_path / name
            if stat.S_ISLNK(path.lstat().st_mode):
                check_symlink_target(root, parent_path, path)


def fingerprint(root):
    entries = []
    for parent, dirs, files in os.walk(root, followlinks=False):
        parent_path = Path(parent)
        for name in sorted(dirs + files):
            normalized = normalize_name(name)
            if normalized == '.git' or (parent_path == root and normalized == '.vaultignore'):
                raise ValueError('Git metadata or guest control file is forbidden in a snapshot')
            path = parent_path / name
            mode = path.lstat().st_mode
            if stat.S_ISLNK(mode):
                content = check_symlink_target(root, parent_path, path)
            elif stat.S_ISREG(mode):
                digest = hashlib.sha256()
                with path.open('rb') as stream:
                    for chunk in iter(lambda: stream.read(1024 * 1024), b''):
                        digest.update(chunk)
                content = digest.hexdigest()
            elif stat.S_ISDIR(mode):
                content = None
            else:
                raise ValueError('Unsupported staged file: ' + str(path.relative_to(root)))
            entries.append((str(path.relative_to(root)), mode, content))
    return hashlib.sha256(json.dumps(sorted(entries)).encode()).hexdigest()


def main():
    if len(sys.argv) == 3 and sys.argv[1] == 'rotate':
        state = Path(sys.argv[2])
        fd, temporary = tempfile.mkstemp(prefix='.generation-', dir=state)
        try:
            with os.fdopen(fd, 'w') as stream:
                stream.write(secrets.token_hex(16) + '\n')
            os.replace(temporary, state / '.copy-generation')
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
        return
    if len(sys.argv) == 3 and sys.argv[1] == 'check-copy':
        check_copy_stage(sys.argv[2])
        return
    action, stage_arg, target_arg, *extra = sys.argv[1:]
    stage, target = Path(stage_arg).resolve(), Path(target_arg).resolve()
    payload, receipt, preview = stage / 'files', stage / 'receipt.json', stage / 'preview.txt'
    if stage == target or stage in target.parents:
        raise ValueError('Stage must not contain the target')
    if not payload.is_dir() or payload.is_symlink() or preview.is_symlink():
        raise ValueError('Invalid or symlink staging payload/preview')
    if target in stage.parents and (stage.parent != target or not stage.name.startswith('.vault-pull-')):
        raise ValueError('Unsafe staging path inside target')
    current = {'target': str(target), 'fingerprint': fingerprint(payload),
               'preview': hashlib.sha256(preview.read_bytes()).hexdigest()}
    if action == 'seal' and len(extra) == 1:
        state = Path(extra[0]).resolve()
    elif action == 'check' and not extra:
        if receipt.is_symlink():
            raise ValueError('Symlink receipt is not allowed')
        saved = json.loads(receipt.read_text())
        if not isinstance(saved, dict) or not isinstance(saved.get('state'), str):
            raise ValueError('Invalid or obsolete receipt; pull again')
        state = Path(saved['state']).resolve()
    else:
        raise ValueError('Invalid stage command')
    baseline = state / '.copy-baseline'
    marker = state / '.copy-source'
    if (not baseline.is_dir() or baseline.is_symlink() or marker.is_symlink()
            or marker.read_text().rstrip('\n') != str(target)):
        raise ValueError('Missing/foreign copy baseline; archive/refresh or merge stage manually')
    generation_file = state / '.copy-generation'
    if generation_file.is_symlink() or not generation_file.is_file():
        raise ValueError('Missing/invalid copy generation; archive/refresh required')
    generation = generation_file.read_text().strip()
    if len(generation) != 32 or any(c not in '0123456789abcdef' for c in generation):
        raise ValueError('Invalid copy generation; refresh required')
    current.update(state=str(state), generation=generation)
    if action == 'seal':
        with receipt.open('x') as stream:
            json.dump(current, stream)
    elif saved != current:
        raise ValueError('Stage or copy baseline changed; pull and review again')
    else:
        print(state)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError) as error:
        sys.exit(str(error))
