#!/usr/bin/env bash
# =============================================================================
#  Dauntless Forever on Linux - one-file installer / repairer / launcher
# =============================================================================
#
#  What this is
#  ------------
#  Dauntless Forever is a Windows Electron launcher + a Windows game + a
#  Windows PowerShell layer. There is no native Linux build, so this script
#  sets the whole thing up under Wine and applies the small compatibility
#  patches needed on Linux. It is one file, safe to run again, and it repairs
#  itself after a launcher or package update.
#
#  It does NOT ship or download any game data behind your back: the launcher
#  still downloads Dauntless from its own servers. This script only installs
#  the launcher, PowerShell 7 and DXVK, then patches the launcher code and the
#  bundled PowerShell scripts so they work under Wine.
#
#  Supported builds
#  ----------------
#    * Dauntless 1.14.7 (offline, the tested build)
#    * "Infinite" 2.5 (online town + hunts, community servers)
#
#  Requirements
#  ------------
#    * x86_64 Linux with a working graphics driver (Vulkan is used for DXVK)
#    * Wine (64-bit prefix), winetricks, curl, unzip, python3
#    * ~20 GB free for the game, plus the Wine prefix
#    * Internet access for the launcher, PowerShell 7 and DXVK downloads
#
#  Usage
#  -----
#    chmod +x dauntless-forever-linux.sh
#    ./dauntless-forever-linux.sh install      # set up everything, then launch
#    ./dauntless-forever-linux.sh install --no-launch
#    ./dauntless-forever-linux.sh repair       # re-apply patches (after updates)
#    ./dauntless-forever-linux.sh launch       # repair + start the launcher
#    ./dauntless-forever-linux.sh status       # show what is installed/patched
#    ./dauntless-forever-linux.sh uninstall    # remove only the menu entry/shortcut
#
#  Environment
#  -----------
#    WINEPREFIX        Wine prefix (default: ~/.wine)
#    DF_PS_VERSION     PowerShell 7.4.x version (default: 7.4.22)
#    DF_LAUNCHER_URL   Override the launcher .zip URL
#
#  First-run checklist (the launcher is a Windows app; this part is clickwork)
#  ---------------------------------------------------------------------------
#    1. install, then let the launcher finish its FIRST start. It downloads
#       newer launcher code and newer server files while it starts. Wait
#       until the window is idle (no progress text).
#    2. CLOSE the launcher completely, then start "Dauntless Forever" again
#       from the app menu. The second start is what applies the Wine patches
#       to the newly downloaded launcher code and server files. This step is
#       required: those downloads replace the patched files.
#    3. Pick 1.14.7 (tested) -> Download. When the download finishes, CLOSE
#       the launcher and start it again from the menu (that patches the
#       downloaded files), then press Set up. If Set up still fails, close,
#       reopen and press it again.
#    4. Switch to Infinite -> Set up -> PLAY INFINITE. If the PC rating is
#       low or hunts will not sync, close/reopen once and press "Update
#       Infinite" (it re-runs the set-up with the patched scripts).
#
#  Notes
#  -----
#    * The script never edits your saves. The launcher re-copies its bundled
#      package over the installed one after a package version bump; run
#      "repair" (or simply start from the menu entry) and the patches return.
#    * If a patch pattern is not found, the launcher/package probably changed.
#      The script prints a warning and leaves the file alone instead of
#      breaking it.
#    * Dauntless Forever itself is AGPL-3.0 (github.com/addison2k/
#      DauntlessForever). This helper is provided as-is, without warranty.
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Locations and constants
# ---------------------------------------------------------------------------
SELF="$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
CMD="install"
NO_LAUNCH=0

WINEPREFIX="${WINEPREFIX:-$HOME/.wine}"
export WINEPREFIX
export WINEDEBUG="${WINEDEBUG:--all}"

PS_VER="${DF_PS_VERSION:-7.4.22}"
PS_WIN='C:\PowerShell\7.4'

WINE_C="$WINEPREFIX/drive_c"
LOCAL="$WINE_C/users/$USER/AppData/Local"
PROGRAMS="$LOCAL/Programs/Dauntless Forever"
LAUNCHER="$PROGRAMS/Dauntless Forever.exe"
DATA_DEFAULT="$LOCAL/DauntlessForever"
DATA_OLD="$LOCAL/DauntlessOffline"
DATA="$DATA_DEFAULT"
PS_DIR="$WINE_C/PowerShell/7.4"

CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/dauntless-forever"
BIN_DIR="$HOME/.local/bin"
BIN="$BIN_DIR/dauntless-forever-linux"
DESKTOP_DIR="$HOME/.local/share/applications"
ICON_DIR="$HOME/.local/share/icons/hicolor/256x256/apps"
ICON_NAME="dauntless-forever"
LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}"
LOG="$LOG_DIR/dauntless-forever.log"

LAUNCHER_FALLBACK_URL="https://github.com/addison2k/DauntlessForever/releases/download/v0.2.10/DauntlessForever-0.2.10-x64.zip"

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
msg()  { printf '==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

usage() {
  cat <<'EOF'
Dauntless Forever on Linux - one-file installer

Usage: dauntless-forever-linux.sh [command] [options]

Commands:
  install       Install/repair everything and start the launcher (default)
  repair        Re-apply the Wine patches only
  launch        Repair, then start the launcher
  status        Show Wine/launcher/game/patch state
  uninstall     Remove the menu entry and installed helper (game data stays)

Options:
  --no-launch   With "install": do not start the launcher afterwards
  -h, --help    Show this help

Environment:
  WINEPREFIX        Wine prefix to use (default: ~/.wine)
  DF_PS_VERSION     PowerShell 7.4.x version (default: 7.4.22)
  DF_LAUNCHER_URL   Override the launcher download URL
EOF
}

resolve_data_root() {
  # Same rule as the launcher's paths.js: the old DauntlessOffline folder
  # wins when it already holds a launcher.json or versions/.
  if [ -d "$DATA_OLD/versions" ] || [ -f "$DATA_OLD/launcher.json" ]; then
    DATA="$DATA_OLD"
  else
    DATA="$DATA_DEFAULT"
  fi
}

download_cached() {
  local url="$1" dest="$2" tmp
  if [ -s "$dest" ]; then
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  tmp="$dest.part"
  rm -f "$tmp"
  msg "Downloading $(basename "$dest") ..."
  if ! curl -fL --retry 3 --connect-timeout 20 --retry-delay 2 -o "$tmp" "$url"; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$dest"
}

# ---------------------------------------------------------------------------
# Host prerequisites
# ---------------------------------------------------------------------------
ensure_deps() {
  local missing=() c
  for c in wine winetricks curl unzip python3; do
    have "$c" || missing+=("$c")
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    return 0
  fi

  msg "Missing host tools: ${missing[*]}"
  have sudo || die "install them as root, or install sudo: ${missing[*]}"

  local pkgs=() p
  for c in "${missing[@]}"; do
    case "$c" in
      wine)       pkgs+=(wine) ;;
      winetricks) pkgs+=(winetricks) ;;
      curl)       pkgs+=(curl) ;;
      unzip)      pkgs+=(unzip) ;;
      python3)    pkgs+=(python3) ;;
    esac
  done

  if have pacman; then
    for i in "${!pkgs[@]}"; do
      if [ "${pkgs[$i]}" = "python3" ]; then
        pkgs[$i]="python"
      fi
    done
    sudo pacman -S --needed --noconfirm "${pkgs[@]}" cabextract
  elif have apt-get; then
    sudo apt-get update
    sudo apt-get install -y "${pkgs[@]}" cabextract
  elif have dnf; then
    sudo dnf install -y "${pkgs[@]}" cabextract
  elif have zypper; then
    sudo zypper install -y "${pkgs[@]}" cabextract
  else
    die "No supported package manager found. Install: wine winetricks curl unzip python3 cabextract"
  fi

  for c in wine winetricks curl unzip python3; do
    have "$c" || die "$c is still missing after the package install"
  done
}

