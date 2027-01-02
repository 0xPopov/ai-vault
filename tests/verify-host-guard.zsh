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
# Only the start of a large file is read: a later change of the same size must still count.
finishes 'same size change past the read limit' \
  'dd if=/dev/null of=.git/hooks/pre-push bs=1 seek=17825792 2>/dev/null' \
  'print -n x | dd of=.git/hooks/pre-push bs=1 seek=17000000 conv=notrunc 2>/dev/null'
# A config that cannot be read completely can hide a hooksPath, so the check must not succeed.
new_repo
cd "$tmp/repo"
dd if=/dev/null of="$tmp/repo/.git/config" bs=1 seek=17825792 2>/dev/null
if fingerprint "$tmp/repo" >/dev/null 2> "$tmp/fingerprint-error"; then fail 'a config larger than the read limit was accepted'; fi
[[ "$(<"$tmp/fingerprint-error")" == *'Git config is too large to check'* ]] || fail 'missing oversized config message'
[[ "$(<"$tmp/fingerprint-error")" != *Traceback* ]] || fail 'oversized config printed a traceback'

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
# The reason is checked too: otherwise another rule could hide that one is missing.
refuses() {
  local expected="${3:-host isolation guardrail}"
  if _ai_vault_check_safe_dir "$1" test "${2:-copy}" 2>"$tmp/reason"; then fail "exposed $1 (${2:-copy})"; fi
  grep -Fq -- "$expected" "$tmp/reason" || fail "$1 (${2:-copy}): expected '$expected', got: $(cat "$tmp/reason")"
}
allows() { _ai_vault_check_safe_dir "$1" test "${2:-live}" || fail "refused $1 (${2:-live})"; }
export AI_VAULT_SERVICES="$tmp/rules/services.json"
cloud="$HOME/Library/CloudStorage" icloud="$HOME/Library/Mobile Documents"
mkdir -p "$HOME/Library/Application Support/demo" "$HOME/.config/myapp" "$HOME/.config/gh" "$tmp/bundles/my.sparsebundle/bands" \
  "$tmp/rules" "$tmp/vols/vault" "$tmp/disks/lima/_config" "$icloud/com~apple~CloudDocs/app" "$cloud/Dropbox/app"
for dir in / "$HOME" "$tmp" "$HOME/.ssh/keys" "$HOME/Library" "$HOME/Library/Keychains" "$HOME/Library/Preferences" \
           "$HOME/Library/Application Support" "$HOME/Library/Application Support/demo" "$icloud" "$cloud" \
           "$HOME/.config" "$AI_VAULT_VOL" "$AI_VAULT_LIMA"; do
  refuses "$dir"
done
for dir in .ssh .aws .azure .gnupg .kube .docker .config/gcloud .config/gh .config/op; do refuses "$HOME/$dir"; done
# A folder above a credential folder is refused, also before that credential folder exists.
[[ ! -e "$tmp/new-home" ]] || fail 'new-home exists'
HOME="$tmp/new-home" refuses "$tmp/new-home/.config"
# Cloud folders hold ordinary projects. ~/Dropbox is usually a link to the real place.
allows "$icloud/com~apple~CloudDocs/app"
allows "$cloud/Dropbox/app"
ln -s "$cloud/Dropbox" "$HOME/Dropbox"
allows "$HOME/Dropbox/app"
ln -s "$HOME/Library/Keychains" "$cloud/Dropbox/keys"
refuses "$cloud/Dropbox/keys"
# macOS shows the data volume a second time below /System/Volumes/Data.
for dir in /System /System/Volumes /System/Volumes/Data /system/volumes/data /System/Library \
           "/System/Volumes/Data$HOME" "/System/Volumes/Data$HOME/.ssh" "/system/VOLUMES/data$HOME/Library/Keychains"; do
  refuses "$dir"
done
real_home="$HOME"
HOME="/System/Volumes/Data$HOME" refuses "$real_home/.ssh"
allows "/System/Volumes/Data$HOME/code/app"
refuses "/System/Volumes/Data$root" live 'ai-vault installation'
# Unmounted vault and its parent/descendants are still refused.
AI_VAULT_VOL="$tmp/unmounted-vault" refuses "$tmp/unmounted-vault"
AI_VAULT_VOL="$tmp/unmounted-vault" refuses "$tmp/unmounted-vault/other"
AI_VAULT_VOL="$tmp/vols/vault" refuses "$tmp/vols"
# So is a Lima folder outside the vault: it holds the disks and the SSH keys of the VMs.
for dir in "$tmp/disks" "$tmp/disks/lima" "$tmp/disks/lima/_config"; do
  AI_VAULT_LIMA="$tmp/disks/lima" refuses "$dir"
