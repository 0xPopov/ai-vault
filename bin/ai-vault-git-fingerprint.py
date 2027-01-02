#!/usr/bin/env python3
"""Fingerprint every file in a live-mounted project that can make host Git run a program.

A guest can write to a live mount. Watching only .git/config and .git/hooks is not enough: Git also
follows commondir and gitdir pointers, core.hooksPath, include.path, submodules, linked worktrees,
bare repositories, and a .git that did not exist before. All content is untrusted: never run Git here,
never follow a path out of the project, and never block on a FIFO or an endless device.
"""
import hashlib
import io
import json
import os
import re
import stat
import sys
import unicodedata

MAX_FILE_BYTES = 16 * 1024 * 1024
MAX_PATH = 4096  # No system opens a longer path.


def normalize_name(name):
    return ''.join(
        c for c in unicodedata.normalize('NFD', name).casefold()
        if unicodedata.category(c) != 'Cf'
    ).rstrip(' .')


CONFIG_HEADER = re.compile(r'\[([A-Za-z0-9.-]*)(\]|[ \t\r]+")')
CONFIG_QUOTED = re.compile(r'(?:[^"\\\n]+|\\[^\n]){1,1000}')
CONFIG_KEY = re.compile(r'([A-Za-z][A-Za-z0-9-]*)[ \t]*(=?)')
CONFIG_PLAIN = re.compile(r'[^ \t\r\n"\\#;]+')


def skip(pattern, text, i):
    """Index after all matches of pattern from i on. One "*" would need over 100 bytes per repetition."""
    match = pattern.match(text, i)
    while match:
        i = match.end()
        match = pattern.match(text, i)
    return i


def config_items(content):
    """Yield (section, key, values) the way Git's config.c reads them. A subsection becomes "section.".

    There are two values if Git versions disagree about the whitespace inside one.

    Git rejects a file with a syntax error. Here only the rest of that line is skipped: recording too
    much is safe, and other Git implementations are more tolerant.
    """
    if content.startswith(b'\xef\xbb\xbf'):
        content = content[3:]
    text = os.fsdecode(content).replace('\r\n', '\n') + '\n'
    section = ''
    i = 0
    while i < len(text):
        if text[i] in ' \t\r\n':
            i += 1
            continue
        header = CONFIG_HEADER.match(text, i)
        if header:
            i = header.end()
            if header.group(2) == ']':
                section = header.group(1).lower()
                continue
            i = skip(CONFIG_QUOTED, text, i)
            if text.startswith('"]', i):
                section = header.group(1).lower() + '.'
                i += 2
            else:
                i = text.index('\n', i)
            continue
        # A comment or a syntax error does not match either, and ends at the newline.
        item = CONFIG_KEY.match(text, i)
        if item and item.group(2):
            values, i = _config_values(text, item.end())
            yield section, item.group(1).lower(), values
        else:
            i = text.index('\n', i)


def _config_values(text, i):
    """(values, index after the line). Only a backslash outside a comment continues the line."""
    out = io.StringIO()
    old = io.StringIO()  # Git before 2.45 turns every unquoted tab and CR into a space.
    keep = 0  # Length without trailing unquoted whitespace.
    quoted = False
    while i < len(text):
        plain = CONFIG_PLAIN.match(text, i)
        if plain:
            out.write(plain.group())
            old.write(plain.group())
            i = plain.end()
            keep = out.tell()
            continue
        ch = text[i]
        i += 1
        if ch == '\n':
            break
        if not quoted and ch in ' \t\r':
            if out.tell():
                out.write(ch)
                old.write(' ')
            continue
        if not quoted and ch in '#;':
            i = text.index('\n', i)
            continue
        if ch == '"':
            quoted = not quoted
        else:
            if ch == '\\' and i < len(text):
                ch = {'n': '\n', 't': '\t', 'b': '\b', '\n': ''}.get(text[i], text[i])
                i += 1
            out.write(ch)
            old.write(ch)
        keep = out.tell()
    return tuple(dict.fromkeys(_c_string(part.getvalue()[:keep]) for part in (out, old))), i


