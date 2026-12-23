# ============================================================
# ai-vault: Isolated Local AI Environments on Apple Silicon
# https://github.com/0xStorm1337/ai-vault
# ============================================================

# Resolve repo root cleanly from the sourced file's location
export AI_VAULT_HOME="${${(%):-%x}:A:h:h}"
export AI_VAULT_BUNDLE="${AI_VAULT_BUNDLE:-$HOME/.ai-vault.sparsebundle}"
export AI_VAULT_VOL="${AI_VAULT_VOL:-/Volumes/AIVault}"
export AI_VAULT_LIMA="${AI_VAULT_LIMA:-$AI_VAULT_VOL/lima}"
export AI_VAULT_MODE="${AI_VAULT_MODE:-project}"   # "project" (default) or "shared"

# Hardware-aware VM resource defaults (override via env vars if desired)
_ai_vault_detect_sizing() {
  local ram_gb
  ram_gb=$(sysctl -n hw.memsize 2>/dev/null | awk '{printf "%.0f", $1/1024/1024/1024}')
  ram_gb=${ram_gb:-16}
  if (( ram_gb >= 64 )); then
    : "${AI_VAULT_CPUS:=6}" "${AI_VAULT_MEMORY:=12}" "${AI_VAULT_DISK:=100}"
    : "${AI_TMP_CPUS:=6}"   "${AI_TMP_MEMORY:=8g}"
  elif (( ram_gb >= 32 )); then
    : "${AI_VAULT_CPUS:=4}" "${AI_VAULT_MEMORY:=6}"  "${AI_VAULT_DISK:=80}"
    : "${AI_TMP_CPUS:=4}"   "${AI_TMP_MEMORY:=4g}"
  else
    : "${AI_VAULT_CPUS:=4}" "${AI_VAULT_MEMORY:=4}"  "${AI_VAULT_DISK:=60}"
    : "${AI_TMP_CPUS:=4}"   "${AI_TMP_MEMORY:=4g}"
  fi
  export AI_VAULT_CPUS AI_VAULT_MEMORY AI_VAULT_DISK AI_TMP_CPUS AI_TMP_MEMORY
}
_ai_vault_detect_sizing

# Auto-switch iTerm2 profile (subtle tint + tiny corner badge)
_iterm_set_profile() {
  local profile="$1"
  [[ "$TERM_PROGRAM" == "iTerm.app" || -n "$ITERM_SESSION_ID" ]] || return 0
  [[ -t 1 ]] || return 0
  if [[ -n "$TMUX" ]]; then
    printf '\033Ptmux;\033\033]1337;SetProfile=%s\007\033\\' "$profile"
  else
    printf '\033]1337;SetProfile=%s\007' "$profile"
  fi
}

# Host isolation guardrail: refuse mounting or copying /, ~, or ~/.ssh
_ai_vault_check_safe_dir() {
  local dir="$1"
  local label="${2:-AI sandbox}"
  if [[ "$dir" == "/" || "$dir" == "${HOME:A}" || "$dir" == "${HOME:A}/.ssh" || "$dir" == "${HOME:A}/.ssh/"* ]]; then
    echo "Refusing to expose $dir into $label (host isolation guardrail). cd into a project directory first." >&2
    return 1
  fi
}

# Validate explicit VM names (<=23 chars keeps Lima socket path under macOS 104-byte limit)
_ai_vault_validate_name() {
  local name="$1"
  if [[ ! "$name" =~ '^[a-z0-9][a-z0-9-]{0,22}$' ]]; then
    echo "Invalid VM name '$name'. Use 1-23 lowercase alphanumeric/hyphen chars." >&2
    return 1
  fi
}

# Wait up to 3s for ai-proxy ready JSON file
_ai_proxy_wait_ready() {
  local ready_file="$1"
  local i=0
  while (( i < 60 )); do
    [[ -s "$ready_file" ]] && return 0
    sleep 0.05
    (( i++ ))
  done
  return 1
}