done
# The encrypted sparsebundle, its internals, and its parent are refused.
AI_VAULT_BUNDLE="$tmp/bundles/my.sparsebundle" refuses "$tmp/bundles"
AI_VAULT_BUNDLE="$tmp/bundles/my.sparsebundle" refuses "$tmp/bundles/my.sparsebundle"
AI_VAULT_BUNDLE="$tmp/bundles/my.sparsebundle" refuses "$tmp/bundles/my.sparsebundle/bands"
# Another letter case names the same folder on a Mac, whether it exists or not.
refuses "$HOME/.SSH"
AI_VAULT_VOL="$tmp/unmounted-vault" refuses "$tmp/UNMOUNTED-Vault/other"
# Other names of the same folder: a symbolic link, and names that only -ef can match.
ln -s "$HOME/.ssh" "$HOME/code/link"
refuses "$HOME/code/link"
refuses "$HOME/code/link/keys"
print x > "$tmp/name-a"
ln "$tmp/name-a" "$tmp/name-b"
_ai_vault_contains "$tmp/name-a" "$tmp/name-b" || fail '-ef does not match two names of one file'
if _ai_vault_contains "$HOME/.ssh" "$HOME/code/app"; then fail 'unrelated folders match'; fi
if _ai_vault_contains "$HOME/.ssh" "$HOME/.ssh-old"; then fail 'a folder that only starts with the same name matches'; fi
refuses "$root" live 'ai-vault installation'
refuses "$root/shell" live 'ai-vault installation'
refuses "${root:h}" live 'Refusing'
mkdir "$HOME/code/a:b"
refuses "$HOME/code/a:b" live 'colon'
allows "$HOME/code/a:b" copy
allows "$HOME/code/app"
allows "$HOME/.config/myapp" copy
allows "$root" copy
print 'PASS: credential folders, parents of home, /System, the vault, Lima, the bundle, ~/Library and the live installation are refused; cloud projects are not'

# 4. The guest can neither edit the service rules nor replace a link that leads to them.
outside='outside the project'
print '{}' > "$tmp/rules/services.json"
mkdir -p "$HOME/code/linked" "$HOME/code/folder" "$HOME/code/chain" "$HOME/code/dots/sub" "$HOME/dotfiles" "$HOME/.config/ai-vault" "$tmp/links"
ln -s "$tmp/rules/services.json" "$HOME/code/linked/services.json"   # the file is a link
ln -s "$tmp/rules" "$HOME/code/folder/rules"                         # a folder on the way is a link
ln -s "$tmp/rules/services.json" "$HOME/code/chain/middle.json"      # a link to a link
ln -s ../home/code/chain/middle.json "$tmp/links/services.json"
ln -s "$HOME/code/dots/sub" "$tmp/links/sub"                         # .. after a link, as the kernel reads it
ln -s loop "$tmp/links/loop"
mkdir -p "$HOME/code/leaves/scripts" "$HOME/code/rules"              # the path enters the project and leaves with ..
print '{}' > "$HOME/code/rules/services.json"
ln -s "$HOME/code/leaves/scripts/../../rules/services.json" "$tmp/links/leaves.json"
for mode in copy live; do
  AI_VAULT_SERVICES="$HOME/code/linked/services.json" refuses "$HOME/code/linked" $mode "$outside"
  AI_VAULT_SERVICES="$HOME/code/folder/rules/services.json" refuses "$HOME/code/folder" $mode "$outside"
  AI_VAULT_SERVICES="$tmp/links/services.json" refuses "$HOME/code/chain" $mode "$outside"
  AI_VAULT_SERVICES="$tmp/links/sub/../services.json" refuses "$HOME/code/dots" $mode "$outside"
  AI_VAULT_SERVICES="$tmp/links/loop" refuses "$HOME/code/app" $mode "$outside"
  AI_VAULT_SERVICES="$HOME/code/leaves/scripts/../../rules/services.json" refuses "$HOME/code/leaves" $mode "$outside"
  AI_VAULT_SERVICES="$tmp/links/leaves.json" refuses "$HOME/code/leaves" $mode "$outside"
  # A guest cannot replace the project folder itself, so leaving directly from there is safe.
  AI_VAULT_SERVICES="$HOME/code/leaves/../rules/services.json" allows "$HOME/code/leaves" $mode
  refuses "$tmp/rules" $mode "$outside"
  AI_VAULT_SERVICES="$tmp/rules/not-created-yet/services.json" refuses "$tmp/rules" $mode "$outside"
