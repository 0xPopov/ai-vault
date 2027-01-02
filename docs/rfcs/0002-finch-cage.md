# RFC: Finch Cage, a macOS VM for Claude Desktop and ChatGPT

| | |
|---|---|
| Author | @0xPopov |
| Status | Proposal, concept only |
| Depends on | #15 and the Rules tab RFC (#24) |

![Finch Cage concept: the idea, the desktop and its page](assets/finch-cage-proposal.png)

## Why ai-vault needs the Finch Cage feature

ai-vault isolates agents that run in a terminal.

But agents have desktop apps too: the Claude Desktop App and the ChatGPT Desktop App can now edit files, run code and control other apps.

Following recent developments in the news, I believe that Finch Cage has the potential to go viral and reach millions of Mac installations across the globe.

These apps run directly on the Mac, next to your documents, browser logins and local network. ai-vault does not cover them today.

The more useful these apps become, the more access they need. Today the choice is to grant that access on your real Mac, or to miss the best features.

Finch Cage offers a third way: give the agent its own whole Mac VM, but not yours.

- A full macOS desktop in a VM, with Claude Desktop, ChatGPT and its own Chrome
- Computer use sees and controls only the VM's screen, so you can keep working as before
- Only the folders you share are visible, and changes come back after your review
- The seal from #15 closes the network, and your rules are the only way out
- If something goes wrong, you reset the VM, not all your Mac

It fits ai-vault because much of the base exists: the encrypted vault, experimental macOS VMs, the dashboard, the review of changes and the seal. New are the app VM, checked installs, the desktop window, folders and clipboard.

**Status:** a concept. I would start with a small test and almost no code: one sealed VM with 8 GB RAM and both apps. If sign-in, coding and computer use do not work through the proxy, we stop there.

**Limits:** two macOS VMs at once, no App Store sign-in, and Claude's local Cowork tasks probably do not run in a VM. Online accounts that you sign in to inside the cage are not protected.

ai-vault started by keeping agents away from your files. Finch Cage extends the same promise to the agents that most people actually use.

## Cost

Nothing for people who do not create a cage. Estimates for one cage: 8 GB of RAM while it runs, 40 to 60 GB of disk, and a macOS download for the first setup. A 16 GB Mac can run one at a time.

## Plan

1. Test by hand: both apps and Chrome in one sealed VM, results in this thread
2. Decide together whether to go on
3. Network for app VMs: always sealed, one exit, no start without the seal
4. App VM: a base without Xcode, and installs with signature checks
5. Window, shared folders and clipboard buttons
6. The Finch Cage page

## Not part of it

Touch ID, AirDrop, camera, USB devices, Docker Desktop, and more than two macOS VMs.

## Alternatives

- **`vault-ssh` (#27):** the lighter option for coding only. The app stays on the Mac and works in a VM over SSH. The app itself is not isolated, and computer use is not covered. Both can exist side by side.
- **Run the apps in a separate macOS user account:** lighter, but it shares the system, the network and installed apps.
- **Other VM apps:** they give you a Mac VM, but not the rules, the review of changes or the activity log of ai-vault.
- **Only command-line agents:** the current state; it leaves the desktop apps uncovered.

## Questions

1. Does this fit where you want ai-vault to go?
2. One cage for both apps, or one each?
3. Apple's license allows macOS VMs for development, testing, macOS Server and personal non-commercial use. Is that enough for the users you have in mind?
4. Can anybody help to test on different Macs?

Trademarks belong to their owners. This project is not affiliated with Anthropic, OpenAI, Google or Apple.