ensure_prefix() {
  if [ ! -f "$WINEPREFIX/system.reg" ]; then
    msg "Creating the Wine prefix at $WINEPREFIX ..."
    mkdir -p "$WINEPREFIX"
    # Mono/Gecko are not used; skipping their installers keeps the first run clean.
    WINEDLLOVERRIDES="mscoree,mshtml=" wineboot -i
    wineserver -w
  fi
  if ! grep -q '#arch=win64' "$WINEPREFIX/system.reg" 2>/dev/null; then
    die "the prefix at $WINEPREFIX is not 64-bit. Set WINEPREFIX to a new path, e.g. WINEPREFIX=~/.wine-df-df"
  fi
}

ensure_dxvk() {
  if grep -qE '^dxvk' "$WINEPREFIX/winetricks.log" 2>/dev/null; then
    return 0
  fi
  msg "Installing DXVK into the prefix (this can take a few minutes) ..."
  if ! winetricks -q dxvk; then
    warn "DXVK could not be installed. Wine's built-in Direct3D will be used instead (slower)."
  fi
}

# ---------------------------------------------------------------------------
# PowerShell 7
# ---------------------------------------------------------------------------
ps_url() {
  printf 'https://github.com/PowerShell/PowerShell/releases/download/v%s/PowerShell-%s-win-x64.zip' "$PS_VER" "$PS_VER"
}

latest_ps_74() {
  curl -fsSL 'https://api.github.com/repos/PowerShell/PowerShell/releases?per_page=40' 2>/dev/null \
    | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for rel in data:
    tag = str(rel.get("tag_name", ""))
    if tag.startswith("v7.4."):
        print(tag[1:])
        break
'
}

ensure_powershell() {
  if [ -f "$PS_DIR/powershell.exe" ] && [ -f "$PS_DIR/pwsh.exe" ]; then
    return 0
  fi

  local ver="$PS_VER" url zip
  url="$(ps_url)"
  zip="$CACHE/PowerShell-$ver-win-x64.zip"

  if ! download_cached "$url" "$zip"; then
    local newer
    newer="$(latest_ps_74 || true)"
    if [ -n "$newer" ] && [ "$newer" != "$ver" ]; then
      msg "PowerShell $ver was not available; using $newer instead."
      ver="$newer"
      url="https://github.com/PowerShell/PowerShell/releases/download/v$ver/PowerShell-$ver-win-x64.zip"
      zip="$CACHE/PowerShell-$ver-win-x64.zip"
      download_cached "$url" "$zip" || die "could not download PowerShell $ver"
    else
      die "could not download PowerShell $ver (set DF_PS_VERSION to another 7.4.x version)"
    fi
  fi

  if ! unzip -tqq "$zip" >/dev/null 2>&1; then
    warn "the PowerShell archive is damaged; downloading it again"
    rm -f "$zip"
    download_cached "$url" "$zip" || die "could not re-download PowerShell"
    unzip -tqq "$zip" >/dev/null 2>&1 || die "the PowerShell archive is still damaged"
  fi

  msg "Installing PowerShell $ver into the prefix ..."
  mkdir -p "$PS_DIR"
  unzip -q -o "$zip" -d "$PS_DIR"
  [ -f "$PS_DIR/powershell.exe" ] || die "PowerShell was extracted but powershell.exe is missing"
}

# ---------------------------------------------------------------------------
# Launcher
# ---------------------------------------------------------------------------
latest_launcher_url() {
  if [ -n "${DF_LAUNCHER_URL:-}" ]; then
    printf '%s\n' "$DF_LAUNCHER_URL"
    return 0
  fi
  local url
  url="$(curl -fsSL 'https://api.github.com/repos/addison2k/DauntlessForever/releases/latest' 2>/dev/null \
        | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for a in data.get("assets", []):
    name = str(a.get("name", ""))
    if name.endswith("-x64.zip"):
        print(a.get("browser_download_url", ""))
        break
' || true)"
  if [ -n "$url" ]; then
    printf '%s\n' "$url"
  else
    printf '%s\n' "$LAUNCHER_FALLBACK_URL"
  fi
}

ensure_launcher() {
  if [ -f "$LAUNCHER" ] && [ -f "$PROGRAMS/resources/app.asar" ]; then
    return 0
  fi

  local url zip
  url="$(latest_launcher_url)"
  [ -n "$url" ] || die "could not find a launcher download URL"
  zip="$CACHE/$(basename "$url")"
  download_cached "$url" "$zip" || die "could not download the launcher"

  if ! unzip -tqq "$zip" >/dev/null 2>&1; then
    warn "the launcher archive is damaged; downloading it again"
    rm -f "$zip"
    download_cached "$url" "$zip" || die "could not re-download the launcher"
    unzip -tqq "$zip" >/dev/null 2>&1 || die "the launcher archive is still damaged"
  fi

  msg "Installing the launcher into $PROGRAMS ..."
  mkdir -p "$PROGRAMS"
  unzip -q -o "$zip" -d "$PROGRAMS"
  [ -f "$LAUNCHER" ] || die "the launcher was extracted but 'Dauntless Forever.exe' is missing"
}

