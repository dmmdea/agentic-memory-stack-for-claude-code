#!/usr/bin/env bash
# STEP 16 — SessionStart hook: warn if any memory store exceeds hard cap.
# v0.12: NO cold-archive tier, so we enforce growth via caps + L7 decay.
# v0.17 Phase 0.E: brand context auto-load (brand inferred from cwd).
# Always exits 0. Emits a single banner line if anything's over cap (else silent).

set +e
# W4: unconditional liveness stamp for the sessionstart-banner capability row. It sits
# ABOVE the MEM0_UP cold gate on purpose — on a cold morning every server-dependent
# section below is skipped, and the hook still ran. Fail-open (|| true).
mkdir -p "$HOME/.mem0" 2>/dev/null && date +%s > "$HOME/.mem0/last-sessionstart-banner" 2>/dev/null || true
warnings=""

# WP-2 (session-12 audit): the role decides which inputs this banner may trust. Read it ONCE, here,
# before any block. ~/.mem0/role is written by the installer beside authority-url; an absent file is
# the brain. Every brain-only artifact below (MEMORY.md, the job-queue mirror, brand-scope status, the
# l10 flags, the contradiction queue/sweep log, the local episodic.db, the morning-summary counter) is
# written by the BRAIN's chain and freezes on a replica at the authority cutover, so a replica prints
# none of them and reads the authority instead (recent sessions + one health line, below).
_ROLE=""; [ -r "$HOME/.mem0/role" ] && _ROLE=$(tr -d '[:space:]' < "$HOME/.mem0/role" 2>/dev/null); [ -n "$_ROLE" ] || _ROLE=brain

# 1.39.0: how much memory context the banner prints. ~/.mem0/sessionstart-context (a file beside role) holds
# `full` or `pointer`; absent or anything else is `pointer`. The default follows a measurement: the lists this
# banner printed at every session start (recent sessions, locked facts, open goals, the ranked precis) stopped a
# self-activating skill from loading in a sandboxed, pre-registered A/B (46 tasks, three arms). Plain text of the
# same length cost some activation; these lists cost far more than their length. In `pointer` mode the same
# content is one recall call away and the banner says so in one line (printed after the health line below);
# `full` restores the lists. Warnings, queues, cap lines and the health line print in both modes.
# (A `< file` redirect that fails prints to the shell's stderr before `2>/dev/null` applies, so an absent file is
# tested first; the role line above gets the same guard.)
_CTX=""; [ -r "$HOME/.mem0/sessionstart-context" ] && _CTX=$(tr -d '[:space:]' < "$HOME/.mem0/sessionstart-context" 2>/dev/null); [ "$_CTX" = full ] || _CTX=pointer

# v0.17 Phase 0.E brand inference; v1.0 Phase 7B: operator-agnostic — rules from
# the deployed brands.json beside this script (no private brand names hardcoded;
# operators add their own). Neutral fallback if absent/unparseable.
infer_brand_from_cwd() {
    local cwd="$1"
    local sdir cfg
    sdir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
    cfg="$sdir/brands.json"
    if [ -f "$cfg" ]; then
        python3 - "$cwd" "$cfg" <<'PY' 2>/dev/null
import sys, json, re
# The C3 resolver's path matching (scripts/wsl/brand_routing.py, pinned by its shared corpus):
# backslash, slash and space are one separator, normalized to "-" in the path and in the pattern,
# so "Projects/ClientA" matches a Windows path, a /mnt path and a Claude Code slug alike.
def norm_pattern(p):
    p = re.sub(r"\\\\|\\/|\\ |[/ ]", "-", p)
    return re.sub(r"\[[^\]]*\]", lambda m: re.sub(r"-{2,}", "-", m.group(0)), p)
def path_match(p, hay):
    if not isinstance(p, str) or not p:
        return False
    try:
        return re.search(norm_pattern(p), hay, re.I) is not None
    except re.error:
        return False
cwd = re.sub(r"[\\/ ]", "-", sys.argv[1])
try:
    rules = json.load(open(sys.argv[2])).get("rules", [])
except Exception:
    rules = []
out = ""
for r in rules:
    if not isinstance(r, dict):
        continue
    p = r.get("pattern")
    if path_match(p, cwd):
        out = r.get("brand", ""); break
print(out)
PY
    else
        # neutral default
        case "$cwd" in *agentic-memory*|*ai-ecosystem*|*mem0*) echo "ai-ecosystem" ;; *) echo "" ;; esac
    fi
}

# Campaign (funnel) inference from cwd — mirrors infer_brand_from_cwd but returns the
# matched rule's "campaign" (e.g. campaign-a). Empty = no funnel (store/shared).
# Isolates funnel-specific canonical rules: a session surfaces shared facts (no campaign)
# + ONLY its own funnel's rules, never another funnel's (2026-06-20 cross-funnel fix).
infer_campaign_from_cwd() {
    local cwd="$1"
    local sdir cfg
    sdir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
    cfg="$sdir/brands.json"
    [ -f "$cfg" ] || { echo ""; return; }
    python3 - "$cwd" "$cfg" <<'PY' 2>/dev/null
import sys, json, re
# The C3 resolver's path matching (scripts/wsl/brand_routing.py, pinned by its shared corpus):
# backslash, slash and space are one separator, normalized to "-" in the path and in the pattern,
# so "Projects/ClientA" matches a Windows path, a /mnt path and a Claude Code slug alike.
def norm_pattern(p):
    p = re.sub(r"\\\\|\\/|\\ |[/ ]", "-", p)
    return re.sub(r"\[[^\]]*\]", lambda m: re.sub(r"-{2,}", "-", m.group(0)), p)
def path_match(p, hay):
    if not isinstance(p, str) or not p:
        return False
    try:
        return re.search(norm_pattern(p), hay, re.I) is not None
    except re.error:
        return False
cwd = re.sub(r"[\\/ ]", "-", sys.argv[1])
try:
    rules = json.load(open(sys.argv[2])).get("rules", [])
except Exception:
    rules = []
out = ""
for r in rules:
    if not isinstance(r, dict):
        continue
    p = r.get("pattern")
    if path_match(p, cwd):
        out = r.get("campaign", ""); break
print(out)
PY
}

