#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""agy-statusline: Zero-inflation real-time context & compaction monitor for Antigravity CLI.

Reads the authoritative server-pushed CheckpointConfig.max_context_tokens directly
from ~/.gemini/antigravity-cli/conversations/<conversation_id>.db (Protobuf wire fields:
gen_metadata f1.f9.f10.f4 and executor_metadata f10.f2.f5), so any backend limit
change (e.g. 256K -> 512K -> 900K -> 1M) is reflected automatically on Turn 1
without hardcoding model limits.
"""

import glob
import json
import os
import re
import sqlite3
import sys
import tempfile
import unicodedata
from urllib.parse import quote


_ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
_MIN_SPLIT_GAP = 8
_TRANSCRIPT_CACHE_VER = 4
_MAX_PROJ_SCORE = 24.0

_HOME_NORM = os.path.expanduser("~").replace("\\", "/").rstrip("/")
_USER_REQ_RE = re.compile(r"<USER_REQUEST>(.*?)</USER_REQUEST>", re.DOTALL)
_BARE_TOKEN_RE = re.compile(r"[A-Za-z0-9\u4e00-\u9fff][A-Za-z0-9._\u4e00-\u9fff-]{2,48}")
_MD_LINK_RE = re.compile(r"\[([^\]]+)\]\([^)]+\)")
_XML_TAG_RE = re.compile(r"</?[A-Za-z_][A-Za-z0-9_-]*[^>]*>")
_URL_RE = re.compile(r"https?://\S+")
_RAW_PATH_STRIP_RE = re.compile(
    r"(?:file://)?(?:/Users/[^\s,，。：:;；\"'`\])}]+|~/[^\s,，。：:;；\"'`\])}]+|/Volumes/[^\s,，。：:;；\"'`\])}]+|/mnt/[^\s,，。：:;；\"'`\])}]+|[A-Za-z]:[\\/][^\s,，。：:;；\"'`\])}]+)"
)
_BOILERPLATE_PREFIX_RE = re.compile(
    r"^(?:本项目是\s*[A-Za-z0-9._-]*|该项目(?:仓库)?(?:中|里|内)?|目前(?:发现)?(?:一个|有个)?(?:很|非常)?(?:严重的)?问题|我(?:现在|目前|其实|经常)?(?:发现|遇到|希望|想要|觉得)?|请?(?:帮我|麻烦你?|帮忙)(?:看看|解决|修复|实现|处理|检查|分析|排查)?|或者|尽快)\s*"
)
_SHORT_REPLY_IGNORE = frozenset({
    "继续", "jixu", "continue", "好的", "好", "收到", "可以", "行", "要",
    "ok", "okay", "yes", "no", "嗯", "对", "是的", "确认", "同意",
})
_GENERIC_STEP_KEYWORDS = (
    "提交代码", "代码提交", "推送到", "远端仓库", "GitHub 仓库", "更新文档",
    "更新变更日志", "CHANGELOG", "回归测试", "全平台回归", "冒烟测试", "实测验收",
    "端到端自测", "自测", "会话验收", "验收", "本机安装", "编译并安装",
    "构建安装", "正式包", "发布 GitHub",
)

_IGNORE_DIRS = frozenset({
    "Library", "Desktop", "Downloads", "Documents", "Pictures", "Movies",
    "Music", "Public", "Applications", "Virtual Machines.localized",
    "Parallels", "OrbStack", "go", "bin", "tmp", "temp", "scratch",
    "node_modules", "vendor", "AppData", "Contacts", "Favorites", "Links",
    "Saved Games", "Searches", "Videos", "OneDrive", "Users", "Windows",
    "Program Files", "Program Files (x86)", "ProgramData", "System",
})

_CONTAINER_DIRS = frozenset({
    "projects", "project", "workspace", "workspaces", "code", "repos",
    "repo", "src", "dev", "work", "github", "git",
})

_TOKEN_STOPWORDS = frozenset({
    "git", "src", "bin", "doc", "docs", "app", "apps", "mac", "macos",
    "web", "api", "cli", "test", "tests", "main", "dev", "tmp", "run",
    "build", "dist", "node", "python", "rust", "swift", "http", "https",
})

_WRITE_TOOLS = frozenset({
    "edit_file", "write_file", "replace_file_content", "multi_replace_file_content",
})

_SEG_CHARS = r"A-Za-z0-9._\u4e00-\u9fff-"
_PATH_SCAN_RE = re.compile(
    (
        r"(?:" + re.escape(_HOME_NORM) + r"|~)/"
        + r"([" + _SEG_CHARS + r"]+)(?:/([" + _SEG_CHARS + r"]+))?"
        if _HOME_NORM
        else r"~/([A-Za-z0-9._\u4e00-\u9fff-]+)(?:/([A-Za-z0-9._\u4e00-\u9fff-]+))?"
    )
    + r"|/Volumes/([^/\s\"'`]+)/([" + _SEG_CHARS + r"]+)(?:/([" + _SEG_CHARS + r"]+))?"
    + r"|/mnt/([^/\s\"'`]+)/([" + _SEG_CHARS + r"]+)(?:/([" + _SEG_CHARS + r"]+))?"
    + r"|(?:^|[\s\"'`=])([A-Za-z]:)/([" + _SEG_CHARS + r"]+)(?:/([" + _SEG_CHARS + r"]+))?"
)

_PCT_COLOR_STOPS = (
    (18.0, (136, 141, 152)),  # Matches muted DIM label gray
    (45.0, (166, 172, 184)),  # Soft slate gray
    (70.0, (198, 204, 215)),  # Clear silver-gray
    (88.0, (225, 230, 238)),  # Crisp snow-white
    (100.0, (244, 246, 250)), # Full bright neutral white
)


def visible_width(text):
    """Calculates terminal column display width ignoring ANSI SGR codes."""
    clean = _ANSI_RE.sub("", text or "")
    width = 0
    for ch in clean:
        if unicodedata.combining(ch) or ord(ch) < 32:
            continue
        if unicodedata.east_asian_width(ch) in ("W", "F"):
            width += 2
        else:
            width += 1
    return width


def truncate_visible(text, max_cols):
    """Truncates plain text to max_cols terminal columns with an ellipsis."""
    if max_cols <= 1 or visible_width(text) <= max_cols:
        return text
    limit = max_cols - 1
    out = []
    used = 0
    for ch in text:
        if unicodedata.combining(ch) or ord(ch) < 32:
            continue
        w = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        if used + w > limit:
            break
        out.append(ch)
        used += w
    return "".join(out) + "…"


def _check_dir_git(path, dir_cache):
    cached = dir_cache.get(path)
    if cached is not None:
        return cached
    isdir = os.path.isdir(path)
    hasgit = isdir and os.path.exists(os.path.join(path, ".git"))
    res = (isdir, hasgit)
    dir_cache[path] = res
    return res


def _resolve_root_pair(base_root, first, second, dir_cache):
    if not first or first.startswith(".") or first in _IGNORE_DIRS:
        return None
    p1 = os.path.join(base_root, first)
    isdir1, hasgit1 = _check_dir_git(p1, dir_cache)
    if not isdir1:
        return None
    if (
        not hasgit1
        and first.lower() in _CONTAINER_DIRS
        and second
        and not second.startswith(".")
        and second not in _IGNORE_DIRS
    ):
        p2 = os.path.join(p1, second)
        isdir2, hasgit2 = _check_dir_git(p2, dir_cache)
        if isdir2:
            return second, hasgit2
    return first, hasgit1


def _extract_projects_from_text(text, dir_cache, allow_bare_tokens=False):
    if not text:
        return {}
    norm = text.replace("\\\\", "/").replace("\\", "/")
    found = {}
    for m in _PATH_SCAN_RE.finditer(norm):
        cand = None
        if m.group(1):
            cand = _resolve_root_pair(_HOME_NORM, m.group(1), m.group(2), dir_cache)
        elif m.group(3):
            vroot = os.path.join("/Volumes", m.group(3))
            cand = _resolve_root_pair(vroot, m.group(4), m.group(5), dir_cache)
        elif m.group(6):
            mroot = os.path.join("/mnt", m.group(6))
            cand = _resolve_root_pair(mroot, m.group(7), m.group(8), dir_cache)
        elif m.group(9):
            droot = m.group(9) + "/"
            if not (_HOME_NORM and _HOME_NORM.lower().startswith(droot.lower())):
                cand = _resolve_root_pair(droot, m.group(10), m.group(11), dir_cache)
        if cand:
            name, hasgit = cand
            found[name] = found.get(name, False) or hasgit

    if not found and allow_bare_tokens and _HOME_NORM:
        for tm in _BARE_TOKEN_RE.finditer(text):
            tok = tm.group(0)
            if tok.startswith(".") or tok.lower() in _TOKEN_STOPWORDS or tok in _IGNORE_DIRS:
                continue
            p = os.path.join(_HOME_NORM, tok)
            _, hasgit = _check_dir_git(p, dir_cache)
            if hasgit:
                try:
                    if os.path.basename(os.path.realpath(p)) == tok:
                        found[tok] = True
                except Exception:
                    found[tok] = True
    return found


def _project_from_dir(raw_dir, dir_cache):
    """Resolves project name from a launch/workspace directory; ignores bare $HOME or temp/system roots."""
    if not raw_dir or not isinstance(raw_dir, str):
        return "", False
    s = raw_dir.strip()
    if s.startswith("file://"):
        s = s[7:]
    s = os.path.expanduser(s)
    if not s:
        return "", False
    norm = os.path.abspath(s).replace("\\", "/").rstrip("/")
    if not norm or re.fullmatch(r"[A-Za-z]:", norm):
        return "", False

    tmp_norm = os.path.abspath(tempfile.gettempdir()).replace("\\", "/").rstrip("/")
    low = norm.lower()
    if (
        (_HOME_NORM and low == _HOME_NORM.lower())
        or (tmp_norm and (low == tmp_norm.lower() or low.startswith(tmp_norm.lower() + "/")))
        or low in ("/users", "/home", "/volumes", "/mnt", "/tmp", "/private/tmp", "/var")
        or low.startswith(("/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"))
    ):
        return "", False

    if _HOME_NORM and low.startswith(_HOME_NORM.lower() + "/"):
        rel = norm[len(_HOME_NORM) + 1 :].split("/")
        if not rel or not rel[0] or rel[0].startswith(".") or rel[0] in _IGNORE_DIRS:
            return "", False
        stop_root = _HOME_NORM
    elif norm.startswith("/Volumes/"):
        parts = norm[len("/Volumes/") :].split("/")
        if len(parts) < 2 or not parts[1] or parts[1].startswith(".") or parts[1] in _IGNORE_DIRS:
            return "", False
        stop_root = "/Volumes/" + parts[0]
    elif norm.startswith("/mnt/"):
        parts = norm[len("/mnt/") :].split("/")
        if len(parts) < 2 or not parts[1] or parts[1].startswith(".") or parts[1] in _IGNORE_DIRS:
            return "", False
        stop_root = "/mnt/" + parts[0]
    else:
        m_drv = re.match(r"^([A-Za-z]:)/", norm)
        stop_root = m_drv.group(1) if m_drv else ""

    # Walk ancestors strictly below stop_root to find outermost .git repository (handles monorepos & worktrees)
    cur = norm
    outer_git = ""
    while cur and cur.lower() != stop_root.lower():
        parent = os.path.dirname(cur).replace("\\", "/").rstrip("/")
        if parent == cur:
            break
        parts_cur = cur.split("/")
        if "node_modules" not in parts_cur and "vendor" not in parts_cur:
            _, hasgit = _check_dir_git(cur, dir_cache)
            if hasgit:
                outer_git = os.path.basename(cur)
        if not stop_root and parent in ("", "/"):
            break
        cur = parent

    if outer_git:
        return outer_git, True

    if stop_root and norm.lower().startswith(stop_root.lower() + "/"):
        segs = norm[len(stop_root) + 1 :].split("/")
        cand = _resolve_root_pair(stop_root, segs[0], segs[1] if len(segs) > 1 else None, dir_cache)
        if cand:
            return cand

    base = os.path.basename(norm)
    if base and not base.startswith(".") and base not in _IGNORE_DIRS:
        return base, False
    return "", False


def resolve_project_label(data, t_stats, dir_cache):
    """Determines the active project label for this agy session."""
    toggle = (os.environ.get("AGY_STATUSLINE_PROJECT") or "").strip().lower()
    if toggle in ("0", "off", "false", "no"):
        return ""
    manual = (os.environ.get("AGY_PROJECT") or "").strip()
    if manual:
        return manual

    dir_candidates = []
    ws = data.get("workspace")
    if isinstance(ws, dict):
        dir_candidates.extend((ws.get("project_dir"), ws.get("current_dir")))
    elif isinstance(ws, str):
        dir_candidates.append(ws)

    ws_paths = data.get("workspace_paths") or data.get("workspacePaths")
    if isinstance(ws_paths, list):
        dir_candidates.extend(p for p in ws_paths if isinstance(p, str))

    dir_candidates.append(data.get("cwd"))
    try:
        dir_candidates.append(os.getcwd())
    except Exception:
        pass

    cwd_proj = ""
    for cand in dir_candidates:
        name, _ = _project_from_dir(cand, dir_cache)
        if name:
            cwd_proj = name
            break

    scores = dict((t_stats or {}).get("proj_scores") or {})
    last_proj = (t_stats or {}).get("last_proj") or ""
    if cwd_proj and cwd_proj not in scores:
        scores[cwd_proj] = 14.0
        if not last_proj:
            last_proj = cwd_proj

    if not scores:
        return cwd_proj

    best_name, _ = max(
        scores.items(),
        key=lambda kv: (round(kv[1], 3), 1 if kv[0] == last_proj else 0),
    )
    return best_name


def _clean_task_clause(clause):
    s = (clause or "").strip(" \t\r\n，,。！？!?：:;；、-—·`'\"“”‘’()（）[]【】")
    for _ in range(3):
        nxt = _BOILERPLATE_PREFIX_RE.sub("", s).strip(
            " \t\r\n，,。！？!?：:;；、-—·`'\"“”‘’()（）[]【】"
        )
        if nxt == s:
            break
        s = nxt
    return s


def _extract_user_task_summary(raw_text):
    """Extracts a concise, path-free task summary from a substantive user prompt."""
    if not raw_text:
        return ""
    s = raw_text.strip()
    if s.startswith("/") and " " not in s.splitlines()[0]:
        return ""
    s = _MD_LINK_RE.sub(r"\1", s)
    s = _XML_TAG_RE.sub(" ", s)
    s = _URL_RE.sub(" ", s)
    s = _RAW_PATH_STRIP_RE.sub(" ", s)
    s = re.sub(r"`([^`]{1,40})`", r"\1", s)

    clauses = re.split(r"[。！？!?\r\n；;，,]+", s)
    for cl in clauses:
        cleaned = re.sub(r"\s+", " ", _clean_task_clause(cl)).strip()
        if not cleaned or cleaned.lower() in _SHORT_REPLY_IGNORE:
            continue
        if visible_width(cleaned) >= 6:
            return cleaned
    whole = re.sub(r"\s+", " ", _clean_task_clause(s)).strip()
    if whole and whole.lower() not in _SHORT_REPLY_IGNORE and visible_width(whole) >= 6:
        return whole
    return ""


def _pick_step_task_summary(steps):
    """Selects the most informative active/core feature step from update_steps."""
    if not isinstance(steps, list) or not steps:
        return ""
    valid = [
        (str(it.get("title") or "").strip(), str(it.get("status") or "").strip())
        for it in steps
        if isinstance(it, dict) and str(it.get("title") or "").strip()
    ]
    if not valid:
        return ""

    def is_generic(title):
        return any(kw in title for kw in _GENERIC_STEP_KEYWORDS)

    # 1. Active in_progress non-generic step
    for title, st in valid:
        if st == "in_progress" and not is_generic(title):
            return title

    # 2. Core non-generic step (prefer implementation/fix step over initial "排查/盘点" when done)
    non_generic = [t for t, _ in valid if not is_generic(t)]
    if non_generic:
        impl = [
            t for t in non_generic if not t.startswith(("排查", "盘点", "检查", "定位", "阅读"))
        ]
        pool = impl if impl else non_generic
        return pool[-1] if len(pool) > 1 else pool[0]

    return valid[0][0]


def resolve_task_label(data, t_stats, proj_label):
    """Determines the concise task summary shown beside the project pill."""
    toggle = (os.environ.get("AGY_STATUSLINE_TASK") or "").strip().lower()
    if toggle in ("0", "off", "false", "no"):
        return ""
    manual = (os.environ.get("AGY_TASK") or "").strip()
    if manual:
        return manual

    raw = str((t_stats or {}).get("task_summary") or "").strip()
    if not raw:
        conv_title = str(data.get("conversation_title") or "").strip()
        if conv_title:
            raw = _clean_task_clause(conv_title)
    if not raw:
        return ""

    if proj_label:
        strip_proj_re = re.compile(
            r"^(?:在\s*)?" + re.escape(proj_label) + r"(?:\s*(?:项目|仓库)?(?:中|里|内|的|上))?\s*",
            re.IGNORECASE,
        )
        stripped = _clean_task_clause(strip_proj_re.sub("", raw))
        if stripped:
            raw = stripped
        elif raw.lower() == proj_label.lower():
            return ""
    return raw


def fmt_tok(n):
    n = int(n or 0)
    if n >= 1000000:
        val = n / 1048576.0 if n % 1048576 == 0 else n / 1000000.0
        s = "{:.1f}".format(val)
        return (s[:-2] if s.endswith(".0") else s) + "M"
    if n >= 1000:
        s = "{:.1f}".format(n / 1000.0)
        return (s[:-2] if s.endswith(".0") else s) + "K"
    return str(n)


def pct_ansi_style(pct, dim_code="\033[2m", bold_code="\033[1m"):
    """Returns calm monochrome ANSI style: muted DIM gray at low %, deepening to crisp bright white."""
    p = max(0.0, min(100.0, float(pct or 0.0)))
    if os.environ.get("NO_COLOR"):
        return bold_code if p >= 75.0 else dim_code
    if p < 18.0:
        return dim_code

    rgb = _PCT_COLOR_STOPS[-1][1]
    for i in range(len(_PCT_COLOR_STOPS) - 1):
        p0, c0 = _PCT_COLOR_STOPS[i]
        p1, c1 = _PCT_COLOR_STOPS[i + 1]
        if p <= p1:
            t = 0.0 if p1 == p0 else (p - p0) / (p1 - p0)
            rgb = (
                int(round(c0[0] + (c1[0] - c0[0]) * t)),
                int(round(c0[1] + (c1[1] - c0[1]) * t)),
                int(round(c0[2] + (c1[2] - c0[2]) * t)),
            )
            break

    fg = "\033[38;2;{};{};{}m".format(rgb[0], rgb[1], rgb[2])
    return (bold_code + fg) if p >= 75.0 else fg


# ─── Minimal Protobuf Wire Decoder (Zero External Dependencies) ──────────────
def _decode_varint(buf, o):
    res = 0
    shift = 0
    n = len(buf)
    while o < n:
        b = buf[o]
        o += 1
        res |= (b & 0x7F) << shift
        if not (b & 0x80):
            return res, o
        shift += 7
    return None, o


def _pb_get_sub(buf, field_num):
    if not buf:
        return None
    o = 0
    n = len(buf)
    while o < n:
        tag, o = _decode_varint(buf, o)
        if tag is None:
            break
        fn = tag >> 3
        wire = tag & 7
        if wire == 0:
            _, o = _decode_varint(buf, o)
        elif wire == 2:
            ln, o = _decode_varint(buf, o)
            if ln is None or o + ln > n:
                break
            if fn == field_num:
                return buf[o : o + ln]
            o += ln
        elif wire == 1:
            o += 8
        elif wire == 5:
            o += 4
        else:
            break
    return None


def _pb_get_varint(buf, field_num):
    if not buf:
        return None
    o = 0
    n = len(buf)
    while o < n:
        tag, o = _decode_varint(buf, o)
        if tag is None:
            break
        fn = tag >> 3
        wire = tag & 7
        if wire == 0:
            v, o = _decode_varint(buf, o)
            if fn == field_num:
                return v
        elif wire == 2:
            ln, o = _decode_varint(buf, o)
            if ln is None or o + ln > n:
                break
            o += ln
        elif wire == 1:
            o += 8
        elif wire == 5:
            o += 4
        else:
            break
    return None


def _sqlite_ro_uri(db_path):
    norm = os.path.abspath(db_path).replace("\\", "/")
    if not norm.startswith("/"):
        norm = "/" + norm
    return "file:{}?mode=ro".format(quote(norm, safe="/:"))


def _extract_limit_from_db(db_path):
    """Reads server-pushed CheckpointConfig.max_context_tokens from conversation SQLite DB."""
    if not db_path or not os.path.isfile(db_path):
        return None
    conn = None
    try:
        conn = sqlite3.connect(_sqlite_ro_uri(db_path), uri=True, timeout=0.15)
        # 1. Latest generation metadata (f1.f9.f10.f4) reflects active turn's live limit
        row = conn.execute("SELECT data FROM gen_metadata ORDER BY idx DESC LIMIT 1").fetchone()
        if row and row[0]:
            b = _pb_get_sub(row[0], 1)
            b = _pb_get_sub(b, 9)
            b = _pb_get_sub(b, 10)
            lim = _pb_get_varint(b, 4)
            if lim and 16000 <= lim <= 10000000:
                return int(lim)
        # 2. Executor CascadeConfig.CheckpointConfig.max_context_tokens (f10.f2.f5)
        erow = conn.execute("SELECT data FROM executor_metadata ORDER BY idx DESC LIMIT 1").fetchone()
        if erow and erow[0]:
            b = _pb_get_sub(erow[0], 10)
            b = _pb_get_sub(b, 2)
            lim = _pb_get_varint(b, 5)
            if lim and 16000 <= lim <= 10000000:
                return int(lim)
    except Exception:
        return None
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass
    return None


def resolve_server_compaction_limit(conv_id, t_path, cache):
    """Resolves live server compaction limit for active conversation (with WAL-aware cache)."""
    base_dir = os.path.expanduser("~/.gemini/antigravity-cli")
    if t_path:
        expanded = os.path.expanduser(t_path).replace("\\", "/")
        marker = "/brain/"
        pos = expanded.find(marker)
        if pos > 0:
            base_dir = expanded[:pos]
            if not conv_id:
                rest = expanded[pos + len(marker) :]
                conv_id = rest.split("/")[0]

    conv_dir = os.path.join(base_dir, "conversations")
    db_path = os.path.join(conv_dir, "{}.db".format(conv_id)) if conv_id else ""

    if db_path and os.path.isfile(db_path):
        try:
            db_sz = os.path.getsize(db_path)
            wal_path = db_path + "-wal"
            wal_sz = os.path.getsize(wal_path) if os.path.isfile(wal_path) else 0
            sig = "{}:{}".format(db_sz, wal_sz)
        except Exception:
            sig = ""

        db_cache = cache.setdefault("_db_limits", {})
        cached = db_cache.get(db_path)
        if isinstance(cached, dict) and cached.get("sig") == sig and cached.get("limit"):
            return int(cached["limit"]), True

        lim = _extract_limit_from_db(db_path)
        if lim:
            if len(db_cache) > 16 and db_path not in db_cache:
                db_cache.pop(next(iter(db_cache)), None)
            db_cache[db_path] = {"sig": sig, "limit": lim}
            cache["_last_known_limit"] = lim
            return lim, True

    # Brand-new session before Turn 1: inherit most recent conversation DB's server limit
    if cache.get("_last_known_limit"):
        return int(cache["_last_known_limit"]), False

    if os.path.isdir(conv_dir):
        try:
            dbs = sorted(
                glob.glob(os.path.join(conv_dir, "*.db")),
                key=os.path.getmtime,
                reverse=True,
            )[:5]
            for cand in dbs:
                lim = _extract_limit_from_db(cand)
                if lim:
                    cache["_last_known_limit"] = lim
                    return lim, False
        except Exception:
            pass

    return 512000, False


def _cache_path():
    uid = getattr(os, "getuid", lambda: 0)()
    return os.path.join(tempfile.gettempdir(), "agy_ctx_status_{}.json".format(uid))


def load_cache():
    cache_file = _cache_path()
    try:
        if os.path.isfile(cache_file):
            with open(cache_file, "r", encoding="utf-8") as cf:
                return cache_file, (json.load(cf) or {})
    except Exception:
        pass
    return cache_file, {}


def save_cache(cache_file, cache):
    try:
        tmp_file = "{}.{}".format(cache_file, os.getpid())
        with open(tmp_file, "w", encoding="utf-8") as cf:
            json.dump(cache, cf)
        os.replace(tmp_file, cache_file)
    except Exception:
        pass


def resolve_transcript_path(t_path, conv_id):
    """Resolves actual transcript.jsonl path on disk (handles antigravity vs antigravity-cli paths)."""
    if t_path:
        expanded = os.path.expanduser(t_path)
        if os.path.isfile(expanded):
            return expanded
        norm_exp = expanded.replace("\\", "/")
        if "/.gemini/antigravity/brain/" in norm_exp:
            alt = norm_exp.replace(
                "/.gemini/antigravity/brain/", "/.gemini/antigravity-cli/brain/"
            )
            if os.path.isfile(alt):
                return alt
    cid = (conv_id or os.environ.get("ANTIGRAVITY_CONVERSATION_ID") or "").strip()
    if cid and "/" not in cid and "\\" not in cid:
        for sub in ("antigravity-cli", "antigravity"):
            cand = os.path.expanduser(
                "~/.gemini/{}/brain/{}/.system_generated/logs/transcript.jsonl".format(
                    sub, cid
                )
            )
            if os.path.isfile(cand):
                return cand
    return ""


def scan_transcript_incremental(t_path, cache, dir_cache=None):
    """Incrementally scans transcript.jsonl for checkpoints, peak context, last turn, and active project."""
    if not t_path:
        return None
    t_path = os.path.expanduser(t_path)
    if not os.path.isfile(t_path):
        return None

    try:
        st = os.stat(t_path)
        f_ino = int(getattr(st, "st_ino", 0))
        f_size = int(st.st_size)
    except Exception:
        return None

    if dir_cache is None:
        dir_cache = {}

    t_map = cache.setdefault("_transcripts", {})
    entry = t_map.get(t_path)
    if (
        isinstance(entry, dict)
        and entry.get("ver") == _TRANSCRIPT_CACHE_VER
        and entry.get("ino") == f_ino
        and isinstance(entry.get("offset"), int)
        and 0 <= entry["offset"] <= f_size
    ):
        offset = entry["offset"]
        ckpts = int(entry.get("ckpts") or 0)
        peak_ctx = int(entry.get("peak_ctx") or 0)
        tot_out = int(entry.get("tot_out") or 0)
        last_turn = entry.get("last_turn")
        proj_scores = {
            str(k): float(v)
            for k, v in (entry.get("proj_scores") or {}).items()
            if isinstance(k, str) and isinstance(v, (int, float))
        }
        last_proj = str(entry.get("last_proj") or "")
        task_summary = str(entry.get("task_summary") or "")
    else:
        offset = 0
        ckpts = 0
        peak_ctx = 0
        tot_out = 0
        last_turn = None
        proj_scores = {}
        last_proj = ""
        task_summary = ""

    if offset < f_size:
        try:
            with open(t_path, "rb") as f:
                f.seek(offset)
                raw_bytes = f.read()
            last_nl = raw_bytes.rfind(b"\n")
            if last_nl >= 0:
                chunk = raw_bytes[: last_nl + 1]
                offset += last_nl + 1
                for bline in chunk.splitlines():
                    if b'"CHECKPOINT"' in bline:
                        try:
                            obj = json.loads(bline.decode("utf-8", "ignore"))
                            if obj.get("type") == "CHECKPOINT":
                                ckpts += 1
                        except Exception:
                            pass
                    elif b'"USER_INPUT"' in bline:
                        try:
                            obj = json.loads(bline.decode("utf-8", "ignore"))
                        except Exception:
                            continue
                        if obj.get("type") == "USER_INPUT":
                            raw_cnt = obj.get("content")
                            txt = (
                                raw_cnt
                                if isinstance(raw_cnt, str)
                                else json.dumps(raw_cnt, ensure_ascii=False)
                            )
                            m_req = _USER_REQ_RE.search(txt)
                            if m_req:
                                txt = m_req.group(1)
                            u_task = _extract_user_task_summary(txt)
                            if u_task:
                                task_summary = u_task
                            hits = _extract_projects_from_text(
                                txt, dir_cache, allow_bare_tokens=True
                            )
                            if hits:
                                for k in list(proj_scores.keys()):
                                    proj_scores[k] *= 0.60
                                for name, hasgit in hits.items():
                                    w = 15.0 if hasgit else 10.0
                                    proj_scores[name] = min(
                                        _MAX_PROJ_SCORE, proj_scores.get(name, 0.0) + w
                                    )
                                    last_proj = name
                                proj_scores = {
                                    k: round(v, 3) for k, v in proj_scores.items() if v >= 0.5
                                }
                    elif b'"PLANNER_RESPONSE"' in bline and (
                        b'"input_tokens"' in bline or b'"tool_calls"' in bline
                    ):
                        try:
                            obj = json.loads(bline.decode("utf-8", "ignore"))
                        except Exception:
                            continue
                        if obj.get("type") == "PLANNER_RESPONSE":
                            if isinstance(obj.get("input_tokens"), int):
                                inp = int(obj.get("input_tokens") or 0)
                                c_read = int(obj.get("cache_read_tokens") or 0)
                                c_create = int(obj.get("cache_creation_tokens") or 0)
                                out = int(obj.get("output_tokens") or 0)
                                tot_out += out
                                turn_total = inp + c_create + c_read + out
                                if turn_total > peak_ctx:
                                    peak_ctx = turn_total
                                last_turn = {
                                    "input_tokens": inp,
                                    "cache_read_input_tokens": c_read,
                                    "cache_creation_input_tokens": c_create,
                                    "output_tokens": out,
                                }
                            for tc in obj.get("tool_calls") or ():
                                if not isinstance(tc, dict):
                                    continue
                                tname = tc.get("name") or ""
                                tc_args = tc.get("args")
                                if tname == "update_steps" and isinstance(tc_args, dict):
                                    raw_steps = tc_args.get("steps")
                                    if isinstance(raw_steps, str):
                                        try:
                                            raw_steps = json.loads(raw_steps)
                                        except Exception:
                                            raw_steps = None
                                    s_task = _pick_step_task_summary(raw_steps)
                                    if s_task:
                                        task_summary = s_task
                                args_s = json.dumps(tc_args or tc, ensure_ascii=False)
                                hits = _extract_projects_from_text(
                                    args_s, dir_cache, allow_bare_tokens=False
                                )
                                if hits:
                                    is_write = tname in _WRITE_TOOLS
                                    for k in list(proj_scores.keys()):
                                        proj_scores[k] *= 0.92
                                    for name, hasgit in hits.items():
                                        if is_write:
                                            w = 12.0 if hasgit else 8.0
                                        else:
                                            w = 3.0 if hasgit else 1.5
                                        proj_scores[name] = min(
                                            _MAX_PROJ_SCORE, proj_scores.get(name, 0.0) + w
                                        )
                                        last_proj = name
                                    proj_scores = {
                                        k: round(v, 3)
                                        for k, v in proj_scores.items()
                                        if v >= 0.5
                                    }
                if len(t_map) > 16 and t_path not in t_map:
                    t_map.pop(next(iter(t_map)), None)
                t_map[t_path] = {
                    "ver": _TRANSCRIPT_CACHE_VER,
                    "ino": f_ino,
                    "offset": offset,
                    "ckpts": ckpts,
                    "peak_ctx": peak_ctx,
                    "tot_out": tot_out,
                    "last_turn": last_turn,
                    "proj_scores": proj_scores,
                    "last_proj": last_proj,
                    "task_summary": task_summary,
                }
        except Exception:
            pass

    return {
        "ckpts": ckpts,
        "peak_ctx": peak_ctx,
        "tot_out": tot_out,
        "last_turn": last_turn,
        "proj_scores": proj_scores,
        "last_proj": last_proj,
        "task_summary": task_summary,
    }


def _parse_model_labels(model_obj):
    """Returns (full_label, compact_label) such as ('Gemini 4 Carbon (High)', 'Gemini 4 Carbon')."""
    if isinstance(model_obj, dict):
        raw_disp = (model_obj.get("display_name") or model_obj.get("id") or "").strip()
        effort = (model_obj.get("effort") or "").strip()
        base = raw_disp
        if effort:
            suffix = " ({})".format(effort)
            if raw_disp.lower().endswith(suffix.lower()):
                base = raw_disp[: -len(suffix)].strip()
        full = "{} ({})".format(base, effort) if (base and effort) else raw_disp
        return full, base
    if isinstance(model_obj, str):
        s = model_obj.strip()
        return s, s
    return "", ""


def main():
    if hasattr(sys.stdout, "reconfigure"):
        try:
            sys.stdout.reconfigure(encoding="utf-8")
        except Exception:
            pass

    raw = sys.stdin.read().strip()
    if not raw:
        return
    data = json.loads(raw)

    no_color = bool(os.environ.get("NO_COLOR"))
    R = "" if no_color else "\033[0m"
    B = "" if no_color else "\033[1m"
    DIM = "" if no_color else "\033[2m"
    GREEN = "" if no_color else "\033[32m"
    YELLOW = "" if no_color else "\033[33m"
    PILL_GOLD = "" if no_color else "\033[1;38;5;16;48;5;220m"
    TASK_GOLD = "" if no_color else "\033[38;5;221m"

    raw_cols = int(data.get("terminal_width") or 0)
    cols = raw_cols if raw_cols > 0 else 100

    cache_file, cache = load_cache()
    before_snapshot = json.dumps(cache, sort_keys=True)

    cache.pop("_pid_starts", None)
    cache.pop("_settings_stack", None)

    conv_id = (
        data.get("conversation_id")
        or data.get("conversationId")
        or data.get("session_id")
        or ""
    )
    raw_t_path = data.get("transcript_path") or data.get("transcriptPath") or ""
    t_path = resolve_transcript_path(raw_t_path, conv_id)

    dir_cache = {}
    t_stats = scan_transcript_incremental(t_path, cache, dir_cache=dir_cache)
    ckpts = int(t_stats["ckpts"]) if t_stats else 0
    peak_ctx = int(t_stats["peak_ctx"]) if t_stats else 0
    proj_label = resolve_project_label(data, t_stats, dir_cache)
    task_label = resolve_task_label(data, t_stats, proj_label)

    server_limit, _ = resolve_server_compaction_limit(conv_id, t_path, cache)

    if json.dumps(cache, sort_keys=True) != before_snapshot:
        save_cache(cache_file, cache)

    cw = data.get("context_window") or {}
    raw_win_size = int(cw.get("context_window_size") or 0)
    raw_used_pct = float(cw.get("used_percentage") or 0.0)
    tot_out = int(cw.get("total_output_tokens") or 0)
    if not tot_out and t_stats:
        tot_out = int(t_stats.get("tot_out") or 0)

    cur = cw.get("current_usage")
    if not isinstance(cur, dict) and t_stats and isinstance(t_stats.get("last_turn"), dict):
        cur = t_stats["last_turn"]

    has_turn = isinstance(cur, dict)
    inp = int(cur.get("input_tokens") or 0) if has_turn else 0
    c_create = int(cur.get("cache_creation_input_tokens") or 0) if has_turn else 0
    c_read = int(cur.get("cache_read_input_tokens") or 0) if has_turn else 0
    turn_out = int(cur.get("output_tokens") or 0) if has_turn else 0

    prompt_ctx = inp + c_create + c_read
    active_ctx = prompt_ctx + turn_out

    if active_ctx == 0 and raw_used_pct > 0 and raw_win_size > 0:
        active_ctx = int(round(raw_win_size * raw_used_pct / 100.0))

    if active_ctx > peak_ctx:
        peak_ctx = active_ctx

    # Effective ceiling = min(model physical window, server-pushed CheckpointConfig.max_context_tokens)
    if raw_win_size > 0 and server_limit > 0:
        effective_limit = min(raw_win_size, server_limit)
    else:
        effective_limit = server_limit or raw_win_size or 512000

    real_pct = (active_ctx * 100.0 / float(effective_limit)) if active_ctx > 0 else 0.0
    p_style = pct_ansi_style(real_pct, dim_code=DIM, bold_code=B)

    if active_ctx > 0 or has_turn:
        tok_label = "{}/{}".format(fmt_tok(active_ctx), fmt_tok(effective_limit))
        ctx_seg = "{dim}上下文{r} {ps}{pct:.1f}%{r} {dim}({tok}){r}".format(
            dim=DIM, r=R, ps=p_style, pct=real_pct, tok=tok_label
        )
        ctx_compact_seg = "{dim}上下文{r} {ps}{pct:.1f}%{r}".format(
            dim=DIM, r=R, ps=p_style, pct=real_pct
        )
    else:
        ctx_seg = "{dim}上下文{r} {dim}0.0%{r} {dim}(上限 {lim}){r}".format(
            dim=DIM, r=R, lim=fmt_tok(effective_limit)
        )
        ctx_compact_seg = "{dim}上下文{r} {dim}0.0%{r}".format(dim=DIM, r=R)

    sep = "{dim} · {r}".format(dim=DIM, r=R)

    proj_seg = ""
    proj_compact_seg = ""
    proj_tiny_seg = ""
    if proj_label:
        short_proj = truncate_visible(proj_label, 20)
        tiny_proj = truncate_visible(proj_label, 12)
        if no_color:
            proj_seg = "[{}]".format(proj_label)
            proj_compact_seg = "[{}]".format(short_proj)
            proj_tiny_seg = "[{}]".format(tiny_proj)
        else:
            proj_seg = "{pill} {p} {r}".format(pill=PILL_GOLD, p=proj_label, r=R)
            proj_compact_seg = "{pill} {p} {r}".format(pill=PILL_GOLD, p=short_proj, r=R)
            proj_tiny_seg = "{pill} {p} {r}".format(pill=PILL_GOLD, p=tiny_proj, r=R)

    task_seg = ""
    task_med_seg = ""
    task_compact_seg = ""
    if task_label:
        t18 = truncate_visible(task_label, 18)
        t14 = truncate_visible(task_label, 14)
        t10 = truncate_visible(task_label, 10)
        task_seg = "{tg}{t}{r}".format(tg=TASK_GOLD, t=t18, r=R)
        task_med_seg = "{tg}{t}{r}".format(tg=TASK_GOLD, t=t14, r=R)
        task_compact_seg = "{tg}{t}{r}".format(tg=TASK_GOLD, t=t10, r=R)

    ckpt_seg = ""
    ckpt_compact_seg = ""
    if ckpts > 0:
        ckpt_compact_seg = "{y}压缩×{n}{r}".format(y=YELLOW, n=ckpts, r=R)
        if cols >= 80 and peak_ctx > 0:
            ckpt_seg = "{y}压缩×{n}{r}{dim}(峰{pk}){r}".format(
                y=YELLOW, n=ckpts, r=R, dim=DIM, pk=fmt_tok(peak_ctx)
            )
        else:
            ckpt_seg = ckpt_compact_seg

    cache_seg = ""
    cache_compact_seg = ""
    if prompt_ctx > 0:
        cache_pct = c_read * 100.0 / float(prompt_ctx)
        cache_color = GREEN if cache_pct >= 50.0 else DIM
        cache_compact_seg = "{dim}缓存{r} {cc}{pct:.0f}%{r}".format(
            dim=DIM, r=R, cc=cache_color, pct=cache_pct
        )
        if cols >= 84 and ckpts == 0:
            cache_seg = "{dim}缓存{r} {cc}{pct:.0f}%{r} {dim}({cr}){r}".format(
                dim=DIM, r=R, cc=cache_color, pct=cache_pct, cr=fmt_tok(c_read)
            )
        else:
            cache_seg = cache_compact_seg

    out_seg = ""
    if cols >= 60 and tot_out > 0:
        out_seg = "{dim}输出 {out}{r}".format(dim=DIM, out=fmt_tok(tot_out), r=R)

    cost_seg = ""
    cost_obj = data.get("cost")
    if cols >= 76 and isinstance(cost_obj, dict) and cost_obj.get("total_usd") is not None:
        usd = float(cost_obj.get("total_usd") or 0.0)
        if usd > 0:
            usd_fmt = "${:.3f}".format(usd) if usd < 0.01 else "${:.2f}".format(usd)
            cost_seg = "{dim}费用 {u}{r}".format(dim=DIM, u=usd_fmt, r=R)

    warn_seg = ""
    warn_compact_seg = ""
    if real_pct >= 85.0:
        warn_seg = "{dim}即将触发压缩{r}".format(dim=DIM, r=R)
        warn_compact_seg = "{dim}将压缩{r}".format(dim=DIM, r=R)

    full_model, base_model = _parse_model_labels(data.get("model"))
    model_seg = "{dim}{m}{r}".format(dim=DIM, m=full_model, r=R) if full_model else ""
    model_compact_seg = "{dim}{m}{r}".format(dim=DIM, m=base_model, r=R) if base_model else ""

    align = (os.environ.get("AGY_STATUSLINE_ALIGN") or "split").strip().lower()

    def build_sides():
        if proj_seg and task_seg:
            ident_seg = proj_seg + " " + task_seg
        else:
            ident_seg = proj_seg or task_seg
        left = sep.join(
            s
            for s in (ident_seg, ctx_seg, ckpt_seg, cache_seg, out_seg, cost_seg, warn_seg)
            if s
        )
        right = model_seg
        return left, right

    def total_needed_width(left, right):
        if align == "split" and raw_cols > 0 and left and right:
            return visible_width(left) + _MIN_SPLIT_GAP + visible_width(right)
        joined = sep.join(s for s in (left, right) if s)
        return visible_width(joined)

    left_line, right_line = build_sides()
    if raw_cols > 0 and total_needed_width(left_line, right_line) > raw_cols:
        # Gracefully compact/shed lower-priority segments so status line never wraps onto 2 rows,
        # while preserving the high-contrast project pill + concise task summary on tiled panes.
        for step in range(15):
            if step == 0 and cache_seg != cache_compact_seg:
                cache_seg = cache_compact_seg
            elif step == 1 and ckpt_seg != ckpt_compact_seg:
                ckpt_seg = ckpt_compact_seg
            elif step == 2 and cost_seg:
                cost_seg = ""
            elif step == 3 and model_seg != model_compact_seg:
                model_seg = model_compact_seg
            elif step == 4 and out_seg:
                out_seg = ""
            elif step == 5 and task_seg != task_med_seg:
                task_seg = task_med_seg
            elif step == 6 and task_seg != task_compact_seg:
                task_seg = task_compact_seg
            elif step == 7 and cache_seg:
                cache_seg = ""
            elif step == 8 and proj_seg != proj_compact_seg:
                proj_seg = proj_compact_seg
            elif step == 9 and model_seg:
                model_seg = ""
            elif step == 10 and warn_seg and warn_seg != warn_compact_seg:
                warn_seg = warn_compact_seg
            elif step == 11 and task_seg:
                task_seg = ""
            elif step == 12 and (warn_seg or ckpt_seg):
                warn_seg = ""
                ckpt_seg = ""
            elif step == 13 and ctx_seg != ctx_compact_seg:
                ctx_seg = ctx_compact_seg
            elif step == 14 and proj_seg != proj_tiny_seg:
                proj_seg = proj_tiny_seg
            else:
                continue
            left_line, right_line = build_sides()
            if total_needed_width(left_line, right_line) <= raw_cols:
                break

    if align == "split" and raw_cols > 0 and left_line and right_line:
        lw = visible_width(left_line)
        rw = visible_width(right_line)
        gap = raw_cols - lw - rw
        if gap >= _MIN_SPLIT_GAP:
            line = left_line + (" " * gap) + right_line
        else:
            line = sep.join((left_line, right_line))
    else:
        line = sep.join(s for s in (left_line, right_line) if s)
        if raw_cols > 0 and align in ("right", "center"):
            vis_w = visible_width(line)
            if vis_w < raw_cols:
                pad = (raw_cols - vis_w) if align == "right" else ((raw_cols - vis_w) // 2)
                line = (" " * pad) + line

    sys.stdout.write(line + "\n")


if __name__ == "__main__":
    try:
        main()
    except Exception:
        sys.stdout.write("\n")
        sys.exit(0)
