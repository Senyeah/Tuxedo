# The vault

The vault is one list of credentials that belongs to the app. The key button on the home screen opens it after Face ID or the passcode. Each Linux machine shows the entries in its KDE wallet and in the Secret Service, beside its own items, with no step in Linux.

`tools/linux/README.md` ("Wallet") describes the wallet of one machine: the protocol, `tux-secrets` and the firewall. This file describes what the vault adds.

## Where it is

- Each entry is one Keychain item in the service `nz.jackgreenhill.tuxedo.vault.v1`. The account is the entry's id. `kSecAttrGeneric` has the title, the user name, the website, "Use in Linux" and the dates. `kSecValueData` has the password and the notes (`VaultStore.swift`).
- The items are for this device only, while it is unlocked. iCloud Keychain does not get them, and a backup restores them only to the same device. So a lost phone loses the vault.
- iOS keeps the Keychain items of an app that is deleted. If you install Tuxedo again, the entries are there. To remove them, delete them in the vault first.
- "Reset Settings" does not touch the vault. Deleting a machine deletes that machine's own items and no entry. An export or a duplicate carries no password.

## When it is open

- In the app: each opening asks for Face ID or the passcode (`VaultLock`). The vault locks when it closes, when the app goes to the background and when the device locks. A cover hides it from the app switcher.
- For Linux (`VaultExposure`): the machine's session must be open after a real check, the device must have Face ID or a passcode, and the machine's "Share the Vault" must be on. A test that skips Face ID (`TUX_AUTOPILOT`) opens the machine's own wallet at most, never the vault.
- "Share the Vault" is on the Protection page and is on at first. A machine that you add from a folder starts with it off, because its disk can come from another person. Turning it on asks for Face ID when the session would.
- "Use in Linux" keeps one entry in the app. Notes never go to Linux.

While the session is locked, the host lists no entry, not even a name. A guest that has listed the entries before keeps the names in memory and shows them as locked.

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

## Who can do what

| Who | What they can do |
|---|---|
| A program as the guest user | Read each shared entry while the session is open. This is the cost of a wallet with no prompt. It cannot change one. |
| Guest root | The same. It can also stop the firewall rule. |
| Another user of the guest | Nothing: `tux-secrets-firewall` refuses the port. |
| Another machine | It reads the shared entries. It never sees what this machine saved. |
| Another app on the phone | It can read the clipboard for up to a minute after a copy. The copy does not go to your other devices. |
| Someone with the unlocked phone | They see the vault only after Face ID or the passcode. |
| A debugger attached to the app | It can read the memory of the app, as before. |

If you paste a password into Linux, the clipboard history of the desktop can keep it. The app logs status codes and counts, never a name or a password.

## Tests

- `make test-vault`: the entries, the items Linux gets, conflicts, the lock, the exposure rule, the generator.
- `build/test_secrets` (in `make test`): the merge, the copy on write, the refused delete and the lock at the host.
- `make test-tux-secrets`: the guest's side with a host in memory.
- `make test-linux-vault`: a real guest, first with its older additions and then with this tree's package and kwallet6. `VAULT_ARGS=--clients` adds git's own helper.
- Not tested: the Keychain and Face ID on a device, KWalletManager and Dolphin themselves (their folders, keys and maps were read through the KWallet API), and a full Plasma session.