# Build provider env assignments pointing at host-side ai-proxy (no raw keys!)
_ai_proxy_build_env_pairs() {
  local base_host="$1"
  local port="$2"
  local cap_token="$3"
  local providers_csv="$4"
  local -a pairs=()
  local prov
  for prov in ${(s:,:)providers_csv}; do
    case "$prov" in
      anthropic)
        pairs+=(
          "ANTHROPIC_BASE_URL=http://${base_host}:${port}/anthropic"
          "ANTHROPIC_API_KEY=${cap_token}"
        )
        ;;
      openai)
        pairs+=(
          "OPENAI_BASE_URL=http://${base_host}:${port}/openai/v1"
          "OPENAI_API_KEY=${cap_token}"
        )
        ;;
      gemini)
        pairs+=(
          "GOOGLE_GENERATIVE_AI_BASE_URL=http://${base_host}:${port}/gemini/v1beta"
          "GEMINI_API_KEY=${cap_token}"
        )
        ;;
      openrouter)
        pairs+=(
          "OPENROUTER_BASE_URL=http://${base_host}:${port}/openrouter/v1"
          "OPENROUTER_API_KEY=${cap_token}"
        )
        ;;
    esac
  done
  printf '%s\n' "${pairs[@]}"
}

# Never silently run an existing VM with the old loopback-access default.
_ai_vault_network_ready() {
  local vm="$1" state="$2" config
  config=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json "$vm") || return 1
  print -r -- "$config" | jq -e '
    .config.vmType == "vz" and
    ([.config.networks[]? | select(.lima == "user-v2")] | length == 0)
  ' >/dev/null || { echo "hostLoopback protection requires VZ without user-v2 networking." >&2; return 1; }
  if print -r -- "$config" | jq -e '.config.networkOpts.hostLoopback == false' >/dev/null; then
    return 0
  fi
  if [[ "$state" != Stopped ]]; then
    echo "Stop $vm explicitly before enabling hostLoopback protection, then reconnect." >&2
    return 1
  fi
  LIMA_HOME="$AI_VAULT_LIMA" limactl edit "$vm" \
    --set '.networkOpts.hostLoopback=false' --start=false || return 1
  config=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json "$vm") || return 1
  print -r -- "$config" | jq -e '.config.networkOpts.hostLoopback == false' >/dev/null
}

# Ensure encrypted sparse bundle is unlocked & mounted
_ai_vault_ensure_unlocked() {
  if [[ ! -d "$AI_VAULT_VOL" ]]; then
    if [[ ! -e "$AI_VAULT_BUNDLE" ]]; then
      echo "Encrypted vault not found at $AI_VAULT_BUNDLE." >&2
      echo "Create it with:" >&2
      echo "  diskutil image create blank --encrypt --format UDSB --size 150g --volumeName AIVault --fs APFS \"$AI_VAULT_BUNDLE\"" >&2
      return 1
    fi
    echo "Unlocking encrypted AI Vault..."
    diskutil image attach "$AI_VAULT_BUNDLE" >/dev/null || return 1
  fi
}

# ============================================================
# 1. ENCRYPTED PERSISTENT VAULT VMs (Per-Project Lima + Rosetta)
# ============================================================
# Usage:
#   vault [flags] [cmd...]
#   Flags:
#     --copy          Zero host mounts; rsync $PWD -> /workspace inside VM
#     --shared        Use single shared 'vault' VM instead of per-project VM
#     --name <name>   Explicit VM name (e.g. parallel worker on same project)
#     --rebind        Stop & rebind VM if currently mounted to a different mode/dir
#     --no-proxy      Disable host-side credential proxy for this session
vault() {
  local copy_mode=0 rebind=0 use_proxy=1
  local mode="$AI_VAULT_MODE"
  local custom_name=""

  while (( $# > 0 )); do
    case "$1" in
      --copy)     copy_mode=1; shift ;;
      --shared)   mode="shared"; shift ;;
      --project)  mode="project"; shift ;;
      --rebind)   rebind=1; shift ;;
      --no-proxy) use_proxy=0; shift ;;
      --name)
        custom_name="${2:-}"
        if [[ -z "$custom_name" ]]; then
          echo "Usage: vault --name <vm-name> [cmd...]" >&2
          return 1
        fi
        shift 2
        ;;
      -h|--help)
        cat <<'EOF'
