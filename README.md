# NIKKE Google BrowserAssist Patch

An experimental, reversible UI patch for the Google Play Games PC build of
NIKKE.

The implemented feature automatically starts the launcher's official Google
browser authorization flow. It removes one click; it does **not** bypass Google
authentication and it does **not** provide unattended login.

## Project status

| Mode | Status | Behavior |
| --- | --- | --- |
| BrowserAssist | Available | Opens the official Google browser flow when the launcher login page loads. |
| CredentialResearch | Blocked by security gates | Reserved for research into a game-scoped, expiring SDK credential. It captures nothing today. |

## What BrowserAssist does

Without the patch:

```text
Open launcher -> click "Sign in with Google" -> browser opens -> verify
```

With BrowserAssist:

```text
Open launcher -> browser opens -> verify
```

The browser page and the resulting login are still handled by the official
Google/INTL flow.

## Installation

1. Download or clone this repository.
2. Either place the repository folder directly inside the launcher directory,
   or copy its files next to `nikke_launcher_google.exe`.
3. Exit the NIKKE launcher completely, including its system-tray process.
4. Run `Install-Browser-Assist-Patch.cmd`.
5. Start NIKKE normally.
6. Complete Google verification in the browser.

The installer backs up `data/client_ui.vfs`, patches one validated JavaScript
record, preserves the exact indexed module length, and verifies the result after
writing.

The script automatically detects the launcher when it is in the script
directory or its parent. An explicit path can also be supplied:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\NikkeGoogleLoginPatch.ps1 -Action Install `
  -Mode BrowserAssist -LauncherRoot "X:\Path\To\NIKKE\launcher"
```

## Status and removal

Check status:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\NikkeGoogleLoginPatch.ps1 -Action Status
```

Remove the patch:

```text
Uninstall-Browser-Assist-Patch.cmd
```

## CredentialResearch is not a cookie extractor

The project deliberately does not read or export Google browser cookies,
passwords, or OAuth refresh tokens. A confirmation dialog would not make broad
Google account credentials safe to collect.

Future research is limited to determining whether the native SDK exposes a
NIKKE/INTL-only credential with a documented expiry and a legitimate replay
entry point. Until that is proven, `CredentialResearch` exits without capturing
or changing anything.

See [GOOGLE_AUTO_LOGIN_PATCH.md](GOOGLE_AUTO_LOGIN_PATCH.md) for technical
findings, failed experiments, hashes, the proposed research boundary, and open
questions.

## Compatibility

This is a version-sensitive patch. The installer validates the archive,
recognizable login-module markers, the target fragment, compressed-record
capacity, and the final extracted hash. If validation fails, it stops instead
of patching an unknown launcher build.

## Launcher updates

The official launcher may require an update before it allows login. Do not try
to block that update and do not restore an old VFS backup over a newer launcher
build.

Use this sequence:

1. Accept the official launcher update and let it finish.
2. Exit the launcher completely, including its system-tray process, and wait
   for `VersionService` and `startup_runner` to finish.
3. Run `Repair-Browser-Assist-Patch.cmd`.
4. Start NIKKE again.

Repair compares the current VFS with the recorded patched and official hashes.
If the patch is still valid, it changes nothing. If the updater replaced the
VFS, Repair treats the new file as a new official source, validates its login
module, creates a new backup, applies BrowserAssist, and verifies the result.

If the updated module no longer contains the expected flow or cannot fit safely
in its VFS record, Repair stops without changing the new launcher build. The
patch must then be reviewed and updated manually.

## Contributing

Useful contributions include:

- analysis of newer launcher builds without distributing proprietary files;
- documentation of SDK field names, result codes, and token lifetimes;
- evidence of a game-scoped SDK cache or replay contract;
- safer validation, backup, and recovery behavior;
- reproducible tests that never publish real credentials.

Do not submit Google cookies, OAuth tokens, game tickets, account data, launcher
binaries, VFS archives, captured sessions, or private logs.

## License

This project is licensed under the
[Creative Commons Attribution-NonCommercial 4.0 International](LICENSE)
license (`CC-BY-NC-4.0`). Commercial use is not permitted. The controlling
legal code is available at
https://creativecommons.org/licenses/by-nc/4.0/legalcode.

## Disclaimer

This is an unofficial research project and is not affiliated with Shift Up,
Level Infinite, Tencent, Google, or the NIKKE project. Launcher updates can break
the patch. Review the source and keep a working backup before use.
