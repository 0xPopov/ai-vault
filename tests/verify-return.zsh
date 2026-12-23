#!/bin/zsh
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export AI_VAULT_VOL="$tmp" AI_VAULT_LIMA="$tmp/lima"
mkdir -p "$AI_VAULT_LIMA/test-vm" "$tmp/guest/sub" "$tmp/guest/meta/.Git" "$tmp/host"
touch "$AI_VAULT_LIMA/test-vm/ssh.config"
print ok > "$tmp/guest/normal"
print private > "$tmp/guest/sub/.git"
print private > "$tmp/guest/meta/.Git/config"
mkfifo "$tmp/guest/pipe"
(cd "$tmp/guest" && python3 -c 'import socket; socket.socket(socket.AF_UNIX).bind("sock")')
binary=$("$AI_VAULT_HOME/bin/ai-sandbox" rsync-path)
_ai_vault_rsync() {
  local -a args=("$@")
  [[ ${args[-2]} == lima-test-vm:/workspace/ ]] || return 1
  args[-2]="$tmp/guest/"
  "$binary" "${args[@]}"
}
cd "$tmp/host"
vault-pull --name test-vm "$tmp/preview"
vault-pull --name test-vm --apply
for dir in "$tmp/preview" "$tmp/host"; do
  [[ $(cat "$dir/normal") == ok && ! -e "$dir/sub/.git" && ! -e "$dir/meta/.Git" && ! -e "$dir/pipe" && ! -e "$dir/sock" ]]
done
print 'PASS: preview and direct apply accept regular files, skip nested Git entries, FIFO and socket'
