# NIKKE Google Login Patch - Technical Notes

This document preserves the investigation history, verified behavior, failed
experiments, and the proposed boundary for future credential research.

## Scope

The target is the Google Play Games PC distribution of NIKKE. This build exposes
only the Google login path and normally requires the user to click the Google
button before the system browser opens.

The project is split into two isolated modes:

| Mode | Status | Purpose |
| --- | --- | --- |
| `BrowserAssist` | Implemented | Automatically invoke the official Google browser flow when the launcher opens. |
| `CredentialResearch` | Security-gated, not implemented | Investigate whether a narrowly scoped NIKKE/INTL credential can be securely cached and replayed. |

Neither mode bypasses server-side authentication.

## Mode A: BrowserAssist

BrowserAssist performs one small UI-flow change:

```text
Official: launcher opens -> Google page -> user clicks Google -> browser opens
Patched:  launcher opens -> official Google action runs -> browser opens
```

The user must still complete Google verification in the official browser page.
The patch does not read passwords, OAuth tokens, or browser cookies.

The official login component routes the Google source to `GooglePCQuery`. The
Google button then invokes the component's `H()` handler, which calls the native
Google query and opens the browser. BrowserAssist changes the initial Google
branch from rendering the intermediate button to calling that same handler.

For the launcher build examined during this research:

- VFS archive: `data/client_ui.vfs`
- Login module record offset: `0x650600`
- Uncompressed module length: `80,248` bytes
- Official module SHA-256:
  `d3d631ce0443e4e47f3ed58f4455bdbb6764c360c4dd5abbccc4bdc9c38cb598`
- Official VFS SHA-256:
  `ab7c5543793d6bd4a22ab33da5cb6c87c5e92b6ee47102ce52997b1d3f40ed69`

The installer:

1. Validates the VFS header and locates a supported login module.
2. Checks semantic markers and the exact source fragment.
3. Creates a timestamped backup of the official VFS.
4. Applies the BrowserAssist fragment.
5. Pads the uncompressed JavaScript to the exact official byte length.
6. Recompresses the record and verifies the patched module hash.
7. Stores an uninstall state file locally.

The exact-length rule is important. An earlier experiment increased the module
length and the VFS index truncated it, producing a blank launcher page.

## Mode B: CredentialResearch

### Original proposal

The original proposal was to capture Google browser cookies and reuse them on a
later launch.

This project does not implement that approach. Google browser cookies are
high-value account credentials with a scope far beyond NIKKE. Exporting them
could expose the entire Google account, even if a confirmation prompt is shown.

### Acceptable research boundary

Future work may investigate only a game-scoped NIKKE/INTL credential, subject to
all of these requirements:

1. Never read Chrome, Edge, or another browser's cookie database.
2. Never store Google cookies, passwords, or OAuth refresh tokens.
3. Prove that the result is scoped only to NIKKE/INTL and has a defined expiry.
4. Require a separate, explicit confirmation for every capture and replay.
5. Encrypt saved material with Windows DPAPI for the current Windows user.
6. Log only timestamps, credential type, expiry, and result codes; never secrets.
7. Identify a legitimate, verified SDK replay entry point before capturing data.
8. Delete experimental credentials and fall back to the official flow on error.

The native binaries contain strings such as `GetAuthTicket`,
`LoginUsePluginCache`, `token_expire_time`, and `refresh_token`. However, the
observed service log exposed only `GetAuthTicket` activity and did not expose a
verifiable `AuthResult`, token lifetime, or supported replay contract.

That evidence is insufficient to capture or store anything safely.
`CredentialResearch` therefore stops at a hard security gate and makes no file
or VFS changes.

### Questions for future researchers

- What is the exact SDK contract of `LoginUsePluginCache` for the Google plugin?
- Does `INTLGoogle.dll` persist any game-scoped state after a successful login?
- Is the `AuthResult` returned to the launcher reusable, or is it session-bound?
- Which token fields are NIKKE-specific, and what are their expiry semantics?
- Does a supported service route expose mapped-channel or cached-plugin login?
- Can replay be tested without handling Google browser credentials?

