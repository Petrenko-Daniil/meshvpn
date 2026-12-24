# ADR-0044: Full-Traffic Mode of the Field-Test Agent

**Status:** accepted (Option C only) · 2026-12-23, owner decision 2026-12-24 · Refs: #29

**Owner decision (2026-12-24):** build no privileged full-traffic mode now; ship unprivileged
checks only (Option C, §7/§8), which already arrive by signed automatic update without tester
action. Question 1 of §9 is answered (C, not B). Questions 2-6 are moot until a privileged mode
is actually undertaken, and are not decided by this entry.

## 1. Context

The field-test agent (`lab/fieldagent`, issue #29) is for consenting testers, Windows first. New tests must arrive by signed automatic update without tester action.

The project lead wants that, by default, only the traffic a check needs goes into a tunnel and the computer's other traffic is untouched. One future scenario may redirect **all** of the computer's traffic, and that possibility must be kept. A separately consented elevated install mode is being added.

## 2. Default (all options)

A check opens its tunnel inside the agent process and dials only its own destination. No virtual adapter, route, DNS, proxy or firewall change is made. The elevated install alone changes none of this and grants no consent to redirect traffic.

The rest of this ADR applies only to a future full-traffic test.

## 3. Privileges and consent

On Windows, capturing all traffic needs a virtual adapter and routes, hence administrator rights. An unelevated install never obtains them through an update: elevation needs the tester's own action.

The current consent text promises that the program changes no network setting and does not look at traffic. A full-traffic test breaks the first and qualifies the second, so it needs its **own** consent, asked separately from installation and from elevation. It must say, in the tester's language:

* all traffic of the computer, including other programs and users, goes through a team server for the stated maximum time;
* the server operator can see destinations, timing, volume and any unencrypted content, and sites see the server's address;
* connections may drop or fail, so do not agree on a computer used for calls, work access or anything that must not be interrupted;
* what is reported and what is never collected (§5);
* the program runs with administrator rights and updates itself, so the tester is trusting the team's release key with the whole computer;
* how to stop a running test and how to withdraw consent or uninstall.

Consent is off by default, recorded with the version of the text, and revocable without uninstalling. An update that widens what the text covers must not run the new behaviour until the tester agrees again. This is a promise kept by honest builds, not a protection against a malicious one.

## 4. Bounds of a test

* **Duration.** A compiled-in ceiling that no manifest can raise (proposed: 5 minutes, one test per day). The attempt is recorded before any change, so a crashing test is not repeated in a loop. It does not run in a build that is not yet confirmed.
* **No persistent changes.** Physical adapters, their DNS and proxy settings are never edited. Everything is tied to the temporary adapter or the test process: routes in the non-persistent store, filters in a dynamic session. No kill switch: on failure traffic goes direct.
* **Restore.** On normal end, error or timeout the test removes its changes. A separate watchdog process with its own deadline kills a hung test and removes leftovers. A reboot drops non-persistent state, and a cleanup step at the next start removes anything left. These Windows behaviours must be demonstrated on a real machine (kill, hang, sleep, reboot, power cut) before any tester gets the mode.
* **Control channel.** Every collector address (configured, fallback and manifest-supplied) and the tunnel node bypass the tunnel. Addresses are resolved and excluded before redirection. If the collector stops answering during the test, the test ends. A failed or broken test must never cut off updates; if the exclusion cannot be set up, the test does not start.
* **Scope.** Loopback, private and link-local destinations stay direct. The test is skipped if another VPN or tunnel adapter is active. The tester can stop it at once.

## 5. Never collected from the tester's traffic

Packet contents or captures; destination addresses, domains, SNI or URLs; DNS queries; process or application names; per-connection records of any kind; local addresses, adapter or Wi-Fi names.

Reports may contain only fixed fields: start, duration, how it ended, total bytes and error counts per typed class, and the results of the agent's own probes. Engine logging stays off. Test nodes used for this mode keep no access or destination logs.

## 6. Release-key compromise

Manifests and binaries are trusted through a release key pinned into the build. Someone who holds that key **and** can answer as a collector can already run code on testers' machines as the tester. With an elevated install this becomes full control of every such machine, including the ability to replace the pinned keys and keep control. Rotation does not help against a build that still trusts the leaked key, and there is no revocation.

Mitigations: keep the key offline, encrypted or on a hardware token; require a **second, separately stored signature** for any binary installed by an elevated agent; never put the signing key on a collector; keep manifest lifetimes short; keep the protected install directory writable by administrators only; keep the number of elevated testers small and on machines they can afford to reinstall; after a suspected leak, ask testers to uninstall rather than relying on an update.

## 7. Options

| Option | Full-traffic test | Privileged code updates without the tester | Exposure if the key leaks |
|---|---|---|---|
| A. No full-traffic mode | no | none | user account |
| B. Whole agent elevated and self-updating | yes | yes | whole computer |
| C. Small elevated helper, never auto-updated; unprivileged auto-updating agent asks it for a typed operation | yes, within what the helper supports | no | user account, plus misuse of the helper's operation |
| D. Elevation prompt for every test | only with the tester present | no | user account between tests |

In C the helper verifies the signed request itself and enforces all of §4. A stolen key could still route a consenting tester's traffic through a hostile node unless the nodes are restricted at install time. Fixing the helper needs a reinstall.

## 8. Recommendation

Build no full-traffic test until it is actually needed; keep the default of §2. When it is needed, use **C**: most new scenarios are new parameters or unprivileged checks and still arrive automatically. If the lead requires that new privileged behaviour also arrive without tester action, take **B** only together with the second signature of §6, shipped in the first elevated build: it cannot be imposed later on a build whose key is already compromised.

## 9. Open questions for the project lead

1. Must new **privileged** behaviour arrive without tester action (B), or is it enough that unprivileged tests do (C)?
2. The elevated mode being added now runs the whole agent elevated. Ship it to testers as is, or hold it until there is a second signature or a helper?
3. Is a second signature acceptable operationally, and who holds the second key?
4. Are 5 minutes and one test per day right? Should every test also ask the tester just before it starts?
5. Which nodes may carry a tester's full traffic, and who is answerable for abuse or complaints about traffic leaving them?
6. What must the full-traffic scenario measure? If probes through an in-process tunnel answer it, the mode is unnecessary.