Usage: vault [options] [command...]

Options:
  --copy           Zero host mounts; rsync $PWD into /workspace (use vault-pull to review changes)
  --name <name>    Use a specific VM instance name (run multiple agents on the same project)
  --shared         Use the single shared 'vault' VM instead of a per-project VM
  --rebind         Restart VM if currently bound to a different folder or mount mode
  --no-proxy       Skip host-side credential-injecting reverse proxy

Examples:
  vault                    # Per-project VM shell with live $PWD mount
  oc                       # Per-project VM running OpenCode v2
  oc --copy                # Untrusted repo: zero host mounts, copy to /workspace
  vault --name worker-2    # Second parallel VM on the same project
  vault-ls                 # List all Vault VMs
  vault-lock               # Stop all Vault VMs & re-encrypt volume
EOF
        return 0
        ;;
      --) shift; break ;;
      -*)
        echo "Unknown vault option: $1 (try 'vault --help')" >&2
        return 1
        ;;
      *) break ;;
    esac
  done

  local target_dir="${PWD:A}"
  _ai_vault_check_safe_dir "$target_dir" "AI Vault" || return 1
  _ai_vault_ensure_unlocked || return 1

  # Resolve VM instance name
  local vm_name
  if [[ -n "$custom_name" ]]; then
    _ai_vault_validate_name "$custom_name" || return 1
    vm_name="$custom_name"
  elif [[ "$mode" == "shared" ]]; then
    vm_name="vault"
  else
    vm_name="$("$AI_VAULT_HOME/bin/ai-sandbox" vm-name "$target_dir")"
  fi

  "$AI_VAULT_HOME/bin/ai-sandbox" check-lima || return 1

  # Clone from golden vault-base if instance does not exist yet
  if ! LIMA_HOME="$AI_VAULT_LIMA" limactl list -q 2>/dev/null | grep -qx "$vm_name"; then
    if ! LIMA_HOME="$AI_VAULT_LIMA" limactl list -q 2>/dev/null | grep -qx "vault-base"; then
      echo "Golden base VM 'vault-base' not found. Initializing it once..."
      "$AI_VAULT_HOME/bin/ai-sandbox" init-base || return 1
    fi
    # Ensure vault-base is stopped before cloning
    local base_status
    base_status=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' vault-base 2>/dev/null)
    if [[ "$base_status" == "Running" ]]; then
      LIMA_HOME="$AI_VAULT_LIMA" limactl stop vault-base >/dev/null || return 1
    fi
    echo "Cloning per-project VM '$vm_name' from vault-base (Rosetta enabled)..."
    LIMA_HOME="$AI_VAULT_LIMA" limactl clone vault-base "$vm_name" \
      --rosetta --cpus="$AI_VAULT_CPUS" --memory="$AI_VAULT_MEMORY" \
      --mount-none --start=false >/dev/null || return 1
  fi

  # Check VM status & desired mount configuration
  local vm_status current_mount desired_mount
  vm_status=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$vm_name" 2>/dev/null)
  _ai_vault_network_ready "$vm_name" "$vm_status" || return 1
  current_mount=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json "$vm_name" 2>/dev/null \
    | jq -r '.config.mounts[0].location // empty' 2>/dev/null)
  if (( copy_mode )); then
    desired_mount=""
  else
    desired_mount="$target_dir"
  fi

  if [[ "$vm_status" == "Running" && "$current_mount" != "$desired_mount" ]]; then
    if (( rebind )) || [[ -z "$current_mount" && -n "$desired_mount" ]]; then
      echo "Rebinding VM '$vm_name'..."
      LIMA_HOME="$AI_VAULT_LIMA" limactl stop "$vm_name" >/dev/null || return 1
      vm_status="Stopped"
    else
      echo "VM '$vm_name' is currently running with mount: ${current_mount:-none (copy mode)}"
      echo "Run 'vault --rebind' to switch it, or use '--name <other>' for a separate VM."
      return 1
    fi
  fi

  if [[ "$vm_status" != "Running" ]]; then
    if (( copy_mode )); then
      LIMA_HOME="$AI_VAULT_LIMA" limactl edit "$vm_name" --mount-none --start=false >/dev/null || return 1
    else
      LIMA_HOME="$AI_VAULT_LIMA" limactl edit "$vm_name" --mount-only "${target_dir}:w" --start=false >/dev/null || return 1
    fi
    echo "Starting VM '$vm_name'..."
    LIMA_HOME="$AI_VAULT_LIMA" limactl start "$vm_name" >/dev/null || return 1
  fi

  # In copy mode, rsync $PWD into /workspace inside the VM (zero host mounts!)
  local workdir="$target_dir"
  local ssh_cfg="$AI_VAULT_LIMA/$vm_name/ssh.config"
  if (( copy_mode )); then
    workdir="/workspace"
    LIMA_HOME="$AI_VAULT_LIMA" limactl shell "$vm_name" bash -lc \
      'sudo mkdir -p /workspace && sudo chown "$(id -u):$(id -g)" /workspace' >/dev/null || return 1
    echo "Copying $target_dir -> $vm_name:/workspace (zero host mounts)..."
    rsync -az --delete --exclude='.git/hooks/' \
      -e "ssh -F \"$ssh_cfg\"" \
      "$target_dir/" "lima-${vm_name}:/workspace/" || return 1
  fi

  # Snapshot .git/config & .git/hooks before live-mount session
  local git_fp_before=""
  if (( ! copy_mode )) && [[ -d "$target_dir/.git" ]]; then
    git_fp_before="$("$AI_VAULT_HOME/bin/ai-sandbox" git-fingerprint "$target_dir")"
  fi

  # Start host-side credential-injecting reverse proxy + SSH reverse tunnel
  local proxy_pid="" tunnel_pid="" ready_file=""
  local -a guest_env_args=()
  if (( use_proxy )); then
    local cap_token
    cap_token="ai_cap_$(openssl rand -hex 24)"
    ready_file="$(mktemp "${TMPDIR:-/tmp}/ai-proxy.XXXXXX")"
    rm -f "$ready_file"
    AI_PROXY_CAP_TOKEN="$cap_token" "$AI_VAULT_HOME/bin/ai-proxy" \
      --bind 127.0.0.1 --port 0 --ready-file "$ready_file" >/dev/null 2>&1 &
    proxy_pid=$!

    if _ai_proxy_wait_ready "$ready_file"; then
      local proxy_port providers_csv
      proxy_port="$(jq -r '.port' "$ready_file")"
      providers_csv="$(jq -r '.providers | join(",")' "$ready_file")"
      if [[ -n "$providers_csv" ]]; then
        ssh -F "$ssh_cfg" \
          -o ControlMaster=no -o ControlPath=none -o ExitOnForwardFailure=yes \
          -N -R "127.0.0.1:${proxy_port}:127.0.0.1:${proxy_port}" "lima-${vm_name}" >/dev/null 2>&1 &
        tunnel_pid=$!
        sleep 0.25
        if kill -0 "$tunnel_pid" 2>/dev/null; then
          local line
          while IFS= read -r line; do
            [[ -n "$line" ]] && guest_env_args+=("$line")
          done < <(_ai_proxy_build_env_pairs "127.0.0.1" "$proxy_port" "$cap_token" "$providers_csv")
        else
          tunnel_pid=""
        fi
      else
        kill "$proxy_pid" 2>/dev/null || true
        proxy_pid=""
      fi
    else
      kill "$proxy_pid" 2>/dev/null || true
      proxy_pid=""
    fi
  fi

  # Enter the VM with guaranteed cleanup of proxy, tunnel, iTerm2 profile, and git-hook check
  local prev_profile="${ITERM_PROFILE:-Default}"
  {
    _iterm_set_profile "AI Vault"
    if (( ${#guest_env_args[@]} > 0 )); then
      if (( $# == 0 )); then
        LIMA_HOME="$AI_VAULT_LIMA" limactl shell --workdir "$workdir" "$vm_name" \
          env "${guest_env_args[@]}" bash -l
      else
        LIMA_HOME="$AI_VAULT_LIMA" limactl shell --workdir "$workdir" "$vm_name" \
          env "${guest_env_args[@]}" "$@"
      fi
    else
      LIMA_HOME="$AI_VAULT_LIMA" limactl shell --workdir "$workdir" "$vm_name" "$@"
    fi
  } always {
    _iterm_set_profile "$prev_profile"
    [[ -n "$tunnel_pid" ]] && kill "$tunnel_pid" 2>/dev/null || true
    [[ -n "$proxy_pid" ]]  && kill "$proxy_pid" 2>/dev/null || true
    [[ -n "$ready_file" ]] && rm -f "$ready_file" 2>/dev/null || true

    if (( copy_mode )); then
      echo ""
      echo "Copy-mode session ended ($vm_name:/workspace). Run 'vault-pull' to inspect & pull changes (excluding .git/)."
    elif [[ -n "$git_fp_before" ]]; then
      local git_fp_after
      git_fp_after="$("$AI_VAULT_HOME/bin/ai-sandbox" git-fingerprint "$target_dir")"
      if [[ "$git_fp_before" != "$git_fp_after" ]]; then
        echo "" >&2
        echo "WARNING: .git/config or .git/hooks changed inside $target_dir during this live-mount session!" >&2
        echo "Inspect .git/config and .git/hooks before running git commands on your Mac host." >&2
      fi
    fi
  }
}

# Launch OpenCode v2 inside the project Vault VM (supports vault flags like --copy, --name, --shared)
oc() {
  local -a vflags=()
  while (( $# > 0 )); do
    case "$1" in
      --copy|--shared|--project|--rebind|--no-proxy)
        vflags+=("$1"); shift ;;
      --name)
        vflags+=("$1" "${2:-}"); shift 2 ;;
      *) break ;;
    esac
  done
  vault "${vflags[@]}" opencode "$@"
}

# Pull changes safely from copy-mode /workspace (excludes .git/ and rejects escaping symlinks)
vault-pull() {
  local apply=0 mode="$AI_VAULT_MODE" custom_name="" dest_dir=""
  while (( $# > 0 )); do
    case "$1" in
      --apply)  apply=1; shift ;;
      --shared) mode="shared"; shift ;;
      --name)   custom_name="${2:-}"; shift 2 ;;
      -h|--help)
        echo "Usage: vault-pull [--apply] [--name <vm>] [--shared] [dest-dir]"
        echo "  Default: pulls /workspace into ./.vault-pull-<timestamp> (excluding .git/) and shows diff."
        echo "  --apply: syncs non-.git changes directly into \$PWD (with --safe-links)."
        return 0
        ;;
      *) dest_dir="$1"; shift ;;
    esac
  done

  local target_dir="${PWD:A}"
  _ai_vault_ensure_unlocked || return 1

  local vm_name
  if [[ -n "$custom_name" ]]; then
    vm_name="$custom_name"
  elif [[ "$mode" == "shared" ]]; then
    vm_name="vault"
  else
    vm_name="$("$AI_VAULT_HOME/bin/ai-sandbox" vm-name "$target_dir")"
  fi

  local ssh_cfg="$AI_VAULT_LIMA/$vm_name/ssh.config"
  if [[ ! -f "$ssh_cfg" ]]; then
    echo "VM '$vm_name' is not running or has no ssh.config." >&2
    return 1
  fi

  if (( apply )); then
    echo "Applying changes from $vm_name:/workspace -> $target_dir (excluding .git/, safe links only)..."
    rsync -az --safe-links --exclude='.git/' \
      -e "ssh -F \"$ssh_cfg\"" \
      "lima-${vm_name}:/workspace/" "$target_dir/" || return 1
    echo "Done. Review with 'git status' and 'git diff'."
  else
    local pull_dir="${dest_dir:-$target_dir/.vault-pull-$(date +%Y%m%d-%H%M%S)}"
    mkdir -p "$pull_dir"
    echo "Pulling $vm_name:/workspace -> $pull_dir (excluding .git/, safe links only)..."
    rsync -az --safe-links --exclude='.git/' \
      -e "ssh -F \"$ssh_cfg\"" \
      "lima-${vm_name}:/workspace/" "$pull_dir/" || return 1
    echo ""
    echo "=== Diff summary (host vs pulled) ==="
    diff -rq --exclude='.git' --exclude='.vault-pull-*' "$target_dir" "$pull_dir" || true
    echo ""
    echo "Staged at: $pull_dir"
    echo "Run 'vault-pull --apply' to sync non-.git files into $target_dir, or remove the staging dir."
  fi
}

