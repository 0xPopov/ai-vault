# Handoff: Isolated Local AI Environment Setup on macOS (OpenCode)

This handoff captures all requirements, architecture decisions, and step-by-step execution instructions to set up a native, isolated AI coding environment on macOS. It is written so a local **Antigravity (`agy` / Antigravity App)** session—or the user manually—can inspect the Mac's hardware and execute the setup end-to-end.

---

## 1. Requirements & Architecture Summary

### User Goals
1. **Persistent, Locked-Up, Encrypted VM ("Vault")**
   - Persistent Linux OS, installed tools, OpenCode configuration, and storage.
   - Encrypted at rest with AES-256: user unlocks it with a passphrase to use it, and on lock/logout it stays unmounted and encrypted (passphrase is **not** saved to macOS Keychain).
   - **Live two-way folder sharing** exposing **only** the current working directory (`$PWD`) so edits appear immediately in the user's Mac IDE/editor, while the rest of macOS (`~`, `~/.ssh`, other projects) remains completely invisible.
2. **Ephemeral Throwaway AI Research Sandbox**
   - Fast (~1s) isolated microVM for ad-hoc AI research/tasks.
   - Automatically destroyed (`--rm`) on exit with zero leftover state.
   - Zero host file access by default, with an option to live-mount only `$PWD`.
3. **Model Provider**
   - Cloud APIs (OpenAI, Anthropic, Gemini, OpenRouter, etc.) via **OpenCode** (`opencode-ai`).
4. **Native Mac Shell Experience**
   - Ergonomic shell commands (`vault`, `oc`, `vault-lock`, `vault-once`, `ai-tmp`) and optional auto-connect terminal profiles (**iTerm2** or **Ghostty**).

### Chosen Stack
| Use Case | Backend | Isolation & Persistence Model |
| :--- | :--- | :--- |
| **Encrypted Persistent Vault** | **Lima** (`Virtualization.framework` / `vz`) stored inside an **AES-256 APFS Sparse Bundle** (`~/.ai-vault.sparsebundle`) | Full Linux VM; entire `LIMA_HOME` (disk, configs, SSH keys) lives on the encrypted volume. Only `$PWD` is live-mounted (`--mount-only "$PWD:w"`). |
| **Ephemeral Research Sandbox** | **Apple `container` CLI** (Apple Silicon, macOS 26+) | 1 container = 1 lightweight hardware microVM (`--rm` destroys VM on exit). Zero host mounts by default, or `-v "$PWD:/workspace"` on demand. |

---

## 2. Pre-Flight: Inspect Mac Hardware & Prerequisites

Run these checks first on the Mac to verify compatibility and size the VMs appropriately:

```bash
sw_vers
sysctl -n machdep.cpu.brand_string
sysctl -n hw.ncpu
sysctl -n hw.memsize | awk '{printf "RAM: %.0f GB\n", $1/1024/1024/1024}'
df -h /
which brew limactl container
ls -d /Applications/iTerm.app /Applications/Ghostty.app 2>/dev/null || true
```

### Recommended VM Resource Sizing
Adjust `--cpus` and `--memory` in Part 3 & Part 5 based on host hardware:

| Mac RAM | Vault VM (`lima`) | Ephemeral MicroVM (`container`) |
| :--- | :--- | :--- |
| **16–24 GB** | `--cpus=4 --memory=6 --disk=60` | `--cpus 4 --memory 4g` |
| **32–48 GB** | `--cpus=6 --memory=8 --disk=80` | `--cpus 4 --memory 4g` |
| **64+ GB** | `--cpus=8 --memory=16 --disk=100` | `--cpus 6 --memory 8g` |

> [!IMPORTANT]
> **Interactive steps requiring user input:**
> 1. Setting and entering the AES-256 passphrase when creating/attaching `~/.ai-vault.sparsebundle`.
> 2. Installing the Apple `container` `.pkg` installer (requires macOS admin password) if not already installed.
> 3. Entering cloud API keys (via `opencode` `/connect` inside the Vault VM and/or macOS Keychain for `ai-tmp`).

---

## 3. Part 1 — Encrypted Persistent Vault VM (Lima + AES-256 Sparse Bundle)

### Step 1.1: Install Lima
```bash
brew install lima
limactl --version
```
*(Verify Lima v2.0+ so `--mount-only` is supported.)*