done
(cd "$HOME/code/linked"; AI_VAULT_SERVICES=services.json refuses "$PWD" copy "$outside")
# The default place, with the file kept in a dotfiles folder.
ln -s "$tmp/rules/services.json" "$HOME/.config/ai-vault/services.json"
AI_VAULT_SERVICES= refuses "$HOME/.config/ai-vault" copy "$outside"
AI_VAULT_SERVICES= allows "$HOME/code/app"
AI_VAULT_SERVICES="$HOME/code/linked/services.json" allows "$HOME/code/app"
AI_VAULT_SERVICES="$tmp/links/services.json" allows "$HOME/code/linked"
print 'PASS: the service rules and every link that leads to them stay out of reach'

# The guard runs in the interactive shell, so options from ~/.zshrc must not change it, whether they are set
# before or after ai-vault is loaded. A wrong option could also make it hang, so there is a time limit.
mkdir "$HOME/code/hard"
print '{}' > "$tmp/links/hard.json"
ln "$tmp/links/hard.json" "$HOME/code/hard/services.json"
cat > "$tmp/options.zsh" <<'ZSH'
if [[ "$2" == before ]]; then setopt ${=3}; fi
source "$1/shell/ai-sandbox.zsh"
if [[ "$2" == after ]]; then setopt ${=3}; fi
bad() { print -u2 -r -- "with $OPTS: $1"; exit 1; }
OPTS="$3 ($2)"
refused() {
  local text
  if text=$(_ai_vault_check_safe_dir "$1" test live 2>&1); then bad "exposed $1"; fi
  [[ "$text" == *"$2"* ]] || bad "wrong reason for $1: $text"
}
data=/System/Volumes/Data
_ai_vault_real_path "$data$HOME/.ssh"
[[ "$REPLY" == "$HOME/.ssh" ]] || bad "wrong real path: $REPLY"
_ai_vault_follow "$HOME/code/linked/services.json" || bad 'a link was not followed'
[[ "$REPLY" == "$T/rules/services.json" && "${reply[*]}" == "$HOME/code/linked" ]] || bad "wrong target: $REPLY, links in: ${reply[*]}"
for dir in $data "$data$HOME" "$data$HOME/.ssh" "$data$HOME/Library/Keychains" "$HOME/.ssh/keys"; do
  refused "$dir" 'host isolation guardrail'
done
for dir in "$HOME/code/app" "$data$HOME/code/app"; do
  _ai_vault_check_safe_dir "$dir" test live || bad "refused $dir"
done
AI_VAULT_SERVICES="$HOME/code/linked/services.json" refused "$HOME/code/linked" 'outside the project'
AI_VAULT_SERVICES="$T/links/leaves.json" refused "$HOME/code/leaves" 'outside the project'
AI_VAULT_SERVICES="$T/links/hard.json" refused "$HOME/code/hard" 'no hard links'
for option in ${=3}; do [[ -o $option ]] || bad "the guard changed $option"; done
ZSH
for flags in ksh_arrays 'no_bare_glob_qual null_glob' 'ksh_arrays no_bare_glob_qual null_glob'; do
  for order in before after; do
    python3 -I - "$tmp/options.zsh" "$root" "$order" "$flags" <<'PY' || fail "the guard depends on shell options: $flags ($order)"
import os, signal, subprocess, sys
probe = subprocess.Popen(["zsh", "-f", *sys.argv[1:]], start_new_session=True)
try:
    sys.exit(probe.wait(timeout=20))
except subprocess.TimeoutExpired:
    os.killpg(probe.pid, signal.SIGKILL)  # With its subshells: one of them is what hangs.
    sys.exit("The guard hangs.")
PY
  done
done
print 'PASS: options of the interactive shell do not change the guard'

