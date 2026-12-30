# Security audits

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

- A guest can reach services on the Mac through the Mac's own network address. SSH answered, also with the sealed network.
- While network isolation is off, a guest can send data to any public address.
- The app is not signed or notarized.
- A hard link that somebody creates inside the project exposes the linked file.
- The Git check misses a change of the same size after the first 16 MiB of a file.

**Redacted before publication:** public and local IP addresses, computer and user name, shortened key hashes, and one sentence about a credential that is not related to ai-vault. No result was changed. SHA-256 of the original: `69a21fdcedaf5981c681836009690ecb11ad6d4cbc256e75e8d2e44f7be87422`.