# List all VMs inside the encrypted Vault
vault-ls() {
  "$AI_VAULT_HOME/bin/ai-sandbox" ls
}

# Stop a project VM, named VM, or --all
vault-stop() {
  if [[ ! -d "$AI_VAULT_VOL" ]]; then
    echo "AI Vault is locked."
    return 0
  fi
  if [[ "${1:-}" == "--all" ]]; then
    local name names st
    local failed=0
    names=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -q) || return 1
    for name in ${(f)names}; do
      if ! st=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$name"); then
        echo "Cannot determine state of $name." >&2
        failed=1
        continue
      fi
      if [[ "$st" == Running ]]; then
        echo "Stopping $name..."
        LIMA_HOME="$AI_VAULT_LIMA" limactl stop "$name" || failed=1
      fi
      if ! st=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' "$name"); then
        echo "Cannot verify final state of $name." >&2
        failed=1
      elif [[ "$st" != Stopped ]]; then
        echo "VM $name has status '$st'; expected Stopped." >&2
        failed=1
      fi
    done
    return "$failed"
  fi

  local vm_name="${1:-}"
  if [[ -z "$vm_name" ]]; then
    if [[ "$AI_VAULT_MODE" == "shared" ]]; then
      vm_name="vault"
    else
      vm_name="$("$AI_VAULT_HOME/bin/ai-sandbox" vm-name "${PWD:A}")"
    fi
  fi
  LIMA_HOME="$AI_VAULT_LIMA" limactl stop "$vm_name"
}

