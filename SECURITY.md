# Security Policy

ai-vault is meant to keep untrusted AI agents away from your Mac. If you find a way around that, please report it privately first.

## Reporting a vulnerability

Use GitHub's private form: [Report a vulnerability](https://github.com/0xStorm1337/ai-vault/security/advisories/new).

If the form is not available, open a public issue that only asks for a private contact. Do not include any details of the problem there.

Please include:

- The ai-vault commit, and your macOS, Lima and `container` versions
- The command you ran, such as `vault`, `oc --copy` or `ai-tmp .`
- The steps to reproduce the problem, and what an agent could do with it

Test only on your own Mac, with your own accounts and keys. Remove real keys and private files from your report.

## What to report

- Code from a VM or a project folder that runs on the Mac without your approval
- An agent that reads or changes files on the Mac outside the shared project folder
- An API key from the Mac's Keychain or a password manager that reaches a VM
- A request that gets past the route allowlist in `ai-proxy`
- An agent that changes the activity log, or controls the dashboard

## Known limits

These are documented, so they do not need a private report. Ideas for fixing them are welcome as normal issues:

- VMs can reach the internet and your local network
- A live-mounted folder can be changed by the agent. Git changes are reported when the session ends, not prevented
- Another user logged in to the same Mac can see the session's temporary proxy token

See [docs/architecture.md](docs/architecture.md) for the full threat model.

## Supported version

Only the latest commit on `main` is supported.
