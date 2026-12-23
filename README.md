# ai-vault

Hardened, native isolated AI coding environments on **Apple Silicon macOS (26+)** with **AES-256 encrypted per-project Linux & experimental macOS VMs**, **<1s throwaway microVMs**, **host loopback isolation (Lima 2.3+)**, **reviewed copy/pull snapshots (`rsync >= 3.5.2`)**, and a **host-side credential-injecting reverse proxy** for AI providers, GitHub, and custom HTTPS APIs.

> Stop running AI coding agents with full access to `~`, `~/.ssh`, host loopback services, and raw cloud API keys.

---

## Architecture

```mermaid
flowchart LR
  subgraph Host["macOS Host (Trusted)"]
    KC["macOS Keychain<br/>(AI & Service Keys)"]
    SV["~/.config/ai-vault/<br/>services.json"]
    PX["ai-proxy<br/>(Allowlisted Reverse Proxy)"]
    KC --> PX
    SV -. opt-in rules .-> PX
    IDE["Mac IDE / Terminal<br/>(iTerm2 Auto-Tint)"]
    SB["~/.ai-vault.sparsebundle<br/>(AES-256 APFS Volume)"]
  end

  subgraph Vault["Per-Project Lima VMs (VZ, hostLoopback: false)"]
    V1["p-repo-a (Linux + Rosetta)<br/>(Live $PWD or --copy)"]
    V2["m-repo-b (macOS Plain)<br/>(Isolated --copy only)"]
  end

  subgraph Tmp["Apple container MicroVM"]
    C1["ai-tmp<br/>(<1s, --rm on exit)"]
  end

  SB -. unlocked at /Volumes/AIVault .-> Vault
  PX <-- "ssh -R + capability token" --> V1
  PX <-- "ssh -R + capability token" --> V2
  PX <-- "vmnet CIDR + capability token" --> C1
  V1 -. "live $PWD or reviewed vault-pull" .- IDE
  V2 -. "reviewed vault-pull" .- IDE
```

### What You Get
1. **Per-Project Encrypted Persistent VMs (`vault` / `oc`)**
   - Entire `LIMA_HOME` (disks, configs, SSH keys, copy baselines) lives inside an **AES-256 encrypted APFS sparse bundle** (`~/.ai-vault.sparsebundle`). Manual passphrase unlock; `vault-lock` verifies every VM has stopped before ejecting the volume.
   - Each Linux project automatically clones a **golden `vault-base` VM** (Ubuntu + dev tools + Node + OpenCode v2 + **Rosetta `x86_64`**) so you can run **multiple project VMs simultaneously** with zero cross-project contamination. Both golden base names (`vault-base` and `vault-base-macos`) are reserved against accidental project use or deletion.
   - Enforces **Lima >= 2.3** with `networkOpts.hostLoopback: false` (VZ without `user-v2`) to block guest access to Mac `127.0.0.1` services via `host.lima.internal`.
   - Live-mounts **only `$PWD`** (with a `.git/hooks` & `.git/config` tamper detector on exit), or run `--copy` for **zero host mounts**.
2. **Host-Side Credential-Injecting Reverse Proxy (`bin/ai-proxy`)**
   - Zero-dependency Python 3 proxy that keeps raw keys strictly in **macOS Keychain** on the host (`ai-keys set` reads via `security -i` stdin so keys >128 characters are never truncated or exposed in process arguments).
   - Guests receive only an ephemeral 256-bit **capability token** (`AI_VAULT_TOKEN` / provider-specific env vars). AI provider routes are strictly allowlisted (`POST /v1/messages`, `/v1/responses`, `/v1/chat/completions`, Gemini `:generateContent`/`:streamGenerateContent`); everything else returns `403`.
   - **Opt-in GitHub & custom HTTPS services:** Pass `--github owner/repo` (read-only issues, PRs, and Actions runs for one repo) or `--service <name>` (custom rules in `~/.config/ai-vault/services.json`, including fetch-only private Git). Works alongside `--no-proxy` (`--no-ai-keys`) for subscription-signed-in agents.
   - Strips `X-HTTP-Method-Override` / `X-Method-Override` / custom auth headers, redacts upstream error details on `502`, passes redirects back unfollowed, and blocks starting `vault` or `ai-tmp` in any folder containing `services.json` (or when it has a hard link).
