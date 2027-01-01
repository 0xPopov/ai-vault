# RFC: Rules tab, per-destination network rules for agents

| | |
|---|---|
| Author | @0xPopov |
| Status | Proposal, comments welcome |
| Depends on | #15 |

## Summary

A **Rules** tab that decides where agents may go: allow, ask or block per destination. It also adds limits, hides typical keys in outgoing requests, and has one button that stops all agents. It is off by default.

![Design of the Rules tab with sample data](assets/rules-tab.png)

## Motivation

ai-vault already protects files and API keys. The network is the gap that is left. `SECURITY.md` lists it as a known limit: VMs can reach the internet and the local network.

#15 closes that gap with a switch, but the switch has only two positions. With isolation on, `npm install`, `pip` and `git clone` stop working. With it off, an agent can send code to any public address. Many people will turn it off to get work done, and then the protection is gone.

Rules add the missing middle. A sandbox that people switch off protects nobody.

## Proposal

- **Allow, ask or block** for the internet, the local network, other VMs and connected services. The most exact rule wins; if two are equal, the stricter one wins.
- **Ask me** waits 60 seconds. No answer means no.
- **Watch mode** shows what the rules would do before anything is blocked.
- **Typical keys are hidden** in requests that go through the proxy, and tool results that look like hidden instructions are marked.
- **Limits** for tokens, dollars and uploads.
- **Stop all agents now** ends the access of every running session.
- Optional: a small local model that can make a decision stricter, never looser.

## Security

- Decisions are made on the Mac, never in the guest. A damaged rules file blocks everything.
- Names are checked before the DNS lookup, and the connection uses the address that was checked.
- Services on the Mac itself are always blocked.
- **Known limits:** an allowed site can still be misused, encrypted connections cannot be read, and the key filter finds typical keys, not all of them.

## Cost and compatibility

Off by default, no new Python dependencies, and only a few megabytes of memory. Existing commands keep working as before.

## Plan

The seal of #15 closes the network from outside the VM, which is the right place. Rules would sit on top of it. If you agree with the direction, I would start after #15 is merged and send small pull requests, each tested on a real Mac:

1. Rules engine and tests
2. Rules in the web gate of #15
3. Rules tab, joined with the Protection page
4. Limits, hidden keys and the stop button
5. Optional small model

## Alternatives

- **Only the on/off switch of #15:** simpler, but development work needs it off.
- **A fixed allowlist in a file:** no questions, but hard to use and easy to make too wide.
- **A firewall app on the Mac:** probably sees one program for all VMs, not each agent.

## Questions

1. Do you want this in ai-vault, and is the scope right?
2. One page for Protection and Rules, or two?
3. Should **Ask** or **Block** be the default for unknown internet addresses?
4. Should limits and hidden keys be a separate proposal?