### Step 1.2: Create the Encrypted APFS Sparse Bundle
Creates a dynamically growing encrypted disk image (uses only actual stored bytes up to 100 GB):

```bash
hdiutil create -type SPARSEBUNDLE -encryption AES-256 -fs APFS \
  -size 100g -volname AIVault ~/.ai-vault.sparsebundle
```
- Enter a strong passphrase when prompted.
- **Do not** save the passphrase in Keychain if you want manual passphrase unlock every session.

### Step 1.3: Unlock Volume & Create the Lima VM Inside It
```bash
# 1. Unlock & mount /Volumes/AIVault
hdiutil attach ~/.ai-vault.sparsebundle

# 2. Point Lima's entire state inside the encrypted volume
export LIMA_HOME="/Volumes/AIVault/lima"

# 3. Create & boot the Ubuntu VM with NO host mounts by default
#    (Adjust --cpus, --memory, --disk per Section 2)
limactl start --yes --name=vault --cpus=6 --memory=8 --disk=80 --mount-none template:default
```

> [!NOTE]
> Keeping the volume name (`AIVault`) and instance name (`vault`) short ensures Unix domain socket paths (`/Volumes/AIVault/lima/vault/sock/ssh.sock`, 41 chars) stay well under macOS's 104-byte socket path limit.

### Step 1.4: Provision Dev Tools & OpenCode Inside the Vault VM
```bash
LIMA_HOME="/Volumes/AIVault/lima" limactl shell vault bash -lc '
  sudo apt-get update && sudo apt-get install -y \
    git curl jq ripgrep python3-venv build-essential ca-certificates
  sudo snap install node --classic
  sudo npm install -g opencode-ai
  opencode --version
'
```

### Step 1.5: Configure Cloud API Credentials Inside the Vault VM
```bash
LIMA_HOME="/Volumes/AIVault/lima" limactl shell vault opencode
```
- Inside OpenCode, run `/connect` to configure your preferred cloud provider(s) (Anthropic, OpenAI, Gemini, OpenRouter, etc.). Credentials are stored inside the encrypted VM disk.
- Exit OpenCode when done.

### Step 1.6: Stop VM & Lock/Re-Encrypt the Vault
```bash
LIMA_HOME="/Volumes/AIVault/lima" limactl stop vault
hdiutil detach /Volumes/AIVault
```

---

## 4. Part 2 — Ephemeral Research MicroVM (Apple `container` CLI)

> [!CAUTION]
> Always use `container run --rm` for sandboxing—**do not** use `container machine`, which automatically mounts your entire `$HOME` read-write and forwards your host SSH agent.

### Step 2.1: Install & Start Apple `container`
1. Download the latest signed `.pkg` installer from https://github.com/apple/container/releases and install it (requires macOS 26+ on Apple Silicon and administrator password).
2. Verify and start the system service:
   ```bash
   container --version
   container system start
   ```

### Step 2.2: Build the `ai-ephemeral` Image
```bash
mkdir -p ~/.config/ai-ephemeral

cat <<'EOF' > ~/.config/ai-ephemeral/Dockerfile
FROM node:22-bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
    git curl jq ripgrep ca-certificates python3 \
    && rm -rf /var/lib/apt/lists/* \
    && npm install -g opencode-ai
WORKDIR /workspace
CMD ["opencode"]
EOF

container build -t ai-ephemeral ~/.config/ai-ephemeral
```

### Step 2.3: Store Cloud API Keys Safely in macOS Keychain (Optional, Recommended)
To avoid storing plaintext API keys in `~/.zshrc` for `ai-tmp`, save only the keys you use in macOS Keychain:

```bash
# Run for whichever provider(s) you use (prompts securely for the secret):
security add-generic-password -U -a "$USER" -s "ai-sandbox:OPENAI_API_KEY" -w
security add-generic-password -U -a "$USER" -s "ai-sandbox:ANTHROPIC_API_KEY" -w
security add-generic-password -U -a "$USER" -s "ai-sandbox:GEMINI_API_KEY" -w
security add-generic-password -U -a "$USER" -s "ai-sandbox:OPENROUTER_API_KEY" -w
```

---

## 5. Part 3 — Native Shell Integration (`~/.zshrc`)

Append the following block to `~/.zshrc` (then run `source ~/.zshrc`):

