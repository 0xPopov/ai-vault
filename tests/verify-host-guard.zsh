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
detects '.git replaced by file'  'mv .git moved; print "gitdir: moved" > .git'
detects 'hooks replaced by link' 'mv .git/hooks h; ln -s ../h .git/hooks'
mkdir "$tmp/empty"
before=$(fingerprint "$tmp/empty")
mkdir -p "$tmp/empty/.git"
print '[core]' > "$tmp/empty/.git/config"
[[ "$before" != "$(fingerprint "$tmp/empty")" ]] || fail 'not detected: repository created in a plain folder'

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