# 5. install.sh quotes shell metacharacters safely in ~/.zshrc and rejects broken marker blocks.
nasty="$tmp/it's \$(touch $tmp/pwned) \"here\""
mkdir -p "$nasty/bin" "$nasty/shell" "$nasty/tests" "$tmp/inst-home" "$tmp/inst-bin"
cp "$root/install.sh" "$nasty/install.sh"
cp -R "$root/iterm2" "$nasty/iterm2"
print 'export AI_VAULT_TEST_SOURCED=1' > "$nasty/shell/ai-sandbox.zsh"
printf '#!/bin/sh\nexit 0\n' > "$nasty/bin/ai-sandbox"
printf '#!/bin/sh\nexit 0\n' > "$nasty/bin/ai-proxy"
printf '#!/bin/sh\nexit 0\n' > "$nasty/tests/verify.sh"
printf '#!/bin/sh\nexit 0\n' > "$tmp/inst-bin/brew"
printf '#!/bin/sh\nexit 0\n' > "$tmp/inst-bin/arch"
printf '#!/bin/sh\n[ "$1" = -m ] && echo arm64 || echo Darwin\n' > "$tmp/inst-bin/uname"
chmod +x "$nasty/install.sh" "$nasty/bin/ai-sandbox" "$nasty/bin/ai-proxy" "$nasty/tests/verify.sh" "$tmp"/inst-bin/*
rc="$tmp/inst-home/.zshrc"
install() { HOME="$tmp/inst-home" PATH="$tmp/inst-bin:$PATH" bash "$nasty/install.sh" --skip-brew --skip-build </dev/null >/dev/null; }
sourced() { zsh -fc "HOME=\"$tmp/inst-home\"; source \"\$HOME/.zshrc\"; [[ \"\${AI_VAULT_TEST_SOURCED:-}\" == 1 ]]"; }
install
sourced || fail 'install.sh source block failed'
[[ ! -e "$tmp/pwned" ]] || fail 'install.sh executed shell metacharacters in REPO_ROOT'
printf '# >>> ai-vault >>>\nsource /old\n' > "$rc"
cp "$rc" "$tmp/rc-before"
if install 2>"$tmp/inst-err"; then
  fail 'install.sh accepted an unterminated marker block'
fi
grep -Fq 'without a matching' "$tmp/inst-err" || fail 'install.sh gave an unexpected error for unterminated block'
cmp -s "$rc" "$tmp/rc-before" || fail 'install.sh changed ~/.zshrc although it reported an error'

# The rest of ~/.zshrc keeps every byte (a literal carriage return, CRLF, Latin-1), its mode and its symbolic link.
python3 -I - "$tmp" "$nasty/shell/ai-sandbox.zsh" <<'PY'
import pathlib, shlex, sys
tmp, script = pathlib.Path(sys.argv[1]), sys.argv[2]
start, end = b'# >>> ai-vault >>>', b'# <<< ai-vault <<<'
before = b"bindkey -s '^X' 'ls\r'\n# caf\xe9\nalias a=b\r\n"
after = b"\n# after \xff\r\nalias last=1"
new = start + b'\nsource ' + shlex.quote(script).encode() + b'\n' + end
(tmp / 'rc-fresh').write_bytes(before + after)
(tmp / 'rc-fresh.want').write_bytes(before + after + b'\n\n' + new + b'\n')
(tmp / 'rc-old').write_bytes(before + start + b'\nsource "/old place/shell/ai-sandbox.zsh"\n' + end + after)
(tmp / 'rc-old.want').write_bytes(before + new + after)
PY
mkdir "$tmp/inst-dotfiles"
real_rc="$tmp/inst-dotfiles/zshrc"
mode_of() { python3 -I -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o7777))' "$1"; }
for case in fresh old; do
  rm -f "$rc"
  cp "$tmp/rc-$case" "$real_rc"
  chmod 640 "$real_rc"
  ln -s ../inst-dotfiles/zshrc "$rc"
  for run in first second; do
    install || fail "install.sh failed ($case, $run run)"
    cmp "$real_rc" "$tmp/rc-$case.want" || fail "install.sh wrote a wrong ~/.zshrc ($case, $run run)"
    [[ -L "$rc" ]] || fail 'install.sh replaced the symbolic link ~/.zshrc'
    [[ "$(mode_of "$real_rc")" == 0o640 ]] || fail 'install.sh changed the mode of ~/.zshrc'
  done
  sourced 2>/dev/null || fail "the new ~/.zshrc does not load ai-vault ($case)"
done
leftovers=("$tmp"/inst-dotfiles/*(DN) "$tmp"/inst-home/.zshrc?*(DN))
[[ "$leftovers" == "$real_rc" ]] || fail "install.sh left files behind: $leftovers"
print 'PASS: install.sh quotes its path, upgrades an old block and keeps every other byte, the mode and the link of ~/.zshrc'
