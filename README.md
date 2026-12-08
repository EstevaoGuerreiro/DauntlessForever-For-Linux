# Dauntless Forever on Linux

One-file setup for Dauntless Forever under Wine, for Omarchy/Arch and other
Linux distributions. Sets up a Wine prefix, PowerShell 7, DXVK and the
official launcher, then applies the compatibility patches needed on Linux.

Works with:
- Dauntless 1.14.7 (offline, tested)
- Infinite 2.5 (online town + hunts, community servers)

It does **not** bundle or download game data. The official launcher still
downloads Dauntless from its own servers.

## Usage

    chmod +x dauntless-forever-linux.sh
    ./dauntless-forever-linux.sh install

Then, in the launcher:

1. Let the first start finish (it downloads newer launcher code/files).
2. Close it completely and start "Dauntless Forever" from the app menu again.
3. Pick 1.14.7 -> Download. When it finishes, close/reopen once, then Set up.
4. Switch to Infinite -> Set up -> PLAY INFINITE.

After a launcher or server-file update, run `./dauntless-forever-linux.sh repair`
or just start the game from the menu entry (it repairs first).

Commands: `install`, `repair`, `launch`, `status`, `uninstall`.
How it works
- Uses your existing ~/.wine by default (WINEPREFIX=... overrides it).
- Installs PowerShell 7.4 into the prefix and puts C:\PowerShell\7.4 on the Wine PATH.
- Installs DXVK through winetricks (a failure is only a warning).
- Installs the official launcher and creates a menu entry that runs ~/.local/bin/dauntless-forever-linux launch, so every start repairs itself.
- Patches the launcher ASAR with a pure-Python patcher (no Node/npm): replaces the tar.exe unzip path with PowerShell Expand-Archive, rewrites offsets/integrity, updates current.json, verifies, and keeps .orig backups.
- Patches the installed 1.14.7 and forever PowerShell scripts (WMI process lookups, .ProcessId, port-owner checks, Wine config folders, JSON fallback) and refreshes .package-files.json so the launcher does not "repair" the patches away.
- Also patches the bundled package copy, so the first copy the launcher makes is already correct.
Verified here
- Live prefix: Wine 11.23, launcher 0.5.3, 1.14.7 package 2026-11-30.2.
- ASAR patched and integrity-verified; second run reports "already patched".
- Script patches applied to the current downloaded 1.14.7-2026-11-30.2.zip with 0 warnings.
- repair is idempotent: 0 changes, 0 warnings.
- Install/uninstall/reinstall and the menu entry all work.
One note from your last session: the launcher log has some own hunts: sync failed lines from Dauntless Forever's own PowerShell tooling. Hunts and town play still worked (a hunt was warmed and moved at 00:07), so I left that upstream code alone. If hosting your own hunts ever fails, tell me and I'll dig into that path separately.