# ---------------------------------------------------------------------------
# PowerShell script patches
# ---------------------------------------------------------------------------
patch_scripts() {
  if [ ! -d "$DATA/versions" ]; then
    msg "No game version is installed yet; script patches will run after Set-up."
    return 0
  fi

  local bundle_versions="$PROGRAMS/resources/versions"
  [ -d "$bundle_versions" ] || bundle_versions=""

  if ! python3 - "$DATA/versions" "$bundle_versions" <<'PY'
import hashlib, json, pathlib, re, sys

installed = pathlib.Path(sys.argv[1])
bundle = pathlib.Path(sys.argv[2]) if sys.argv[2] else None
patched = 0
warned = 0

COMMON_OLD = """# Game copies started by this package as servers have -server on their command line; the player's game does not.
function Get-ServerCopies {
    @(Get-CimInstance Win32_Process -Filter "Name='Dauntless-Win64-Shipping.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match '(^|\\s)-server(\\s|$)' })
}
function Get-PlayerGame {
    @(Get-CimInstance Win32_Process -Filter "Name='Dauntless-Win64-Shipping.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -notmatch '(^|\\s)-server(\\s|$)' })
}"""

COMMON_NEW = """# --- Wine/Linux patch (df-linux-fix): WMI and Process.CommandLine are not available here.
# Server copies are the PIDs this package records in data\\server.json / data\\server_hunt.json.
function Get-DfServerPids {
    $ids = @()
    foreach ($f in @('server.json', 'server_hunt.json')) {
        $p = Join-Path $Root "data\\$f"
        if (Test-Path -LiteralPath $p) {
            try { $j = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json; if ($j.pid) { $ids += [int]$j.pid } } catch { }
        }
    }
    return $ids
}
function Get-ServerCopies {
    $ids = @(Get-DfServerPids)
    @(Get-Process -Name 'Dauntless-Win64-Shipping*' -ErrorAction SilentlyContinue |
        Where-Object { $ids -contains $_.Id })
}
function Get-PlayerGame {
    $ids = @(Get-DfServerPids)
    @(Get-Process -Name 'Dauntless-Win64-Shipping*' -ErrorAction SilentlyContinue |
        Where-Object { $ids -notcontains $_.Id })
}"""


def read(p):
    return p.read_text(encoding='utf-8')


def write(p, t):
    p.write_text(t, encoding='utf-8', newline='\n')


def patch_tools(tools):
    global patched, warned
    changed_files = []
    print(f'== {tools}')

    # 1. common.ps1: replace the two WMI functions
    common = tools / 'common.ps1'
    if common.exists():
        t = read(common)
        if 'Get-DfServerPids' in t:
            print('   common.ps1: already patched')
        elif COMMON_OLD in t:
            write(common, t.replace(COMMON_OLD, COMMON_NEW, 1))
            changed_files.append(common)
            print('   common.ps1: patched WMI process lookup')
        else:
            warned += 1
            print('   common.ps1: WARNING pattern not found (package changed?)')

    # 2. start.ps1: .ProcessId -> .Id, and disable the WMI-based df-watch overlay under Wine
    start = tools / 'start.ps1'
    if start.exists():
        t = read(start)
        changed = False
        if '$c.ProcessId' in t:
            t = t.replace('$c.ProcessId', '$c.Id')
            changed = True
            print('   start.ps1: .ProcessId -> .Id')
        if 'winecfg.exe' not in t:
            old = 'if (-not (Test-Path -LiteralPath $w)) { return }'
            new = "if ((Test-Path -LiteralPath (Join-Path $env:WINDIR 'system32\\winecfg.exe')) -or (-not (Test-Path -LiteralPath $w))) { return }"
            if old in t:
                t = t.replace(old, new, 1)
                changed = True
                print('   start.ps1: disabled the WMI-based df-watch overlay under Wine')
        if changed:
            write(start, t)
            changed_files.append(start)
        else:
            print('   start.ps1: already patched / nothing to do')

    # 3. server-1147.ps1: use the patched Get-ServerCopies and .Id
    srv = tools / 'server-1147.ps1'
    if srv.exists():
        t = read(srv)
        changed = False
        new = re.sub(
            r'^([ \t]*)\$copies = @\(Get-CimInstance Win32_Process[^\r\n]*\)',
            r'\1$copies = @(Get-ServerCopies)',
            t, count=1, flags=re.M)
        if new != t:
            t = new
            changed = True
            print('   server-1147.ps1: WMI process lookup -> Get-ServerCopies')
        if '$c.ProcessId' in t:
            t = t.replace('$c.ProcessId', '$c.Id')
            changed = True
            print('   server-1147.ps1: .ProcessId -> .Id')
        if changed:
            write(srv, t)
            changed_files.append(srv)
        else:
            print('   server-1147.ps1: already patched / nothing to do')

    # 4. common.ps1: Clear-Ports asks WMI who owns a port; WMI does not work under Wine
    if common.exists():
        t = read(common)
        changed = False
        if 'function Get-DfProc' not in t and 'function Get-DfServerPids' in t:
            helper = (
                "function Get-DfProc([int]$id) {\n"
                "    $w = Get-CimInstance Win32_Process -Filter \"ProcessId=$id\" -ErrorAction SilentlyContinue\n"
                "    if ($w) { return $w }\n"
                "    $gp = Get-Process -Id $id -ErrorAction SilentlyContinue\n"
                "    if ($gp) { return [pscustomobject]@{ Name = ($gp.ProcessName + '.exe'); CommandLine = ''; ExecutablePath = $gp.Path } }\n"
                "    return $null\n"
                "}\n"
            )
            t = t.replace('function Get-ServerCopies {', helper + 'function Get-ServerCopies {', 1)
            changed = True
            print('   common.ps1: added Get-DfProc (port-owner lookup without WMI)')
        old_ours = r"""$ours = ($pname -eq 'node.exe' -and $cmd -match '(recorder-1147|join-proxy-1147|df-gateway-1147)\.js') -or
                ($pname -eq 'Dauntless-Win64-Shipping.exe' -and $cmd -match '(^|\s)-server(\s|$)')"""
        new_ours = r"""$ours = ($pname -eq 'node.exe' -and ($cmd -eq '' -or $cmd -match '(recorder-1147|join-proxy-1147|df-gateway-1147)\.js')) -or
                ($pname -like 'Dauntless-Win64-Shipping*' -and ($cmd -eq '' -or $cmd -match '(^|\s)-server(\s|$)'))"""
        if old_ours in t:
            t = t.replace(old_ours, new_ours, 1)
            changed = True
            print('   common.ps1: port-owner check accepts Wine process names')
        new = t.replace('Get-CimInstance Win32_Process -Filter "ProcessId=$id" -ErrorAction SilentlyContinue', 'Get-DfProc $id')
        if new != t:
            t = new
            changed = True
            print('   common.ps1: port-owner WMI lookups -> Get-DfProc')
        if changed:
            write(common, t)
            if common not in changed_files:
                changed_files.append(common)
        else:
            print('   common.ps1: Clear-Ports already patched / nothing to do')

    # 5. every script: Get-Process objects have .Id, WMI objects had .ProcessId
    for ps in sorted(tools.glob('*.ps1')):
        if ps.name == 'common.ps1':
            continue
        t = read(ps)
        if '$c.ProcessId' in t:
            write(ps, t.replace('$c.ProcessId', '$c.Id'))
            changed_files.append(ps)
            print(f'   {ps.name}: .ProcessId -> .Id')

    # 6. play-1147.ps1: Wine's known folders ignore LOCALAPPDATA, so the endpoints also go to the real config folder
    play = tools / 'play-1147.ps1'
    if play.exists():
        t = read(play)
        if 'knownCfg' not in t:
            add = (
                "\n\n"
                "# --- Wine/Linux patch (df-linux-fix): Wine's known folders are literal registry paths, so the game ignores the\n"
                "# LOCALAPPDATA redirect and reads C:\\users\\<user>\\AppData\\Local. Put the same endpoints where it really looks.\n"
                "if (Test-Path -LiteralPath (Join-Path $env:WINDIR 'system32\\winecfg.exe')) {\n"
                "    $knownCfg = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Archon\\Saved\\Config\\WindowsClient'\n"
                "    if ($knownCfg) {\n"
                "        New-Item -ItemType Directory -Force $knownCfg | Out-Null\n"
                "        Copy-Item -LiteralPath (Join-Path $PrivCfg 'Game.ini') -Destination (Join-Path $knownCfg 'Game.ini') -Force\n"
                "        if (Get-Command Set-ChatConfig1147 -ErrorAction SilentlyContinue) { Set-ChatConfig1147 $knownCfg $(if ($JoinHost) { $JoinHost } else { '127.0.0.1' }) 63000 }\n"
                "    }\n"
                "}"
            )
            anchors = [
                "Set-ChatConfig1147 $PrivCfg $(if ($JoinHost) { $JoinHost } else { '127.0.0.1' }) 63000",
                "    Copy-Item -LiteralPath (Join-Path $Root 'profile\\Game.ini') -Destination (Join-Path $PrivCfg 'Game.ini') -Force\n}",
            ]
            anchor = next((a for a in anchors if a in t), None)
            if anchor:
                t = t.replace(anchor, anchor + add, 1)
                write(play, t)
                changed_files.append(play)
                print('   play-1147.ps1: endpoints also written to the real config folder (Wine)')
            else:
                warned += 1
                print('   play-1147.ps1: WARNING pattern not found')
        else:
            print('   play-1147.ps1: already patched / nothing to do')

    # 7. play-1147.ps1: the real Engine.ini must mirror the private one
    if play.exists():
        t = read(play)
        marker = "Copy-Item -LiteralPath (Join-Path $PrivCfg 'Engine.ini')"
        if marker not in t and 'Set-ChatConfig1147 $knownCfg' in t:
            new = "\n        " + marker + " -Destination (Join-Path $knownCfg 'Engine.ini') -Force"
            m = re.search(r'^[ \t]*.*Set-ChatConfig1147 \$knownCfg[^\r\n]*$', t, re.M)
            if m:
                t = t[:m.end()] + new + t[m.end():]
                write(play, t)
                changed_files.append(play)
                print('   play-1147.ps1: real Engine.ini mirrors the private one (no stray start map)')
            else:
                warned += 1
                print('   play-1147.ps1: WARNING chat line not found for the Engine.ini copy')
        else:
            print('   play-1147.ps1: real Engine.ini already handled')

    # 8. server-1147.ps1: the server copy also ignores the private home under Wine
    srvps = tools / 'server-1147.ps1'
    if srvps.exists():
        t = read(srvps)
        changed = False
        wine_block = (
            "\nif (Test-Path -LiteralPath (Join-Path $env:WINDIR 'system32\\winecfg.exe')) {\n"
            "    $realCfg = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Archon\\Saved\\Config\\WindowsClient'\n"
            "    New-Item -ItemType Directory -Force $realCfg | Out-Null\n"
            "    Copy-Item -LiteralPath (Join-Path %s 'Game.ini') -Destination (Join-Path $realCfg 'Game.ini') -Force\n"
            "    [System.IO.File]::WriteAllText((Join-Path $realCfg 'Engine.ini'), %s, [System.Text.Encoding]::ASCII)\n"
            "}"
        )
        anchors = [
            ('[System.IO.File]::WriteAllText((Join-Path $srvCfg "Engine.ini"), $engineIni, [System.Text.Encoding]::ASCII)', '$srvCfg', '$engineIni'),
            ('[System.IO.File]::WriteAllText((Join-Path $hCfg "Engine.ini"), $hIni, [System.Text.Encoding]::ASCII)', '$hCfg', '$hIni'),
        ]
        for anchor, cfg, ini in anchors:
            if anchor in t:
                if "Copy-Item -LiteralPath (Join-Path %s 'Game.ini')" % cfg in t:
                    continue
                t = t.replace(anchor, anchor + (wine_block % (cfg, ini)), 1)
                changed = True
        if changed:
            write(srvps, t)
            changed_files.append(srvps)
            print('   server-1147.ps1: start map + endpoints also written to the real config folder (Wine)')
        else:
            print('   server-1147.ps1: real config folder already handled')

    # 9. remote-hunts-1147.ps1 (Infinite): PowerShell 7 has no System.Web.Extensions
    rh = tools / 'remote-hunts-1147.ps1'
    if rh.exists():
        t = read(rh)
        if 'DF-WINE-JSON' in t:
            print('   remote-hunts-1147.ps1: already patched')
        else:
            old = ("Add-Type -AssemblyName System.Web.Extensions\n"
                   "$js = New-Object System.Web.Script.Serialization.JavaScriptSerializer\n"
                   "$js.MaxJsonLength = [int]::MaxValue; $js.RecursionLimit = 1000\n")
            new = ("$js = $null\n"
                   "try { Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop; $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer; $js.MaxJsonLength = [int]::MaxValue; $js.RecursionLimit = 1000 } catch { }\n"
                   "if (-not $js) {\n"
                   "    # DF-WINE-JSON (df-linux-fix): PowerShell 7 has no System.Web.Extensions. Same two methods, from ConvertFrom/To-Json.\n"
                   "    $js = New-Object psobject\n"
                   "    $js | Add-Member -MemberType ScriptMethod -Name DeserializeObject -Value { param([string]$t) ConvertFrom-Json -InputObject $t -AsHashtable }\n"
                   "    $js | Add-Member -MemberType ScriptMethod -Name Serialize -Value { param($o) ConvertTo-Json -InputObject $o -Depth 100 -Compress }\n"
                   "}\n")
            if old in t:
                write(rh, t.replace(old, new, 1))
                changed_files.append(rh)
                print('   remote-hunts-1147.ps1: hunt sync without System.Web.Extensions (Wine)')
            else:
                warned += 1
                print('   remote-hunts-1147.ps1: WARNING pattern not found (pack changed?)')

    patched += len(changed_files)
    return changed_files


# Only the builds this guide supports. Other versions are left untouched.
targets = []
for tools in sorted(installed.glob('*/tools')):
    if tools.parent.name in ('1.14.7', 'forever'):
        targets.append(tools)

for tools in targets:
    patch_tools(tools)

    # Keep the launcher's integrity manifest in step with the patched files
    # (otherwise it "repairs" them away on the next start).
    manifest = tools.parent / '.package-files.json'
    if manifest.exists():
        try:
            data = json.loads(read(manifest))
        except Exception:
            data = None
        if isinstance(data, dict):
            updated = 0
            for rel, entry in data.get('files', {}).items():
                if not rel.startswith('tools/'):
                    continue
                f = tools.parent / rel
                if not f.exists():
                    continue
                h = hashlib.sha256(f.read_bytes()).hexdigest().upper()
                if entry.get('sha256') != h or entry.get('size') != f.stat().st_size:
                    entry['sha256'] = h
                    entry['size'] = f.stat().st_size
                    updated += 1
            if updated:
                write(manifest, json.dumps(data, indent=1))
                print(f'   .package-files.json: refreshed {updated} hash(es)')

if bundle and bundle.is_dir():
    for tools in sorted(bundle.glob('1.14.7/package/tools')):
        patch_tools(tools)

# Infinite's host check reads CPU/RAM/GPU through WMI, which Wine does not have.
CHECK_OLD = """} catch {}
$best = $null"""
CHECK_NEW = r"""} catch {}
# DF-WINE-CHECK (df-linux-fix): WMI is not available under Wine. Read the same numbers from the registry and .NET.
if (-not $o.threads) { $o.threads = [int][Environment]::ProcessorCount }
if (-not $o.cores) { $o.cores = $o.threads }
if (-not $o.cpu) { try { $o.cpu = [string](Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -ErrorAction Stop).ProcessorNameString } catch { $o.cpu = [string]$env:PROCESSOR_IDENTIFIER } }
if (-not $o.ramGB) {
    try {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class DFMem {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Auto)]
  public class MEMORYSTATUSEX { public uint dwLength; public uint dwMemoryLoad; public ulong ullTotalPhys; public ulong ullAvailPhys; public ulong ullTotalPageFile; public ulong ullAvailPageFile; public ulong ullTotalVirtual; public ulong ullAvailVirtual; public ulong ullAvailExtendedVirtual; public MEMORYSTATUSEX() { this.dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX)); } }
  [DllImport("kernel32.dll", SetLastError=true)] [return: MarshalAs(UnmanagedType.Bool)] public static extern bool GlobalMemoryStatusEx([In, Out] MEMORYSTATUSEX lpBuffer);
}
"@ -ErrorAction Stop
        $m = New-Object DFMem+MEMORYSTATUSEX
        if ([DFMem]::GlobalMemoryStatusEx($m)) { $o.ramGB = [math]::Round($m.ullTotalPhys/1GB,1); $o.freeGB = [math]::Round($m.ullAvailPhys/1GB,1) }
    } catch {}
}
if (-not $o.gpu -or $o.gpu.Count -eq 0) {
    try { $o.gpu = @(Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Video' -ErrorAction Stop | ForEach-Object { $p = Get-ItemProperty ($_.PSPath + '\0000') -ErrorAction SilentlyContinue; if ($p.DriverDesc) { [string]$p.DriverDesc } } | Where-Object { $_ } | Select-Object -Unique) } catch {}
}
if (-not $o.gpu -or $o.gpu.Count -eq 0) { $o.gpu = @('Wine display') }
$best = $null"""

for checkps in sorted(installed.glob('*/core/tools/check.ps1')):
    if checkps.parent.parent.parent.name not in ('1.14.7', 'forever'):
        continue
    t = read(checkps)
    if 'DF-WINE-CHECK' in t:
        print(f'   {checkps.parent.parent.parent.name}: core/tools/check.ps1 already patched')
    elif CHECK_OLD in t:
        write(checkps, t.replace(CHECK_OLD, CHECK_NEW, 1))
        patched += 1
        print(f'   {checkps.parent.parent.parent.name}: core/tools/check.ps1 patched (rating without WMI)')
    else:
        warned += 1
        print(f'   {checkps}: WARNING pattern not found (pack changed?)')

if bundle and bundle.is_dir():
    for checkps in sorted(bundle.glob('1.14.7/package/core/tools/check.ps1')):
        t = read(checkps)
        if 'DF-WINE-CHECK' in t:
            print('   bundled: core/tools/check.ps1 already patched')
        elif CHECK_OLD in t:
            write(checkps, t.replace(CHECK_OLD, CHECK_NEW, 1))
            patched += 1
            print('   bundled: core/tools/check.ps1 patched (rating without WMI)')

print(f'Script patches: {patched} change(s), {warned} warning(s).')
PY
  then
    warn "the PowerShell script patcher hit an unexpected error; see the output above"
  fi
}