# v0.22 Pillar 1: initiative inference from cwd (mirrors the hook's
# Get-SessionInitiative). Two initiatives can share one brand
# (agentic-memory-stack and local-offload both = ai-ecosystem), so the
# SessionStart goal injection must scope by the repo leaf or local-offload
# goals bleed into agentic-memory-stack sessions. git repo-root leaf, falling
# back to the cwd leaf when cwd is not inside a git repo. Empty -> unscoped.
infer_initiative_from_cwd() {
    local cwd="$1"
    [ -z "$cwd" ] && { echo ""; return; }
    local top
    top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)
    if [ -n "$top" ]; then
        basename "$top"
    else
        # A Windows cwd from the hook's stdin uses backslashes; take its leaf too.
        local unix
        unix=$(printf '%s' "$cwd" | tr '\134' '/')
        unix="${unix%/}"
        basename "$unix"
    fi
}

# mem0 SQLite (history.db) — cap 500 MB
MEM0_DB="$HOME/.mem0/history.db"
if [ -f "$MEM0_DB" ]; then
  size_mb=$(stat -c%s "$MEM0_DB" 2>/dev/null | awk '{printf "%.0f", $1/1024/1024}')
  [ "${size_mb:-0}" -gt 500 ] && warnings+="mem0 SQLite ${size_mb} MB (cap 500). "
fi

# Qdrant storage dir — cap 1024 MB
QDRANT_DIR="$HOME/qdrant-server/storage"
if [ -d "$QDRANT_DIR" ]; then
  size_mb=$(du -sm "$QDRANT_DIR" 2>/dev/null | awk '{print $1}')
  [ "${size_mb:-0}" -gt 1024 ] && warnings+="Qdrant storage ${size_mb} MB (cap 1024). "
fi

# L10 audit flags — MEM-11 (2026-07-03): the old banner printed raw line count
# minus a baseline file that holds 0, i.e. EVERY flag ever written (328) — 4.6x
# the real backlog and unfixable by triage (audit-flags.jsonl is append-only;
# --resolve marks reviewed_keys in l10-state.json, it never shrinks the file).
# Count what SLOWDRIP counts (l10-audit.py / audit-flags-triage.py --summary):
# flags whose "<memory_id>:<flag_type>" dedup-key is NOT in
# l10-state.json["reviewed_keys"] — so the banner (71 today) matches the number
# the operator actually clears with the triage tool. Pure-local: two file
# reads, no server call.
FLAGS="$HOME/.mem0/audit-flags.jsonl"
L10STATE="$HOME/.mem0/l10-state.json"
if [ "$_ROLE" = brain ] && [ -f "$FLAGS" ]; then
  l10counts=$(python3 - "$FLAGS" "$L10STATE" <<'PY' 2>/dev/null
import json, sys
flags_p, state_p = sys.argv[1], sys.argv[2]
try:
    reviewed = set(json.load(open(state_p, encoding="utf-8")).get("reviewed_keys", []))
except Exception:
    reviewed = set()   # no/unreadable state -> all flags unreviewed (conservative, same as SLOWDRIP)
unrev = total = 0
try:
    for line in open(flags_p, encoding="utf-8"):
        line = line.strip()
        if not line:
            continue
        try:
            r = json.loads(line)
        except ValueError:
            continue
        total += 1
        if f"{r.get('memory_id')}:{r.get('flag_type')}" not in reviewed:
            unrev += 1
except OSError:
    pass
print(f"{unrev} {total}")
PY
)
  n_unrev="${l10counts%% *}"; n_total="${l10counts##* }"
  [ "${n_unrev:-0}" -gt 20 ] && warnings+="L10 audit-flags: ${n_unrev} unreviewed (total ${n_total}). Review ~/.mem0/audit-flags.jsonl. "
fi

