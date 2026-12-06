#!/usr/bin/env bash
set -euo pipefail

AGY_DIR="${HOME}/.gemini/antigravity-cli"
TARGET_SCRIPT="${AGY_DIR}/statusline.sh"
SETTINGS_FILE="${AGY_DIR}/settings.json"
REPO_RAW="https://raw.githubusercontent.com/zzusec/agy-statusline/main/statusline.sh"

echo "==> Installing agy-statusline..."
mkdir -p "${AGY_DIR}"

SCRIPT_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

if [ -n "${SCRIPT_DIR}" ] && [ -f "${SCRIPT_DIR}/statusline.sh" ]; then
  cp "${SCRIPT_DIR}/statusline.sh" "${TARGET_SCRIPT}"
else
  curl -fsSL "${REPO_RAW}" -o "${TARGET_SCRIPT}"
fi
chmod +x "${TARGET_SCRIPT}"
rm -f "${AGY_DIR}/.statusline_unstacked_at"

if [ -f "${SETTINGS_FILE}" ] && [ ! -f "${SETTINGS_FILE}.bak_statusline" ]; then
  cp "${SETTINGS_FILE}" "${SETTINGS_FILE}.bak_statusline"
fi

python3 - "${SETTINGS_FILE}" <<'PY'
import json, os, sys

path = sys.argv[1]
cfg = {}
if os.path.isfile(path):
    with open(path, "r", encoding="utf-8-sig") as f:
        content = f.read().strip()
        if content:
            cfg = json.loads(content)

cfg["statusLine"] = {
    "type": "command",
    "command": "~/.gemini/antigravity-cli/statusline.sh",
    "enabled": True,
    "stack_with_default": False,
}

with open(path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(path, 0o600)
PY

echo "==> Installed successfully!"
echo "    Script:   ${TARGET_SCRIPT}"
echo "    Settings: ${SETTINGS_FILE}"
echo ""
echo "Tip: New 'agy' sessions enable it automatically."
echo "     In an already-open 'agy' session, run:"
echo "       /statusline ~/.gemini/antigravity-cli/statusline.sh"