# ---------------------------------------------------------------------------
# Launcher asar patch (the infinite set-up unzip path)
# ---------------------------------------------------------------------------
patch_asar() {
  local appupd="$DATA/app-update"
  local builtin="$PROGRAMS/resources/app.asar"

  if [ ! -f "$builtin" ] && [ ! -d "$appupd" ]; then
    return 0
  fi

  if ! python3 - "$appupd" "$builtin" <<'PY'
import hashlib, json, os, pathlib, shutil, struct, sys

MARK = b'winecfg.exe'


def align4(n):
    return (n + 3) & ~3


def load(path):
    data = path.read_bytes()
    if len(data) < 16:
        raise ValueError('file is too small')
    u0, u4, u8, u12 = struct.unpack('<IIII', data[:16])
    if u0 != 4:
        raise ValueError('not an asar archive')
    root = json.loads(data[16:16 + u12].decode('utf-8'))
    return data, 16 + align4(u12), root


def file_nodes(root):
    out = []

    def rec(node):
        if not isinstance(node, dict):
            return
        if 'files' in node:
            for value in node['files'].values():
                rec(value)
        elif 'offset' in node and 'size' in node:
            out.append(node)

    rec(root)
    return out


def newline_of(content):
    return b'\r\n' if b'\r\n' in content[:4096] else b'\n'


def forever_block(nl):
    lines = [
        b"    // df-linux-fix: Wine has no tar.exe; unpack with PowerShell's Expand-Archive there",
        b"    let wine = false;",
        b"    try { wine = fs.existsSync(path.join(process.env.WINDIR || 'C:\\\\windows', 'system32', 'winecfg.exe')); } catch {}",
        b"    if (wine) {",
        b"      const q = (s) => String(s).replace(/'/g, \"''\");",
        b"      const script = `$ErrorActionPreference='Stop'; try { Expand-Archive -LiteralPath '${q(zipFile)}' -DestinationPath '${q(into)}' -Force; exit 0 } catch { Write-Error $_; exit 1 }`;",
        b"      const enc = Buffer.from(script, 'utf16le').toString('base64');",
        b"      const p = spawn('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', enc], { windowsHide: true, stdio: 'ignore' });",
        b"      p.on('exit', (code) => code === 0 ? resolve() : reject(new Error(`could not unpack ${path.basename(zipFile)} (tar exit ${code})`)));",
        b"      p.on('error', reject);",
        b"      return;",
        b"    }",
    ]
    return nl.join(lines) + nl


def updates_block(nl):
    lines = [
        b"    if (fs.existsSync(path.join(process.env.WINDIR || 'C:\\\\windows', 'system32', 'winecfg.exe'))) {",
        b"      const q = (s) => String(s).replace(/'/g, \"''\");",
        b"      const script = `$ErrorActionPreference='Stop'; try { Expand-Archive -LiteralPath '${q(zip)}' -DestinationPath '${q(dir)}' -Force; exit 0 } catch { Write-Error $_; exit 1 }`;",
        b"      const enc = Buffer.from(script, 'utf16le').toString('base64');",
        b"      execFile('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', enc], (e, _o, err) => e ? reject(new Error('unzip failed: ' + (err || e.message))) : resolve());",
        b"      return;",
        b"    }",
    ]
    return nl.join(lines) + nl


def transform(content):
    if MARK in content:
        return None

    # forever.js (Infinite overlay/core unpacking)
    if b'function unzip' in content and b'P.ensureDir(into)' in content and b'tar.exe' in content:
        nl = newline_of(content)
        anchor = b'    P.ensureDir(into);' + nl
        if anchor not in content:
            return None
        return content.replace(anchor, anchor + forever_block(nl), 1)

    # older launchers' updates.js (server-file package unpacking)
    old = (b"    execFile(IS_WIN ? 'tar.exe' : 'tar', ['-xf', zip, '-C', dir], "
           b"(e, _o, err) => e ? reject(new Error('unzip failed: ' + (err || e.message))) : resolve());")
    if b"execFile(IS_WIN ? 'tar.exe' : 'tar'" in content and old in content:
        nl = newline_of(content)
        anchor = b'    ensureDir(dir);' + nl
        if anchor not in content:
            return None
        return content.replace(old, updates_block(nl) + old, 1)

    return None


def verify(path):
    data, start, root = load(path)
    bad = 0
    for node in file_nodes(root):
        off = int(node['offset'])
        size = int(node['size'])
        blob = data[start + off:start + off + size]
        if len(blob) != size:
            bad += 1
            continue
        integ = node.get('integrity')
        if isinstance(integ, dict):
            if integ.get('hash') != hashlib.sha256(blob).hexdigest():
                bad += 1
                continue
            bs = int(integ.get('blockSize') or 4194304)
            blocks = [hashlib.sha256(blob[i:i + bs]).hexdigest() for i in range(0, size, bs)]
            if not blocks:
                blocks = [hashlib.sha256(b'').hexdigest()]
            if integ.get('blocks') != blocks:
                bad += 1
    return bad == 0


def patch_file(path):
    path = pathlib.Path(path)
    data, start, root = load(path)
    nodes = file_nodes(root)
    changes = {}
    already = False

    for node in nodes:
        off = int(node['offset'])
        size = int(node['size'])
        content = data[start + off:start + off + size]
        if MARK in content:
            already = True
        new = transform(content)
        if new is not None:
            changes[id(node)] = new

    if not changes:
        return 'already' if already else 'no-target'

    # Keep a pristine copy of THIS version. A stale .orig from an older
    # launcher must not be used if the verification below has to roll back.
    backup = pathlib.Path(str(path) + '.orig')
    shutil.copy2(path, backup)

    nodes.sort(key=lambda n: int(n['offset']))
    buf = bytearray()
    for node in nodes:
        off = int(node['offset'])
        size = int(node['size'])
        blob = changes.get(id(node), data[start + off:start + off + size])
        buf += b'\x00' * ((-len(buf)) % 4)
        node['offset'] = str(len(buf))
        node['size'] = len(blob)
        integ = node.get('integrity')
        if isinstance(integ, dict):
            bs = int(integ.get('blockSize') or 4194304)
            blocks = [hashlib.sha256(blob[i:i + bs]).hexdigest() for i in range(0, len(blob), bs)]
            if not blocks:
                blocks = [hashlib.sha256(b'').hexdigest()]
            integ['algorithm'] = 'SHA256'
            integ['hash'] = hashlib.sha256(blob).hexdigest()
            integ['blockSize'] = bs
            integ['blocks'] = blocks
        buf += blob

    header_json = json.dumps(root, separators=(',', ':'), ensure_ascii=False).encode('utf-8')
    pad = align4(len(header_json)) - len(header_json)
    payload = align4(len(header_json) + 4)
    header = struct.pack('<IIII', 4, 4 + payload, payload, len(header_json))
    out = header + header_json + b'\x00' * pad + bytes(buf)

    tmp = pathlib.Path(str(path) + '.tmp')
    tmp.write_bytes(out)
    os.replace(tmp, path)

    if not verify(path):
        if backup.exists():
            shutil.copy2(backup, path)
        raise RuntimeError('repacked archive did not verify')
    return 'patched'


def sha256(path):
    return hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest()


def sync_current(cur_path, asar_path, patched):
    try:
        current = json.loads(cur_path.read_text(encoding='utf-8'))
    except Exception:
        return
    digest = sha256(asar_path)
    changed = False
    if current.get('sha256') != digest:
        current['sha256'] = digest
        changed = True
    # Only clear the "did not open" counter for an archive we just rewrote.
    # Otherwise a launcher that keeps crashing never falls back to the
    # built-in code (boot.js refuses after two tries).
    if patched:
        if current.get('tries') != 0:
            current['tries'] = 0
            changed = True
        if current.get('good') is not True:
            current['good'] = True
            changed = True
        if 'bad' in current:
            current.pop('bad', None)
            changed = True
    if changed:
        cur_path.write_text(json.dumps(current, indent=1), encoding='utf-8')
        print('   current.json: checksum/tries updated')


appupd = pathlib.Path(sys.argv[1])
builtin = pathlib.Path(sys.argv[2])
current_json = appupd / 'current.json'

# The built-in asar is used on the very first start (and after a full launcher
# update). Patch it too: its updates.js can then unpack package zips under Wine.
if builtin.is_file():
    try:
        status = patch_file(builtin)
        if status == 'patched':
            print('builtin app.asar: patched (Wine-safe unzip)')
        elif status == 'already':
            print('builtin app.asar: already patched')
    except Exception as exc:
        print(f'builtin app.asar: WARNING {exc}')

# The active small launcher update (0.5.x) is what boot.js actually loads.
if current_json.is_file():
    try:
        current = json.loads(current_json.read_text(encoding='utf-8'))
    except Exception:
        current = {}
    version = str(current.get('version') or '')
    asar = appupd / version / 'app.asar'
    if version and asar.is_file():
        try:
            status = patch_file(asar)
            if status == 'patched':
                print(f'launcher asar {version}: patched (Wine-safe unzip)')
            elif status == 'already':
                print(f'launcher asar {version}: already patched')
            else:
                print(f'launcher asar {version}: no unzip code found (nothing to patch)')
            sync_current(current_json, asar, status == 'patched')
        except Exception as exc:
            print(f'launcher asar {version}: WARNING {exc}')
    else:
        print(f'launcher asar: current.json points at {version or "(none)"}, archive missing')
else:
    print('launcher asar: no app-update yet (patched on the next start)')
PY
  then
    warn "the launcher asar patcher hit an unexpected error (Infinite Set-up may fail)"
  fi
}