# Auto-memory (System A) lint surface. memory-lint.ps1 writes this summary from the SessionStart
# spawn; it is a plain recompute with no watermark, so a count here is always current. Only the
# ACTIONABLE classes reach the banner (orphan / dangling / duplicate slug / over a hard cap /
# the compactor having gone silent / the history repo growing a remote) - long-line noise is left
# to the write-time hook, which reports it where it can actually be fixed. A run receipt from the
# last 24h is surfaced so a night's changes are visible without opening anything.
_WINPROFILE=""
case "${BASH_SOURCE[0]:-}" in
  /mnt/c/Users/*) _WINPROFILE="$(echo "${BASH_SOURCE[0]}" | sed -E 's#^(/mnt/c/Users/[^/]+)/.*#\1#')" ;;
esac
[ -n "${AMS_WINPROFILE_OVERRIDE:-}" ] && _WINPROFILE="$AMS_WINPROFILE_OVERRIDE"

_AMLINT=""
for _c in "$HOME/.claude/state/automemory/lint-summary.json" "/mnt/c/Users/$USER/.claude/state/automemory/lint-summary.json"; do
  [ -f "$_c" ] && { _AMLINT="$_c"; break; }
done
if [ -z "$_AMLINT" ] && [ -n "${_WINPROFILE:-}" ] && [ -f "$_WINPROFILE/.claude/state/automemory/lint-summary.json" ]; then
  _AMLINT="$_WINPROFILE/.claude/state/automemory/lint-summary.json"
fi
if [ -z "$_AMLINT" ]; then
  case "${BASH_SOURCE[0]:-}" in
    /mnt/c/Users/*)
      _amp="$(echo "${BASH_SOURCE[0]}" | sed -E 's#^(/mnt/c/Users/[^/]+)/.*#\1#')/.claude/state/automemory/lint-summary.json"
      [ -f "$_amp" ] && _AMLINT="$_amp" ;;
  esac
fi
if [ -n "$_AMLINT" ]; then
  _amline=$(AMLINT="$_AMLINT" python3 - <<'PY' 2>/dev/null
import json, os, datetime
try:
    d = json.load(open(os.environ["AMLINT"], encoding="utf-8"))
except Exception:
    raise SystemExit(0)
parts = []
# The lint fails open on every path and never rewrites this file on failure, so an old summary
# would otherwise be presented as this morning's truth. Report the staleness instead of counts.
gen = d.get("generated_at")
stale_h = None
if gen:
    try:
        import re as _re
        # Python 3.10 rejects more than 6 fractional digits; trim so an older runtime cannot
        # make this guard inert and silently present stale counts as current.
        g = _re.sub(r"(\.\d{1,6})\d*", r"\1", gen.replace("Z", "+00:00"))
        t = datetime.datetime.fromisoformat(g)
        stale_h = round((datetime.datetime.now(datetime.timezone.utc) - t).total_seconds() / 3600.0, 1)
    except Exception:
        stale_h = None
if stale_h is not None and stale_h > 12:
    parts.append(f"auto-memory lint: STALE ({stale_h}h old) - the store lint has not completed since then")
else:
    c = d.get("counts") or {}
    n = int(c.get("actionable") or 0)
    if n:
        kinds = {}
        for f in d.get("findings") or []:
            k = f.get("kind")
            if k in ("orphan", "dangling", "dup-slug", "over-sync-limit", "over-inject-limit",
                     "compactor-silent", "compactor-unproductive", "compactor-starved", "history-remote", "scan-error",
                     "resurrected", "conflict-in-history"):
                kinds[k] = kinds.get(k, 0) + 1
        detail = ", ".join(f"{v} {k}" for k, v in sorted(kinds.items()))
        parts.append(f"auto-memory lint: {n} actionable ({detail})")
    # G7 (design section 9, register P4-1c): hours CONTINUOUSLY over trigger, per store, from the
    # store lint's over_trigger_hours (the over-trigger clock that rides in the synced tree; min
    # across PCs). The clock only resets when the store falls back under the trigger, so a judge
    # that applies a decision every night and still leaves the store over trigger keeps it running:
    # the alarm line therefore states the measurements (lines and bytes against the triggers), when this
    # PC last ran and applied a pass, and where the judge's own decisions are read (they are recorded on
    # the authority; the PC cannot see them). Quiet below 24 h, loud at or above - this line is the
    # one observer that does not depend on the authority being up.
    LINE_TRIGGER, BYTE_TRIGGER = 160, 20000   # mirrors ams-store/internal/store/constants.go
    now = datetime.datetime.now(datetime.timezone.utc)
    def _ago(ts):
        try:
            t = datetime.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
        except Exception:
            return None
        return max(0.0, (now - t).total_seconds() / 3600.0)
    over = []
    for s in d.get("stores") or []:
        try:
            h = float(s.get("over_trigger_hours") or 0)
        except Exception:
            h = 0.0
        if h > 0:
            over.append((str(s.get("workspace") or "?"), h, s))
    if over:
        over.sort(key=lambda x: -x[1])
        worst = over[0][1]
        listing = ", ".join(f"{w} {h:g}h" for w, h, _s in over)
        if worst >= 24:
            w0, _h0, s0 = over[0]
            size = ""
            if isinstance(s0.get("lines"), int) and isinstance(s0.get("bytes"), int):
                size = f" ({s0['lines']} lines vs the {LINE_TRIGGER}-line trigger, {s0['bytes']} B vs the {BYTE_TRIGGER} B trigger)"
            run_ago, dec_ago = _ago(s0.get("last_status_at")), _ago(s0.get("last_decision_at"))
            # These two times come from THIS PC's own receipt rows (its derive and sync passes), not from the
            # judge, which runs on the authority: the line says what the PC did and where the judge's own
            # decisions are recorded, and does not judge the judge or the nightly chain from PC-local data.
            seen = []
            if run_ago is not None:
                seen.append(f"this PC's last run ({s0.get('last_status') or 'unknown'}) was {run_ago:.1f}h ago")
            if dec_ago is not None and dec_ago <= 36:
                seen.append(f"its last applied pass was {dec_ago:.1f}h ago")
            elif dec_ago is not None or run_ago is not None:
                seen.append("this PC has applied no pass inside 36h")
            last = ""
            if seen:
                last = ("; " + ", ".join(seen) + "; the judge's own decisions are recorded on the authority"
                        " (its compact-receipts.jsonl and the store-judge line of its morning summary)")
            others = f" (all: {listing})" if len(over) > 1 else ""
            parts.append(f"AUTO-MEMORY G7 ALARM: {w0} has been over its trigger for {worst:g}h{size}{last}{others}")
        else:
            parts.append(f"auto-memory G7: over trigger {listing} (alarm at 24h; the hub judge decides nightly)")
age = d.get("last_receipt_age_hours")
if age is not None and age <= 24:
    parts.append(f"compactor ran {age}h ago (receipt: ~/.claude/state/automemory/compact-receipts.jsonl)")
print(". ".join(parts))
PY
)
  [ -n "$_amline" ] && warnings+="$_amline. "
fi

# Recent-sessions surface (cross-restart). 2026-06-24: REPOINTED from recent-decisions.jsonl to
# episodic.db. recent-decisions.jsonl was written by UserPromptSubmit 0.B (decision capture); in June
# the per-turn hooks were silent in the Claude Code VSCode-extension / Agent-SDK runtime (a hook
# command-form defect, fixed in 1.18.0), so it froze on 2026-06-16 and this banner showed stale 06-16
# decisions forever. Episodes are captured by the Stop, SessionStart and PreCompact hooks alike and
# are the store the rest of the stack reads, so the surface stays on them. Show the last 5
# episodes that have a real goal (skip empty placeholder rows).
# WP-2: this read is the BRAIN's. A replica's episodic.db stopped receiving writes at the authority
# cutover, so it presented weeks-old sessions as current; a replica reads the authority instead (the
# block after the MEM0_UP probe below).
EPDB="$HOME/.mem0/episodic.db"
if [ "$_CTX" = full ] && [ "$_ROLE" = brain ] && [ -f "$EPDB" ]; then
  ep=$(python3 - "$EPDB" <<'PY' 2>/dev/null
import sys, sqlite3
try:
    con = sqlite3.connect(sys.argv[1]); con.row_factory = sqlite3.Row
    rows = con.execute(
        "SELECT e.goal_text AS goal, e.ended_at AS ended, s.brand AS brand "
        "FROM episodes e LEFT JOIN sessions s ON e.session_id = s.session_id "
        "WHERE e.goal_text IS NOT NULL AND TRIM(e.goal_text) <> '' "
        "ORDER BY e.ended_at DESC LIMIT 5"
    ).fetchall()
    out = []
    for r in rows:
        ended = (r["ended"] or "")[:16].replace("T", " ")
        goal = (r["goal"] or "")[:90]
        brand = (r["brand"] or "")
        tag = ("[" + brand + "] ") if brand else ""
        out.append("  - " + ended + ": " + tag + goal)
    if out:
        print("[agentic-memory-stack] recent sessions (last 5):")
        print("\n".join(out))
except Exception:
    pass
PY
)
  [ -n "$ep" ] && echo "$ep"
fi

# v1.23 P2-8 (spec §7 Y7): canonizations queued for the authority (outbox `canonize` ops) and
# drained since the last banner (per-fact confirmations written by replay-ops.py). A queued
# request is never silently dropped: it stays on this line until it has its confirmation.
_cq=0
for _f in "$HOME/.mem0/outbox.jsonl" "$HOME/.mem0/outbox.replaying.jsonl"; do
  [ -f "$_f" ] && _cq=$(( _cq + $(grep -c '"op": *"canonize"' "$_f" 2>/dev/null || echo 0) ))
done
_cd=0; _stamp="$HOME/.mem0/canonize-shown.stamp"; _conf="$HOME/.mem0/canonize-confirmations.jsonl"
if [ -f "$_conf" ]; then
  _since="$(cat "$_stamp" 2>/dev/null || echo 0)"
  _cd=$(python3 - "$_conf" "$_since" <<'PY' 2>/dev/null || echo 0
import sys, json, datetime
n = 0
for ln in open(sys.argv[1], encoding="utf-8"):
    try:
        t = json.loads(ln).get("confirmed_ts", "")
        e = int(datetime.datetime.strptime(t, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc).timestamp())
    except Exception:
        continue
    if e > int(float(sys.argv[2] or 0)):
        n += 1
print(n)
PY
)
  date +%s > "$_stamp" 2>/dev/null || true
fi
if [ "${_cq:-0}" -gt 0 ] || [ "${_cd:-0}" -gt 0 ]; then
  echo "[agentic-memory-stack] canonizations: $_cq queued for the authority, $_cd drained since the last session (per-fact confirmations: ~/.mem0/canonize-confirmations.jsonl)"
fi

# v0.17 Phase 0.E: brand context auto-load
# The session's working directory is the hook's stdin JSON "cwd". $PWD is not it: wsl.exe starts this
# script in $HOME whenever it cannot translate the Windows cwd (a drive WSL does not mount, such as a
# cloud-sync letter), and a brand inferred from $HOME is none, so the whole brand block (canonical facts,
# open goals) was skipped for every session started there. Read once, bounded; CLAUDE_CWD still wins.
_HOOK_CWD=""
if [ -z "${CLAUDE_CWD:-}" ] && [ ! -t 0 ]; then
  _HOOK_CWD=$(python3 -c "
import json, os, select, time
buf = b''
cwd = ''
end = time.monotonic() + 2.0
while len(buf) < 65536:
    left = end - time.monotonic()
    if left <= 0 or not select.select([0], [], [], left)[0]:
        break
    chunk = os.read(0, 65536 - len(buf))
    if not chunk:
        break
    buf += chunk
    try:
        d = json.loads(buf.decode('utf-8'))
    except ValueError:
        continue
    c = d.get('cwd') if isinstance(d, dict) else None
    cwd = c if isinstance(c, str) else ''
    break
print(cwd)
" 2>/dev/null)
fi
# A Windows path WSL can enter is used in its /mnt form, the form $PWD would have had: rules written
# with forward slashes match it and git finds the repository root for the initiative. A drive WSL does
# not mount (why $PWD is $HOME) has no such form and stays as given; its leaf is the initiative.
case "$_HOOK_CWD" in
  [A-Za-z]:\\*|[A-Za-z]:/*)
    if command -v wslpath >/dev/null 2>&1; then
      _WSL_CWD=$(wslpath -u "$_HOOK_CWD" 2>/dev/null)
      [ -n "$_WSL_CWD" ] && [ -d "$_WSL_CWD" ] && _HOOK_CWD="$_WSL_CWD"
    fi ;;
esac
SESSION_CWD="${CLAUDE_CWD:-${_HOOK_CWD:-$PWD}}"
BRAND="$(infer_brand_from_cwd "$SESSION_CWD")"
# Funnel/campaign axis (2026-06-20): isolates funnel-specific canonical rules so a
# a campaign-a session never sees campaign-b's rules and vice-versa.
CAMPAIGN="$(infer_campaign_from_cwd "$SESSION_CWD")"
# v0.22 Pillar 1: initiative axis for goal scoping (same cwd source as brand).
INITIATIVE="$(infer_initiative_from_cwd "$SESSION_CWD")"
KEY="$(cat "$HOME/.mem0/api-key" 2>/dev/null)"
# v1.23 P2-3: the banner probes the AUTHORITY this box talks to (per-host file, the shim's
# precedence), never loopback — on a replica loopback is the dormant local store and this
# banner read "still starting" forever.
ams_authority_url() {
  local f="$HOME/.mem0/authority-url" line
  if [ -r "$f" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
      case "$line" in ''|'#'*) continue ;; esac
      printf '%s\n' "${line%/}"; return 0
    done < "$f"
  fi
  printf '%s\n' "${MEM0_URL:-http://127.0.0.1:18791}"
}
AMS_URL="$(ams_authority_url)"
# v1.12 F3 (HK-4): cold-morning guard. This hook runs SYNCHRONOUSLY at SessionStart;
# when the mem0 server isn't up yet (WSL just booted, services starting) every curl
# below burns its full --max-time SERIALLY and the session start blocks 15-30s+.
# Probe once for 1s; when cold, print the local-file blocks only (episodic recents,
# storage warnings — no server needed) and skip every server-dependent section.
MEM0_UP=1
curl -sf --max-time 1 $AMS_URL/health >/dev/null 2>&1 || MEM0_UP=0
if [ "$MEM0_UP" = 0 ]; then
  if [ "$_ROLE" = brain ]; then
    echo "[agentic-memory-stack] memory server still starting — brand facts/goals skipped this session (they return next session)"
  else
    # WP-2: a replica whose authority is down has NOTHING current to show, and its own files are
    # frozen at the cutover. One plain, loud line; never a grey "still starting" and never stale data.
    echo "[AMS] authority unreachable"
  fi
fi
# 1.38.0: the ranked-bundle precis (B1 below) was the slowest step of this synchronous hook (0.6 s of
# 1.4 s measured, one HTTP round trip to the authority). Its inputs are known here, so it starts now in
# the background and the later block only collects its output, in the same place in the banner.
B1_OUT=""
B1_PID=""
# 1.39.0: in pointer mode the precis runs only for a post-compaction restore, i.e. when a PreCompact marker
# is present (the helper consumes the marker either way, so it never lingers into a later session).
if [ "${MEM0_UP:-0}" = 1 ] && [ -n "$KEY" ] && { [ "$_CTX" = full ] || [ -f "$HOME/.mem0/precompact-query.json" ]; }; then
  SDIR_B1="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
  B1_OUT="$(mktemp 2>/dev/null)"
  if [ -n "$B1_OUT" ]; then
    python3 "$SDIR_B1/sessionstart_bundle.py" --brand "$BRAND" --initiative "$INITIATIVE" >"$B1_OUT" 2>/dev/null &
    B1_PID=$!
  fi
fi
# WP-2 (register: alert-no-session-start-reader): the client half of /health/maintenance. ONE bounded
# read (1.5 s) behind the MEM0_UP probe, any role; silent when the brain is OK, loud when it is not.
# The endpoint is public (no key). A malformed or missing body prints nothing: this line must never
# be the reason a session start fails.
if [ "$MEM0_UP" = 1 ]; then
  curl -sf --max-time 1.5 "$AMS_URL/health/maintenance" 2>/dev/null | AMS_ROLE="$_ROLE" python3 -c "
import json, os, sys
try:
    d = json.load(sys.stdin)
    if not isinstance(d, dict):
        raise ValueError
    # The review queue lives on the authority. The brain prints it from its own file further down;
    # every other role reads it here, or no session would ever see it (the brain runs none).
    rq = d.get('review_queue'); rq = rq if isinstance(rq, dict) else {}
    n_rq = rq.get('pending') if isinstance(rq.get('pending'), int) else 0
    if os.environ.get('AMS_ROLE') != 'brain' and n_rq > 0:
        age = rq.get('oldest_age_d')
        age_txt = (', oldest %sd' % age) if isinstance(age, (int, float)) else ''
        sys.stdout.buffer.write(('[AMS] %d contradiction verdict(s) await review on the authority%s '
                                 '(there: contradiction-sweep.py --promote <id> | --resolve-supersede <id> --winner <w> | --dismiss <id>; '
                                 'list: ~/.mem0/contradiction-promote-review.jsonl)\n' % (n_rq, age_txt)).encode('utf-8'))
    drift = d.get('drift'); drift = drift if isinstance(drift, dict) else {}
    pool = d.get('pool'); pool = pool if isinstance(pool, dict) else {}
    wpath = d.get('write_path'); wpath = wpath if isinstance(wpath, dict) else {}
    if d.get('ok') is not False and not drift.get('alarm') and wpath.get('ok') is not False:
        raise SystemExit(0)
    def names(v):
        out = []
        for x in (v if isinstance(v, list) else []):
            n = x.get('step') if isinstance(x, dict) else x
            if isinstance(n, str) and n:
                out.append(n)
        return out
    parts = []
    f, g, st = names(d.get('failed_steps')), names(d.get('degraded_steps')), names(d.get('stale_steps'))
    if f: parts.append('failed: ' + ', '.join(f))
    if g: parts.append('degraded: ' + ', '.join(g))
    if (pool.get('alarm') or pool.get('health_alarm')) and pool.get('used_pct') is not None:
        parts.append('pool %s%% %s' % (pool.get('used_pct'), pool.get('health') or 'ONLINE'))
    elif pool.get('health_alarm'):
        parts.append('pool %s' % (pool.get('health') or 'unhealthy'))
    if wpath.get('ok') is False:
        le, la = wpath.get('last_error'), wpath.get('last_error_at')
        bits = [le] if isinstance(le, str) and le else []
        if isinstance(la, str) and la:
            bits.append('since ' + la)
        parts.append('write path failing' + ((' (' + ' '.join(bits) + ')') if bits else ''))
    if st: parts.append('stale: ' + ', '.join(st))
    if drift.get('alarm'): parts.append('drift alarm')
    line = '[AMS] brain NOT OK' + ((' \u2014 ' + '; '.join(parts)) if parts else '')
    sys.stdout.buffer.write((line + '\n').encode('utf-8'))
except BaseException:
    pass
" 2>/dev/null
fi
# WP-2: a replica's recent sessions come from the authority (its own episodic.db froze at the
# cutover). GET /v1/episodes?recent=60&state=complete (1.5 s; unfinished sessions have no goal and the
# newest ended_at, so without the filter they can fill the window), keep the 5 newest sessions that have a goal,
# label the source. Authority reachable but the read fails -> one "unavailable" line, never silent.
if [ "$_CTX" = full ] && [ "$_ROLE" != brain ] && [ "$MEM0_UP" = 1 ] && [ -n "$KEY" ]; then
  _eps=$(curl -fsS --max-time 1.5 -H "X-API-Key: $KEY" "$AMS_URL/v1/episodes?recent=60&state=complete" 2>/dev/null)
  _epout=$(printf '%s' "$_eps" | AMS_BRAND="$BRAND" AMS_BRANDS_JSON="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/brands.json" python3 -c "
import os, sys, json, datetime as dt
try:
    rows = json.load(sys.stdin)
    if not isinstance(rows, list):
        raise ValueError
except Exception:
    print('UNAVAILABLE'); raise SystemExit(0)
def ago(iso):
    # ended_at is UTC; printed bare it read as a local time hours in the future. An age needs no zone.
    try:
        t = dt.datetime.fromisoformat(str(iso).replace('Z', '+00:00'))
        t = t if t.tzinfo else t.replace(tzinfo=dt.timezone.utc)
        s = max(0, int((dt.datetime.now(dt.timezone.utc) - t).total_seconds()))
    except Exception:
        return (str(iso or '')[:16].replace('T', ' ') or '?')
    return ('%dm ago' % (s // 60)) if s < 3600 else ('%dh ago' % (s // 3600)) if s < 172800 else ('%dd ago' % (s // 86400))
def clip(text, n=90):
    # Cut at a word boundary, never mid-word.
    if len(text) <= n:
        return text
    cut = text[:n].rsplit(' ', 1)[0].rstrip(' ,;:-')
    return (cut or text[:n]) + '\u2026'
# One line per session (a session writes an episode per extraction window, so the newest rows were
# mostly one session's), and the memory admission rule for brands: the session's own brand, a shared
# brand, or untagged. Another brand's session titles never print here.
session_brand = os.environ.get('AMS_BRAND', '').strip().lower()
try:
    shared = set(json.load(open(os.environ.get('AMS_BRANDS_JSON', ''), encoding='utf-8')).get('shared_brands') or [])
except Exception:
    shared = set()
shared = {str(b).strip().lower() for b in shared | set(os.environ.get('MEM0_SHARED_BRANDS', '').split(','))} - {''}
seen = set()
out = []
for i, r in enumerate(rows):
    if not isinstance(r, dict):
        continue
    goal = (r.get('goal_text') or '').strip()
    if not goal:
        continue
    brand = (r.get('brand') or '').strip()
    if brand and brand.lower() != session_brand and brand.lower() not in shared:
        continue
    sid = r.get('session_id') or ('row-' + str(i))
    if sid in seen:
        continue
    seen.add(sid)
    tag = ('[' + brand + '] ') if brand else ''
    out.append('  - ' + ago(r.get('ended_at')) + ': ' + tag + clip(goal))
    if len(out) == 5:
        break
if out:
    # Bytes, not print(): a goal or the ellipsis is not ASCII, and a C locale would make print() raise.
    sys.stdout.buffer.write(('[agentic-memory-stack] recent sessions (last 5) (authority):' + chr(10) + chr(10).join(out) + chr(10)).encode('utf-8'))
" 2>/dev/null)
  if [ "$_epout" = UNAVAILABLE ]; then
    echo "[agentic-memory-stack] recent sessions unavailable: authority unreachable"
  elif [ -n "$_epout" ]; then
    echo "$_epout"
  fi
fi
if [ "$_CTX" = full ] && [ "$MEM0_UP" = 1 ] && [ -n "$BRAND" ] && [ -n "$KEY" ]; then
  echo "[agentic-memory-stack] brand context ($BRAND):"
  # Canonical memories for this brand (highest trust). v0.30 FIX (2026-06-19): fetch via
  # the canonical SEARCH path, NOT the list endpoint. GET /v1/memories is a plain
  # get_all(top_k) with NO tier filter, so canonical facts outside the top-N window were
  # silently dropped (the hook surfaced 1 of 7). query_class=canonical + threshold=0 returns
  # EVERY canonical record for the brand, query-independently (verified 2026-06-19).
  canon_body=$(python3 -c "
import sys, json
print(json.dumps({
    'query': sys.argv[1] + ' canonical ground-truth facts',
    'query_class': 'canonical',
    'threshold': 0,
    'limit': 50,
    'hook_contract_version': '17.0',
    'filters': {'tier': 'canonical', 'user_id': '__WSL_USER__', 'brand': sys.argv[1]},
}))
" "$BRAND" 2>/dev/null)
  canon=$(curl -fsS --max-time 3 -X POST -H "X-API-Key: $KEY" -H "Content-Type: application/json" "$AMS_URL/v1/memories/search" -d "$canon_body" 2>/dev/null \
    | python3 -c "
import sys, json
brand = sys.argv[1]
campaign = sys.argv[2]
try:
    d = json.load(sys.stdin)
    recs = []
    for r in d.get('results', []):
        md = r.get('metadata') or {}
        rc = md.get('campaign') or ''
        if md.get('tier') == 'canonical' and md.get('brand') == brand and (not rc or rc == campaign):
            recs.append(r)
        if len(recs) >= 8:
            break
    for r in recs:
        text = (r.get('memory') or '')[:120]
        print(f'  - [canonical] {text}')
except Exception:
    pass
" "$BRAND" "$CAMPAIGN" 2>/dev/null)
  # v0.28 Phase 2a: advisory frame — emitted iff ≥1 canonical fact exists.
  # The frame is advisory ("verify before risky actions"), never an imperative.
  if [ -n "$canon" ]; then
    echo "Locked facts you can lean on this session — verify before risky actions:"
    echo "$canon"
  fi
  # Top 3 open goals for this brand, scoped to the session's initiative
  # (v0.22 Pillar 1): server returns this initiative + cross-cutting (NULL)
  # goals only, so another initiative's goals under the same brand don't bleed
  # in. URL-encode the initiative (cwd-leaf fallback may contain spaces).
  INIT_Q=""
  if [ -n "$INITIATIVE" ]; then
    INIT_ENC=$(python3 -c "import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1]))" "$INITIATIVE" 2>/dev/null)
    [ -n "$INIT_ENC" ] && INIT_Q="&initiative=$INIT_ENC"
  fi
  BRAND_ENC=$(python3 -c "import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1]))" "$BRAND" 2>/dev/null)
  [ -z "$BRAND_ENC" ] && BRAND_ENC="$BRAND"
  goals=$(curl -fsS --max-time 2 -H "X-API-Key: $KEY" "$AMS_URL/v1/goals?status=open&brand=${BRAND_ENC}&limit=3${INIT_Q}" 2>/dev/null \
    | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    for g in d:
        title = (g.get('title') or '')[:100]
        prio = g.get('priority', 3)
        print(f'  - [goal P{prio} OPEN] {title}')
except Exception:
    pass
" 2>/dev/null)
  [ -n "$goals" ] && echo "$goals"
fi

# B1 (2026-06-28, Phase 1+2): durable/evidence ranked-bundle enrichment — the thin precis of what the
# per-prompt UserPromptSubmit hook injects once a prompt exists (none does at session start), which
# the canonical+goals lines do NOT cover. Runs REGARDLESS of brand (gated only on the api key): a brandless session still has
# brand-neutral facts AND must consume any fresh PreCompact marker so it can't linger. Reuses the
# live /v1/context/bundle: Phase 2 — a FRESH PreCompact marker supplies a real CONVERSATION query
# (tier=frontier, K<=2); otherwise a RECENCY pseudo-query (most-recent episode goal; precision-first
# tier=small, K<=1) + distilled. Silent on abstention. Helper is fail-silent with its own HTTP
# timeout + checkpoint=False (no synthetic episode in the resume banner).
if [ -n "$B1_PID" ]; then
  wait "$B1_PID" 2>/dev/null
  recall="$(cat "$B1_OUT" 2>/dev/null)"
  [ -n "$recall" ] && echo "$recall"
fi
[ -n "$B1_OUT" ] && rm -f "$B1_OUT"   # started in the background after the health probe (1.38.0)
# 1.39.0 pointer mode: one line in place of the lists above. Only when the authority answered the probe (an
# unreachable authority already printed its own line) and the box holds a key to recall with.
if [ "$_CTX" = pointer ] && [ "$MEM0_UP" = 1 ] && [ -n "$KEY" ]; then
  if [ -n "$BRAND" ]; then
    echo "[agentic-memory-stack] memory online (brand $BRAND): recent sessions, locked facts and open goals are one mcp__mem0__memory_recall(query, brand) call away."
  else
    echo "[agentic-memory-stack] memory online: recent sessions, locked facts and open goals are one mcp__mem0__memory_recall(query) call away."
  fi
fi

# v0.13 SessionStart hydration: emit a one-line pointer to the stack repo's
# session_summary.md if present. v1.0 Phase 7B: resolve the repo from the operator
# receipt (~/.mem0/stack.env MEM0_REPO_ROOT_WSL) instead of a hardcoded dev path.
# Silent if the receipt/file is absent (e.g. a third party who didn't keep the repo).
[ -f "$HOME/.mem0/stack.env" ] && . "$HOME/.mem0/stack.env"
SS="${MEM0_REPO_ROOT_WSL:-}/docs/session_summary.md"
if [ -n "${MEM0_REPO_ROOT_WSL:-}" ] && [ -f "$SS" ]; then
  # Extract the first non-empty line under "**What's next:**"
  next=$(awk '
    /^\*\*What.s next:\*\*/ {found=1; next}
    found && /^[[:space:]]*$/ {next}
    found && /^-[[:space:]]/ {gsub(/^-[[:space:]]+/, ""); print; exit}
    found && /^[^*[:space:]]/ {exit}
  ' "$SS" 2>/dev/null | head -c 200)
  [ -n "$next" ] && echo "[agentic-memory-stack] last session next-up: $next"
