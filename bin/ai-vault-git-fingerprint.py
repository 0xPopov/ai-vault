#!/usr/bin/env python3
"""Fingerprint every file in a live-mounted project that can make host Git run a program.

A guest can write to a live mount. Watching only .git/config and .git/hooks is not enough: Git also
follows commondir and gitdir pointers, core.hooksPath, include.path, submodules, linked worktrees,
bare repositories, and a .git that did not exist before. All content is untrusted: never run Git here,
never follow a path out of the project, and never block on a FIFO or an endless device.
"""
import hashlib
import json
import os
import re
import stat
import sys
import unicodedata

MAX_FILE_BYTES = 16 * 1024 * 1024


def normalize_name(name):
    return ''.join(
        c for c in unicodedata.normalize('NFD', name).casefold()
        if unicodedata.category(c) != 'Cf'
    ).rstrip(' .')


CONFIG_HEADER = re.compile(r'\[([A-Za-z0-9.-]*)(?:[ \t\r]+"(?:\\[^\n]|[^"\\\n])*")?\]')
CONFIG_KEY = re.compile(r'([A-Za-z][A-Za-z0-9-]*)[ \t]*(=?)')


def config_items(content):
    """Yield (section, key, value) the way Git's config.c reads them. Subsection names are dropped.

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
            section = header.group(1).lower()
            i = header.end()
            continue
        # A comment or a syntax error does not match either, and ends at the newline.
        item = CONFIG_KEY.match(text, i)
        if item and item.group(2):
            value, i = _config_value(text, item.end())
            yield section, item.group(1).lower(), value
        else:
            i = text.index('\n', i)


def _config_value(text, i):
    """(value, index after its line). Only a backslash outside a comment continues the line."""
    out = []
    keep = 0  # Length without trailing unquoted whitespace.
    quoted = False
    while i < len(text):
        ch = text[i]
        i += 1
        if ch == '\n':
            break
        if not quoted and ch in ' \t\r':
            if out:
                out.append(ch)
            continue
        if not quoted and ch in '#;':
            i = text.index('\n', i)
            continue
        if ch == '"':
            quoted = not quoted
        elif ch == '\\' and i < len(text):
            ch = text[i]
            i += 1
            if ch != '\n':
                out.append({'n': '\n', 't': '\t', 'b': '\b'}.get(ch, ch))
        else:
            out.append(ch)
        keep = len(out)
    return _c_string(''.join(out[:keep])), i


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


# Attributes that never select a driver. Any other bare word can be a macro that does.
PLAIN_ATTRIBUTES = {
    b'text', b'crlf', b'eol', b'ident', b'binary', b'diff', b'merge', b'filter', b'whitespace', b'delta',
    b'export-ignore', b'export-subst', b'lockable',
}


def selects_driver(content):
    """True if a .gitattributes file can select a filter, diff or merge program from the Git config."""
    if content.startswith(b'\xef\xbb\xbf'):
        content = content[3:]
    for line in content.split(b'\n'):
        if line.lstrip(b' \t\r').startswith(b'#'):
            continue
        # Git accepts "*.c"filter=x without a space after the quoted pattern.
        for word in line.replace(b'"', b' ').split()[1:]:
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
    def __init__(self, root):
        self.root = os.path.realpath(root)
        self.entries = {}
        self.git_dirs = set()
        self.searched = set()
        self.configs = set()
        self.trees = set()

    def inside(self, path):
        real = os.path.realpath(path)
        return real == self.root or real.startswith(self.root.rstrip('/') + '/')

    def read(self, path):
        """(content, size) of a regular file, or None. O_NONBLOCK: opening a FIFO must not hang the host."""
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
        except OSError:
            return None
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                os.close(fd)
                return None
            with os.fdopen(fd, 'rb') as stream:
                return stream.read(MAX_FILE_BYTES), info.st_size
        except OSError:
            try:
                os.close(fd)
            except OSError:
                pass
            return None

    def add(self, path):
        """Record one file or link. Returns its content for pointer files."""
        name = os.path.relpath(path, self.root)
        try:
            info = os.lstat(path)
        except OSError:
            return None
        parts = [stat.S_IFMT(info.st_mode), info.st_mode & 0o111]
        if stat.S_ISLNK(info.st_mode):
            try:
                parts.append(os.readlink(path))
            except OSError:
                return None
        content = None
        if self.inside(path):
            loaded = self.read(path)
            if loaded is not None:
                content, size = loaded
                parts += [hashlib.sha256(content).hexdigest(), size]
        self.entries[name] = hashlib.sha256(json.dumps(parts).encode()).hexdigest()
        return content

    def add_tree(self, path):
        """Record all files below path, such as a hooks folder."""
        if os.path.islink(path) or not os.path.isdir(path):
            self.add(path)
        key = (os.path.normpath(path), os.path.realpath(path))
        if key in self.trees or not os.path.isdir(path) or not self.inside(path):
            return
        self.trees.add(key)
        for parent, dirs, files in os.walk(path):
            for name in files + [d for d in dirs if os.path.islink(os.path.join(parent, d))]:
                if not name.endswith('.sample'):
                    self.add(os.path.join(parent, name))

    def add_attributes(self, path):
        """Record a .gitattributes file, unless it is readable and only has harmless attributes."""
        if not os.path.islink(path):
            loaded = self.read(path)
            if loaded and len(loaded[0]) == loaded[1] and not selects_driver(loaded[0]):
                return
        self.add(path)

    def add_config(self, path, worktree):
        pending = [path]
        while pending:
            path = pending.pop()
            # Record every name. The same file read from another folder or worktree has other targets.
            content = self.add(path)
            context = (os.path.realpath(path), os.path.realpath(os.path.dirname(path)), worktree)
            if content is None or context in self.configs:
                continue
            self.configs.add(context)
            for section, key, value in config_items(content):
                if not value:
                    continue
                if section in ('include', 'includeif') and key == 'path':
                    target = os.path.join(os.path.dirname(path), os.path.expanduser(value))
                    if self.inside(target):
                        pending.append(target)
                elif section == 'core' and key == 'hookspath':
                    target = os.path.join(worktree, os.path.expanduser(value))
                    if self.inside(target):
                        self.add_tree(target)

    def add_git_dir(self, path, worktree):
        """Record the control files of one repository and everything it points to."""
        # A relative hooksPath starts at the worktree, so each worktree of a repository counts.
        real = os.path.realpath(path)
        if (real, worktree) in self.git_dirs or not self.inside(path) or not os.path.isdir(path):
            return
        self.git_dirs.add((real, worktree))
        for name in ('config', 'config.worktree'):
            self.add_config(os.path.join(path, name), worktree)
        self.add_tree(os.path.join(path, 'hooks'))
        self.add(os.path.join(path, 'info', 'attributes'))
        self.add(os.path.join(path, 'gitdir'))
        common = self.add(os.path.join(path, 'commondir'))
        if common:
            for target in pointer_targets(common):
                self.add_git_dir(os.path.join(path, target), worktree)
        if real in self.searched:
            return
        self.searched.add(real)
        for group in ('modules', 'worktrees'):
            # Submodule names may contain slashes, so search for repositories at any depth.
            for parent, dirs, files in os.walk(os.path.join(path, group)):
                dirs_low = {d.casefold() for d in dirs}
                if 'head' in dirs_low | {f.casefold() for f in files}:
                    self.add_git_dir(parent, worktree)
                    dirs[:] = [
                        d for d in dirs
                        if d.casefold() in ('modules', 'worktrees') or 'objects' not in dirs_low
                    ]

    def scan(self):
        for parent, dirs, files in os.walk(self.root):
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
                content = self.add(path) if name in files or os.path.islink(path) else None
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
    main()
