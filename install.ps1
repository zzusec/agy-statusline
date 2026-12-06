$ErrorActionPreference = "Stop"

$AgyDir = Join-Path $HOME ".gemini\antigravity-cli"
$TargetScript = Join-Path $AgyDir "statusline.py"
$SettingsFile = Join-Path $AgyDir "settings.json"
$RepoRaw = "https://raw.githubusercontent.com/zzusec/agy-statusline/main/statusline.sh"

Write-Host "==> Installing agy-statusline for Windows..."
New-Item -ItemType Directory -Force -Path $AgyDir | Out-Null

$LocalSource = if ($PSScriptRoot) { Join-Path $PSScriptRoot "statusline.sh" } else { "" }
if ($LocalSource -and (Test-Path $LocalSource)) {
    Copy-Item $LocalSource $TargetScript -Force
} else {
    Invoke-WebRequest -Uri $RepoRaw -UseBasicParsing -OutFile $TargetScript
}

if ((Test-Path $SettingsFile) -and -not (Test-Path "$SettingsFile.bak_statusline")) {
    Copy-Item $SettingsFile "$SettingsFile.bak_statusline" -Force
}

python -c @"
import json, os
p = r'''$SettingsFile'''
cfg = {}
if os.path.isfile(p):
    with open(p, 'r', encoding='utf-8-sig') as f:
        s = f.read().strip()
        if s:
            cfg = json.loads(s)
cfg['statusLine'] = {
    'type': 'command',
    'command': 'python ~/.gemini/antigravity-cli/statusline.py',
    'enabled': True,
    'stack_with_default': False,
}
with open(p, 'w', encoding='utf-8') as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write('\n')
"@

Write-Host "==> Installed successfully!"
Write-Host "    In an already-open 'agy' session, run: /statusline python ~/.gemini/antigravity-cli/statusline.py"