# ---------------------------------------------------------------------------
# PowerShell on the Wine Windows PATH
# ---------------------------------------------------------------------------
ensure_path() {
  local cur
  cur="$(wine reg query 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' /v Path 2>/dev/null \
        | sed -n 's/.*REG_EXPAND_SZ[[:space:]]*//p' | tr -d '\r' | head -1 || true)"
  if [ -z "$cur" ]; then
    cur='C:\windows\system32;C:\windows;C:\windows\system32\wbem'
  fi
  if printf '%s' "$cur" | tr ';' '\n' | grep -Fxiq -- "$PS_WIN"; then
    return 0
  fi
  msg "Adding $PS_WIN to the Wine Windows PATH"
  wine reg add 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' \
    /v Path /t REG_EXPAND_SZ /d "$PS_WIN;$cur" /f >/dev/null
}

# ---------------------------------------------------------------------------
# Desktop entry / installed helper
# ---------------------------------------------------------------------------
install_shortcut() {
  if [ ! -f "$SELF" ]; then
    warn "this script is running from a pipe; the menu entry cannot be installed. Save it to a file and rerun."
    return 0
  fi

  mkdir -p "$BIN_DIR"
  if [ "$(readlink -f -- "$SELF" 2>/dev/null || printf '%s' "$SELF")" != "$(readlink -f -- "$BIN" 2>/dev/null || printf '%s' "$BIN")" ]; then
    install -m 755 "$SELF" "$BIN"
    info "helper installed: $BIN"
  fi

  local icon="wine"
  if [ -f "$PROGRAMS/resources/icon.png" ]; then
    mkdir -p "$ICON_DIR"
    cp -f "$PROGRAMS/resources/icon.png" "$ICON_DIR/$ICON_NAME.png"
    icon="$ICON_NAME"
  fi

  mkdir -p "$DESKTOP_DIR"
  cat > "$DESKTOP_DIR/dauntless-forever.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Dauntless Forever
Comment=Dauntless 1.14.7 and Infinite, through Wine
Exec=$BIN launch
TryExec=$BIN
Icon=$icon
Terminal=false
Categories=Game;
Keywords=Dauntless;Forever;Wine;
StartupNotify=true
StartupWMClass=dauntless forever.exe
EOF
  chmod 644 "$DESKTOP_DIR/dauntless-forever.desktop"
  info "menu entry: $DESKTOP_DIR/dauntless-forever.desktop"

  local desk
  desk="$(xdg-user-dir DESKTOP 2>/dev/null || true)"
  if [ -n "$desk" ] && [ -d "$desk" ]; then
    desk="$(readlink -f -- "$desk" 2>/dev/null || printf '%s' "$desk")"
  fi
  if [ -n "$desk" ] && [ -d "$desk" ] && [ "$desk" != "$HOME" ]; then
    cp -f "$DESKTOP_DIR/dauntless-forever.desktop" "$desk/dauntless-forever.desktop"
    chmod +x "$desk/dauntless-forever.desktop" 2>/dev/null || true
    info "desktop shortcut: $desk/dauntless-forever.desktop"
  fi

  adopt_wine_shortcuts

  have update-desktop-database && update-desktop-database "$DESKTOP_DIR" >/dev/null 2>&1 || true
  if have gtk-update-icon-cache; then
    gtk-update-icon-cache -q -t "$HOME/.local/share/icons/hicolor" >/dev/null 2>&1 || true
  fi
}

