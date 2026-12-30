#!/bin/zsh
# The untrusted project must not run code on the host, hide Git changes or be a sensitive folder.
set -eu
root="${0:A:h:h}"
tmp=$(mktemp -d)
tmp=${tmp:A}
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" AI_VAULT_VOL="$tmp/volume" AI_VAULT_LIMA="$tmp/volume/lima" T="$tmp"
mkdir -p "$HOME/.ssh/keys" "$HOME/.aws" "$HOME/Library/Keychains" "$HOME/code/app" "$AI_VAULT_LIMA"
source "$root/shell/ai-sandbox.zsh"
fail() { print -u2 -- "FAIL: $1"; exit 1; }

# 1. Modules planted in the project are never imported by host-side Python.
mkdir "$tmp/planted"
for module in hashlib os re json pathlib shutil stat unicodedata tempfile secrets; do
  print 'open(__import__("posix").environ[b"T"] + b"/host-code-ran", "w").close()' > "$tmp/planted/$module.py"
done
print '*.log' > "$tmp/planted/.vaultignore"
mkdir -p "$tmp/planted/.git/hooks"
cd "$tmp/planted"
"$root/bin/ai-sandbox" vm-name "$PWD" >/dev/null
"$root/bin/ai-sandbox" git-fingerprint "$PWD" >/dev/null
_ai_vault_transfer_filters "$PWD"
[[ ! -e "$tmp/host-code-ran" ]] || fail 'a module from the project ran on the host'
if grep -nE 'python3 +-( |$)|python3 "\$AI_VAULT_HOME' "$root"/bin/ai-sandbox "$root"/shell/ai-sandbox.zsh "$root"/install.sh; then
  fail 'host-side python3 without -I'
fi
print 'PASS: modules planted in a project never run on the host'