Any answer should be demonstrated using field names, result codes, lifetimes,
and controlled tests, not by publishing real tokens or cookies.

## Failed experiments

### Loose-file UI override

Writing `data/client_ui/web/assets/login--index.js` did not affect the launcher.
The production launcher loaded the module from `client_ui.vfs`.

### Oversized VFS module

A patched JavaScript module that exceeded the indexed uncompressed length was
truncated and caused a blank launcher screen. The installer now enforces exact
byte-length equality and performs a post-write extraction check.

### Silent Google SDK call

Calling the official Google flow automatically did not reuse a prior login. It
only opened the browser. The last-account query reported the Google channel but
no reusable account, password, or auto-login state.

### Level Infinite / CustomAccount

The launcher UI can be changed to display the real Level Infinite email/password
form, and the Level Infinite login itself succeeds. The Google game build then
rejects the result with:

```text
Please use a Google account to log in (1400014)
```

This demonstrates that a valid `CustomAccount` result is not a Google-channel
game ticket.

### `login_with_third_channel`

Adding `login_with_third_channel` to the CustomAccount request does not convert
the result into a mapped Google ticket. The login service rejects the request:

```text
Server exception ID: 5/1104
```

The protobuf data contains mapped-channel-related fields, but the launcher
service adapter examined here does not expose a verified mapped-channel login
route to the UI.

## Installation

Place the repository folder directly inside the launcher directory, or copy its
files into the directory containing `nikke_launcher_google.exe`. The script
detects the launcher in its own directory or its parent. Exit the launcher
completely, including its system-tray process, then run:

```text
Install-Browser-Assist-Patch.cmd
```

The project does not provide unattended Google login.

For a repository stored elsewhere, pass the launcher path explicitly:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\NikkeGoogleLoginPatch.ps1 -Action Install `
  -Mode BrowserAssist -LauncherRoot "X:\Path\To\NIKKE\launcher"
```

## Status

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\NikkeGoogleLoginPatch.ps1 -Action Status
```

## Uninstallation

Run:

```text
Uninstall-Browser-Assist-Patch.cmd
```

Uninstallation restores the VFS backup recorded at installation time. It does
not delete launcher account data, game files, or caches. If the VFS changed
after installation, the script refuses to overwrite it unless the user
explicitly requests a forced restore.

## Launcher update handling

The Google launcher can require an update before it permits login. Rejecting a
mandatory update closes the launcher, so BrowserAssist must coexist with the
official updater rather than trying to bypass it.

After accepting an update:

1. Let the official updater finish.
2. Exit the launcher and its system-tray process, then wait for
   `VersionService` and `startup_runner` to exit.
3. Run `Repair-Browser-Assist-Patch.cmd`.
4. Restart NIKKE.

The `Repair` action has three cases:

| Current VFS state | Repair behavior |
| --- | --- |
| Hash matches the recorded patched VFS | Report healthy and make no changes. |
| Hash matches the recorded official VFS | Reapply BrowserAssist after validation. |
| Hash differs from both recorded hashes | Treat it as a possible launcher update, validate the new module, back up the new VFS, then patch it. |

An old backup is never restored over an unrecognized new VFS during repair. If
semantic markers, the source fragment, the exact module-length constraint, or
record capacity checks fail, Repair exits before writing. This deliberately
requires a researcher to review substantial launcher changes.

## Privacy and publication

This repository is licensed under `CC-BY-NC-4.0`. The canonical legal code is
linked from `LICENSE`.

Do not publish:

- `client_ui.vfs` or its backups
- NIKKE launcher executables or DLLs
- launcher logs, caches, or account data
- OAuth tokens, game tickets, cookies, or captured network sessions

Only the original patch scripts and documentation should be committed.
