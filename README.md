# ai-vault

Hardened, native isolated AI coding environments on **Apple Silicon macOS (26+)** with **OpenCode v2**, **AES-256 encrypted per-project VMs**, **<1s throwaway microVMs**, and a **host-side credential-injecting reverse proxy**.

> Stop running AI coding agents with full access to `~`, `~/.ssh`, and raw cloud API keys.

---

## Architecture

```mermaid
flowchart LR
  subgraph Host["macOS Host (Trusted)"]
    KC["macOS Keychain<br/>(Raw API Keys)"]
    PX["ai-proxy<br/>(Allowlisted Reverse Proxy)"]
    KC --> PX
    IDE["Mac IDE / Terminal<br/>(iTerm2 Auto-Tint)"]
    SB["~/.ai-vault.sparsebundle<br/>(AES-256 APFS Volume)"]
  end

  subgraph Vault["Per-Project Lima VMs (vz + Rosetta)"]
    V1["p-repo-a<br/>(Live $PWD or --copy)"]
    V2["p-repo-b<br/>(Simultaneous VM)"]
  end

  subgraph Tmp["Apple container MicroVM"]
    C1["ai-tmp<br/>(<1s, --rm on exit)"]
  end

  SB -. unlocked at /Volumes/AIVault .-> Vault
  PX <-- "ssh -R + capability token" --> V1
  PX <-- "ssh -R + capability token" --> V2
  PX <-- "vmnet CIDR + capability token" --> C1
  V1 -. "live $PWD or vault-pull" .- IDE
```

### What You Get
1. **Per-Project Encrypted Persistent VMs (`vault` / `oc`)**
   - Entire `LIMA_HOME` (disks, configs, SSH keys) lives inside an **AES-256 encrypted APFS sparse bundle** (`~/.ai-vault.sparsebundle`). Manual passphrase unlock; `vault-lock` stops all VMs and ejects the volume.
   - Each project automatically clones a **golden `vault-base` VM** (Ubuntu + dev tools + Node + OpenCode v2 + **Rosetta `x86_64`**) so you can run **multiple project VMs simultaneously** with zero cross-project contamination.
   - Live-mounts **only `$PWD`** (with a `.git/hooks` & `.git/config` tamper detector on exit), or run `--copy` for **zero host mounts**.
2. **Host-Side Credential-Injecting Reverse Proxy (`bin/ai-proxy`)**
   - Zero-dependency Python 3 proxy that keeps raw API keys strictly in **macOS Keychain** on the host.
   - Guests receive only an ephemeral 256-bit **capability token** and can only call strictly allowlisted inference endpoints (`POST /v1/messages`, `/v1/responses`, `/v1/chat/completions`, Gemini `:generateContent`/`:streamGenerateContent`). Admin/billing/file/discovery routes return `403`.
3. **Copy-and-Pull Mode for Untrusted Repos (`--copy` + `vault-pull`)**
   - `oc --copy` / `vault --copy` boots with `--mount-none` and rsyncs `$PWD` into `/workspace`.
   - `vault-pull` pulls changes back via rsync with safe links, Git metadata exclusions and special-file filtering into a staging directory with a `diff -rq` summary before you merge.
4. **Sub-Second Throwaway MicroVMs (`ai-tmp`)**
   - Powered by **Apple `container`** (1 container = 1 hardware microVM, `--rm` destroyed on exit).
   - Zero host file access by default, live `$PWD` with `ai-tmp .`, or isolated copy with `ai-tmp --copy`.
5. **Subtle iTerm2 Auto-Switching**
   - Automatically shifts background tint (Light & Dark mode aware) and shows a tiny top-right corner badge (`VAULT VM` / `EPHEMERAL`) when entering, and snaps back cleanly on exit (even on Ctrl+C).

---

## Quickstart

