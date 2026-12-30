#!/bin/zsh
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
AI_VAULT_RSYNC=$("$AI_VAULT_HOME/bin/ai-sandbox" rsync-path)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/source/.aws" "$tmp/source/node_modules" "$tmp/source/.vault-pull-old" "$tmp/dest"
for file in .env .env.local private.p12 credentials.json .aws/credentials node_modules/file .vault-pull-old/file keep omit; do
  print synthetic > "$tmp/source/$file"
done
# All supported engines must reject filter-control syntax before any transfer.
local -a reply
for control in '!' '+ .env' '- x'; do
  print -r -- "$control" > "$tmp/source/.vaultignore"
  if _ai_vault_transfer_filters "$tmp/source"; then exit 1; fi
done
command unlink "$tmp/source/.vaultignore"
ln -s .env "$tmp/source/.vaultignore"
if _ai_vault_transfer_filters "$tmp/source"; then exit 1; fi
command unlink "$tmp/source/.vaultignore"
print omit > "$tmp/source/.vaultignore"
_ai_vault_transfer_filters "$tmp/source"
_ai_vault_rsync -a --safe-links "${reply[@]}" "$tmp/source/" "$tmp/dest/"
[[ -f "$tmp/dest/keep" && ! -e "$tmp/dest/omit" ]]
for file in .env .env.local private.p12 credentials.json .aws node_modules .vault-pull-old; do
  [[ ! -e "$tmp/dest/$file" ]] || exit 1
done
mkdir -p "$tmp/source/scripts/build" "$tmp/source/Sources/dist" "$tmp/source/.GIT/hooks" "$tmp/source/.AWS"
print source > "$tmp/source/scripts/build/run.sh"
print source > "$tmp/source/Sources/dist/Feed.swift"
print presentation > "$tmp/source/slides.key"
print fixture > "$tmp/source/test.pem"
for mixed in .ENV .Env.local Credentials.json ID_RSA .AWS/creds .GIT/hooks/pre-commit .GIT/commondir .GIT/FETCH_HEAD; do
  print synthetic > "$tmp/source/$mixed"
done
_ai_vault_rsync -a --safe-links "${reply[@]}" "$tmp/source/" "$tmp/dest/"
[[ -f "$tmp/dest/scripts/build/run.sh" && -f "$tmp/dest/Sources/dist/Feed.swift" ]]
[[ -f "$tmp/dest/slides.key" && -f "$tmp/dest/test.pem" ]]
for mixed in .ENV .Env.local Credentials.json ID_RSA .AWS .GIT/hooks .GIT/commondir .GIT/FETCH_HEAD; do
  [[ ! -e "$tmp/dest/$mixed" ]] || { print -u2 "FAIL: leaked $mixed"; exit 1; }
done
print 'PASS: synthetic secrets/generated/staging excluded (case-insensitively); project rules add exclusions without overriding defaults'
