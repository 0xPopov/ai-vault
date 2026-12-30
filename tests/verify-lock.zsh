#!/bin/zsh
export AI_VAULT_LIVE_SWITCH=off
set -eu
source "${0:A:h:h}/shell/ai-sandbox.zsh"
AI_VAULT_VOL=$(mktemp -d)
trap 'rmdir "$AI_VAULT_VOL"' EXIT
AI_VAULT_LIMA="$AI_VAULT_VOL"
integer ejected=0 stopped=0
scenario=ok
limactl() {
  if [[ "$1 $2" == 'list -q' ]]; then
    [[ "$scenario" != list-fail ]] || return 1
    print test-vm
  elif [[ "$1" == list ]]; then
    if [[ "$scenario" == unknown ]]; then print Broken
    elif (( stopped )) && [[ "$scenario" != still-running ]]; then print Stopped
    else print Running; fi
  elif [[ "$1" == stop ]]; then
    [[ "$scenario" != stop-fail ]] || return 1
    stopped=1
  else return 1; fi
}
diskutil() { ejected=1; [[ "$scenario" != eject-fail ]]; }
for scenario in list-fail stop-fail still-running unknown; do
  ejected=0 stopped=0
  if vault-lock; then print -u2 "Unexpected success: $scenario"; exit 1; fi
  (( ejected == 0 )) || exit 1
done
scenario=ok stopped=0
vault-lock
(( ejected == 1 ))
scenario=eject-fail stopped=0
if vault-lock; then print -u2 'Unexpected success on eject failure'; exit 1; fi
print 'PASS: lock refuses enumeration/stop/state failures; ejects after verified stop'

integer second_stopped=0
limactl() {
  if [[ "$1 $2" == 'list -q' ]]; then
    print -l p-broken m-running
  elif [[ "$1" == list ]]; then
    if [[ "$4" == p-broken ]]; then print Broken
    elif (( second_stopped )); then print Stopped
    else print Running; fi
  elif [[ "$1" == stop && "$2" == m-running ]]; then
    second_stopped=1
  else return 1; fi
}
ejected=0
if vault-lock; then exit 1; fi
(( second_stopped == 1 && ejected == 0 ))
print 'PASS: a broken first VM does not prevent stopping the second VM'