fi

# MEMORY.md staleness. W3/F19: MEMORY.md is rebuilt by memory-index-refresh.ps1
# on its own 6h SessionStart throttle, DECOUPLED from the dream — the old
# "dream-consolidator may be failing" hint misdiagnosed this for months.
MEMORYMD="$HOME/.mem0/MEMORY.md"
if [ "$_ROLE" = brain ] && [ -f "$MEMORYMD" ]; then
  age_days=$(( ( $(date +%s) - $(stat -c %Y "$MEMORYMD") ) / 86400 ))
  [ "$age_days" -gt 8 ] && warnings+="MEMORY.md stale (${age_days}d old; memory-index-refresh.ps1 is not firing at SessionStart). "
fi

# Brand-scope integrity (2026-06-20): the nightly brand-scope-audit writes this status.
# Warn if any canonical fact ABOUT a brand is brand-untagged (invisible to that brand's
# sessions — the bug that hid the Brand-A pre-filled-pens fact). Self-clears next clean run.
BSSTATUS="$HOME/.mem0/brand-scope-status.json"
if [ "$_ROLE" = brain ] && [ -f "$BSSTATUS" ]; then
  nmis=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('n_misscoped',0))" "$BSSTATUS" 2>/dev/null || echo 0)
  [ "${nmis:-0}" -gt 0 ] && warnings+="brand-scope: ${nmis} canonical fact(s) brand-untagged (invisible to brand sessions; see brand-scope-audit.py). "