3. **Copy-and-Pull Mode with Frozen Reviewed Snapshots (`--copy` + `vault-pull`)**
   - `oc --copy` / `vault --copy` boots with `--mount-none` and initializes `/workspace` **once** per VM (serialized by a host lock), preserving guest edits across reconnects and second terminals.
   - Leaving a marked copy for a live mount requires an explicit `vault --rebind`; replacing `/workspace` requires an interactive `vault --refresh-copy` (which archives the old workspace first).
   - `config/copy-excludes` and optional project `.vaultignore` exclude common secrets, signing files, `.git/config`, hooks/worktrees, and build artifacts.
   - `vault-pull` requires **upstream `rsync >= 3.5.2`** (rejects macOS `openrsync`), skips devices/special files and `.git` in any ASCII case, seals a private snapshot (`files/` + `receipt.json` + checksum preview), and `vault-pull --apply [--delete] <stage>` applies offline only when both the reviewed snapshot and the host baseline still match.
4. **Experimental macOS Project VMs (`--os macos`)**
   - Uses Lima's experimental macOS VZ guests (Apple Silicon) with a separate `vault-base-macos` golden template for Xcode, iOS Simulator, and native Apple app development with Codex, Claude, or OpenCode.
   - Strictly enforces VZ plain mode, zero host mounts, isolated guest-home copy mode, and automated base cleanliness checks (no saved Codex/Claude credentials or codesigning identities).
5. **Sub-Second Throwaway MicroVMs (`ai-tmp`)**
   - Powered by **Apple `container`** (1 container = 1 hardware microVM, `--rm` destroyed on exit).
   - Zero host file access by default, live `$PWD` with `ai-tmp .`, or hardened isolated copy with `ai-tmp --copy` / `ai-tmp --copy --apply`.
6. **Subtle iTerm2 Auto-Switching**
   - Automatically shifts background tint (Light & Dark mode aware) and shows a tiny top-right corner badge (`VAULT VM` / `EPHEMERAL`) when entering, and snaps back cleanly on exit (even on Ctrl+C).

---

## Quickstart

