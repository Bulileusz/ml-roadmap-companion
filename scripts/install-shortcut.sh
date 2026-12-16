#!/usr/bin/env bash
# Skrót "ML Roadmap" na pulpicie i w menu Start Windows.
#
#   scripts/install-shortcut.sh          załóż albo odśwież skrót
#   scripts/install-shortcut.sh remove   usuń skrót i ikonę
#
# Skrót woła scripts/app.sh przez wslg.exe - program, którym WSL odpala
# aplikacje bez okna konsoli. Zwykłe wsl.exe zostawiałoby na pasku czarne okno
# terminala na cały czas działania serwera.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
POWERSHELL="/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
WSLG="/mnt/c/Program Files/WSL/wslg.exe"

if [[ -z "${WSL_DISTRO_NAME:-}" || ! -e "$POWERSHELL" ]]; then
  echo "Skrót ma sens tylko w WSL pod Windows." >&2
  exit 1
fi
if [[ ! -e "$WSLG" ]]; then
  echo "Brak wslg.exe - zaktualizuj WSL poleceniem 'wsl --update' w Windows." >&2
  exit 1
fi
if [[ "$ROOT" =~ [[:space:]] ]]; then
  echo "Ścieżka repo zawiera spację - skrót nie przekaże jej poprawnie." >&2
  exit 1
fi

# Wartości jadą do PowerShella zmiennymi środowiskowymi (WSLENV), a nie
# wklejone w tekst skryptu: nie trzeba ich wtedy cytować na dwa sposoby naraz.
export MLR_ACTION="${1:-install}"
export MLR_DISTRO="$WSL_DISTRO_NAME"
export MLR_SCRIPT="$ROOT/scripts/app.sh"
MLR_ICON="$(wslpath -w "$ROOT/frontend/public/favicon.ico")"
MLR_WSLG="$(wslpath -w "$WSLG")"
export MLR_ICON MLR_WSLG
export WSLENV="${WSLENV:+$WSLENV:}MLR_ACTION:MLR_DISTRO:MLR_SCRIPT:MLR_ICON:MLR_WSLG"

# Komunikaty w PowerShellu bez polskich znaków: jego wyjście idzie w stronie
# kodowej konsoli i ogonki wracają jako krzaki.
ps_script="$(
  cat <<'PS1'
$ErrorActionPreference = 'Stop'
# Bez tego PowerShell dopisuje do wyjscia pasek postepu ladowania modulow
# jako XML - kilkaset znakow smieci przed wlasciwym komunikatem.
$ProgressPreference = 'SilentlyContinue'

$appDir = Join-Path $env:LOCALAPPDATA 'ml-roadmap'
$icon = Join-Path $appDir 'ml-roadmap.ico'
$links = @(
  (Join-Path ([Environment]::GetFolderPath('Desktop')) 'ML Roadmap.lnk'),
  (Join-Path ([Environment]::GetFolderPath('Programs')) 'ML Roadmap.lnk')
)

if ($env:MLR_ACTION -eq 'remove') {
  foreach ($path in $links) {
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path; 'usuniety: ' + $path }
  }
  if (Test-Path -LiteralPath $icon) { Remove-Item -LiteralPath $icon }
  if ((Test-Path -LiteralPath $appDir) -and -not (Get-ChildItem -LiteralPath $appDir)) {
    Remove-Item -LiteralPath $appDir
  }
  exit 0
}

# Ikona kopiowana na dysk Windows: skrot wskazujacy na \\wsl.localhost traci
# ja, gdy WSL spi - czyli dokladnie wtedy, gdy sie na niego patrzy.
New-Item -ItemType Directory -Force -Path $appDir | Out-Null
Copy-Item -Force -LiteralPath $env:MLR_ICON -Destination $icon

$shell = New-Object -ComObject WScript.Shell
foreach ($path in $links) {
  $lnk = $shell.CreateShortcut($path)
  $lnk.TargetPath = $env:MLR_WSLG
  $lnk.Arguments = '-d ' + $env:MLR_DISTRO + ' --cd "~" -- ' + $env:MLR_SCRIPT
  $lnk.WorkingDirectory = $env:USERPROFILE
  $lnk.IconLocation = $icon
  $lnk.Description = 'ML Roadmap Companion'
  $lnk.Save()
  'skrot: ' + $path
}
PS1
)"

# -EncodedCommand, a nie skrypt na standardowym wejściu: PowerShell czytający
# z stdin po cichu pomija blok, po którym nie ma już pustej linii - pętla
# zakładająca skróty nie wykonałaby się wcale, a kod wyjścia i tak byłby 0.
# Z /mnt/c, bo program Windows odpalony z katalogu WSL dostaje ścieżkę UNC jako
# katalog roboczy.
cd /mnt/c
"$POWERSHELL" -NoProfile -NonInteractive -EncodedCommand \
  "$(printf '%s' "$ps_script" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)" |
  tr -d '\r'