fi

# Contradiction-resolve trigger (2026-06-30): run the SAFE Codex resolver when the shim is UP
# (session-time only — it is NOT up at the Sun 05:00 systemd timer). It CLEARS false advisory flags
# + QUEUES genuine contradictions for human review (NEVER auto-hides — Codex over-promotes: a live
# run hid 3/4 CONSISTENT facts). Weekly-throttled; detached so it never blocks SessionStart. The
# weekly local sweep keeps minting advisory flags; this is what authoritatively resolves them.
RESOLVE_MARKER="$HOME/.mem0/last-contradiction-rejudge"
# WP-2: brain only. A replica targets its dormant local store (the run degraded to qdrant-unreachable
# and burned the weekly throttle) and, were a failover store ever raised, --apply would mutate a
# replica: the brain runs its own authoritative Sunday sweep.
if [ "$_ROLE" = brain ] && [ -n "${MEM0_REPO_ROOT_WSL:-}" ]; then
  _do=1
  if [ -f "$RESOLVE_MARKER" ]; then
    _age=$(( ( $(date +%s) - $(stat -c %Y "$RESOLVE_MARKER" 2>/dev/null || echo 0) ) / 86400 ))
    [ "$_age" -lt 7 ] && _do=0
  fi
  # v1.12: gate on MEM0_UP (cold morning = no sweep) + exec the DEPLOYED copy
  # (~/apps/mem0-scripts, B1/MEM-7), never the dev working tree. Placement stays at
  # SessionStart deliberately: the Codex shim is only reliably up at session time,
  # and the resolver is queue-only (never auto-hides) by design.
  # 2026-08-24 judge-resilience: at SessionStart the spawn hook may still be binding
  # the shim when the old inline probe fired (--max-time 2), which silently skipped
  # whole rejudge weeks. ensure-codex-shim.sh (idempotent, bounded) closes that — but
  # it can legitimately take ~30s+, and THIS hook runs synchronously in SessionStart:
  # blocking here past the harness hook timeout would kill the whole hook's output
  # (brand auto-load, cap warnings). So the ENTIRE ensure→gate→rejudge chain runs in
  # a detached subshell; SessionStart latency is unchanged, and a failed ensure
  # degrades to the exact pre-fix behavior (probe misses, rejudge skips this week).
  if [ "$_do" = 1 ] && [ "${MEM0_UP:-0}" = 1 ]; then
    _ENSURE="$HOME/apps/mem0-scripts/ensure-codex-shim.sh"
    [ -f "$_ENSURE" ] || _ENSURE="$MEM0_REPO_ROOT_WSL/scripts/wsl/ensure-codex-shim.sh"
    _PYB="$HOME/apps/mem0-server/.venv/bin/python"; [ -x "$_PYB" ] || _PYB=python3
    _SWEEP="$HOME/apps/mem0-scripts/contradiction-sweep.py"
    [ -f "$_SWEEP" ] || _SWEEP="$MEM0_REPO_ROOT_WSL/scripts/wsl/contradiction-sweep.py"
    (
      # On the Claude API provider the sweep calls the API itself: there is no shim to wait for.
      if [ "${MEM0_JUDGE_PROVIDER:-}" = anthropic ]; then
        touch "$RESOLVE_MARKER"
        nohup "$_PYB" "$_SWEEP" --rejudge-stamped --judge codex --apply >/dev/null 2>&1 &
        exit 0
      fi
      [ -f "$_ENSURE" ] && bash "$_ENSURE" 45 >/dev/null 2>&1
      if curl -sf --max-time 2 http://127.0.0.1:18792/health >/dev/null 2>&1; then
        # marker touched only when the rejudge actually fires — a failed ensure must
        # not burn the weekly throttle on a run that never happened.
        touch "$RESOLVE_MARKER"
        nohup "$_PYB" "$_SWEEP" --rejudge-stamped --judge codex --apply >/dev/null 2>&1 &
      fi
    ) >/dev/null 2>&1 &
  fi
