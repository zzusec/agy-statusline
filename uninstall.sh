#!/usr/bin/env bash
set -euo pipefail

AGY_DIR="${HOME}/.gemini/antigravity-cli"
TARGET_SCRIPT="${AGY_DIR}/statusline.sh"
SETTINGS_FILE="${AGY_DIR}/settings.json"

echo "==> Uninstalling agy-statusline..."

rm -f "${TARGET_SCRIPT}" "${AGY_DIR}/.statusline_unstacked_at"
python3 - <<'PY' 2>/dev/null || true
import os, tempfile
uid = getattr(os, "getuid", lambda: 0)()
for d in {tempfile.gettempdir(), "/tmp"}:
    p = os.path.join(d, f"agy_ctx_status_{uid}.json")
    if os.path.isfile(p):
        os.remove(p)
PY

if [ -f "${SETTINGS_FILE}" ]; then
  python3 - "${SETTINGS_FILE}" <<'PY'
import json, os, sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8-sig") as f:
    cfg = json.load(f)

sl = cfg.get("statusLine")
if isinstance(sl, dict) and "statusline.sh" in str(sl.get("command", "")):
    cfg.pop("statusLine", None)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
        f.write("\n")
PY
fi

echo "==> Uninstalled cleanly. In open 'agy' sessions, run: /statusline delete"