# 2. Every change that lets host Git run a program is reported.
fingerprint() { "$root/bin/ai-sandbox" git-fingerprint "$1"; }
new_repo() {
  rm -rf "$tmp/repo"
  mkdir -p "$tmp/repo/.git/hooks" "$tmp/repo/.git/objects" "$tmp/repo/.git/refs" "$tmp/repo/src"
  print 'ref: refs/heads/main' > "$tmp/repo/.git/HEAD"
  print '[core]\n\tbare = false\n\thooksPath = tools/hooks\n[include]\n\tpath = ../shared.gitconfig' > "$tmp/repo/.git/config"
  mkdir -p "$tmp/repo/tools/hooks" "$tmp/repo/.git/modules/lib/a/objects" "$tmp/repo/.git/worktrees/w" "$tmp/repo/.husky"
  print 'exit 0' > "$tmp/repo/tools/hooks/pre-commit"
  print 'exit 0' > "$tmp/repo/.husky/pre-commit"
  print '[user]' > "$tmp/repo/shared.gitconfig"
  for d in modules/lib/a worktrees/w; do
    print x > "$tmp/repo/.git/$d/HEAD"
    print '[core]' > "$tmp/repo/.git/$d/config"
  done
}
detects() {
  local name="$1" before after
  new_repo
  cd "$tmp/repo"
  before=$(fingerprint "$PWD")
  eval "$2"
  after=$(fingerprint "$PWD") || fail "the check crashed: $name"
  [[ "$before" != "$after" ]] || fail "not detected: $name"
}
detects 'config'                 'print x >> .git/config'
detects 'new hook'               'print x > .git/hooks/pre-push'
detects 'hook made executable'   'chmod +x tools/hooks/pre-commit'
detects 'core.hooksPath folder'  'print x >> tools/hooks/pre-commit'
detects 'husky hook'             'print x >> .husky/pre-commit'
detects 'included config'        'print x >> shared.gitconfig'
detects 'config.worktree'        'print x > .git/config.worktree'
detects 'commondir redirect'     'print ../evil > .git/commondir'
detects 'submodule config'       'print x >> .git/modules/lib/a/config'
detects 'submodule hook'         'mkdir .git/modules/lib/a/hooks; print x > .git/modules/lib/a/hooks/post-checkout'
detects 'worktree config'        'print x >> .git/worktrees/w/config'
detects 'nested repository'      'mkdir -p src/x/.git; print x > src/x/.git/config'
detects 'other letter case'      'mkdir -p src/x/.GIT; print x > src/x/.GIT/config'
detects '.git pointer file'      'print "gitdir: ../evil" > src/.git'
detects 'bare repository'        'mkdir -p b/objects b/refs; print x > b/HEAD; print x > b/config'
detects 'case-variant bare repo' 'mkdir -p b2/OBJECTS b2/REFS; print x > b2/head; print x > b2/config'
detects 'unicode .git lookalike' $'mkdir -p src/u/.\u200bgit; print x > src/u/.\u200bgit/config'
detects 'working .gitattributes' 'print "*.c filter=evil" > .gitattributes'
detects 'nested .husky hook'     'mkdir -p packages/app/.husky; print x > packages/app/.husky/pre-commit'
detects 'config inline comment'  $'printf "[core]\\n\\thooksPath = tools/hooks2 # comment\\n" > .git/config; mkdir -p tools/hooks2; print x > tools/hooks2/pre-commit'
detects 'config line continuation' $'printf "[core]\\n\\thooksPath = tools/\\x5c\\nhooks3\\n" > .git/config; mkdir -p tools/hooks3; print x > tools/hooks3/pre-commit'
detects '.git replaced by file'  'mv .git moved; print "gitdir: moved" > .git'
detects 'hooks replaced by link' 'mv .git/hooks h; ln -s ../h .git/hooks'
# Verify inline comments and line continuations actually trace hooksPath changes after config is already set.
new_repo
cd "$tmp/repo"
mkdir -p tools/h2 tools/h3
printf '[core]\n\thooksPath = tools/h2 # trailing comment\n[include]\n\tpath = ../\\\ninc.gitconfig\n' > .git/config
print '[core]' > inc.gitconfig
print 'exit 0' > tools/h2/pre-commit
before=$(fingerprint "$PWD")
print 'evil' >> tools/h2/pre-commit
[[ "$before" != "$(fingerprint "$PWD")" ]] || fail 'not detected: hooksPath with inline comment'
before=$(fingerprint "$PWD")
print 'evil' >> inc.gitconfig
[[ "$before" != "$(fingerprint "$PWD")" ]] || fail 'not detected: include.path with line continuation'
mkdir "$tmp/empty"
before=$(fingerprint "$tmp/empty")
mkdir -p "$tmp/empty/.git"
print '[core]' > "$tmp/empty/.git/config"
after=$(fingerprint "$tmp/empty")
[[ "$before" != "$after" ]] || fail 'not detected: repository created in a plain folder'
warn_out=$(_ai_vault_git_warn "$tmp/empty" "$before" "$after" 2>&1)
if print -r -- "$warn_out" | grep -qE '^  $'; then
  fail '_ai_vault_git_warn emitted a phantom blank entry'
fi

