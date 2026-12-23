# The vault

The vault is one list of credentials that belongs to the app. The key button on the home screen opens it after Face ID or the passcode. Each Linux machine shows the entries in its KDE wallet and in the Secret Service, beside its own items, with no step in Linux.

`tools/linux/README.md` ("Wallet") describes the wallet of one machine: the protocol, `tux-secrets` and the firewall. This file describes what the vault adds.

## Where it is

- Each entry is one Keychain item in the service `nz.jackgreenhill.tuxedo.vault.v1`. The account is the entry's id. `kSecAttrGeneric` has the title, the user name, the website, "Use in Linux" and the dates. `kSecValueData` has the password and the notes (`VaultStore.swift`).
- The items are for this device only, while it is unlocked. iCloud Keychain does not get them, and a backup restores them only to the same device. So a lost phone loses the vault.
- iOS keeps the Keychain items of an app that is deleted. If you install Tuxedo again, the entries are there. To remove them, delete them in the vault first.
- "Reset Settings" does not touch the vault. Deleting a machine deletes that machine's own items and no entry. An export or a duplicate carries no password.

## When it is open

- In the app: with the app's approval (below). The vault screen and the sessions share that one approval, so after a machine's Face ID the vault opens with no new request. A stricter vault screen, which asks at each opening, is one line: give `lock.ask` in `VaultSession.ask` no approval.
- The vault's screens drop the entries from memory when the vault closes, when the app goes to the background and when the device locks. A cover hides them from the app switcher.
- For Linux (`VaultExposure`): the machine's session must be open after a real check, the device must have Face ID or a passcode, and the machine's "Share the Vault" must be on. A test that skips Face ID (`TUX_AUTOPILOT`) opens the machine's own wallet at most, never the vault.
- "Share the Vault" is on the Protection page and is on at first. A machine that you add from a folder starts with it off, because its disk can come from another person. Turning it on asks for Face ID when the session would.
- "Use in Linux" keeps one entry in the app. Notes never go to Linux.

While the session is locked, the host lists no entry, not even a name. A guest that has listed the entries before keeps the names in memory and shows them as locked.

## The Face ID approval

`AppApproval` has the rule and `AppLock` applies it. The first machine or vault that opens after a cold start asks for Face ID or the passcode. While Tuxedo stays on the screen, nothing asks again.

When Tuxedo leaves the screen, a time starts. "Ask for Face ID" in Settings sets it: Immediately, or after 1, 5 (the default), 15 or 60 minutes. A return in that time needs no check. After a later return, the cover stays over the session and the vault, and the list shows no saved picture, until a check passes.

The end of the time counts for Linux too. The host store (`hv_secrets_set_deadline`) keeps it and compares it at each request, so a guest that still runs gets `423` from that moment, also when iOS had stopped the app and its timer. The clock is `CLOCK_MONOTONIC_RAW`, which goes on while the device sleeps and does not follow the date setting.

| Case | What happens |
|---|---|
| The device locks | The time starts, if it did not start before. The wallet and the vault shut for Linux at once. If the device is unlocked in time, the session opens again with no check. |
| Face ID fails or is cancelled | The cover stays with its button. It does not ask again by itself. No approval comes, and one that holds elsewhere is not lost. |
| Tuxedo leaves during the check | The answer does not count. |
| Two screens ask at once | They share one check. |
| Face ID is off in iOS, or locked | iOS asks for the passcode. |
| The device has no passcode | No check can pass, so machines and the vault stay shut. If the passcode is removed while Tuxedo is away, the approval ends at the return. |
| The app switcher, Control Center | The cover hides the session and the vault. This starts no time. In the background the list hides its saved pictures too. |
| An external display, the iPad link | They are black while Tuxedo is not on the phone's screen, as before. The time also starts when only the phone's part of Tuxedo leaves the screen. |
| A machine with "Every Return" (Protection) | It needs a check after each return, with any setting. A check for the vault or another machine since the return counts. |
| Tuxedo is closed or iOS ends it | The approval is only in memory, so the next start asks. |
| "Reset Settings" | It keeps the setting: a reset must not make Tuxedo ask less often. |
| A longer time in Settings | It needs the approval, as "Share the Vault" does. |
| `TUX_AUTOPILOT` in the launch environment | The session opens with no check and gives no approval. It never opens the vault, also when the vault screen passed a real check. |
| The simulator | It skips the check. With `TUX_SIM_FACE_ID` in the launch environment it asks the simulator's own Face ID. |

