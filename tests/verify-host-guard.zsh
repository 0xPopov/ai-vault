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