def config_settings(content):
    """The (kind, value) pairs of a Git config that lead to other files, without duplicates."""
    found = {}
    worktree = ()
    for section, key, values in config_items(content):
        if key == 'path' and (section == 'include' or section.startswith('includeif')):
            kind = 'include'
        elif section == 'core' and key in ('hookspath', 'attributesfile'):
            kind = key
        elif section == 'core' and key == 'worktree':
            worktree = values  # The last one wins.
            continue
        else:
            continue
        for value in values:
            # Since 2.52 Git skips a path with this prefix if the file is missing.
            for path in (value, value[11:]) if value.startswith(':(optional)') else (value,):
                found[kind, os.path.expanduser(path)] = None
    found.update({('worktree', value): None for value in worktree})
    return [(kind, value) for kind, value in found if value]


def _c_string(text):
    """Git paths end at the first NUL, and Python refuses a path that contains one."""
    return text.split('\0', 1)[0]


def pointer_targets(raw):
    """Paths a commondir or gitdir: value can mean.

    Git strips only trailing CR and LF: spaces and inner newlines belong to the name. libgit2, used by
    many editors, trims all surrounding whitespace.
    """
    text = os.fsdecode(raw)
    targets = (_c_string(text.rstrip('\r\n')), _c_string(text.strip(' \t\r\n\v\f')))
    return [target for target in dict.fromkeys(targets) if target]


# Inside the quoted pattern of an attributes line: only the escapes that Git accepts.
ATTRIBUTES_QUOTED = re.compile(rb'(?:[^"\\]+|\\(?:[abfnrtv"\\]|[0-3][0-7][0-7])){1,1000}')
ATTRIBUTES_WORD = re.compile(rb'[^ \t\r]+')
# Attributes that never select a driver. Any other bare word can be a macro that does.
PLAIN_ATTRIBUTES = {
    b'text', b'crlf', b'eol', b'ident', b'binary', b'diff', b'merge', b'filter', b'whitespace', b'delta',
    b'export-ignore', b'export-subst', b'lockable',
}


def selects_driver(content):
    """True if a .gitattributes file can select a filter, diff or merge program from the Git config."""
    if content.startswith(b'\xef\xbb\xbf'):
        content = content[3:]
    for line in io.BytesIO(content):
        # Only these separate words: Git takes a form feed for a pattern.
        line = line.strip(b' \t\r\n')
        if not line or line.startswith(b'#'):
            continue
        if line.startswith(b'"'):
            end = skip(ATTRIBUTES_QUOTED, line, 1)
            if line[end:end + 1] != b'"':
                return True
            # Git accepts "*.c"filter=x without a space after the quoted pattern.
            end += 1
        else:
            end = ATTRIBUTES_WORD.match(line).end()
        for match in ATTRIBUTES_WORD.finditer(line, end):
            word = match.group()
            if word.startswith((b'filter=', b'diff=', b'merge=')):
                return True
            if (b'=' not in word and not word.startswith((b'-', b'!', b'linguist-', b'gitlab-'))
                    and word not in PLAIN_ATTRIBUTES):
                return True
    return False


def is_git_dir(names):
    """Whether Git can take a folder with these entries for a repository.

    Git only checks access to objects and refs, so executable files are enough, and with commondir they
    are looked up elsewhere.
    """
    low = {name.casefold() for name in names}
    return 'head' in low and ('commondir' in low or {'objects', 'refs'} <= low)