A new machine whose saved password is behind Face ID can ask one more time at its first start, if Tuxedo left the screen since the approval: iOS then needs its own check for that item.

## What Linux sees

The entries are ordinary items of the `login` collection, which KWallet calls `kdewallet` (`VaultItems.swift`). Older Tuxedo Additions show them too.

| Entry | KWallet folder and key | Attributes | Found by |
|---|---|---|---|
| Each one | `Passwords`, the title | `server`, `user`, `type=plaintext` | KWalletManager, `kwallet-query -f Passwords -r TITLE kdewallet`, `secret-tool lookup server Passwords user TITLE` |
| With an http or https site and a user name | the host, the user name | `server`, `user`, `protocol`, `port` if typed, `xdg:schema=org.git.Password` | `git-credential-libsecret`, `secret-tool lookup server HOST user USER` |
| With an sftp, smb or ftp address | `Passwords`, `SCHEME-HOST:PORT` and `SCHEME-USER@HOST:PORT` | the same, `type=map` (`login`, `password`) | KIO's `kpasswdserver` (Dolphin) |

- If two entries have one title, the older one keeps the plain key. The newer one gets the user name or a number after it.
- KIO writes `-1` for a missing port. The form is from `KPasswdServer::createCacheKey` in KIO 6.13.
- KIO's key for http also has the realm that the server names. A person does not know it, so Dolphin and Konqueror still ask for an http password.
- If the machine has an item of its own under the same folder and key, that item stays and hides the entry in that machine.

## What Linux can change

Any program that runs as the guest user can call the wallet, so Linux cannot change or delete an entry.

- A write over an entry makes the machine's own copy. That machine then reads the copy. The vault and the other machines keep the vault's value. A refusal was the first idea, but KWallet's `writeMap` and libsecret's store then fail, and git, KIO and KWalletManager cannot save a new password.
- With `tux-guest` 1.13.0 a write of the value that the vault has makes no copy. git saves its password after each use, so without this rule a later change in the vault would not reach git.
- A delete of the copy brings the vault's value back. A delete of an entry gets `403` from the host, and the program gets an error with the reason.
- If you delete an entry in the app, a copy that a machine made stays in that machine.
- In the app, Protection, "Saved by Linux" lists the machine's own items. It marks the ones that hide an entry. You can go back to the vault's password, put the machine's password in the vault, or copy any other item to the vault.

An edit in the app reaches a running guest with `tux-guest` 1.13.0 at once: it raises the number that the guest's long poll waits for, and the guest reads the list again. Older additions get a changed password at once too, and a new or renamed entry at the next unlock.

## 1Password in Linux

1Password for Linux has "Unlock using system authentication". It asks polkit for the action `com.1password.1Password.unlock`, whose policy is `auth_self`: the user must type the Linux password. While the vault is open to this machine, `tux-guest` 1.14.0 answers yes in place of that prompt. Tuxedo never gets, types or stores the 1Password password or the Secret Key.

1. polkitd runs the rule `/usr/share/polkit-1/rules.d/50-tux-1password.rules`. It looks only at this one action, and only at a program of an active local session.
2. The rule starts `tux-vault-ask`, which asks over `/run/tux-vault-ask.sock`. Only `polkitd` can open that socket. polkitd itself has no network.
3. systemd starts `tux-vault-answer` for the one question. It runs as root for the wallet's port, with no capabilities. It says yes only for the machine's account (the one that the firewall lets in), and only when the host answers `yes` to `GET /.tux/secrets/approve/1password`.
4. The host says yes when the session is unlocked, the vault is shown to this machine, and "Unlock 1Password" is on. Else it says `403`. An older app says `404`.

