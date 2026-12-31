#!/usr/bin/env python3
"""Bind a reviewed guest snapshot to a host-owned copy baseline."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import secrets
import shlex
import string
import subprocess
import tempfile
import sys
import unicodedata


def normalize_name(name):
    return ''.join(c for c in unicodedata.normalize('NFD', name).casefold()
                   if unicodedata.category(c) != 'Cf').rstrip(' .')


def shown(path):
    """Guest-chosen names reach the host terminal through errors: escape everything but plain ASCII."""
    return ascii(str(path))


def check_symlink_target(root, parent_path, path):
    content = os.readlink(path)
    for component in Path(content).parts:
        if normalize_name(component) == '.git':
            raise ValueError('Git metadata symlink target: ' + shown(path.relative_to(root)))
    resolved = os.path.normpath(os.path.join(str(parent_path), content)) if not os.path.isabs(content) else os.path.normpath(content)
    # The second path also follows links on the way, such as a -> . for a/.vaultignore.
    for resolved in (resolved, os.path.realpath(path)):
        if os.path.dirname(resolved) == str(root) and normalize_name(os.path.basename(resolved)) == '.vaultignore':
            raise ValueError('Control file symlink target: ' + shown(path.relative_to(root)))
    return content


POSIX_LETTERS = {'lower': string.ascii_lowercase, 'upper': string.ascii_uppercase, 'xdigit': 'abcdefABCDEF',
                 **dict.fromkeys(('alnum', 'alpha', 'graph', 'print'), string.ascii_letters)}


def bracket_letters(pattern, start):
    """Read the [set] at start as rsync's wildmatch.c does: the index after it and its ASCII letters.

    None if the set is not closed.
    """
    i = start + 2 if pattern[start + 1:start + 2] in ('!', '^') else start + 1
    letters, previous = set(), ''
    try:
        while True:
            c = pattern[i]
            if c == '-' and previous and pattern[i + 1] != ']':
                i += 2 if pattern[i + 1] == '\\' else 1
                letters.update(x for x in string.ascii_letters if previous <= x <= pattern[i])
                c = ''
            elif pattern.startswith('[:', i) and pattern[pattern.index(']', i + 2) - 1] == ':' and pattern[i + 2] != ']':
                end = pattern.index(']', i + 2)
                letters.update(POSIX_LETTERS.get(pattern[i + 2:end - 1], ''))
                i, c = end, ''
            else:
                if c == '\\':
                    i += 1
                    c = pattern[i]
                letters.update(x for x in string.ascii_letters if x == c)
            previous = c
            i += 1
            if pattern[i] == ']':
                return i + 1, letters
    except (IndexError, ValueError):
        return None


def fold_pattern(pattern):
    """Rewrite an rsync pattern so its ASCII letters match in either case."""
    wild = any(c in pattern for c in '*?[')
    if not wild and not any(c in string.ascii_letters for c in pattern):
        return pattern
    folded, i = '', 0
    while i < len(pattern):
        c = pattern[i]
        if c == '[':
            found = bracket_letters(pattern, i)
            if not found:
                # rsync never matches such a rule. Take the bracket as an ordinary character.
                folded += '\\['
                i += 1
                continue
            end, letters = found
            body = pattern[i + 1:end]
            missing = ''.join(sorted({x.swapcase() for x in letters} - letters))
            # Letters go in front, where they cannot form a range. A negated set stays as written.
            if missing and body[0] not in '!^':
                body = missing + ('\\' if body[0] in ']-' else '') + body
            folded += '[' + body
            i = end
            continue
        if c == '\\':
            # rsync reads a backslash literally unless the pattern has a wildcard.
            if wild and i + 1 == len(pattern):
                return folded + c
            if wild:
                i += 1
                c = pattern[i]
            if c not in string.ascii_letters:
                folded += '\\' + c
                i += 1
                continue
        folded += '[' + c.lower() + c.upper() + ']' if c in string.ascii_letters else c
        i += 1
    return folded


def ignore_patterns(path):
    """Validate .vaultignore and return any-case versions of its patterns.

    macOS file systems usually ignore case: PRIVATE.TXT from the guest is private.txt on the host.
    """
    patterns = []
    text = os.fsdecode(Path(path).read_bytes())
    if '\0' in text:
        raise ValueError('.vaultignore must not contain NUL bytes')
    for line in re.split('[\n\r]', text):
        if line.strip() == '!' or line.strip().startswith(('+ ', '- ')):
            raise ValueError('.vaultignore accepts exclusion patterns only; filter-control syntax is forbidden')
        if line and line[0] not in '#;' and fold_pattern(line) != line:
            patterns.append(fold_pattern(line))
    return patterns


def escape_line(line):
    r"""Write what a terminal could act on as rsync does, \#ooo per byte.

    rsync itself leaves U+202E, and in some versions U+009B, alone if the locale is UTF-8.
    """
    return ''.join(c if c == '\t' or c.isprintable() else
                   ''.join('\\#%03o' % byte for byte in c.encode('utf-8', 'surrogateescape'))
                   for c in line.decode('utf-8', 'surrogateescape')).encode()


def write_escaped(lines, stream):
    for line in lines:
        stream.write(escape_line(line.rstrip(b'\r\n')) + b'\n')


def run_rsync(command, **options):
    """Run rsync and pass on its errors escaped: they can name guest files."""
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **options)
    write_escaped(result.stderr.splitlines(), sys.stderr.buffer)
    return result


def list_transfer(command, source):
    """Ask rsync which paths below source the command would send; nothing is written."""
    with tempfile.TemporaryDirectory() as empty:
        result = run_rsync(
            [command[0], '-n', *command[1:-2], '--no-c', '--out-format=n:%n', source, empty + '/'],
            env={**os.environ, 'LC_ALL': 'C'})
    if result.returncode:
        raise ValueError('Could not list the files to transfer')
    names = set()
    for line in result.stdout.split(b'\n'):
        if line.startswith(b'n:'):
            # rsync writes unusual bytes, line feeds included, as \#ooo.
            name = re.sub(rb'\\#([0-7]{3})', lambda m: bytes([int(m[1], 8)]), line[2:])
            names.add(os.fsdecode(name).rstrip('/'))
    return names - {'', '.'}


def skipped_patterns(command):
    """Anchored exclusions for host links and special files that the options in command leave behind."""
    everything = [a for a in command if a not in ('--safe-links', '--no-specials', '--no-devices')]
    skipped = list_transfer(everything, command[-2]) - list_transfer(command, command[-2])
    return ['/' + (re.sub(r'([\\*?[])', r'\\\1', name) if re.search(r'[*?[]', name) else name)
            for name in sorted(skipped)]


def check_copy(command):
    """Refuse a return transfer (rsync, options, stage, target) that could reach protected host files."""
    root, target = Path(command[-2]).resolve(), Path(command[-1]).resolve()
    if not root.is_dir() or not target.is_dir():
        raise ValueError('Invalid copy staging or target directory')
    # Only what rsync would apply matters: excluded entries never leave the stage.
    host_names, collisions = {'': ['']}, []
    listings = {}
    for name in sorted(list_transfer(command, command[-2])):
        path = root / name
        parent, base = os.path.split(name)
        normalized = normalize_name(base)
        if normalized == '.git' or (not parent and normalized == '.vaultignore'):
            raise ValueError('Git metadata or guest control file is forbidden in a copy stage: ' + shown(name))
        if path.is_symlink():
            check_symlink_target(root, path.parent, path)
        # Find the host entries this name can land on, also when the file system ignores case.
        matches = []
        for host_parent in host_names.get(parent, []):
            if host_parent not in listings:
                folder = target / host_parent
                listings[host_parent] = {}
                if folder.is_dir() and (not host_parent or not folder.is_symlink()):
                    for entry in os.listdir(folder):
                        listings[host_parent].setdefault(normalize_name(entry), []).append(entry)
            similar = listings[host_parent].get(normalized, [])
            matches += [os.path.join(host_parent, entry)
                        for entry in ([base] if base in similar else similar)]
        host_names[name] = matches
        collisions += [(name, match) for match in matches]
    if collisions:
        allowed = list_transfer(command, command[-1])
        for name, match in collisions:
            if match not in allowed:
                raise ValueError('Staged ' + shown(name) + ' would replace the excluded host path ' + shown(match))


def fingerprint(root):
    entries = []
    for parent, dirs, files in os.walk(root, followlinks=False):
        parent_path = Path(parent)
        for name in sorted(dirs + files):
            normalized = normalize_name(name)
            if normalized == '.git' or (parent_path == root and normalized == '.vaultignore'):
                raise ValueError('Git metadata or guest control file is forbidden in a snapshot: '
                                 + shown((parent_path / name).relative_to(root)))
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
                raise ValueError('Unsupported staged file: ' + shown(path.relative_to(root)))
            entries.append((str(path.relative_to(root)), mode, content))
    return hashlib.sha256(json.dumps(sorted(entries)).encode()).hexdigest()


def shell_quote(word):
    """Quote for the printed command, with bytes a terminal could act on in $'\\ooo' form."""
    if word.isprintable():
        return shlex.quote(word)
    return "$'" + ''.join(c if c.isprintable() and c not in "\\'" else
                          ''.join('\\%03o' % byte for byte in os.fsencode(c)) for c in word) + "'"


def write_patterns(patterns):
    """NUL-terminated for the shell: file names may hold line feeds."""
    sys.stdout.buffer.write(b''.join(os.fsencode(p) + b'\0' for p in patterns))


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
    if sys.argv[1:] == ['escape']:
        write_escaped(sys.stdin.buffer, sys.stdout.buffer)
        return
    if sys.argv[1:2] == ['quote']:
        print(' '.join(map(shell_quote, sys.argv[2:])))
        return
    if len(sys.argv) == 3 and sys.argv[1] == 'ignore-patterns':
        write_patterns(ignore_patterns(sys.argv[2]))
        return
    # The rest of these command lines is a complete rsync command: rsync OPTION... SOURCE/ TARGET/
    if len(sys.argv) >= 5 and sys.argv[1] == 'skipped':
        write_patterns(skipped_patterns(sys.argv[2:]))
        return
    if len(sys.argv) >= 5 and sys.argv[1] in ('check-copy', 'apply-copy'):
        check_copy(sys.argv[2:])
        if sys.argv[1] == 'apply-copy':
            result = run_rsync(sys.argv[2:])
            write_escaped(result.stdout.splitlines(), sys.stdout.buffer)
            sys.exit(result.returncode if result.returncode >= 0 else 128 - result.returncode)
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