# A program that is already configured is followed: "setup" selects it, then only its content changes.
traces() {
  local name="$1" before
  new_repo
  cd "$tmp/repo"
  mkdir -p tools/h
  print 'exit 0' > tools/h/pre-commit
  eval "$2"
  before=$(fingerprint "$PWD") || fail "the check crashed: $name"
  eval "${3:-print evil >> tools/h/pre-commit}"
  [[ "$before" != "$(fingerprint "$PWD")" ]] || fail "not followed: $name"
}
# Config syntax.
config() { print -rn -- "$1" > .git/config; }
traces 'comment ending in a backslash'        'config $'\''[core]\n\t# legacy C:\\hooks\\\n\thooksPath = tools/h\n'\'
traces 'comment before a header'              'config $'\''; old\\\n[core]\n\thooksPath = tools/h\n'\'
traces 'comment after a header'               'config $'\''[core] # x\\\n\thooksPath = tools/h\n'\'
traces 'inline comment ending in a backslash' 'config $'\''[core]\n\tbare = false ; C:\\\n\thooksPath = tools/h\n'\'
traces 'continued value'                      'config $'\''[core]\n\thooksPath = too\\\nls/\\\r\nh\r\n'\'
traces 'byte order mark'                      'config $'\''\xef\xbb\xbf[core]\n\thooksPath = tools/h\n'\'
traces 'two headers on one line'              'config $'\''[user][core] hooksPath = tools/h\n'\'
traces 'bracket in a subsection'              'config $'\''[includeIf "gitdir:a]\\"b"] path = ../shared.gitconfig\n'\' 'print x >> shared.gitconfig'
traces 'quotes, escapes and comment signs'    'mkdir "a#b;\"c"; print x > "a#b;\"c/pre-commit"; config $'\''[core]\n\thooksPath = "a#b;"\\"c # x\n'\' 'print x >> "a#b;\"c/pre-commit"'
for odd in $'\f' $'\u2028' $'\u00a0'; do
  traces 'unusual whitespace in a value'      'mkdir "h${odd}i$odd"; print x > "h${odd}i$odd/pre-commit"; config "[core]"$'\''\n\thooksPath = '\''"h${odd}i$odd"$'\'' \t\n'\' 'print x >> "h${odd}i$odd/pre-commit"'
done

# Repositories that Git accepts without the usual folders.
bare() { mkdir b; print 'ref: refs/heads/main' > b/HEAD; print '[core]' > b/config; }
traces 'bare repository with files as objects and refs' 'bare; touch b/objects b/refs; chmod +x b/objects b/refs' 'print x >> b/config'
traces 'repository with HEAD and commondir' 'bare; mkdir common; print ../common > b/commondir; print "[core]" > common/config' 'print x >> common/config'

# The same file under another name or in another place.
traces 'config.worktree linked to a known config' 'mkdir -p pkg/.git; print "[core]" > pkg/.git/config' 'ln -s ../../.git/config pkg/.git/config.worktree'
traces 'config linked from another repository' 'mkdir -p pkg/.git pkg/tools/hooks; ln -s ../../.git/config pkg/.git/config; print x > pkg/tools/hooks/pre-commit' 'print x >> pkg/tools/hooks/pre-commit'
traces 'relative include in a linked config'   'mkdir -p pkg/.git; ln -s ../../.git/config pkg/.git/config; print "[core]" > pkg/shared.gitconfig' 'print x >> pkg/shared.gitconfig'

# Pointers: only trailing CR and LF are not part of the name.
for odd in 'evil ' ' evil' $'evil\nx' $'evil\fx' $'evil\u2028x' evil; do
  traces 'commondir name' 'mkdir "$odd"; print "[core]" > "$odd/config"; print -rn -- "../$odd"$'\''\r\n\n'\'' > .git/commondir' 'print x >> "$odd/config"'
  traces 'gitdir name'    'mkdir "src/$odd"; print "[core]" > "src/$odd/config"; print -rn -- "gitdir: $odd"$'\''\r\n\n'\'' > src/.git' 'print x >> "src/$odd/config"'
done
# Git takes the second space as part of the path, libgit2 skips it.
traces 'gitdir with two spaces' 'mkdir src/evil; print "[core]" > src/evil/config; print "gitdir:  evil" > src/.git' 'print x >> src/evil/config'

# Lookalikes are ordinary folders on most file systems.
for odd in '.git.' '.git ' $'.\u200bgit'; do
  traces 'repository inside a lookalike' 'mkdir -p "$odd/x/y/.git"; print "[core]" > "$odd/x/y/.git/config"' 'print x >> "$odd/x/y/.git/config"'
done

# A relative hooksPath starts at the worktree that uses it.
traces 'hooks of a linked worktree' 'mkdir -p wt/tools/hooks; print x > wt/tools/hooks/pre-commit; print ../.. > .git/worktrees/w/commondir; print "gitdir: ../.git/worktrees/w" > wt/.git' 'print x >> wt/tools/hooks/pre-commit'
traces 'hooks of a submodule'       'mkdir -p lib/a/own; print x > lib/a/own/pre-commit; print "[core] hooksPath = own" > .git/modules/lib/a/config; print "gitdir: ../../.git/modules/lib/a" > lib/a/.git' 'print x >> lib/a/own/pre-commit'

# Attributes matter only when they can select a program.
quiet_attributes() {
  new_repo
  cd "$tmp/repo"
  local before=$(fingerprint "$PWD")
  mkdir -p node_modules/fast-uri
  print -r -- "$1" > node_modules/fast-uri/.gitattributes
  [[ "$before" == "$(fingerprint "$PWD")" ]] || fail "harmless attributes were reported: $1"
}
quiet_attributes '* text=auto eol=lf'
quiet_attributes $'# *.c filter=x\n\n*.png binary\n*.lock -diff linguist-generated=true\n/test export-ignore\n*.sh text eol=lf\r'
for line in '*.txt filter=evil' '*.txt text diff=evil' '*.txt merge=evil' '"*.txt"filter=evil' '[attr]mac filter=evil' '*.txt mac'; do
  detects "attributes: $line" 'print -r -- "$line" > src/.gitattributes'
done
detects 'linked .gitattributes'     'ln -s ../x src/.gitattributes'
detects 'oversized .gitattributes'  'python3 -I -c "open(\"src/.gitattributes\", \"wb\").truncate(16 * 1024 * 1024 + 1)"'

# Attributes and husky files never push a .git change out of the 20 names that are shown.
new_repo
cd "$tmp/repo"
mkdir -p z .husky/x/.git
before=$(fingerprint "$PWD")
for i in {1..30}; do mkdir "a$i"; print '*.c filter=x' > "a$i/.gitattributes"; print x > ".husky/h$i"; done
minor_only=$(_ai_vault_git_warn "$PWD" "$before" "$(fingerprint "$PWD")" 2>&1)
[[ "$minor_only" == *'".husky/h1"'* && "$minor_only" == *'and 40 more'* ]] || fail 'husky and attributes changes are not shown'
mkdir z/.git; print '[core]' > z/.git/config; print '[core]' > .husky/x/.git/config
out=$(_ai_vault_git_warn "$PWD" "$before" "$(fingerprint "$PWD")" 2>&1)
[[ "$out" == *'"z/.git/config"'* && "$out" == *'".husky/x/.git/config"'* ]] || fail 'attributes hide a .git change'
if print -r -- "$minor_only$out" | grep -qE '^  +$'; then
  fail 'the warning has a blank entry'
fi

# Folders of submodules and worktrees: a link is reported, and never followed out of the project or in a loop.
outside="$tmp/outside"
mkdir -p "$outside/hooks" "$outside/sub"
print x > "$outside/HEAD"; print x > "$outside/config"; print x > "$outside/hooks/pre-commit"; print x > "$outside/sub/HEAD"
# finishes "name" "setup" ["change"]: the check ends in time without much memory, and reports the change.
finishes() {
  local name="$1" before
  new_repo
  cd "$tmp/repo"
  eval "$2"
  before=$(python3 -I -c 'import resource, subprocess, sys
print(subprocess.run([sys.executable, "-I", *sys.argv[1:]], timeout=30, check=True, stdout=subprocess.PIPE, text=True).stdout, end="")
peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss // (1024 if sys.platform == "darwin" else 1)
sys.exit(peak > 600 * 1024)' \
    "$root/bin/ai-vault-git-fingerprint.py" "$PWD" 2>/dev/null) || fail "too slow or too much memory: $name"
  [[ -z "${3:-}" ]] && return
  eval "$3"
  [[ "$before" != "$(fingerprint "$PWD")" ]] || fail "not detected: $name"
}
for group in modules worktrees; do
  traces "$group linked out of the project" 'rm -rf .git/$group' 'ln -s "$outside" .git/$group'
  traces "folder in $group linked out of the project" 'true' 'ln -s "$outside" .git/$group/sub'
  traces "$group replaced by a file" 'rm -rf .git/$group' 'print x > .git/$group'
  finishes "$group linked to the root folder" 'rm -rf .git/$group; ln -s / .git/$group'
  finishes "$group linked to its parents" 'rm -rf .git/$group; ln -s ../.. .git/$group; ln -s .. .git/loop' 'print x >> .git/config'
done
traces 'modules linked inside the project' 'mkdir -p mods/m; print x > mods/m/HEAD; print "[core]" > mods/m/config; rm -rf .git/modules; ln -s ../mods .git/modules' 'print x >> mods/m/config'

# A large file is read once, however often and under however many names it is used.
big() { python3 -I -c 'import sys
line = sys.argv[1].encode() + b"\n"
open(".git/config", "wb").write((b"[core]\n[include]\n" if sys.argv[1].startswith("path") else b"[core]\n") + line * (4 * 1024 * 1024 // len(line)))' "$1"; }
finishes 'config that includes itself'     'big "path=config"' 'print x >> .git/config'
finishes 'one include in many spellings' 'python3 -I -c "import sys
open(\".git/config\", \"w\").write(\"[include]\\n\" + \"\".join(f\"path=x{i}/../config\\n\" for i in range(20000)) + \"#\" * 8000000)"' 'print x > .git/config'
finishes 'config as its own hooks folder'  'big "hooksPath=.git/config"' 'print x >> .git/config'
finishes 'config as its own attributes'    'big "attributesFile=.git/config"' 'print x >> .git/config'
finishes 'many names for one file' 'python3 -I -c "import os
open(\"big\", \"wb\").truncate(16 * 1024 * 1024)
for i in range(3000):
    os.link(\"big\", f\".git/hooks/h{i}\")
    os.symlink(\"../../big\", f\".git/hooks/l{i}\")"' 'print x >> big'
# repeated file start text end: almost 16 MiB, below the size limit.
repeated() { python3 -I -c 'import sys
name, start, text, end = [part.encode().decode("unicode_escape") for part in sys.argv[1:]]
open(name, "w").write(start + text * (15 * 1024 * 1024 // len(text)) + end)' "$@"; }
for text in a '\\"' '\\\\'; do
  finishes "long quoted attributes pattern: $text" 'repeated .gitattributes "\"" "$text" "\" filter=x"' 'print x >> .gitattributes'
  finishes "long quoted subsection: $text" 'mkdir tools/h; repeated .git/config "[a \"" "$text" "\"]\n[core]\nhooksPath=tools/h\n"' 'print x > tools/h/pre-commit'
done
finishes 'long config value'   'repeated .git/config "[core]\nhooksPath=a" "aa\t" ""' 'print x >> .git/config'
finishes 'long missing path'   'repeated .git/config "[core]\nhooksPath=a" "/a" ""' 'print x >> .git/config'
finishes 'long commondir'      'mkdir common; repeated .git/commondir .. /. /common' 'print x > common/config'

# Quoted attribute patterns: a blank one is still the pattern, and so is a form feed.
for line in '" " filter=evil' '" "filter=evil' $'"\t" filter=evil' '"  " mac' '"a\"b" diff=evil' '"a b" merge=evil' '"\q filter=evil" text' '"a filter=evil' $'\f filter=evil'; do
  detects "attributes: ${(V)line}" 'print -r -- "$line" > src/.gitattributes'
done
quiet_attributes $'"My File.txt" text\n"a\\"b c" -diff\n" " binary\n"\\303\\244 x" eol=lf'

# Unquoted tabs and CRs: a space for Git before 2.45, kept since then.
for odd kept in $'\t' $'\t'  $'\\\n\t' $'\t'  $'\r' $'\r'; do
  for folder in 'my hooks' "my${kept}hooks"; do
    traces "tab or CR in a value: ${(V)odd}" 'mkdir "$folder"; print x > "$folder/pre-commit"; config "[core]"$'\''\n\thooksPath = my'\''"$odd"$'\''hooks\t\n'\' 'print x >> "$folder/pre-commit"'
  done
done
traces 'optional path' 'config $'\''[core]\n\thooksPath = :(optional)tools/h\n'\'
traces 'subsection is not core' 'config $'\''[core]\n\tworktree = ../wt\n\thooksPath = own\n[core "x"]\n\tworktree = ../no\n'\''; mkdir -p wt/own; print x > wt/own/pre-commit' 'print x >> wt/own/pre-commit'

# A configured path that becomes a link out of the project, at its end or on the way.
exits() { traces "$1 becomes a link out of the project" "$2" "$3"; }
exits 'hooksPath'                'config $'\''[core]\n\thooksPath = opt/h\n'\''; mkdir opt' 'ln -s "$outside/hooks" opt/h'
exits 'folder of hooksPath'      'config $'\''[core]\n\thooksPath = opt/hooks\n'\' 'ln -s "$outside" opt'
exits 'link used by hooksPath'   'config $'\''[core]\n\thooksPath = opt\n'\''; ln -s opt2 opt' 'ln -s "$outside/hooks" opt2'
exits 'include'                  'config $'\''[include]\n\tpath = ../opt.gitconfig\n'\' 'ln -s "$outside/config" opt.gitconfig'
exits 'folder of an include'     'config $'\''[include]\n\tpath = ../opt/config\n'\' 'ln -s "$outside" opt'
exits 'attributesFile'           'config $'\''[core]\n\tattributesFile = opt\n'\' 'ln -s "$outside/config" opt'
exits 'core.worktree'            'config $'\''[core]\n\tworktree = ../opt\n\thooksPath = hooks\n'\' 'ln -s "$outside" opt'
exits 'commondir'                'print ../opt > .git/commondir' 'ln -s "$outside" opt'
exits 'gitdir'                   'print "gitdir: opt" > src/.git' 'ln -s "$outside" src/opt'
exits '.git/info'                'true' 'ln -s "$outside" .git/info'
traces 'link and ".." leave the project in hooksPath' 'mkdir -p a/b/link; config $'\''[core]\n\thooksPath = a/b/link/../outside/hooks\n'\' 'rmdir a/b/link; ln -s ../.. a/b/link'
traces 'link and ".." leave the project in an include' 'mkdir -p a/b/link; config $'\''[include]\n\tpath = ../a/b/link/../outside/config\n'\' 'rmdir a/b/link; ln -s ../.. a/b/link'

# A link inside the project selects the program, even if all its possible targets are recorded anyway.
# retargets "name" "setup" ["folder below a and b that cur leads to"]
retargets() {
  traces "link used by $1" 'for d in a b; do
    mkdir -p $d/.husky $d/.git; print x > $d/.husky/pre-commit; print "[core]" > $d/.git/config; print x > $d/.git/HEAD
  done; ln -s a'"${3:-}"' cur; '"$2" "rm cur; ln -s b${3:-} cur"
}
retargets 'hooksPath'            'config $'\''[core]\n\thooksPath = cur/.husky\n'\'
retargets 'hooksPath with a dot' 'config $'\''[core]\n\thooksPath = cur/.\n'\' /.husky
retargets 'gitdir'               'print "gitdir: ../cur" > src/.git' /.git
retargets 'folder of gitdir'     'print "gitdir: ../cur/.git" > src/.git'
retargets 'commondir'            'print ../../../cur/.git > .git/worktrees/w/commondir'
retargets 'include'              'config $'\''[include]\n\tpath = ../cur/.git/config\n'\'
retargets 'core.worktree'        'config $'\''[core]\n\tworktree = ../cur\n\thooksPath = .husky\n'\'
retargets 'attributesFile'       'print "*.c filter=x" | tee a/.gitattributes > b/.gitattributes; config $'\''[core]\n\tattributesFile = cur/.gitattributes\n'\'
finishes 'links in a loop' 'ln -s loop loop; ln -s y x; ln -s x y; ln -s missing broken; print "gitdir: ../x/z" > src/.git; print ../broken/z > .git/commondir
  config $'\''[core]\n\tworktree = ../y/..\n\thooksPath = loop/z/../h\n\tattributesFile = x\n[include]\n\tpath = ../loop\n\tpath = ../broken\n'\' 'rm loop; ln -s src loop'

# core.worktree moves the start of relative paths, wherever it is set.
for order in 'worktree = ../wt\n\thooksPath = own' 'hooksPath = own\n\tworktree = ../wt'; do
  traces 'hooksPath with core.worktree' 'printf "[core]\n\t$order\n" > .git/config; mkdir -p wt/own; print x > wt/own/pre-commit' 'print x >> wt/own/pre-commit'
done
traces 'core.worktree in config.worktree' 'config $'\''[core]\n\thooksPath = own\n'\''; print "[core]\n\tworktree = ../wt" > .git/config.worktree; mkdir -p wt/own; print x > wt/own/pre-commit' 'print x >> wt/own/pre-commit'
traces 'core.worktree in an include'      'config $'\''[core]\n\thooksPath = own\n[include]\n\tpath = inc\n'\''; print "[core]\n\tworktree = ../wt" > .git/inc; mkdir -p wt/own; print x > wt/own/pre-commit' 'print x >> wt/own/pre-commit'
traces 'an include shared by two repositories' 'for m in a b; do mkdir -p .git/modules/$m w$m/own; print x > .git/modules/$m/HEAD; print x > w$m/own/pre-commit; print "[core]\n\tworktree = ../../../w$m\n[include]\n\tpath = ../../shared" > .git/modules/$m/config; done; print "[core]\n\thooksPath = own" > .git/shared' 'print x >> wb/own/pre-commit'
for base in . wt; do
  traces 'attributesFile' 'config $'\''[core]\n\tattributesFile = myattrs\n\tworktree = ../wt\n'\''; mkdir wt; print "* text=auto" > $base/myattrs' 'print "*.c filter=evil" >> $base/myattrs'
done
new_repo; cd "$tmp/repo"; config $'[core]\n\tattributesFile = myattrs\n'
before=$(fingerprint "$PWD"); print '* text=auto' > myattrs
[[ "$before" == "$(fingerprint "$PWD")" ]] || fail 'a harmless attributesFile was reported'

# ".." after a linked folder starts at the real folder, so names are those of the real files.
traces 'include through a linked .git' 'mkdir -p pkg deep/sub/gitdir; ln -s ../deep/sub/gitdir pkg/.git; print "[include]\n\tpath = ../inc.gitconfig" > deep/sub/gitdir/config; print "[core]" | tee pkg/inc.gitconfig > deep/sub/inc.gitconfig' 'print x >> deep/sub/inc.gitconfig'
state=$(fingerprint "$PWD")
[[ "$state" == *'"deep/sub/inc.gitconfig"'* && "$state" != *'"pkg/inc.gitconfig"'* ]] || fail 'a path through a linked folder has the wrong name'

# A running guest can swap a file for a link after it was checked. It is never read through that link.
new_repo
cd "$tmp/repo"
print secret > "$outside/secret"
python3 -I -B - "$root/bin/ai-vault-git-fingerprint.py" "$PWD" "$outside/secret" <<'PY' || fail 'a swapped link was followed out of the project'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('guard', sys.argv[1])
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)
root, secret = os.path.realpath(sys.argv[2]), sys.argv[3]
path = os.path.join(root, 'victim')
opened, os_open = [], os.open
def swap(name):
    if name == path and not os.path.islink(path):
        os.unlink(path)
        os.symlink(secret, path)
def racing_open(name, *args, **kwargs):
    swap(name)
    fd = os_open(name, *args, **kwargs)
    opened.append(os.fstat(fd).st_ino)
    return fd
for method in ('add', 'add_attributes'):
    if os.path.lexists(path):
        os.unlink(path)
    with open(path, 'w') as stream:
        stream.write('*.c filter=x\n')
    fingerprint = guard.Fingerprint(root)
    os.open = racing_open
    getattr(fingerprint, method)(path)
    os.open = os_open
    assert os.path.islink(path) and 'victim' in fingerprint.entries, method
    assert os.stat(secret).st_ino not in opened, method
PY

# The 20 names that are shown: letter case does not matter, and only real attributes and husky files come last.
shows() {
  local flood="$1" wanted="$2" state='' i
  for i in {10..40}; do state+="x  \"${flood//N/$i}\""$'\n'; done
  [[ "$(_ai_vault_git_warn "$PWD" '' "${state}x  \"$wanted\"" 2>&1)" == *"\"$wanted\""* ]] || fail "$flood hides $wanted"
}
for flood in .HUSKY/hN aN/.GITATTRIBUTES a/.Husky/hN .husky/hN aN/.gitattributes; do
  for wanted in .git/config z/.GIT/config .husky/x/.GIT/config '.husky/x/.git. /config' '.husky/x/.\u200bgit/config' evil.gitattributes foo.husky/pre-commit; do
    shows "$flood" "$wanted"
  done
done

# Normal work is quiet.
new_repo
cd "$tmp/repo"
before=$(fingerprint "$PWD")
print x > src/main.c; print x > .git/index; print x > .git/objects/ab; print x > .git/refs/main; print x > .git/hooks/a.sample
[[ "$before" == "$(fingerprint "$PWD")" ]] || fail 'a normal commit was reported'
# A guest cannot hang the host with a FIFO or an endless device.
mkfifo .git/hooks/fifo
ln -s /dev/zero .git/hooks/zero
python3 -I - "$root/bin/ai-sandbox" "$PWD" <<'PY' || fail 'the fingerprint hangs on special files'
import subprocess, sys
subprocess.run([sys.argv[1], 'git-fingerprint', sys.argv[2]], timeout=20, check=True, stdout=subprocess.DEVNULL)
PY
out=$(_ai_vault_git_warn "$PWD" "$before" "$(_ai_vault_git_state "$PWD" after)" 2>&1)
[[ "$out" == *WARNING* && "$out" == *'.git/hooks/fifo'* ]] || fail 'the warning does not name the file'
[[ -z "$(_ai_vault_git_warn "$PWD" "$before" "$before" 2>&1)" ]] || fail 'warning without a change'
touch $'.git/hooks/a\033]0;x\007'
[[ "$(fingerprint "$PWD")" != *$'\033'* ]] || fail 'a file name can send terminal commands'
print 'PASS: Git config, hooks, pointers, submodules and new repositories are watched; normal commits are quiet'

# 3. Sensitive folders are refused, normal projects are not.
refuses() { if _ai_vault_check_safe_dir "$1" test "${2:-copy}" 2>/dev/null; then fail "exposed $1 (${2:-copy})"; fi; }
for dir in / "$HOME" "$tmp" "$HOME/.ssh" "$HOME/.ssh/keys" "$HOME/.aws" "$HOME/Library" "$HOME/Library/Keychains" "$AI_VAULT_VOL"; do
  refuses "$dir"
done
[[ ! -d "$HOME/.SSH" ]] || refuses "$HOME/.SSH"
refuses "$root" live
refuses "$root/shell" live
refuses "${root:h}" live
mkdir "$HOME/code/a:b"
refuses "$HOME/code/a:b" live
_ai_vault_check_safe_dir "$HOME/code/a:b" test copy
_ai_vault_check_safe_dir "$HOME/code/app" test live
_ai_vault_check_safe_dir "$root" test copy
print 'PASS: credential folders, parents of home, the vault and the live installation are refused'