### Prerequisites
- macOS 26+ on Apple Silicon (`arm64`)
- [Homebrew](https://brew.sh)
- **Lima >= 2.3** (installed by `./install.sh`; required for `networkOpts.hostLoopback: false` and macOS guest support)
- **Upstream `rsync >= 3.5.2`** (installed by `./install.sh`; macOS `openrsync` is rejected for copy/pull transfers)
- *(Optional)* iTerm2 for automatic profile tinting & badges

### 1. Install
```bash
git clone https://github.com/0xStorm1337/ai-vault.git
cd ai-vault
./install.sh
source ~/.zshrc
```

### 2. Create the Encrypted Vault Volume
Create the AES-256 sparse bundle (enter a strong passphrase; **do not** save it in Keychain if you want manual unlock every session; use ~300g if you also plan to use experimental macOS VMs):
```bash
diskutil image create blank --encrypt --format UDSB --size 150g \
  --volumeName AIVault --fs APFS ~/.ai-vault.sparsebundle

diskutil image attach ~/.ai-vault.sparsebundle
vault-init-base                # Linux golden base (default)
# vault-init-base --os macos   # Optional: experimental macOS golden base (see guide below)
```

### 3. Store Cloud API Keys in macOS Keychain (Recommended)
Keys stored here stay strictly on the Mac host and are injected transparently by `ai-proxy` (supports keys up to 1,000 characters via `security -i` stdin):
```bash
ai-keys set anthropic     # prompts securely for key (hidden input)
ai-keys set openai
ai-keys set gemini
ai-keys set openrouter
ai-keys list              # shows AI providers, github, and configured services
ai-keys rm <provider>     # removes a stored key
```

### 4. Optional: GitHub and Other Services
Agents can use an API without seeing its key. Access is off unless you name the service when starting a session.
The guest gets a local URL and a session token. The key stays in Keychain.

**GitHub, read-only, one repository.** Create a
[fine-grained token](https://github.com/settings/personal-access-tokens/new) for only that repository,
with read-only **Issues**, **Pull requests** and **Actions** permissions.
```bash
ai-keys set github
vault --github owner/repo
```

**Any other HTTPS API with a key in a header.** Copy the example and keep only what you need:
```bash
mkdir -p ~/.config/ai-vault
cp config/services.example.json ~/.config/ai-vault/services.json   # then edit it
ai-keys set sentry
vault --service sentry --service cloudflare-dns
```

Both flags also work with `oc`. Add `--no-proxy` to leave out AI provider keys, for
example when agents are signed in with a subscription. `ai-tmp` does not support these flags.

Inside the guest:
```bash
curl -s -H "Authorization: Bearer $AI_VAULT_TOKEN" "$AI_VAULT_GITHUB_URL/issues/12"
curl -s -H "Authorization: Bearer $AI_VAULT_TOKEN" "$AI_VAULT_CLOUDFLARE_DNS_URL/dns_records"
```
A request outside the rules returns `403` with the list of allowed ones.

Fields in `services.json`:

| Field | Meaning |
| :--- | :--- |
| `url` | HTTPS address. Put the account, project or repository here, so the guest cannot choose another |
| `allow` | Allowed requests, such as `"GET /issues/*"`. `*` is exactly one path segment. Everything else is denied |
| `header`, `prefix` | Where the key goes. Default: `Authorization` and `Bearer ` |
| `basic_user` | Use HTTP Basic authentication with this user name and the key as the password |

**Private Git repositories, fetch only.** With the `my-repo-git` example and a token that can read Contents:
```bash
git -c http.extraHeader="Authorization: Bearer $AI_VAULT_TOKEN" clone "$AI_VAULT_MY_REPO_GIT_URL" my-repo
```

Before you add a service:
- Keep `services.json` out of every folder that a VM mounts. `vault` and `ai-tmp` refuse to start in a folder
  that contains it, or while it has a hard link.
- Give the key itself the smallest possible permissions. The proxy rules are a second barrier.
- Query strings and request bodies are not checked. Allow a `POST` only if you accept any body the agent
  may send. A GraphQL endpoint takes every operation through one `POST`, so it cannot be limited here.
- The proxy protects the key, not the data. Text from an API can contain instructions aimed at the agent,
  and the agent can send what it reads to the internet.
- Do not use an API that repeats request headers in its response. It would show the key to the guest.
- Databases, AWS request signing and `gh` are not supported. Follow GitHub pages with `?page=2`.

---

## Daily Usage

### Persistent Per-Project Vault (`vault` / `oc`)
```bash
cd ~/repos/my-app
oc                                # Unlock (if locked), clone/boot project VM, launch OpenCode v2
vault                             # Same, interactive Linux shell in $PWD
vault --name worker-2             # Run a second parallel VM on the same project
oc --shared                       # Opt into a single shared 'vault' VM instead of per-project

# Opt-in proxied APIs (keeps real keys in Mac Keychain)
vault --github owner/repo         # Add read-only GitHub API access for one repo
oc --service sentry               # Add a custom service from ~/.config/ai-vault/services.json
vault --no-proxy --github o/r     # Proxy ONLY GitHub (omit AI provider keys)

# Untrusted repo mode (ZERO host mounts, one-time copy + reviewed snapshots)
vault-copy-excludes               # Preview files skipped by config/copy-excludes & .vaultignore
oc --copy                         # Initialize /workspace once; later entries preserve guest edits
vault-pull                        # Pull snapshot into .vault-pull-XXXXXXXX/ + checksum preview
vault-pull --apply <stage>        # Apply reviewed snapshot offline (keeps host-only files)
vault-pull --apply --delete <stage> # Apply reviewed snapshot including listed deletions
vault --refresh-copy              # Archive old /workspace in guest & re-copy from host (interactive)
vault --rebind                    # Explicitly switch from a marked copy to a live host mount

# Lifecycle
vault-ls                          # List all Vault VMs, status, resources, and mount paths
vault-stop                        # Stop current project's VM (or: vault-stop --all)
vault-rm                          # Delete current project's VM (or: vault-rm [--force] <name>)
vault-lock                        # Verify ALL VMs stopped & re-encrypt /Volumes/AIVault
vault-upgrade                     # Upgrade OpenCode v2 in vault-base & rebuild ai-ephemeral
```

### Experimental macOS Project VMs (`--os macos`)
```bash
vault-init-base --os macos              # Create/verify vault-base-macos (Xcode, Simulator, Codex, Claude)
vault --os macos --no-proxy             # Interactive zsh in isolated macOS project VM (copy-only)
vault --os macos --no-proxy codex       # Run Codex in the macOS project VM
vault --os macos --no-proxy claude      # Run Claude in the macOS project VM
vault-pull --os macos                   # Pull reviewed snapshot from guest ~/workspace
vault-pull --apply <stage>              # Apply reviewed snapshot offline on Mac host
vault --os macos --refresh-copy --no-proxy # Archive & refresh guest ~/workspace
vault-stop --os macos                   # Stop current project's macOS VM
vault-rm --os macos                     # Delete current project's macOS VM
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

## Deep-Dive Guides & Security Details

### Persistent Copy Workspace & Rebind Guard

Use `vault --copy` or `oc --copy` to reconnect without exposing the host folder.
Switching from a marked copy to a writable live mount requires `vault --rebind`
or `oc --rebind`, even when the VM is stopped. Stop agent work first. A running VM
will restart. Later plain entries reuse the live mount. Legacy copies without
`.copy-source` are **not protected** by this check.

`vault --copy` copies only once per VM. Later entries preserve guest edits,
new files and deletions. A different source directory is refused. Initialization
uses a per-VM host lock; concurrent entry fails safely and can be retried.
An interrupted copy or a legacy unmarked workspace is never overwritten.
Use `vault --refresh-copy` to explicitly replace it: stop all agents first,
then type `REPLACE` at the interactive prompt. The old workspace is moved to
`/workspace-backup.XXXXXX/workspace` in the guest before copying (or `<workspace>-backup.XXXXXX/workspace` on macOS guests). Archives consume
guest disk space and must be reviewed and removed manually. A stale `.copy-lock`
inside the VM's host-side Lima directory requires manual inspection before removal.
Existing pre-upgrade `/workspace` copies require this explicit archive/refresh migration.
The lock covers initialization, not agent edits or general VM lifecycle operations.

### Review and Apply a Frozen Pull

`vault-pull` creates a private staging bundle with `files/` and `receipt.json`.
Pull checks host content against the baseline before sealing. A divergent host
leaves an unsealed snapshot for manual merge; automatic apply is refused.
Review `files/` and the printed rsync change summary, then explicitly supply that
bundle to `vault-pull --apply <stage>`. Apply works offline and never fetches new
guest changes. A content/mode/link fingerprint refuses staging edits after preview
and a receipt binds the bundle to the original host directory and copy generation. Pull again for a
new snapshot. Existing staging directories are refused. Both apply modes compare
transferable host content against a host-owned baseline captured at initial copy
(or the previous successful apply). Newer host edits cause a refusal, including
edits made before pull. Keep the stage for manual merge, or stop agents and use
archive/refresh. No project Git commands or filters are executed. The baseline
is one extra filtered project copy under the VM's encrypted host Lima state;
a successful apply advances it from the reviewed stage and rotates a random
`.copy-generation` identifier. A refresh rotates that identifier even for identical
content; old stages are invalidated without hashing the whole baseline. Legacy copies without
this baseline/generation require refresh before automatic application. Apply needs this
host state mounted, but never needs a running VM. The receipt detects accidents; it is not a security boundary
against another process running as the host user. `.git` files/directories and
the root `.vaultignore` are never applied. The retained stage prints a cleanup command.

If the host write succeeded but baseline advancement failed, retry the same
reviewed stage with the same flags. If the host already contains that result,
apply repairs the baseline and rotates the generation. If host files differ from
both the baseline and stage, it refuses and lists the first 20 differing paths
plus the total count. Partial host writes that do not match either tree still
require manual recovery. Stop external writers before apply/refresh.

Empty directories are not treated as host content changes. Baseline snapshots
prune them; explicit deletion application can remove empty directories. Protected
excluded children (for example `xcuserdata`) remain protected. FIFO/device/socket
entries are not imported by pull; the validator names unsupported staged entries.

### Copy/Pull Exclusions

Persistent VM copy and pull use `config/copy-excludes`: common `.env` files,
credential locations, private key extensions, `.git/config`, hooks/worktrees,
generated directories and old `.vault-pull-*` bundles are excluded. These are
filename rules, not secret detection; inspect your project before transfer.
Secrets embedded in source or Git history can still be copied. `.git` history is
copied initially but is never pulled back. `.env.example` is also excluded.
Add exclusion patterns to `.vaultignore`. Filter-control lines (`!`, `+ ...`,
`- ...`) and a symlink `.vaultignore` are refused before transfer. This file is
host-controlled and never pulled from the guest. Initial copies report excluded
entry counts (directories count once); run `vault-copy-excludes` for details.
Generated `/build/`, `/dist/`, `/.build/`, `/DerivedData/` exclusions are root-only;
`node_modules/` is excluded at any depth. `.DS_Store` and Xcode `xcuserdata/` are ignored. `.key` and `.pem`
are intentionally not blanket-excluded: Keynote files and certificate test fixtures
may be source. Add your own patterns for private keys using these extensions.
Signing files `*.p8`, `*.p12`, `*.mobileprovision` and `.git-credentials` are excluded.
Excluding `.git/config` removes remotes/local settings; repositories requiring
`extensions.*` may not open correctly in the guest. Configure a guest repository
manually if needed; never automatically import guest Git metadata.
Excluded files are also protected during pull application. To intentionally move
an excluded file, review and copy it manually rather than disabling all defaults.
These rules currently cover persistent `vault` copy/pull, not `ai-tmp`.
Updating these exclusions can change the transferable set for existing VMs and
cause a baseline conflict. Review the named paths, manually merge any pending work,
then explicitly archive/refresh; do not silently adopt a new baseline.

### Explicit Deletion Application

Pull previews include `*deleting` lines. Plain `--apply <stage>` keeps host-only
files. Use `vault-pull --apply --delete <stage>` only after reviewing the deletion
list. This explicit flag enables rsync deletion with `.git`, defaults and project
exclusions protected. Both the deletion preview and the host content baseline must still
match; otherwise pull and review again. Stop host editors/builds
before application: these checks do not lock other host processes. Staging bundles
inside the project must be top-level `.vault-pull-*` directories, protected from
their own deletion. Custom bundles outside the project may use other names.

### Experimental macOS Guests on Apple Silicon

Linux remains the default (`vault --os linux`). For macOS, plan for a visible
VM window, a 32 GiB host and roughly 300 GiB of vault capacity. These are
planning estimates. Prefer one running macOS VM at a time, never more than two.
The candidate uses 4 CPUs, 16 GiB of memory and a 120 GiB disk. Check free space
first. Lima enforces socket path length limits, so use short vault paths.

1. Unlock the vault and run `vault-init-base --os macos`. The first call
   starts `vault-base-macos` from Lima’s template for the host major version.
2. In the guest, install Xcode, complete first launch, select Xcode as the
   developer directory, install an iOS Simulator runtime, Codex and Claude.
   Configure the CLI paths in `~/.zprofile`. Keep the base free of accounts,
   credentials, signing identities, projects and existing `~/workspace`.
   For an offline transfer, copy the complete signed app bundles over SSH.
   If Codex comes from CodexCLI.app, link its executable into your PATH and
   include `codex-code-mode-host` and `rg` from the same distribution in
   `~/.local/bin`. In our test with codex-cli 0.180.0-alpha.5, a copy of only the
   executable failed signature verification, and a project VM without the
   two helpers reported success without editing files. Other Codex
   distributions may use a different layout.
   For Xcode in `~/Applications`, run
   `sudo xcode-select --switch "$HOME/Applications/Xcode.app/Contents/Developer"`.
   Review the license with `sudo xcodebuild -license` and accept only if you
   agree. Then run `sudo xcodebuild -runFirstLaunch`.
   For a local iOS Simulator runtime image, run
   `xcrun simctl runtime add "$HOME/ios.dmg"` in the guest and confirm the
   iOS version appears in `xcrun simctl list runtimes available`.
3. Check manually for iCloud and other logins. Run `vault-init-base --os macos`
   again to check tools, known credentials and signing identities, stop the
   base and mark it ready. The Claude check looks for the Keychain service
   `Claude Code-credentials` visible to the guest SSH session. Manually check
   all accounts even when the automated checks pass. Repeat to recheck. `vault-upgrade` skips macOS.

From a project directory, macOS always uses copy mode in the guest's home directory (`~/workspace`). Shared mode and `--rebind` are rejected. Use the same `--name` for entry and pull if overriding the project VM name.

The two CLIs share one guest account and workspace. Use one writer, one
read-only reviewer, separate Xcode derived-data paths and at most two review
rounds. Subscription login belongs only in a project VM with `--no-proxy`.
In one trial, both CLIs worked in a project VM after subscription sign-in.
Claude over SSH needed the guest login Keychain unlocked. Both CLIs answered
short requests in fresh SSH sessions. If Claude reports no login after a
successful browser sign-in, open the guest desktop and unlock the login
Keychain in the guest terminal with `security unlock-keychain`, then check
`claude auth status` again. In a fresh project clone, both CLIs retained
their sign-in across a VM restart without a desktop login; Claude required
the guest login Keychain to be unlocked again.

For local execution, sign ad hoc in the project VM or use a self-signed
certificate there if necessary. Keep Apple accounts and production identities
out of the VM. Return the signed app under `release/` because root `build/` and
`dist/` are excluded. Review all changes before applying. Verify the returned
bundle with `codesign --verify --deep --strict release/MyApp.app`. A valid ad-hoc
signature does not establish trust in the program. No publishing step is needed.

When replacing an existing app, plain `--apply` keeps files missing from the
new build, even inside the bundle. These leftovers can break signature
verification. Review **every** `*deleting` line first. If all deletions are
intended, run `vault-pull --apply --delete <dir>` and then
`codesign --verify --deep --strict release/MyApp.app`.
**Deletion applies to the whole project**, including files outside the app.

### Host Loopback Restriction (Lima 2.3+)

New golden VMs set `networkOpts.hostLoopback: false`. Persistent VM entry requires
Lima >= 2.3 and VZ without the unsupported `user-v2` network. Existing stopped VMs
are updated before start. A running VM with the old default is refused: stop it
explicitly with `vault-stop`, then reconnect. No automatic forced shutdown occurs.
This blocks the default guest route to host loopback, not host LAN addresses or
other LAN devices. Loopback-based outbound HTTP proxies may stop working. The
credential proxy still uses the existing SSH reverse tunnel; real guest tunnel,
AI API reachability and LAN/loopback probes remain integration tests, not claims
established by the mocked configuration tests.

### Host rsync Prerequisite (rsync 3.5.2+)

Persistent copy/pull and `ai-tmp --copy` require upstream rsync >= 3.5.2. The helper prefers
`/opt/homebrew/bin/rsync` without changing global PATH; `AI_VAULT_RSYNC` can select
another binary subject to the same version check. Install/update using
`brew install rsync` / `brew upgrade rsync`; if a previous path was selected,
run `unset AI_VAULT_RSYNC`. Selection is lazy on the first transfer, not shell startup. The installer includes
this dependency and the transfer gate rejects openrsync and older releases before
persistent transfers or an `ai-tmp --copy` session. This floor follows the [upstream security advisories](https://rsync.samba.org/security.html)
as of 2026-12-22; keep rsync updated. No claim is made about openrsync's CVE status.

### Verified Shutdown

`vault-stop --all` attempts every shutdown and returns a nonzero status if
listing, stopping or verifying a VM fails. `vault-lock` leaves the volume
mounted on failure and reports eject errors. No forced stop is used.

---

## Verification

Run local static, proxy, and mocked-Lima regression checks without touching real VMs:
```bash
bash tests/verify-local.sh
```

Run the full automated security & isolation test suite (including live microVM / Vault VM integration checks when unlocked):
```bash
./tests/verify.sh
```

Run the interactive PTY refresh-archive verification test:
```bash
python3 tests/verify-refresh.py            # Linux workspace refresh
python3 tests/verify-refresh.py --macos    # macOS guest workspace refresh
```

See [docs/architecture.md](docs/architecture.md) for the full threat model, trust zones, and proxy route allowlist.

## License

[MIT](LICENSE)
