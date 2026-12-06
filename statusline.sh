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

_PCT_COLOR_STOPS = (
    (18.0, (136, 140, 150)),  # Matches muted DIM label gray
    (38.0, (184, 174, 142)),  # Soft warm sand
    (58.0, (228, 186, 102)),  # Warm amber yellow
    (75.0, (236, 136, 72)),   # Rich orange
    (88.0, (230, 80, 66)),    # Vivid crimson
    (100.0, (212, 42, 46)),   # Deep intense red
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
    """Returns progressive ANSI style: identical DIM gray at low %, deepening to warm amber -> orange -> deep red."""
    p = max(0.0, min(100.0, float(pct or 0.0)))
    if os.environ.get("NO_COLOR"):
        return bold_code if p >= 65.0 else dim_code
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
    return (bold_code + fg) if p >= 55.0 else fg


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


def scan_transcript_incremental(t_path, cache):
    """Incrementally scans transcript.jsonl for checkpoints, peak context, and last turn."""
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

    t_map = cache.setdefault("_transcripts", {})
    entry = t_map.get(t_path)
    if (
        isinstance(entry, dict)
        and entry.get("ino") == f_ino
        and isinstance(entry.get("offset"), int)
        and 0 <= entry["offset"] <= f_size
    ):
        offset = entry["offset"]
        ckpts = int(entry.get("ckpts") or 0)
        peak_ctx = int(entry.get("peak_ctx") or 0)
        tot_out = int(entry.get("tot_out") or 0)
        last_turn = entry.get("last_turn")
    else:
        offset = 0
        ckpts = 0
        peak_ctx = 0
        tot_out = 0
        last_turn = None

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
                    elif b'"input_tokens"' in bline and b'"PLANNER_RESPONSE"' in bline:
                        try:
                            obj = json.loads(bline.decode("utf-8", "ignore"))
                        except Exception:
                            continue
                        if obj.get("type") == "PLANNER_RESPONSE" and isinstance(obj.get("input_tokens"), int):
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
                if len(t_map) > 12 and t_path not in t_map:
                    t_map.pop(next(iter(t_map)), None)
                t_map[t_path] = {
                    "ino": f_ino,
                    "offset": offset,
                    "ckpts": ckpts,
                    "peak_ctx": peak_ctx,
                    "tot_out": tot_out,
                    "last_turn": last_turn,
                }
        except Exception:
            pass

    return {
        "ckpts": ckpts,
        "peak_ctx": peak_ctx,
        "tot_out": tot_out,
        "last_turn": last_turn,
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

    R = "\033[0m"
    B = "\033[1m"
    DIM = "\033[2m"
    GREEN = "\033[32m"
    YELLOW = "\033[33m"

    raw_cols = int(data.get("terminal_width") or 0)
    cols = raw_cols if raw_cols > 0 else 100

    cache_file, cache = load_cache()
    before_snapshot = json.dumps(cache, sort_keys=True)

    cache.pop("_pid_starts", None)
    cache.pop("_settings_stack", None)

    conv_id = data.get("conversation_id") or data.get("session_id") or ""
    t_path = data.get("transcript_path") or ""

    t_stats = scan_transcript_incremental(t_path, cache)
    ckpts = int(t_stats["ckpts"]) if t_stats else 0
    peak_ctx = int(t_stats["peak_ctx"]) if t_stats else 0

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
        out_seg = "{dim}输出{r} {b}{out}{r}".format(dim=DIM, r=R, b=B, out=fmt_tok(tot_out))

    cost_seg = ""
    cost_obj = data.get("cost")
    if cols >= 76 and isinstance(cost_obj, dict) and cost_obj.get("total_usd") is not None:
        usd = float(cost_obj.get("total_usd") or 0.0)
        if usd > 0:
            usd_fmt = "${:.3f}".format(usd) if usd < 0.01 else "${:.2f}".format(usd)
            cost_seg = "{dim}费用{r} {b}{u}{r}".format(dim=DIM, r=R, b=B, u=usd_fmt)

    warn_seg = ""
    warn_compact_seg = ""
    if real_pct >= 85.0:
        warn_style = pct_ansi_style(max(real_pct, 88.0), dim_code=DIM, bold_code=B)
        warn_seg = "{ws}即将触发压缩{r}".format(ws=warn_style, r=R)
        warn_compact_seg = "{ws}将压缩{r}".format(ws=warn_style, r=R)

    full_model, base_model = _parse_model_labels(data.get("model"))
    model_seg = "{dim}{m}{r}".format(dim=DIM, m=full_model, r=R) if full_model else ""
    model_compact_seg = "{dim}{m}{r}".format(dim=DIM, m=base_model, r=R) if base_model else ""

    align = (os.environ.get("AGY_STATUSLINE_ALIGN") or "split").strip().lower()

    def build_sides():
        left = sep.join(s for s in (ctx_seg, ckpt_seg, cache_seg, out_seg, cost_seg, warn_seg) if s)
        right = model_seg
        return left, right

    def total_needed_width(left, right):
        if align == "split" and raw_cols > 0 and left and right:
            return visible_width(left) + _MIN_SPLIT_GAP + visible_width(right)
        joined = sep.join(s for s in (left, right) if s)
        return visible_width(joined)

    left_line, right_line = build_sides()
    if raw_cols > 0 and total_needed_width(left_line, right_line) > raw_cols:
        # Gracefully compact/shed lower-priority segments so status line never wraps onto 2 rows
        for step in range(10):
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
            elif step == 5 and model_seg:
                model_seg = ""
            elif step == 6 and warn_seg and warn_seg != warn_compact_seg:
                warn_seg = warn_compact_seg
            elif step == 7 and cache_seg:
                cache_seg = ""
            elif step == 8 and (warn_seg or ckpt_seg):
                warn_seg = ""
                ckpt_seg = ""
            elif step == 9 and ctx_seg != ctx_compact_seg:
                ctx_seg = ctx_compact_seg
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