### Prerequisites
- macOS 26+ on Apple Silicon (`arm64`)
- [Homebrew](https://brew.sh)
- *(Optional)* iTerm2 for automatic profile tinting & badges

### 1. Install
```bash
git clone https://github.com/0xStorm1337/ai-vault.git
cd ai-vault
./install.sh
source ~/.zshrc
```

### 2. Create the Encrypted Vault Volume
Create the AES-256 sparse bundle (enter a strong passphrase; **do not** save it in Keychain if you want manual unlock every session):
```bash
diskutil image create blank --encrypt --format UDSB --size 150g \
  --volumeName AIVault --fs APFS ~/.ai-vault.sparsebundle

diskutil image attach ~/.ai-vault.sparsebundle
vault-init-base
```

### 3. Store Cloud API Keys in macOS Keychain (Recommended)
Keys stored here stay strictly on the Mac host and are injected transparently by `ai-proxy`:
```bash
ai-keys set anthropic     # prompts securely for key
ai-keys set openai
ai-keys set gemini
ai-keys set openrouter
ai-keys list
```

---

## Daily Usage

### Persistent Per-Project Vault (`vault` / `oc`)
```bash
cd ~/repos/my-app
oc                        # Unlock (if locked), clone/boot project VM, launch OpenCode v2
vault                     # Same, interactive Linux shell in $PWD
vault --name worker-2     # Run a second parallel VM on the same project
oc --shared               # Opt into a single shared 'vault' VM instead of per-project

# Untrusted repo mode (ZERO host mounts)
oc --copy                 # Copies $PWD -> /workspace inside VM with --mount-none
vault-pull                # Pulls non-.git changes into ./.vault-pull-<ts> + shows diff
vault-pull --apply        # Syncs non-.git changes into $PWD (--safe-links)

# Lifecycle
vault-ls                  # List all Vault VMs, status, resources, and mount paths
vault-stop                # Stop current project's VM (or: vault-stop --all)
vault-rm                  # Delete current project's VM (or: vault-rm <name>)
vault-lock                # Stop ALL running Vault VMs & re-encrypt /Volumes/AIVault
vault-upgrade             # Upgrade OpenCode v2 in vault-base & rebuild ai-ephemeral
```

### Ephemeral Throwaway MicroVM (`ai-tmp`)
```bash
ai-tmp                    # Pure research microVM (ZERO Mac files), destroyed on exit
ai-tmp .                  # Live-mount ONLY $PWD at /workspace, destroyed on exit
ai-tmp --copy             # Copy $PWD (no .git/hooks) into temp dir, diff on exit
ai-tmp --copy --apply     # Copy eligible changes back automatically on exit
ai-tmp shell              # Drop into bash instead of OpenCode v2
```

Both automatic apply and the manual command printed by `ai-tmp --copy` skip
devices, special files (including FIFOs and sockets), and entries named `.git`
in any ASCII case. These filters apply on return only. The initial copy skips
`.git/hooks/` but can include secrets such as `.env`. Use a sanitized project.
If automatic apply fails, the command returns an error and prints the path to
the retained copy. Inspect both directories before retrying as some files may
already have been written.

---

### Verified shutdown

`vault-stop --all` attempts every shutdown and returns a nonzero status if
listing, stopping or verifying a VM fails. `vault-lock` leaves the volume
mounted on failure and reports eject errors. No forced stop is used.

## Verification

Run `bash tests/verify-local.sh` for local checks without real guests.


Run the automated security & isolation test suite:
```bash
./tests/verify.sh
```

See [docs/architecture.md](docs/architecture.md) for the full threat model, trust zones, and proxy route allowlist.

### Host rsync prerequisite

Persistent copy/pull and `ai-tmp --copy` require upstream rsync >= 3.5.2. The helper prefers
`/opt/homebrew/bin/rsync` without changing global PATH; `AI_VAULT_RSYNC` can select
another binary subject to the same version check. Install/update using
`brew install rsync` / `brew upgrade rsync`; if a previous path was selected,
run `unset AI_VAULT_RSYNC`. Selection is lazy on the first transfer, not shell startup. The installer includes
this dependency and the transfer gate rejects openrsync and older releases before
persistent transfers or an `ai-tmp --copy` session. This floor follows the [upstream security advisories](https://rsync.samba.org/security.html)
as of 2026-12-22; keep rsync updated. No claim is made about openrsync's CVE status.

## License

[MIT](LICENSE)