```zsh
# ============================================================
# 1. ENCRYPTED PERSISTENT VAULT VM (Lima + AES-256 SparseBundle)
# ============================================================
export AI_VAULT_BUNDLE="$HOME/.ai-vault.sparsebundle"
export AI_VAULT_VOL="/Volumes/AIVault"
export AI_VAULT_LIMA="$AI_VAULT_VOL/lima"

# Unlock vault, expose ONLY $PWD live (read-write), and enter the VM.
# Usage:
#   vault              -> interactive Linux shell in $PWD
#   vault opencode     -> launch OpenCode directly in $PWD
#   vault --rebind ... -> if VM is running on another folder, restart it bound to $PWD
vault() {
  local rebind=0
  if [[ "$1" == "--rebind" ]]; then
    rebind=1
    shift
  fi

  local target_dir="$PWD"

  # 1. Decrypt & attach encrypted vault if currently locked
  if [[ ! -d "$AI_VAULT_VOL" ]]; then
    echo "Unlocking encrypted AI Vault..."
    hdiutil attach "$AI_VAULT_BUNDLE" >/dev/null || return 1
  fi

  # 2. Check VM status & ensure ONLY $PWD is mounted
  local status current_mount
  status=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list -f '{{.Status}}' vault 2>/dev/null)
  current_mount=$(LIMA_HOME="$AI_VAULT_LIMA" limactl list --json vault 2>/dev/null \
    | jq -r '.config.mounts[0].location // empty' 2>/dev/null)

  if [[ "$status" == "Running" && -n "$current_mount" && "$current_mount" != "$target_dir" ]]; then
    if (( rebind )); then
      echo "Rebinding vault VM from $current_mount -> $target_dir..."
      LIMA_HOME="$AI_VAULT_LIMA" limactl stop vault >/dev/null || return 1
      status="Stopped"
    else
      echo "AI Vault VM is currently mounted to: $current_mount"
      echo "Run 'vault --rebind' to switch it to $target_dir, or 'vault-lock' first."
      return 1
    fi
  fi

  if [[ "$status" != "Running" ]]; then
    LIMA_HOME="$AI_VAULT_LIMA" limactl edit vault --mount-only "${target_dir}:w" --start=false >/dev/null || return 1
    LIMA_HOME="$AI_VAULT_LIMA" limactl start vault >/dev/null || return 1
  fi

  # 3. Enter the VM in $PWD (runs OpenCode, custom command, or interactive shell)
  LIMA_HOME="$AI_VAULT_LIMA" limactl shell --workdir "$target_dir" vault "$@"
}

# Stop VM and immediately re-lock/encrypt the vault
vault-lock() {
  if [[ -d "$AI_VAULT_VOL" ]]; then
    LIMA_HOME="$AI_VAULT_LIMA" limactl stop vault 2>/dev/null
    hdiutil detach "$AI_VAULT_VOL" && echo "AI Vault locked & encrypted."
  else
    echo "AI Vault is already locked."
  fi
}

# Single-session convenience: unlock -> run -> auto-lock on exit
vault-once() {
  vault "$@"
  vault-lock
}

alias oc='vault opencode'

# ============================================================
# 2. EPHEMERAL AI RESEARCH MICROVM (Apple container, auto-deleted)
# ============================================================
# Usage:
#   ai-tmp          -> pure research (ZERO access to Mac files), deleted on exit
#   ai-tmp .        -> mounts ONLY current folder live at /workspace, deleted on exit
#   ai-tmp shell    -> drops into bash instead of opencode
#   ai-tmp . shell  -> mounts ONLY $PWD and drops into bash
ai-tmp() {
  local mount_args=()
  local cmd=("opencode")

  if [[ "$1" == "." ]]; then
    mount_args=(-v "$PWD:/workspace" -w /workspace)
    shift
  fi
  if [[ "$1" == "shell" ]]; then
    cmd=("bash")
    shift
  fi

  # Collect API keys from current env or macOS Keychain ("ai-sandbox:<VAR>")
  local env_args=() val
  for k in ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY OPENROUTER_API_KEY; do
    val="${(P)k}"
    if [[ -z "$val" ]]; then
      val=$(security find-generic-password -a "$USER" -s "ai-sandbox:$k" -w 2>/dev/null)
    fi
    [[ -n "$val" ]] && env_args+=(-e "$k=$val")
  done

  container run --rm -it --cpus 4 --memory 4g \
    "${mount_args[@]}" "${env_args[@]}" \
    ai-ephemeral "${cmd[@]}" "$@"
}
```