# Wine (or an older attempt) may have made a second "Dauntless Forever" menu
# entry that starts wine directly and skips the repair. Point it at this
# helper instead, so every shortcut applies the patches before launching.
adopt_wine_shortcuts() {
  local f
  for f in "$DESKTOP_DIR"/*.desktop "$HOME"/Dauntless*.desktop; do
    [ -f "$f" ] || continue
    [ "$f" = "$DESKTOP_DIR/dauntless-forever.desktop" ] && continue
    grep -q '^\[Desktop Entry\]' "$f" 2>/dev/null || continue
    grep -qi 'dauntless' "$f" 2>/dev/null || continue
    grep -q 'dauntless-forever-linux' "$f" 2>/dev/null && continue
    grep -q 'Dauntless Forever\.exe\|dauntless-forever' "$f" 2>/dev/null || continue

    cp -n -- "$f" "$f.orig" 2>/dev/null || true
    if python3 - "$f" "$BIN" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
launch = sys.argv[2]
t = p.read_text(encoding='utf-8')
t2 = re.sub(r'(?m)^Exec=.*$', 'Exec=' + launch + ' launch', t)
if re.search(r'(?m)^TryExec=', t2):
    t2 = re.sub(r'(?m)^TryExec=.*$', 'TryExec=' + launch, t2)
else:
    t2 = t2.rstrip('\n') + '\nTryExec=' + launch + '\n'
if t2 != t:
    p.write_text(t2, encoding='utf-8')
    sys.exit(0)
sys.exit(1)
PY
    then
      info "updated shortcut: $f"
    fi
  done
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
repair_all() {
  patch_scripts
  patch_asar
  ensure_path
  adopt_wine_shortcuts
}

launch_game() {
  resolve_data_root
  [ -f "$LAUNCHER" ] || die "the launcher is not installed; run: $0 install"

  if pgrep -f 'Dauntless Forever\.exe' >/dev/null 2>&1; then
    warn "the launcher is already running"
    return 0
  fi

  if [ -t 1 ] && [ -t 2 ]; then
    repair_all
  else
    mkdir -p "$LOG_DIR"
    { printf '\n=== %s launch\n' "$(date -Is)"; repair_all; } >>"$LOG" 2>&1 || true
  fi

  cd "$PROGRAMS"
  exec wine "$LAUNCHER"
}

cmd_install() {
  msg "Dauntless Forever on Linux"
  msg "Wine prefix: $WINEPREFIX"

  ensure_deps
  ensure_prefix
  ensure_dxvk
  ensure_powershell
  ensure_launcher
  resolve_data_root
  patch_scripts
  patch_asar
  ensure_path
  install_shortcut

  cat <<EOF

=============================================================================
 Installed. What to do in the launcher (it is a Windows app; these clicks
 are the only manual part):

   1. Let the launcher finish its FIRST start: it downloads newer launcher
      code and newer server files. Wait until the window is idle.
   2. CLOSE IT COMPLETELY, then start "Dauntless Forever" again from your
      app menu. The second start applies the Wine patches to the downloaded
      launcher code and server files. Do not skip this: the first start
      replaces the patched files.
   3. Pick "1.14.7 (tested)" -> Download. When the download finishes,
      CLOSE the launcher, start it again from the menu (that patches the
      downloaded files), then press Set up. If Set up still fails, close,
      reopen and press it again.
   4. Switch to "Infinite" -> Set up -> PLAY INFINITE. If the rating is low
      or hunts will not sync, close/reopen and press "Update Infinite".

 If anything stops working after a launcher/package update, run:
   $0 repair
 or just start the game from the menu entry (it repairs first).
=============================================================================
EOF

  if [ "$NO_LAUNCH" -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
    msg "Starting the launcher ..."
    launch_game
  fi
}

cmd_status() {
  resolve_data_root
  printf 'Dauntless Forever - Linux status\n\n'
  printf '  Wine prefix:      %s\n' "$WINEPREFIX"
  if have wine; then
    printf '  Wine:             %s\n' "$(wine --version 2>/dev/null | head -1 || echo unknown)"
  else
    printf '  Wine:             missing\n'
  fi
  printf '  Launcher:         '
  if [ -f "$LAUNCHER" ]; then printf 'installed\n'; else printf 'missing\n'; fi
  printf '  PowerShell:       '
  if [ -f "$PS_DIR/powershell.exe" ]; then
    if have wine && wine reg query 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' /v Path 2>/dev/null \
         | tr -d '\r' | grep -Fq "$PS_WIN"; then
      printf 'installed, on PATH\n'
    else
      printf 'installed, NOT on PATH\n'
    fi
  else
    printf 'missing\n'
  fi
  printf '  DXVK:             '
  if grep -qE '^dxvk' "$WINEPREFIX/winetricks.log" 2>/dev/null; then printf 'installed\n'; else printf 'missing\n'; fi
  printf '  Game data:        %s\n' "$DATA"

  local v d
  for v in 1.14.7 forever; do
    d="$DATA/versions/$v"
    if [ -d "$d" ]; then
      printf '  Version %-8s  installed' "$v"
      if [ "$v" = "forever" ]; then
        if [ -f "$d/tools/remote-hunts-1147.ps1" ] && grep -q 'DF-WINE-JSON' "$d/tools/remote-hunts-1147.ps1"; then
          printf ', online patches applied'
        else
          printf ', online patches MISSING'
        fi
      else
        if [ -f "$d/tools/common.ps1" ] && grep -q 'Get-DfServerPids' "$d/tools/common.ps1"; then
          printf ', Wine patches applied'
        else
          printf ', Wine patches MISSING'
        fi
      fi
      printf '\n'
    fi
  done
  [ -d "$DATA/versions/forever" ] || printf '  Version forever   not installed yet (Infinite Set-up)\n'
  [ -d "$DATA/versions/1.14.7" ] || printf '  Version 1.14.7    not installed yet\n'

  printf '  Launcher update:  '
  if [ -f "$DATA/app-update/current.json" ]; then
    local ver
    ver="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version","?"))' "$DATA/app-update/current.json" 2>/dev/null || echo '?')"
    printf '%s' "$ver"
    if [ -f "$DATA/app-update/$ver/app.asar" ] && grep -aq 'winecfg.exe' "$DATA/app-update/$ver/app.asar"; then
      printf ', asar patched'
    else
      printf ', asar NOT patched'
    fi
    printf '\n'
  else
    printf 'none yet\n'
  fi
  printf '\n'
}

cmd_uninstall() {
  local removed=0
  for f in "$DESKTOP_DIR/dauntless-forever.desktop" "$BIN" "$ICON_DIR/$ICON_NAME.png"; do
    if [ -e "$f" ]; then
      rm -f -- "$f"
      info "removed $f"
      removed=$((removed + 1))
    fi
  done
  local desk
  desk="$(xdg-user-dir DESKTOP 2>/dev/null || true)"
  if [ -n "$desk" ] && [ -d "$desk" ]; then
    desk="$(readlink -f -- "$desk" 2>/dev/null || printf '%s' "$desk")"
  fi
  if [ -n "$desk" ] && [ -d "$desk" ] && [ "$desk" != "$HOME" ] && [ -f "$desk/dauntless-forever.desktop" ]; then
    rm -f -- "$desk/dauntless-forever.desktop"
    info "removed $desk/dauntless-forever.desktop"
    removed=$((removed + 1))
  fi
  have update-desktop-database && update-desktop-database "$DESKTOP_DIR" >/dev/null 2>&1 || true
  if [ "$removed" -eq 0 ]; then
    info "nothing to remove"
  fi
  printf '\nThe Wine prefix, the launcher and your game data were left in place.\n'
  printf 'To remove those too: delete %s and %s\n' "$PROGRAMS" "$DATA"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
for arg in "$@"; do
  case "$arg" in
    install|repair|launch|status|uninstall) CMD="$arg" ;;
    --no-launch) NO_LAUNCH=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $arg (try --help)" ;;
  esac
done

if [ "$EUID" -eq 0 ]; then
  die "run this as your normal user, not root (sudo is used only for packages)"
fi

if [ "$CMD" = "install" ] && [ ! -f "$SELF" ]; then
  die "save this script to a file first (e.g. curl -LO ...), then run it: piping hides the installed menu entry"
fi

case "$CMD" in
  install)
    cmd_install
    ;;
  repair)
    ensure_prefix
    resolve_data_root
    repair_all
    ;;
  launch)
    launch_game
    ;;
  status)
    cmd_status
    ;;
  uninstall)
    cmd_uninstall
    ;;
esac