fi

# Contradiction review queue: the safe resolver QUEUES genuine contradictions for human review
# instead of auto-hiding — surface the outstanding count so the operator promotes the real ones
# (--promote for a contradiction line, --resolve-supersede for a supersede line: the banner names both).
# MEM-13 (2026-07-03): own line, not the [storage-cap] warnings blob — the queue must be visible
# even when nothing is over cap. /health/deep mirrors it as checks.pending_contradiction_reviews.
RQ="$HOME/.mem0/contradiction-promote-review.jsonl"
if [ "$_ROLE" = brain ] && [ -s "$RQ" ]; then
  nrev=$(grep -c . "$RQ" 2>/dev/null)
  [ "${nrev:-0}" -gt 0 ] && echo "${nrev} contradiction verdict(s) await review (contradiction -> contradiction-sweep.py --promote <id>; supersede -> contradiction-sweep.py --resolve-supersede <id> --winner <w>; list -> ~/.mem0/contradiction-promote-review.jsonl)"
fi

# W3 AMS-05 heartbeat digest — one own-line (MEM-13 convention), silent when all
# clear. BRAIN ONLY since WP-2 (a replica's copies of these files are frozen; its health signal is the
# authority's one "[AMS]" line above). CHEAP FILE READS ONLY (the 1s cold-morning guard exists because serial
# curls once blocked sessions 15-30s; /health/deep is never called inline here).
# Windows-side files are reached via this script's own /mnt/c deployment path
# (review F10 — never $HOME for Windows artifacts: the two-homes bug class).
# No ack-stamp by design (review F11): overnight autonomous sessions would
# false-ack; the section count is a 48h window (idempotent, race-free) and
# alarm items key on live state so they re-show until actually cleared.
_hb=""
_WINPROFILE=""
case "${BASH_SOURCE[0]:-}" in
  /mnt/c/Users/*) _WINPROFILE="$(echo "${BASH_SOURCE[0]}" | sed -E 's#^(/mnt/c/Users/[^/]+)/.*#\1#')" ;;
esac
# Test seam: honoured only when set. The tests run this script from the repo path, never from
# /mnt/c/Users/*, so without it the morning-summary counter (and its role gate) is unreachable.
[ -n "${AMS_WINPROFILE_OVERRIDE:-}" ] && _WINPROFILE="$AMS_WINPROFILE_OVERRIDE"
if [ "$_ROLE" = brain ] && [ -n "$_WINPROFILE" ]; then
  _MS="$_WINPROFILE/.claude/state/dream/morning-summary.md"
  if [ -f "$_MS" ]; then
    # Tail-read (bounded — the file rotates at ~128KB but be defensive) and count
    # sections whose header date parses within 48h. Headers may carry mojibake
    # dashes from pre-W3 PS 5.1 runs — match on the leading '## ' + date shape only.
    _cutoff=$(( $(date +%s) - 172800 ))
    _nsec=$(tail -c 65536 "$_MS" 2>/dev/null | grep -E '^## ' | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}' | while read -r _d; do
      _e=$(date -d "$_d" +%s 2>/dev/null) || continue
      [ "$_e" -ge "$_cutoff" ] && echo x
    done | wc -l)
    [ "${_nsec:-0}" -gt 0 ] && _hb+="${_nsec} morning-summary section(s) in last 48h (review: ~/.claude/state/dream/morning-summary.md). "
  fi
fi
# 1.28.4 (register P5-11): the drift guard runs inside the brain's dream. A replica's copy of this
# state file is frozen at the last night the dream ran locally (before the authority cutover) and
# printed a permanent "DRIFT GUARD DEAD" here. Read it on the brain only ($_ROLE is read at the top).
_RDS="$HOME/.mem0/retrieval-drift-state.json"
if [ "$_ROLE" = brain ] && [ -f "$_RDS" ]; then
  _rd=$(python3 -c "
import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: sys.exit(0)
bits=[]
if d.get('alarm'): bits.append('DRIFT ALARM standing (%s/%s retrievable, hwm %s)' % (d.get('before_retrievable'), d.get('n_total'), d.get('hwm')))
if int(d.get('consecutive_snapshot_failures') or 0) >= 2: bits.append('DRIFT GUARD DEAD (>=2 snapshot failures)')
if d.get('compat_fallback') and not d.get('last_compare_ts'): bits.append('drift guard in compat-fallback (update moat checkout)')
print('; '.join(bits))" "$_RDS" 2>/dev/null)
  [ -n "$_rd" ] && _hb+="$_rd. "
fi
_CSW="$HOME/.mem0/contradiction-sweep.jsonl"
if [ "$_ROLE" = brain ] && [ -s "$_CSW" ]; then
  # grep -c prints the count even on zero matches (exit 1) — no ||-fallback, it
  # would append a second line and break the -ge integer test (diff-review fix 4).
  # W5 T3.5: the streak reads NORMAL sweep lines only — mode-tagged lines
  # (rejudge-stamped / evidence-sweep / retrieval-pairs) have their own
  # semantics and a burst of them must not fake a dead judgment leg.
  _noop=$(grep -v '"mode":' "$_CSW" 2>/dev/null | tail -n 3 | grep -c '"outcome": *"no-op' 2>/dev/null)
  [ "${_noop:-0}" -ge 3 ] && _hb+="contradiction sweep: 3+ consecutive no-op runs (judgment leg dead — see AMS-07). "
fi
# W6 D5: job-queue signals — a cheap FILE read of the jobs.py mirror (never
# the sqlite db; the banner's no-/health/deep pin applies to db opens in
# spirit). Age-gated (F7d): a stale mirror is itself the alarm.
_JHB="$HOME/.mem0/jobs-heartbeat.json"
if [ "$_ROLE" = brain ] && [ -s "$_JHB" ]; then
  _jq=$(python3 -c "
import json, sys, datetime as dt
try:
    d = json.load(open(sys.argv[1]))
    ts = dt.datetime.fromisoformat(str(d.get('ts')).replace('Z', '+00:00'))
    age_h = (dt.datetime.now(dt.timezone.utc) - ts).total_seconds() / 3600
    bits = []
    if age_h > 192: bits.append('job-queue mirror STALE %.0fh (dead queue?)' % age_h)
    if int(d.get('failed_24h') or 0) > 0: bits.append('%d job(s) FAILED in 24h (jobs.py status <name>)' % int(d['failed_24h']))
    if d.get('oldest_queued_age_s') and float(d['oldest_queued_age_s']) > 172800: bits.append('a queued job has waited %.0fh (stuck row?)' % (float(d['oldest_queued_age_s'])/3600))
    if d.get('oldest_running_age_s') and float(d['oldest_running_age_s']) > 172800: bits.append('a job has been RUNNING %.0fh (wedged claim - jobs.py status <name>)' % (float(d['oldest_running_age_s'])/3600))
    print('; '.join(bits))
except Exception:
    pass" "$_JHB" 2>/dev/null)
  [ -n "$_jq" ] && _hb+="$_jq. "
fi
[ -n "$_hb" ] && echo "[heartbeat] $_hb"

[ -n "$warnings" ] && echo "[storage-cap] $warnings Triage with: python scripts/wsl/audit-flags-triage.py --summary  (then --resolve --reason ...)."
exit 0