---

## 6. Part 4 — Terminal Auto-Connect Setup (iTerm2 vs Ghostty)

### Comparison
- **iTerm2** *(best for GUI profiles & safety cues)*: Supports dedicated Profiles, hotkey windows, directory inheritance ("Reuse previous session's directory"), background color tinting, and a large **Badge** (`VAULT VM`) so you never confuse host vs sandbox terminals.
- **Ghostty** *(best for raw speed & minimalism)*: Native Swift/Metal rendering with minimal config (`~/.config/ghostty/config`); ideal if you prefer launching via `vault` / `oc` / `ai-tmp`.

### iTerm2 Profile Setup
1. Open **Settings → Profiles → `+`** → Name: **AI Vault**.
2. **Colors**: Give it a subtle distinct background tint.
3. **General → Badge**: Set to `VAULT VM`.
4. **General → Working Directory**: Select **Reuse previous session's directory**.
5. **General → Command**: Choose **Command** and set:
   ```bash
   /bin/zsh -ic 'vault'
   ```
   *(Use `/bin/zsh -ic 'vault-once'` if you want closing the tab to automatically stop and re-encrypt the vault.)*
6. Optionally create a second profile named **AI Ephemeral** with badge `EPHEMERAL` and command:
   ```bash
   /bin/zsh -ic 'ai-tmp'
   ```

### Ghostty Shortcut Setup
Launch a dedicated sandboxed Ghostty window from shell, Raycast, or Spotlight:
```bash
ghostty -e zsh -ic 'vault'
ghostty -e zsh -ic 'ai-tmp'
```

### Optional: Connect Antigravity Desktop App to the Running Vault VM
When the vault is unlocked and running, Lima generates `/Volumes/AIVault/lima/vault/ssh.config`. You can connect the Antigravity Desktop App directly to the VM via `Cmd+Shift+P` → **Connect to SSH Host…** → **Choose File…** → select `/Volumes/AIVault/lima/vault/ssh.config`.

---

## 7. Part 5 — Verification & Security Checklist

Run these checks after setup completes to verify isolation and encryption:

1. **Vault live mount & host isolation:**
   ```bash
   mkdir -p ~/tmp-ai-test && cd ~/tmp-ai-test
   vault bash -lc 'pwd && touch from-vm.txt && ls -la "$HOME" && ls -la /Users/'"$USER"' 2>&1 || true'
   ls -la ~/tmp-ai-test/from-vm.txt
   ```
   - **Expected:** `from-vm.txt` appears immediately on your Mac inside `~/tmp-ai-test`, while other folders in `/Users/$USER` (like `~/.ssh`, `~/Documents`, other repos) are **not** accessible from inside the VM.
2. **Vault encryption at rest:**
   ```bash
   vault-lock
   ls /Volumes/AIVault 2>&1 || true
   ```
   - **Expected:** `/Volumes/AIVault` does not exist; `~/.ai-vault.sparsebundle` cannot be opened without your passphrase.
3. **Ephemeral microVM isolation & auto-cleanup:**
   ```bash
   ai-tmp shell -c 'ls -la /workspace && touch /tmp/ephemeral-check && ls /tmp/ephemeral-check'
   ai-tmp shell -c 'ls /tmp/ephemeral-check 2>&1 || echo "CLEAN: previous VM destroyed"'
   ```
   - **Expected:** `/workspace` is empty (no host files mounted) and `/tmp/ephemeral-check` no longer exists on the second run.
4. **Ephemeral microVM with `$PWD` live mount:**
   ```bash
   cd ~/tmp-ai-test
   ai-tmp . shell -c 'touch /workspace/from-container.txt'
   ls -la ~/tmp-ai-test/from-container.txt
   rm -rf ~/tmp-ai-test
   ```
   - **Expected:** `from-container.txt` appears live on your Mac, and `container ls -a` shows no lingering stopped containers.

### Operational Security Guardrails
- **Never mount `~` or `~/.ssh`** and do not forward `SSH_AUTH_SOCK` into the VM.
- **Git push hygiene:** Prefer running `git push` from your Mac host, or use a fine-grained, single-repo `GH_TOKEN` inside the VM.
- **Live-mount blast radius:** Isolation protects the rest of your Mac, *not* uncommitted files inside the mounted `$PWD`—commit before running unattended agent tasks.