class Fingerprint:
    """Every file is hashed and every folder walked once, however many names and settings lead there.

    Files and folders are therefore known by device and inode: links, hard links and other letter cases
    are cheap ways to make a second name.
    """

    def __init__(self, root):
        self.root = os.path.realpath(root)
        self.entries = {}
        self.steps = {}
        self.digests = {}
        self.settings = {}
        self.harmless = set()
        self.git_dirs = set()
        self.searched = set()
        self.trees = set()
        self.tree_tops = set()

    def contains(self, real):
        return real == self.root or real.startswith(self.root.rstrip('/') + '/')

    def inside(self, path):
        return self.contains(os.path.realpath(path))

    def resolve(self, path):
        """os.path.realpath that also records every link in the project on the way.

        Such a link selects the file even if it leads to one that is recorded anyway. Each step starts at
        a real folder, so a long path takes linear time.
        """
        here = '/'
        for match in re.finditer('[^/]+', path):
            part = match.group()
            if part == '.':
                continue
            if part == '..':
                here = os.path.dirname(here)
                continue
            step = os.path.join(here, part)
            if len(step) > MAX_PATH:
                return '/'  # Outside every project.
            if step not in self.steps:
                link = os.path.islink(step)
                self.steps[step] = os.path.realpath(step) if link else step
                if link:
                    self.add(step)
            here = self.steps[step]
        return here

    def locate(self, path):
        """path with its folder resolved, but not a link in its last part. ".." must not undo a link."""
        parent, base = os.path.split(path.rstrip('/'))
        if base in ('', '.', '..'):
            return self.resolve(path)
        return os.path.join(self.resolve(parent), base)

    def identity(self, path):
        try:
            info = os.stat(path)
        except OSError:
            return None
        return info.st_dev, info.st_ino

    def read(self, path, known=()):
        """(identity, content, size) of a regular file, or None. The content is None if it is known.

        O_NONBLOCK: opening a FIFO must not hang the host. O_NOFOLLOW: a guest that is still running can
        put a link here after the path was checked.
        """
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC | os.O_NOFOLLOW)
        except OSError:
            return None
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                return None
            identity = (info.st_dev, info.st_ino)
            content = None
            if identity not in known:
                with os.fdopen(fd, 'rb', closefd=False) as stream:
                    content = stream.read(MAX_FILE_BYTES)
            return identity, content, info.st_size
        except OSError:
            return None
        finally:
            os.close(fd)

    def add(self, path, content=False):
        """Record one file or link, and the file a link leads to. Returns the content if asked for."""
        path = self.locate(path)
        if not self.contains(path):
            return None
        name = os.path.relpath(path, self.root)
        if name in self.entries and not content:
            return None
        try:
            info = os.lstat(path)
            target = os.readlink(path) if stat.S_ISLNK(info.st_mode) else None
        except OSError:
            return None
        parts = [stat.S_IFMT(info.st_mode), info.st_mode & 0o111]
        data = None
        if target is not None:
            # The final path also covers a link to a link.
            real = os.path.realpath(path)
            parts += [target, real]
            if self.contains(real) and os.path.isfile(real) and not os.path.islink(real):
                data = self.add(real, content)
        elif stat.S_ISREG(info.st_mode):
            loaded = self.read(path, () if content else self.digests)
            if loaded:
                identity, data, size = loaded
                if data is not None:
                    self.digests[identity] = [hashlib.sha256(data).hexdigest(), size]
                    if size > MAX_FILE_BYTES:
                        # Only the start is hashed. Any write moves ctime, and it cannot be set back.
                        self.digests[identity].append(info.st_ctime_ns)
                parts += self.digests[identity]
        self.entries[name] = hashlib.sha256(json.dumps(parts).encode()).hexdigest()
        return data

    def walk(self, path, seen):
        """os.walk without the folders in seen, which also ends loops."""
        for parent, dirs, files in os.walk(os.path.realpath(path)):
            identity = self.identity(parent)
            if identity in seen:
                dirs[:] = []
                continue
            seen.add(identity)
            dirs.sort()
            yield parent, dirs, sorted(files)

    def add_tree(self, path):
        """Record all files below path, such as a hooks folder."""
        located = self.locate(path)
        if located in self.tree_tops:
            return
        self.tree_tops.add(located)
        if not self.inside(located) or os.path.islink(located) or not os.path.isdir(located):
            self.add(located)
        if not self.inside(located):
            return
        for parent, dirs, files in self.walk(located, self.trees):
            for name in files + [d for d in dirs if os.path.islink(os.path.join(parent, d))]:
                if not name.endswith('.sample'):
                    self.add(os.path.join(parent, name))

    def add_attributes(self, path):
        """Record an attributes file, unless it is readable and only has harmless attributes."""
        path = self.locate(path)
        if self.contains(path):
            # A link is recorded: read refuses it.
            loaded = self.read(path, self.harmless)
            if loaded:
                identity, content, size = loaded
                if content is None:
                    return
                if len(content) == size and not selects_driver(content):
                    self.harmless.add(identity)
                    return
        self.add(path)

    def add_configs(self, git_dir, worktree):
        """Record the config of one repository and the files it leads to."""
        pending = [os.path.join(git_dir, name) for name in ('config', 'config.worktree')]
        names = set()
        seen = set()
        worktrees = {worktree: None}
        programs = {}
        while pending:
            path = self.locate(pending.pop())
            if path in names:
                continue
            names.add(path)
            identity = self.identity(path) if self.inside(path) else None
            if identity is None or identity in self.settings:
                self.add(path)
                if identity is None:
                    continue
            else:
                content = self.add(path, content=True)
                # Settings after the limit would not be followed, and Git reads them.
                if content and len(content) >= MAX_FILE_BYTES:
                    name = os.path.relpath(path, self.root)
                    raise ValueError('Git config is too large to check: ' + json.dumps(name))
                self.settings[identity] = config_settings(content) if content else []
            # The same file read from another folder has other targets.
            folder = os.path.dirname(path)
            if (identity, folder) in seen:
                continue
            seen.add((identity, folder))
            for kind, value in self.settings[identity]:
                if kind == 'include':
                    pending.append(os.path.join(folder, value))
                elif kind == 'worktree':
                    worktrees[os.path.join(git_dir, value)] = None
                else:
                    programs[kind, value] = None
        # core.worktree can come after a relative path that starts there.
        for base in worktrees:
            for kind, value in programs:
                add = self.add_tree if kind == 'hookspath' else self.add_attributes
                add(os.path.join(base, value))

    def add_git_dir(self, path, worktree):
        """Record the control files of one repository and everything it points to."""
        # A relative hooksPath starts at the worktree, so each worktree of a repository counts.
        path = self.resolve(path)
        if (path, worktree) in self.git_dirs or not self.contains(path) or not os.path.isdir(path):
            return
        self.git_dirs.add((path, worktree))
        self.add_configs(path, worktree)
        self.add_tree(os.path.join(path, 'hooks'))
        self.add(os.path.join(path, 'info', 'attributes'))
        self.add(os.path.join(path, 'gitdir'))
        common = self.add(os.path.join(path, 'commondir'), content=True)
        if common:
            for target in pointer_targets(common):
                self.add_git_dir(os.path.join(path, target), worktree)
        for group in ('modules', 'worktrees'):
            group = os.path.join(path, group)
            if os.path.islink(group) or not os.path.isdir(group):
                self.add(group)
            if not self.inside(group):
                continue
            # Submodule names may contain slashes, so search for repositories at any depth.
            for parent, dirs, files in self.walk(group, self.searched):
                for name in dirs:
                    if os.path.islink(os.path.join(parent, name)):
                        self.add(os.path.join(parent, name))
                dirs_low = {d.casefold() for d in dirs}
                if 'head' in dirs_low | {f.casefold() for f in files}:
                    self.add_git_dir(parent, worktree)
                    dirs[:] = [
                        d for d in dirs
                        if d.casefold() in ('modules', 'worktrees') or 'objects' not in dirs_low
                    ]

    def scan(self):
        for parent, dirs, files in self.walk(self.root, set()):
            for name in files:
                if name.casefold() == '.gitattributes':
                    self.add_attributes(os.path.join(parent, name))
            for name in dirs:
                if name.casefold() == '.husky':
                    self.add_tree(os.path.join(parent, name))
            for name in dirs + files:
                # macOS matches .GIT and Unicode lookalikes when Git asks for .git.
                if normalize_name(name) != '.git':
                    continue
                path = os.path.join(parent, name)
                content = self.add(path, content=True) if name in files or os.path.islink(path) else None
                if content is None:
                    self.entries.setdefault(os.path.relpath(path, self.root), 'repository')
                    self.add_git_dir(path, parent)
                elif content[:7].lower() == b'gitdir:':
                    # Git wants exactly one space here; any more are part of the path.
                    raw = content[8:] if content[7:8] == b' ' else content[7:]
                    for target in pointer_targets(raw):
                        self.add_git_dir(os.path.join(parent, target), parent)
            # Where a lookalike is an ordinary folder, it can hide a real repository further down.
            dirs[:] = [d for d in dirs if d.casefold() != '.git']
            if is_git_dir(dirs + files):
                self.entries[os.path.relpath(parent, self.root)] = 'bare repository'
                self.add_git_dir(parent, parent)
        return self.entries


def main():
    for name, digest in sorted(Fingerprint(sys.argv[1]).scan().items()):
        # JSON escapes control characters: names come from the guest and end up in a terminal.
        print(digest, json.dumps(os.fsencode(name).decode('utf-8', 'replace')), sep='  ')


if __name__ == '__main__':
    try:
        main()
    except ValueError as exc:
        print('Git fingerprint failed: ' + str(exc), file=sys.stderr)
        sys.exit(1)
