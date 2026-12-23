#!/bin/zsh
set -eu
root="${0:A:h:h}"
real_rsync=$("$root/bin/ai-sandbox" rsync-path)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/shell" "$tmp/bin"
cp "$root/shell/ai-sandbox.zsh" "$tmp/shell/ai-sandbox.zsh"
export RESOLVE_COUNTER="$tmp/calls" TEST_RSYNC="$real_rsync"
cat > "$tmp/bin/ai-sandbox" <<'SH'
#!/bin/sh
printf 'resolve\n' >> "$RESOLVE_COUNTER"
printf '%s\n' "$TEST_RSYNC"
SH
chmod +x "$tmp/bin/ai-sandbox"
unset AI_VAULT_RSYNC
source "$tmp/shell/ai-sandbox.zsh"
[[ ! -e "$RESOLVE_COUNTER" ]]
_ai_vault_rsync --version >/dev/null
_ai_vault_rsync --version >/dev/null
[[ "$(wc -l < "$RESOLVE_COUNTER" | tr -d ' ')" == 1 ]]
print 'PASS: sourcing does not resolve rsync; the first transfer resolves it lazily'
