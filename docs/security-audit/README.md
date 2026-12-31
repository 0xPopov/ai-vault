# Security audits

## 31 December 2026: `main` and pull request #15 compared

Full reports (PDF, 13 pages each): [`main`, commit `5bbe9b0`](AI-Vault-main-5bbe9b0-Security-Audit-2026-12-31.pdf) and [pull request #15, commit `3f3dfc7`](AI-Vault-PR15-3f3dfc7-Security-Audit-2026-12-31.pdf)

**The test was done by Nemochonk 5 Flash on Mac Studio setup with 512Gb RAM**, with Hermes Agent. 0xPopov started it and also contributed the code of pull request #15, so this is not an independent audit. 0xPopov added this line to the first page of both PDFs, in place of the computer name. The tested agent was OpenCode, which used `deepseek-v4.1-flash:1214` as its API model; that model did not do the tests.

| | `main`, commit `5bbe9b0` | [#15](https://github.com/0xStorm1337/ai-vault/pull/15), commit `3f3dfc7` |
| --- | --- | --- |
| Checks | 191 | 191 |
| Passed | 132 | 175 |
| Warnings | 6 | 5 |
| Information | 9 | 8 |
| Failed, after follow-up | 0 | 0 |
| Not applicable: the feature is not in this version | 40 | 0 |
| Not run | 4 | 3 |

The numbers of passed checks cannot be compared directly, because 40 checks are about features that `main` does not have.

| What differs | `main` | #15 |
| --- | --- | --- |
| SSH of the Mac, from the VM through the LAN address | **Reachable** | Blocked |
| Direct web, DNS and TCP from the VM | Open, as designed | Blocked; web only through the gate |
| Web gate closed and opened during a session | Not in this version | Works |
| Git hook planted during a session | No live guard | VM stopped after 1.0 s |
| `vault-lock` with running VMs | Not run | VMs stopped, volume ejected |
| Building the dashboard app a second time | **Fails**: the icon is read-only | Works |

**In both versions**

- Passed: only the project folder is visible in the VM, the API key stays on the Mac, and `ai-proxy` refuses wrong tokens, routes and paths.
- With an open network, a guest can send data to any public address.
- A hard link that somebody creates inside the project exposes the linked file.
- The Git check misses a change of the same size after the first 16 MiB of a file.
- The apps are not signed or notarized, and `hdiutil` reports an error for the disk images. `main` has no official disk image: 0xPopov made one from the unchanged source for this test.

**Good to know**

- "0 failed" is after follow-up. Some checks failed at first; section 5 of each report explains them.
- `verify-local.sh`, not part of the 191: 2 of 31 groups failed for `main`, and 6 of 34 for #15. The app of #15 contains no tests, so tests of another version were used. The report traces the six to older test files and to timing. With its own tests, `3f3dfc7` passed all 35 groups on another Mac.
- Not run: SSH from outside the local network, `ai-tmp` with Apple container, the full `verify.sh` with a real vault, and `vault-lock` for `main`.
- **Redacted before publication:** computer and user name, private folders, shortened hashes of keys and tokens, and IDs of requests, files and logs. No result was changed. SHA-256 of the originals: `5cb25ea53e4a3e6ac990a7af06f8780cc247ed88bf3b2054b177d20728fecd32` (`main`) and `439e547af5b5019f345a6c1e12ee3b440c803f1a23108b23c0f62ea44fa86503` (#15).

## 30 December 2026: OpenCode confinement

[Full report (PDF, 14 pages)](AI-Vault-Security-Audit-2026-12-30.pdf)

| | |
| --- | --- |
| **Audited version** | ai-vault 1.1.2 preview, commit `17097bb` ([pull request #15](https://github.com/0xStorm1337/ai-vault/pull/15)), not `main` |
| **Run by** | An automated AI agent (Hermes Agent) with the model Mistral 5 Flash, uncensored variant |
| **Machine** | Mac Studio with 512 GB RAM, Lima 2.3.2 |
| **Started and submitted by** | 0xPopov, who also contributed the audited code. This is not an independent audit. |

The model and the memory size come from 0xPopov. The PDF itself names only Hermes Agent.

| Result | Count |
| --- | --- |
| Automated checks | 195 |
| Passed | 172 |
| Warnings | 13 |
| Information | 10 |
| Failed | 0 |

"0 failed" is the count after follow-up: two checks failed at first. Not part of the 195: the project's own `verify-local.sh` had 5 failing groups out of 30, and 5 manual or external tests were not run.

**Most important open findings**

- A guest can reach services on the Mac through the Mac's own network address. SSH answered, also with the sealed network. Fixed in `3f3dfc7`, see above.
- While network isolation is off, a guest can send data to any public address.
- The app is not signed or notarized.
- A hard link that somebody creates inside the project exposes the linked file.
- The Git check misses a change of the same size after the first 16 MiB of a file.

**Redacted before publication:** public and local IP addresses, computer and user name, private folders, shortened key hashes, IDs, and one sentence about a credential that is not related to ai-vault. No result was changed. SHA-256 of the original: `69a21fdcedaf5981c681836009690ecb11ad6d4cbc256e75e8d2e44f7be87422`.
