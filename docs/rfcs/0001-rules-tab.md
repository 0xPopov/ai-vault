# RFC: Rules tab, per-destination network rules for agents

| | |
|---|---|
| Author | @0xPopov |
| Status | Proposal, comments welcome |
| Depends on | #15 |

## Summary

A **Rules** tab that decides where agents may go: allow, ask or block per destination. It also filters what goes to the model, adds limits, and has one button that stops all agents. It is off by default.

![Design of the Rules tab with sample data](assets/rules-tab.png)

## Motivation

ai-vault already protects files and API keys. The network is the gap that is left. `SECURITY.md` lists it as a known limit: VMs can reach the internet and the local network.

#15 closes that gap with a switch, but the switch has only two positions. With isolation on, `npm install`, `pip` and `git clone` stop working. With it off, an agent can send code to any public address. Many people will turn it off to get work done, and then the protection is gone.

Rules add the missing middle. A sandbox that people switch off protects nobody.

## Proposal

- **Allow, ask or block** for the internet, the local network, other VMs and connected services. The most exact rule wins; if two are equal, the stricter one wins.
- **Ask me** waits 60 seconds. No answer means no.
- **Watch mode** shows what the rules would do before anything is blocked.
- **Hidden instructions** in tool results, such as web pages, are marked before the AI reads them.
- **Limits** for tokens, dollars and uploads.
- **Stop all agents now** ends the access of every running session.
- **A filter for what goes to the model**, see below.

## Filter for what goes to the model

Network rules decide *where* data may go. They do not see *what* an agent sends to the AI provider that you allow. Agents that use the key proxy send every request through it in readable form, so the text can be checked before it leaves the Mac.

Patterns and a small local model work together:

| | Patterns and your own list | Small local model |
|---|---|---|
| Finds | API keys, card numbers, IBANs, emails, client and project names | Meaning, such as customer data, contracts, medical or HR text |
| Does | Hides the exact words | Judges a whole piece of text and gives a probability |
| Misses | Anything that is not a pattern or on the list | Exact keys and numbers, and some clever wording |

1. Patterns run first.
2. The model checks the remaining text, piece by piece. A low score is sent, a medium score asks you, a high score is blocked or that piece is removed.
3. Only new text is checked, because agents send the whole conversation again with each request.
4. The model can only make a decision **stricter**. It never releases what a pattern or a rule has stopped.

The model must run on the Mac. Otherwise private text would go to another company, only to ask whether it is private. A candidate is [Jev-Style](https://github.com/lawrence3699/jev-style), open decision models with 0.8B or 2B parameters. The filter also works with patterns alone.

Names could be replaced by placeholders: `PERSON_1` goes to the model, and the proxy puts the real name back into the answer.

It starts as **flag only**, so that you can see its mistakes before it hides or blocks anything. Delay, memory and wrong decisions have to be measured on real Macs first.

**Limits:** it reduces accidents, but reworded, encoded or split data can get through. It does not see agents that use a subscription login (`--no-proxy`), because their traffic is encrypted.

## Security

- Decisions are made on the Mac, never in the guest. A damaged rules file blocks everything.
- Names are checked before the DNS lookup, and the connection uses the address that was checked.
- Services on the Mac itself are always blocked.
- **Known limits:** an allowed site can still be misused, encrypted connections cannot be read, and the filter for outgoing text finds typical cases, not all of them.

## Cost and compatibility

Off by default, no new Python dependencies, and only a few megabytes of memory. The small model is optional and needs its own disk space and memory. Existing commands keep working as before.

## Plan

The seal of #15 closes the network from outside the VM, which is the right place. Rules would sit on top of it. If you agree with the direction, I would start after #15 is merged and send small pull requests, each tested on a real Mac:

1. Rules engine and tests
2. Rules in the web gate of #15
3. Rules tab, joined with the Protection page
4. Limits and the stop button
5. Filter for what goes to the model: patterns and the small model together, flag only at first

## Alternatives

- **Only the on/off switch of #15:** simpler, but development work needs it off.
- **A fixed allowlist in a file:** no questions, but hard to use and easy to make too wide.
- **A firewall app on the Mac:** probably sees one program for all VMs, not each agent.

## Questions

1. Do you want this in ai-vault, and is the scope right?
2. One page for Protection and Rules, or two?
3. Should **Ask** or **Block** be the default for unknown internet addresses?
4. Should the filter for what goes to the model be part of this, or a separate proposal?