# Remove a project VM (protects vault-base unless --force)
vault-rm() {
  local force=0 vm_name=""
  while (( $# > 0 )); do
    case "$1" in
      --force|-f) force=1; shift ;;
      *) vm_name="$1"; shift ;;
    esac
  done
  _ai_vault_ensure_unlocked || return 1
  if [[ -z "$vm_name" ]]; then
    vm_name="$("$AI_VAULT_HOME/bin/ai-sandbox" vm-name "${PWD:A}")"
  fi
  if [[ "$vm_name" == "vault-base" && $force -eq 0 ]]; then
    echo "Refusing to delete golden template 'vault-base' without --force." >&2
    return 1
  fi
  LIMA_HOME="$AI_VAULT_LIMA" limactl stop "$vm_name" 2>/dev/null || true
  LIMA_HOME="$AI_VAULT_LIMA" limactl delete "$vm_name"
}

# Stop ALL running Vault VMs and immediately re-lock/encrypt the volume
vault-lock() {
  if [[ -d "$AI_VAULT_VOL" ]]; then
    vault-stop --all || return 1
    diskutil eject "$AI_VAULT_VOL" && echo "AI Vault locked & encrypted."
  else
    echo "AI Vault is already locked."
  fi
}

# Single-session convenience: unlock -> run -> lock when no other VMs remain
vault-once() {
  vault "$@"
  vault-lock
}