Nothing is cached. With any other answer, an error, or 3 s of silence, the rule does not decide and the normal prompt comes. A yes takes about 0.2 s on a Mac.

"Unlock 1Password" is on the Protection page and is on at first, because it does nothing until the person turns on 1Password's own setting, which is off at first and needs the account password. If "Share the Vault" is off, it has no effect. Both start off for a machine that is added from a folder.

What 1Password decides itself (8.12.50 for arm64, and its support pages, read on 24/12/2026):

- It keeps its unlock secret in memory only. After 1Password or Linux restarts, it asks for the account password one time. It also asks after the time in its "Confirm my account password" setting.
- For arm64, 1Password has a tarball and a Flatpak. Its apt repository has only the command line tool. The tarball's `after-install.sh` installs the policy file. The Flatpak and Snap versions have no system authentication.
- The tarball and the Flatpak use the same name for the desktop file, `com.onepassword.OnePassword.desktop`. So an autostart file with that name does not say which one is installed. The report of `tux-guest` looks for the policy file and the Flatpak folder, and the Protection page says when 1Password cannot do this.
- The command line tool and the SSH agent have actions of their own (`authorizeCLI`, `authorizeSshAgent`). They keep their prompts.

## Who can do what

| Who | What they can do |
|---|---|
| A program as the guest user | Read each shared entry while the session is open. This is the cost of a wallet with no prompt. It cannot change one. |
| The same program, and 1Password | If 1Password's system unlock is on, it can bring 1Password to the front and make it unlock with no prompt while the vault is open. Before, that needed the Linux password. It gets no key from the yes: polkit tells only the program that asks. After the unlock it has what it has beside any unlocked 1Password. "Unlock 1Password" turns this off. |
| Guest root | The same. It can also stop the firewall rule. It could add a polkit rule of its own before. |
| Another user of the guest | Nothing: `tux-secrets-firewall` refuses the port, the socket refuses the user, and the 1Password rule says yes only for the machine's account. |
| Someone over ssh in the guest | A program that they start gets 1Password's normal prompt: its session is not local. |
| Another machine | It reads the shared entries. It never sees what this machine saved. |
| Another app on the phone | It can read the clipboard for up to a minute after a copy. The copy does not go to your other devices. |
| Someone with the unlocked phone | They see the vault and the machines only after Face ID or the passcode, or in the time that Settings gives after the owner left Tuxedo. |
| A debugger attached to the app | It can read the memory of the app, as before. |

If you paste a password into Linux, the clipboard history of the desktop can keep it. The app logs status codes and counts, never a name or a password.

## Tests

- `make test-app-approval` and `make test-session-gate`: the approval's time, its edges and the session.
- `make test-vault`: the entries, the items Linux gets, conflicts, the lock, the exposure rule, the generator.
- `build/test_secrets` (in `make test`): the merge, the copy on write, the refused delete, the lock, the end of the time and the 1Password answer at the host.
- `make test-tux-secrets`: the guest's side with a host in memory, and the decision table of the 1Password rule.
- `make test-linux-onepassword`: a real guest with Debian's polkitd. `pkcheck` gets a yes with the vault open, and the prompt when it is locked, not shared, switched off, out of time or out of reach, in a session that is not active, and for another user.
- `make test-linux-vault`: a real guest, first with its older additions and then with this tree's package and kwallet6. `VAULT_ARGS=--clients` adds git's own helper.
- Not tested: 1Password itself with an account (the check asks polkit in its place, with 1Password's own policy file or a stand-in), the Keychain and Face ID on a device, KWalletManager and Dolphin themselves (their folders, keys and maps were read through the KWallet API), and a full Plasma session.