# Initialize golden vault-base VM or upgrade OpenCode v2 across base + ai-ephemeral
vault-init-base() { "$AI_VAULT_HOME/bin/ai-sandbox" init-base "$@"; }
vault-upgrade()   { "$AI_VAULT_HOME/bin/ai-sandbox" upgrade "$@"; }
ai-keys()         { "$AI_VAULT_HOME/bin/ai-sandbox" keys "$@"; }

# ============================================================
# 2. EPHEMERAL AI RESEARCH MICROVM (Apple container, auto-deleted)
# ============================================================
# Usage:
#   ai-tmp              -> pure research (ZERO Mac files), deleted on exit
#   ai-tmp .            -> live-mounts ONLY $PWD at /workspace, deleted on exit
#   ai-tmp --copy       -> copies $PWD into isolated staging dir (no .git/hooks), diff on exit
#   ai-tmp shell        -> drops into bash instead of opencode
#   ai-tmp . shell      -> live-mounts $PWD and drops into bash
#   ai-tmp --no-proxy   -> skip host-side credential proxy
ai-tmp() {
  local live_mount=0 copy_mode=0 apply_copy=0 use_proxy=1
  local -a mount_args=()
  local -a cmd=("opencode")

  while (( $# > 0 )); do
    case "$1" in
      .)          live_mount=1; shift ;;
      --copy)     copy_mode=1; shift ;;
      --apply)    apply_copy=1; shift ;;
      --no-proxy) use_proxy=0; shift ;;
      shell)      cmd=("bash"); shift; break ;;
      -h|--help)
        cat <<'EOF'
Usage: ai-tmp [.|--copy] [--apply] [--no-proxy] [shell] [args...]

  ai-tmp              Pure research microVM (zero host files, OpenCode v2)
  ai-tmp .            Live-mount ONLY $PWD at /workspace
  ai-tmp --copy       Copy $PWD to an isolated temp dir (strips .git/hooks), diff on exit
  ai-tmp shell        Drop into bash instead of OpenCode
EOF
        return 0
        ;;
      *) break ;;
    esac
  done

  local target_dir="${PWD:A}"
  local stage_dir="" git_fp_before=""

  if (( live_mount && copy_mode )); then
    echo "Choose either '.' (live mount) or '--copy' (isolated copy), not both." >&2
    return 1
  fi

  if (( live_mount )); then
    _ai_vault_check_safe_dir "$target_dir" "ai-tmp" || return 1
    mount_args=(-v "$target_dir:/workspace" -w /workspace)
    if [[ -d "$target_dir/.git" ]]; then
      git_fp_before="$("$AI_VAULT_HOME/bin/ai-sandbox" git-fingerprint "$target_dir")"
    fi
  elif (( copy_mode )); then
    _ai_vault_check_safe_dir "$target_dir" "ai-tmp" || return 1
    stage_dir="$(mktemp -d "${TMPDIR:-/tmp}/ai-tmp-copy.XXXXXX")"
    rsync -a --exclude='.git/hooks/' "$target_dir/" "$stage_dir/" || { rm -rf "$stage_dir"; return 1; }
    mount_args=(-v "$stage_dir:/workspace" -w /workspace)
  fi

  # Start host-side credential-injecting reverse proxy (CIDR-restricted to container vmnet subnet)
  local proxy_pid="" ready_file=""
  local -a env_args=()
  if (( use_proxy )); then
    local bridge_ip bridge_subnet cap_token
    read -r bridge_ip bridge_subnet < <("$AI_VAULT_HOME/bin/ai-sandbox" container-net)
    cap_token="ai_cap_$(openssl rand -hex 24)"
    ready_file="$(mktemp "${TMPDIR:-/tmp}/ai-proxy-tmp.XXXXXX")"
    rm -f "$ready_file"

    AI_PROXY_CAP_TOKEN="$cap_token" "$AI_VAULT_HOME/bin/ai-proxy" \
      --bind "$bridge_ip" --port 0 \
      --allow-cidr "$bridge_subnet" --fallback-bind-any \
      --ready-file "$ready_file" >/dev/null 2>&1 &
    proxy_pid=$!

    if _ai_proxy_wait_ready "$ready_file"; then
      local proxy_port providers_csv line
      proxy_port="$(jq -r '.port' "$ready_file")"
      providers_csv="$(jq -r '.providers | join(",")' "$ready_file")"
      if [[ -n "$providers_csv" ]]; then
        while IFS= read -r line; do
          [[ -n "$line" ]] && env_args+=(-e "$line")
        done < <(_ai_proxy_build_env_pairs "$bridge_ip" "$proxy_port" "$cap_token" "$providers_csv")
      else
        kill "$proxy_pid" 2>/dev/null || true
        proxy_pid=""
      fi
    else
      kill "$proxy_pid" 2>/dev/null || true
      proxy_pid=""
    fi
  fi

  local -a tty_args=(-i)
  [[ -t 0 && -t 1 ]] && tty_args=(-it)

  local prev_profile="${ITERM_PROFILE:-Default}"
  {
    _iterm_set_profile "AI Ephemeral"
    container run --rm "${tty_args[@]}" --cpus "$AI_TMP_CPUS" --memory "$AI_TMP_MEMORY" \
      "${mount_args[@]}" "${env_args[@]}" \
      ai-ephemeral "${cmd[@]}" "$@"
  } always {
    _iterm_set_profile "$prev_profile"
    [[ -n "$proxy_pid" ]]  && kill "$proxy_pid" 2>/dev/null || true
    [[ -n "$ready_file" ]] && rm -f "$ready_file" 2>/dev/null || true

    if [[ -n "$git_fp_before" ]]; then
      local git_fp_after
      git_fp_after="$("$AI_VAULT_HOME/bin/ai-sandbox" git-fingerprint "$target_dir")"
      if [[ "$git_fp_before" != "$git_fp_after" ]]; then
        echo "" >&2
        echo "WARNING: .git/config or .git/hooks changed inside $target_dir during this live-mount session!" >&2
        echo "Inspect .git/config and .git/hooks before running git commands on your Mac host." >&2
      fi
    fi

    if [[ -n "$stage_dir" && -d "$stage_dir" ]]; then
      local diff_out
      diff_out="$(diff -rq --exclude='.git' "$target_dir" "$stage_dir" 2>/dev/null || true)"
      if [[ -z "$diff_out" ]]; then
        rm -rf "$stage_dir"
      elif (( apply_copy )); then
        rsync -a --safe-links --exclude='.git/' "$stage_dir/" "$target_dir/"
        rm -rf "$stage_dir"
        echo "Applied non-.git changes from ephemeral copy into $target_dir."
      else
        echo ""
        echo "=== Ephemeral copy diff (host vs isolated copy) ==="
        printf '%s\n' "$diff_out"
        echo ""
        echo "Staged copy kept at: $stage_dir"
        echo "To apply non-.git changes: rsync -a --safe-links --exclude='.git/' \"$stage_dir/\" \"$target_dir/\""
      fi
    fi
  }
}
