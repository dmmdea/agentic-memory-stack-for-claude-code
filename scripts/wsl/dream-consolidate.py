#!/usr/bin/env python3
"""dream-consolidate.py — the nightly consolidator on the native authority (spec §4, register P1-3).

Port of scripts/windows/dream-consolidate.ps1 (4-phase pattern orient -> gather -> consolidate ->
prune, from grandamenium/dream-skill MIT; phase 3.5 autonomous canonical promotion behind the 4C
gate; phase 5 retrieval-drift canary). The PowerShell original keeps running on the WSL brain until
the Phase 5 gate retires it.

What differs on the authority, and why:
- GATHER READS THE STORE, NOT PC TRANSCRIPTS. The PCs' transcripts never reach the authority
  (centralised transcript extraction was cut in review, spec §2/§12): each PC's L1a extractor is
  the transcript reader and its facts land here as evidence. The gather window is therefore the
  last 36 h of evidence (source-tagged) plus the recent episodes, with any transcripts that DO
  exist locally appended exactly as the PS did (a box may run its own Claude Code sessions).
- ONE JUDGE, ONE LOCK. Every Codex call goes through codex_shim_client.judge on the native
  transport; the file lock inside it is the single-flight mutex. This process also holds
  ~/.mem0/maintenance/dream.lock for the whole cycle so a chain re-entry cannot overlap.
- QUOTA GATE (spec §4): before the first judge call the newest Codex plan-window probe is read
  (codex-usage-report.py --probe writes it; the dream step runs that first) and the cycle is
  skipped, receipted and NOT throttle-marked when the window has less than the 25 % reserve.
- NO CATCH-UP SCRIPT: ams-nightly.timer is Persistent= and the boot guard covers a missed night.
- NOTHING UNDER /tmp: the drift snapshots and every receipt live under ~/.mem0/maintenance/dream
  (a symlink into the dataset; the root disk carries no AMS state).

Exit codes: 0 for every completed OR deliberately skipped cycle (throttle, quota, dedup mutex, no
signals; the receipt note says which); 4 when the authority is unreachable; 5 when a phase
FAILED (judge call failed, malformed judge JSON, index build failed). A failed phase must
receipt ok:false, or /health/maintenance could never report a dream that breaks every night.

Step outcome (C1, scripts/wsl/ams-step.sh): exit 0 says the dream finished, not that it did its job.
Under the chain it also writes one line to $AMS_OUTCOME_FILE - `ok {counts}` or `degraded:<reasons>
{counts}` (posted-<p>-of-<c>, drift-snapshot-failed, canonical-fetch-failed, canonical-fetch-truncated,
autopromote-failed-<n>) - counts
being {signals, consolidated, posted, spooled, replayed, replay_failed, spool_depth, nominated,
structural_rejected, promoted, promote_failed, gate_blocked}. Phase 3 waits for a warm embedder first (up to
10 min), and an insight whose POST fails is spooled to dream/insight-spool.jsonl and replayed first
on the next run.
"""
from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # deployed flat: ~/apps/mem0-scripts
import ams_env  # noqa: E402
import autopromote_lib as ap  # noqa: E402
import brand_routing  # noqa: E402
import codex_usage  # noqa: E402

# The server package (codex_shim_client, redact) lives beside the scripts in the repo and under
# ~/apps/mem0-server when deployed (contradiction-sweep.py's layout-aware bridge).
for _cand in (Path(__file__).resolve().parents[2] / "mem0-server", Path.home() / "apps" / "mem0-server"):
    if _cand.is_dir():
        sys.path.insert(0, str(_cand))
        break
import embedder_profile as ep  # noqa: E402  (the memories collection of the active embedding space)
try:
    import codex_shim_client as _csc
except Exception:  # noqa: BLE001 — the dream must still import for a dry run without the server package
    _csc = None
try:
    from redact import redact_secrets as _redact
except Exception:  # noqa: BLE001
    def _redact(text):  # type: ignore[misc]
        return text

import httpx  # noqa: E402

COMPONENT = "dream"
THROTTLE_S = 82800            # 23 h, NOT 24 h (2026-07-24): the stamp lands ~1 min after 03:00
# 1.37.0 (audit NC-05, operator decision 2026-10-18): the insight phases (gather + consolidate, about
# 25k Codex tokens a night) run once a week; promotion, the store judge and the index still run every
# night. 6.5 days, so the stamp landing a minute after 03:00 never pushes the run to the 8th night.
# AMS_DREAM_INSIGHT_INTERVAL_S overrides it (0 = every night, as before).
INSIGHT_INTERVAL_S = int(os.environ.get("AMS_DREAM_INSIGHT_INTERVAL_S", "561600"))
EVIDENCE_WINDOW_H = 36
DEDUP_LOCK_MAX_MIN = 30
TRANSCRIPT_FILES = 10
TRANSCRIPT_TURNS = 48
TRANSCRIPT_CHARS = 6000
GATHER_TIMEOUT_S = 180
SYNTH_TIMEOUT_S = 240
MORNING_ROTATE_BYTES = 131072
MORNING_KEEP_SECTIONS = 20
# The embedder idles out after 5 minutes and llama-swap can fail its cold load (2026-09-24: 167 x 500 in
# 96 minutes around the 03:00 chain). Phase 3 embeds (drift snapshot, insight POSTs), so it waits for a
# warm embedder first: 21 probes 30 s apart = 10 minutes, then proceeds and lets the outcome say what broke.
EMBEDDER_WAIT_S = 600
EMBEDDER_STEP_S = 30
# An insight POST that fails is spooled here and replayed FIRST on the next run: the consolidator's
# output is one night's judge spend, and a 500 at post time must not be the end of it.
SPOOL_NAME = "insight-spool.jsonl"
# hook_contract.py KNOWN_HOOK_CONTRACT_VERSIONS: '17.0' is the /v1/memories/search wire contract. The dream's
# own searches carried no version, which is what /health/deep hook_contract.missing mostly counted.
SEARCH_HOOK_CONTRACT_VERSION = "17.0"
# The canonical fetch filters by tier with threshold 0, so its answer is the whole canonical set whatever the query
# says, up to the server's cap on one search (_search_core: min(limit, 500)); the text only has to be non-empty
# (mem0 2.1.0 rejects an empty or whitespace-only query). A full page means the set may be cut: the night reads
# degraded:canonical-fetch-truncated (37 canonicals live on 2026-10-08).
CANONICAL_FETCH_QUERY = "canonical facts"
CANONICAL_FETCH_LIMIT = 500

# ---- store judge (register P4-1b) --------------------------------------------------------
# The fleet's per-workspace auto-memory stores are maintained deterministically on every PC
# (`ams-store gate` and `sync`), and JUDGED once a night here, on the hub's own checkout.
# This phase does not touch a store: it writes a PLAN, and `ams-step-store-judge` applies it
# with `ams-store judge-apply`, where every apply-guard lives. The split is deliberate - the
# model's output is data that a guarded applier may refuse, never an edit it performs.
STORE_JUDGE_PHASE = "store-judge"
STORE_JUDGE_TIMEOUT_S = 240
# One prompt per store, bounded. A store with hundreds of over-cap lines would otherwise
# build a prompt no budget survives; the rest wait for tomorrow's attempt, and the
# convergence floor in `derive` holds the index under the caps meanwhile.
STORE_JUDGE_MAX_CANDIDATES = 40
STORE_JUDGE_CANDIDATES_TIMEOUT_S = 120
# P5-10 (2026-09-19): the checkout syncs only inside the chain, so at 03:00 its store was the
# PREVIOUS night's. A session had edited two of the facts the judge then migrated from the stale
# copies, and the chain's own post-apply merge met modify-vs-delete and kept the edited files -
# `resurrected`, the deletion table working as designed on a wrong-input decision. The plan is
# now written only against a checkout that synced seconds earlier.
STORE_JUDGE_SYNC_TIMEOUT_S = 300
PLAN_VERSION = 1


def log(msg: str) -> None:
    ams_env.log(COMPONENT, msg)


def _now(now) -> dt.datetime:
    if isinstance(now, dt.datetime):
        return now if now.tzinfo else now.replace(tzinfo=dt.timezone.utc)
    if isinstance(now, str) and now:
        d = dt.datetime.fromisoformat(now.replace("Z", "+00:00"))
        return d if d.tzinfo else d.replace(tzinfo=dt.timezone.utc)
    return dt.datetime.now(dt.timezone.utc)


def _parse_ts(s) -> dt.datetime | None:
    try:
        d = dt.datetime.fromisoformat(str(s).replace("Z", "+00:00"))
        return d if d.tzinfo else d.replace(tzinfo=dt.timezone.utc)
    except (ValueError, TypeError, AttributeError):
        return None


def _sleep(seconds: float) -> None:
    """The embedder wait's clock, one seam so a test does not sit through ten minutes."""
    time.sleep(seconds)


def _insight_hash(text: str) -> str:
    return hashlib.sha256(" ".join(str(text).split()).encode("utf-8")).hexdigest()[:24]


def _clip(s, n: int) -> str:
    s = "" if s is None else str(s)
    return s if len(s) <= n else s[:n]


# ---------------------------------------------------------------------------------------------
# mem0 client (the HTTP surface the PS helpers used, one place)
# ---------------------------------------------------------------------------------------------
class Mem0Client:
    def __init__(self, url: str, key: str, user_id: str, http: httpx.Client | None = None):
        self.url = url.rstrip("/")
        self.key = key
        self.user_id = user_id
        self.http = http or httpx.Client(timeout=30.0)
        # 1.32.5: carries the service key when the unit loaded it (the insight add needs it).
        self.h = ams_env.mem0_headers(key)

    def _get(self, path: str, timeout: float = 5.0):
        r = self.http.get(f"{self.url}{path}", headers=self.h, timeout=timeout)
        r.raise_for_status()
        return r.json()

    def health(self) -> bool:
        try:
            return bool(self._get("/health").get("ok"))
        except Exception:  # noqa: BLE001
            return False

    def health_embedder(self) -> bool:
        """True once GET /health/embedder answers ok (it warms the embedder; a cold or dead one is a 503)."""
        try:
            return bool(self._get("/health/embedder", timeout=30.0).get("ok"))
        except Exception:  # noqa: BLE001
            return False

    def health_deep(self) -> dict | None:
        try:
            return self._get("/health/deep", timeout=30.0)
        except Exception:  # noqa: BLE001
            return None

    def evidence(self, limit: int = 100) -> list[dict]:
        d = self._get(f"/v1/memories?user_id={self.user_id}&limit={limit}", timeout=30.0)
        return list(d.get("results", d) if isinstance(d, dict) else d) or []

    def all_points(self, qdrant_url: str = "http://127.0.0.1:6333", collection: str | None = None) -> list[dict]:
        """Every point of the live collection, NEWEST FIRST, in the /v1/memories record shape
        ({id, memory, created_at, updated_at, metadata:{tier, source, ...}}). GET /v1/memories is
        mem0 get_all — an unordered top_k over a 13k-point store — so "the last 36 h" cannot be
        read from it (the first live run saw no recent evidence in a store that had plenty).
        The nightly index build scrolls the same way; the tenant filter is applied here."""
        col = collection or ep.collection("memories")
        pts, off = [], None
        while True:
            body = {"limit": 256, "with_payload": True, "with_vector": False,
                    "filter": {"must": [{"key": "user_id", "match": {"value": self.user_id}}]}}
            if off is not None:
                body["offset"] = off
            r = self.http.post(f"{qdrant_url.rstrip('/')}/collections/{col}/points/scroll", json=body, timeout=30.0)
            r.raise_for_status()
            res = r.json().get("result") or {}
            for p in res.get("points") or []:
                pl = p.get("payload") or {}
                if pl.get("retrievable") is False:
                    continue
                # a superseded fact must not feed the consolidation; a partial annotation does not hide
                if pl.get("superseded_by"):
                    continue
                meta = {k: v for k, v in pl.items() if k not in ("data", "memory", "hash", "user_id")}
                pts.append({"id": str(p.get("id")), "memory": pl.get("data") or pl.get("memory") or "",
                            "created_at": pl.get("created_at") or "", "updated_at": pl.get("updated_at") or "",
                            "user_id": pl.get("user_id"), "metadata": meta})
            off = res.get("next_page_offset")
            if not off:
                break
        pts.sort(key=lambda e: str(e.get("created_at") or ""), reverse=True)
        return pts

    def search_canonical(self) -> list[dict]:
        # FIX 6 + A4a: filter-only fetch so the canonical set comes back (to CANONICAL_FETCH_LIMIT); the server
        # requires a scope key in filters (user_id) or it 500s. threshold 0 so no canonical is dropped
        # by its cosine to the query (the request default is 0.1), and a fixed non-empty query because
        # mem0 2.1.0 rejects an empty one (HTTP 500, which this fetch would read as "no canonicals").
        body = {"query": CANONICAL_FETCH_QUERY,
                "query_class": "canonical",
                "allow_cross_brand": True,
                "filters": {"tier": "canonical", "user_id": self.user_id},
                "limit": CANONICAL_FETCH_LIMIT, "threshold": 0.0, "raw": True,
                "hook_contract_version": SEARCH_HOOK_CONTRACT_VERSION}
        r = self.http.post(f"{self.url}/v1/memories/search", headers=self.h, json=body, timeout=10.0)
        r.raise_for_status()
        d = r.json()
        return list(d.get("results", d) if isinstance(d, dict) else d) or []

    def goals(self, status: str, limit: int) -> list[dict]:
        return list(self._get(f"/v1/goals?status={status}&limit={limit}") or [])

    def open_questions(self, status: str, limit: int) -> list[dict]:
        return list(self._get(f"/v1/open_questions?status={status}&limit={limit}") or [])

    def episodes(self, recent: int) -> list[dict]:
        # finished sessions only: the unfinished ones carry the newest ended_at and would fill the window
        # (an older server ignores ?state=, and _cycle drops unfinished rows by their state either way)
        return list(self._get(f"/v1/episodes?recent={recent}&state=complete") or [])

    def add(self, text: str, metadata: dict):
        body = {"messages": text, "user_id": self.user_id, "infer": False, "metadata": metadata}
        r = self.http.post(f"{self.url}/v1/memories", headers=self.h, json=body, timeout=15.0)
        r.raise_for_status()
        d = r.json()
        try:
            return d["results"][0]["id"]
        except (KeyError, IndexError, TypeError):
            return True

    def patch_metadata(self, mid: str, metadata: dict, actor: str, reason: str) -> bool:
        body = {"metadata": metadata, "actor": actor, "reason": reason}
        r = self.http.patch(f"{self.url}/v1/memories/{mid}/metadata", headers=self.h, json=body, timeout=5.0)
        r.raise_for_status()
        return True

    def read_memory_md(self) -> str:
        try:
            return (Path.home() / ".mem0" / "MEMORY.md").read_text(encoding="utf-8")
        except OSError:
            return ""


# ---------------------------------------------------------------------------------------------
# pure helpers (ported from memory-common.ps1)
# ---------------------------------------------------------------------------------------------
def extract_json(text: str | None, expected_key: str):
    """Extract-JsonFromText: fence strip -> bare top-level array (wrapped under the key; the
    2026-09-07 empty-list case) -> whole-object parse -> regex fallback. None when nothing fits."""
    if not text or not text.strip():
        return None
    cleaned = re.sub(r"```(?:json)?\s*", "", text, flags=re.S)
    cleaned = re.sub(r"```\s*", "", cleaned)
    trimmed = cleaned.strip()
    if trimmed.startswith("["):
        try:
            arr = json.loads(trimmed)
            if isinstance(arr, list):
                return {expected_key: arr}
        except ValueError:
            pass
    try:
        obj = json.loads(cleaned)
        if isinstance(obj, dict) and expected_key in obj:
            return obj
    except ValueError:
        pass
    m = re.search(r'\{[^{}]*"' + re.escape(expected_key) + r'"\s*:\s*\[[^\]]*\][^{}]*\}', cleaned, flags=re.S)
    if m:
        try:
            return json.loads(m.group(0))
        except ValueError:
            return None
    return None


def recent_transcript_turns(path: Path, max_turns: int = TRANSCRIPT_TURNS, max_chars: int = TRANSCRIPT_CHARS) -> str | None:
    """Get-RecentTranscriptTurns: bounded tail read (512 KB), oversized records skipped (the
    24.6 MB single-line transcript that pegged a core for 11 h), secrets redacted, newest-bounded."""
    tail_bytes, max_record = 524288, 262144
    try:
        with open(path, "rb") as fh:
            fh.seek(0, os.SEEK_END)
            size = fh.tell()
            seeked = size > tail_bytes
            fh.seek(-tail_bytes if seeked else 0, os.SEEK_END)
            raw = fh.read().decode("utf-8", errors="replace")
    except OSError:
        return None
    if not raw.strip():
        return None
    records = raw.split("\n")
    if seeked and len(records) > 1:
        records = records[1:]
    turns = []
    for line in reversed(records):
        line = line.rstrip("\r")
        if not line.strip() or len(line) > max_record:
            continue
        try:
            obj = json.loads(line)
            # Only conversation turns: a logged request payload (type api-request-blob) and text the
            # harness injects (isMeta) carry a role and text too, and are not what the session said.
            rec_type = obj.get("type")
            if (rec_type and rec_type not in ("user", "assistant")) or obj.get("isMeta") is True:
                continue
            msg = obj.get("message") or {}
            role, content = msg.get("role"), msg.get("content")
            if role not in ("user", "assistant") or not content:
                continue
            text = content if isinstance(content, str) else "\n".join(
                c.get("text", "") for c in content if isinstance(c, dict) and c.get("type") == "text")
            if text:
                turns.append(f"[{role}] {text}")
                if len(turns) >= max_turns:
                    break
        except (ValueError, AttributeError):
            continue
    turns.reverse()
    if not turns:
        return None
    joined = _redact("\n\n".join(turns)) or ""
    return joined[-max_chars:] if len(joined) > max_chars else joined


def gather_transcripts(transcripts_dir: str, now: dt.datetime) -> str:
    """Last 36 h of local *.jsonl transcripts (10 newest files), as the PS did. Empty when the
    directory does not exist — on the authority that is the normal case."""
    if not transcripts_dir:
        return ""
    root = Path(transcripts_dir)
    if not root.is_dir():
        return ""
    cutoff = now.timestamp() - EVIDENCE_WINDOW_H * 3600
    files = [p for p in root.rglob("*.jsonl") if p.is_file() and p.stat().st_mtime > cutoff]
    files.sort(key=lambda p: p.stat().st_mtime, reverse=True)
    out = []
    for f in files[:TRANSCRIPT_FILES]:
        turns = recent_transcript_turns(f)
        if turns:
            mtime = dt.datetime.fromtimestamp(f.stat().st_mtime, dt.timezone.utc).isoformat()
            out.append(f"=== transcript: {f.name} (mtime={mtime}) ===\n{turns}\n")
    return "\n".join(out)


def evidence_window(evidence: list[dict], now: dt.datetime, hours: int = EVIDENCE_WINDOW_H, cap: int = 60) -> list[dict]:
    """Evidence records created inside the window (undated records are kept: absence of a stamp
    is not evidence of age), newest first, capped."""
    cutoff = now - dt.timedelta(hours=hours)
    keep = []
    for e in evidence:
        ts = _parse_ts(e.get("created_at") or (e.get("metadata") or {}).get("created_at"))
        if ts is None or ts >= cutoff:
            keep.append(e)
    keep.sort(key=lambda e: str(e.get("created_at") or ""), reverse=True)
    return keep[:cap]


def _mem_text(e: dict) -> str:
    return str(e.get("memory") or e.get("data") or e.get("text") or "")


def _tier(e: dict):
    return (e.get("metadata") or {}).get("tier")


def insight_brand(source_ids: list, by_id: dict, shared: set) -> str | None:
    """The brand an insight is written under: the brand held by MORE THAN HALF of the memories it
    cites (neutral sources count in the denominator), unless that brand is a shared label. No
    majority -> None, and the insight stays brand-neutral. Insights used to carry no brand at all,
    so a client brand's facts leaked into every other brand's recall through them."""
    if not source_ids:
        return None
    counts: dict[str, int] = {}
    for sid in source_ids:
        b = str(((by_id.get(str(sid)) or {}).get("metadata") or {}).get("brand") or "").strip()
        if b:
            counts[b] = counts.get(b, 0) + 1
    if not counts:
        return None
    brand, n = max(counts.items(), key=lambda kv: kv[1])
    if n * 2 <= len(source_ids) or brand.lower() in shared:
        return None
    return brand


def _lines(items) -> str:
    return "\n".join(items)


# ---------------------------------------------------------------------------------------------
# prompts (verbatim from the PS, with the authority's gather input named)
# ---------------------------------------------------------------------------------------------
def gather_prompt(memorymd, insights, episodes, open_goals, blocked_goals, open_questions, corpus) -> str:
    return f"""You are reading the last 36h of captured evidence and conversation transcripts to identify HIGH-SIGNAL events for memory consolidation. Output STRICT JSON:
{{"signals":[{{"kind":"correction|decision|surprise|contradiction","text":"...","source_transcript":"...","priority":1-5}}]}}

Prioritize signals that REDUCE UNCERTAINTY or CONTRADICT existing memory (Information Gain principle):
- CORRECTIONS: user said "actually X" / "no, Y" / "wait" / "stop" / "that's wrong" - these are the strongest signals.
- DECISIONS: locked-in choices ("ok let's do X", "go with Y", "approved")
- SURPRISES: outcomes the user didn't expect (positive or negative)
- CONTRADICTIONS: claims that conflict with the existing memory index below

Existing memory index (do NOT restate; only flag what contradicts it):
{memorymd}

Existing insights (do NOT restate; only update if newer evidence supersedes):
{insights}

Recent sessions (episodic context — use to detect goal continuity and contradictions across sessions; the Information Gain principle prefers SURPRISES vs these established goals):
{episodes}

Active goals (top OPEN by priority):
{open_goals}

Currently BLOCKED goals (sources of friction):
{blocked_goals}

Open frontier questions (Epistemic Reachability — what we know we don't know):
{open_questions}

PRIORITY: surprises in the evidence that RESOLVE an open question are HIGHEST signal. Treat them as the strongest source of insight.

VALUE IMPROVEMENT priority: surprises that ADVANCE the OPEN goals or UNBLOCK the BLOCKED goals are HIGHEST signal. Corrections that CONTRADICT an existing goal's premise are also HIGHEST signal. Treat goal continuity across sessions as Information Gain when the current session moves a goal forward or reveals a block.

Rules:
- Max 8 signals. Drop low-priority ones first.
- Each signal: <=30 words, self-contained, declarative.
- priority 5 = corrects an existing canonical/insight; priority 1 = generic confirmation.
- If nothing surprising/correcting/deciding happened: {{"signals":[]}}.

Recent evidence and transcripts:
{corpus}
"""


def consolidate_prompt(signal_bullets: str, evidence_bullets: str) -> str:
    return f"""You are a memory consolidator. Synthesize 1-3 INSIGHTS that emerge from BOTH the surprise/correction signals below AND the recent evidence. Output STRICT JSON:
{{"insights":[{{"text":"...","source_signal_indexes":[0,2],"source_memory_ids":["..."],"confidence":0.7}}]}}

Rules:
- Each insight: <=40 words, declarative, durable.
- An insight must integrate >=1 signal AND >=1 evidence id (lineage matters).
- Resolve contradictions: newer evidence + corrections WIN over older statements.
- If nothing crosses the bar of "more than the sum of its parts": {{"insights":[]}}.

Surprise/correction signals (priority-weighted):
{signal_bullets}

Recent evidence (use ids in source_memory_ids):
{evidence_bullets}
"""


def promote_prompt(evidence_bullets: str, canonical_facts: list[str]) -> str:
    canon = _lines(f"- {c}" for c in canonical_facts[:30])
    return f"""You are a precision-first memory curator. Review the evidence memories below and nominate ONLY those that meet ALL of the following strict criteria for promotion to canonical (ground-truth) tier:

PROMOTE ONLY IF the memory is:
1. EVERGREEN — will still be true in a year (no time-bound or session-specific content)
2. DECLARATIVE — a fact, operator preference, locked decision, or environment invariant (never a task, status update, ship log, or action item)
3. GROUND-TRUTH — operator-stated or a verifiable environment fact (not speculation or inference)
4. CROSS-SESSION — relevant beyond the current session or project
5. HIGH-CONFIDENCE — you are certain it belongs in the authority tier
6. CONSEQUENTIAL — a later decision or action depends on it (a true fact that nothing will ever turn on does not belong in the authority tier)

NEVER nominate: tasks, ship logs, status updates, transient debugging notes, brand/voice content, speculation, the momentary state of a service or machine ("X is up", "X is running"), a one-off value from a single task, an account alias or an inventory detail that no decision depends on, anything imperative (rules/orders), anything already in the canonical set, or anything where you are unsure.

PRECISION OVER RECALL: when in doubt, omit. A missed nomination is cheap (it will be re-reviewed tomorrow); a wrong authority-write is not.

Return STRICT JSON only — no prose, no markdown:
[{{"memory_id":"<id>","reason":"<why this is canonical: <=30 words>","confidence":<0.0-1.0>}}]

If nothing meets the bar, return: []

Evidence memories to evaluate:
{evidence_bullets}

Existing canonical facts (do NOT re-nominate anything that duplicates these):
{canon}
"""


# ---------------------------------------------------------------------------------------------
# collaborators with real side effects (injectable)
# ---------------------------------------------------------------------------------------------
def store_judge_prompt(workspace: str, shorten: list[dict], migrate: list[dict],
                       lines: int | None = None, line_trigger: int | None = None,
                       line_target: int | None = None) -> str:
    """One store's offer set, as the prompt the nightly judge answers.

    The offer set comes from the binary (`judge-apply --candidates`), which already excludes
    doctrine and already-sealed lines, so the model is never shown a line it may not touch.
    Everything it returns is re-checked at apply time anyway.

    `lines`, `line_trigger` and `line_target` are the store's index line count and the budget the
    binary holds it to (also from `--candidates`). Over the trigger, the prompt says MIGRATE is
    the preferred verdict for a pullable fact and that KEEP does not shield it from the apply-time
    oldest-first line floor. A binary that predates those fields gives None and the budget
    paragraph is left out, so the prompt reads as it did.
    """
    budget = ""
    if isinstance(lines, int) and isinstance(line_trigger, int) and isinstance(line_target, int):
        if lines >= line_trigger:
            budget = (f"\nLine budget: this store's index is {lines} lines against a line trigger of "
                      f"{line_trigger} and a target of {line_target}; lines past 200 are not injected at all. "
                      f"The store is OVER its line trigger, so MIGRATE is the preferred verdict for a pullable "
                      f"project or reference fact, and KEEP does not protect a pullable fact: whatever you KEEP, "
                      f"the apply step still migrates the oldest pullable facts until the store is back at "
                      f"{line_target} lines. Choose which ones go instead of leaving that to age alone.\n")
        else:
            budget = (f"\nLine budget: this store's index is {lines} lines against a line trigger of "
                      f"{line_trigger} and a target of {line_target}. It is not over its line trigger, so "
                      f"KEEP is a fine verdict for a pullable fact.\n")
    def _bullets(items: list[dict], kind: str) -> str:
        out = []
        for c in items:
            hook = _clip(str(c.get("Hook") or ""), 200)
            desc = _clip(str(c.get("Description") or ""), 200)
            out.append(f'- {c.get("Slug")} [{kind}, {c.get("Bytes")} B, type={c.get("Type")}]\n'
                       f'  hook: {hook}\n  description: {desc}')
        return "\n".join(out) if out else "- (none)"

    return f"""You maintain one Claude Code auto-memory store: {workspace}. Decide each candidate below. Output STRICT JSON:
{{"decisions":[{{"slug":"x.md","verb":"SHORTEN","new_hook":"..."}},{{"slug":"y.md","verb":"MIGRATE"}},{{"slug":"z.md","verb":"KEEP"}}]}}

Verbs:
- SHORTEN: the index line is over the 130 B cap. Give a STRICTLY SHORTER new_hook that keeps the
  trigger detail a future session searches for (the error string, the flag, the path, the number).
  Losing the anchor is worse than leaving the line long: a rewrite that keeps the topic and drops
  the specifics is REJECTED at apply time.
- MIGRATE: the fact is reference material a session rarely needs in context. It moves to the
  searchable corpus and leaves the index. Prefer MIGRATE for narrow, self-contained facts.
- KEEP: leave it exactly as it is. The safe default, and the right answer whenever unsure
  (unless the line budget below says the store is over its line trigger).

Rules:
- One decision per slug, at most one verb each. Slugs exactly as given.
- SHORTEN carries new_hook and nothing else; MIGRATE and KEEP carry no new_hook.
- Never invent a slug that is not listed.
- Deciding nothing is valid: {{"decisions":[]}}.
{budget}
Over-cap lines (SHORTEN or KEEP):
{_bullets(shorten, "over-cap")}

Pullable facts (MIGRATE or KEEP):
{_bullets(migrate, "pullable")}
"""


def _ams_store_bin() -> str:
    """The store binary the authority installer put in /usr/local/bin."""
    return (os.environ.get("AMS_STORE_BIN")
            or ams_env.stack_env().get("MEM0_AMS_STORE_BIN")
            or "/usr/local/bin/ams-store").strip()


def _ams_checkout_root() -> str:
    """The hub's own checkout: <root>/projects is the work tree, <root>/state the state root
    (holding role=hub). Empty means this box has no checkout and the phase is a no-op.

    The environment wins, then stack.env - the same precedence as every other install value
    (see ams_env.eval_root). Reading stack.env is what makes this work AT ALL under the
    nightly chain: the plan is written by ams-step-dream.service, whose unit carries the
    credentials and the transport but not the store variables, so an env-only lookup skipped
    the phase every night and no plan was ever written - the applier would have run the
    deterministic path forever with every test green. Found by reading the deployed unit
    after the first live install, not by any test.
    """
    return (os.environ.get("AMS_STORE_CHECKOUT")
            or ams_env.stack_env().get("MEM0_AMS_CHECKOUT")
            or "").strip()


def _ams_hub_host() -> str:
    """The MagicDNS name the sync's remote policy pins the hub to: the store-judge unit's
    AMS_STORE_HUB_HOST, else the host part of stack.env's MEM0_AMS_HUB (user@host:repo.git).
    Empty means the policy checks shape only - the sync still runs."""
    host = os.environ.get("AMS_STORE_HUB_HOST", "").strip()
    if host:
        return host
    hub = ams_env.stack_env().get("MEM0_AMS_HUB", "").strip()
    if "@" in hub and ":" in hub:
        return hub.split("@", 1)[1].split(":", 1)[0].strip()
    return ""


def _plan_schema_path() -> Path | None:
    """The deployed schema sits beside this script (linux-authority.sh copies it there); a
    repo checkout keeps it under docs/schemas. Returns whichever exists, else None."""
    here = Path(__file__).resolve().parent
    for p in (here / "judge-plan.schema.json",
              here.parents[1] / "docs" / "schemas" / "judge-plan.schema.json"):
        if p.exists():
            return p
    return None


def validate_plan(plan: dict) -> str:
    """"" when the plan validates, else the first error, one line.

    The schema is GENERATED from the Go types `ams-store judge-apply` decodes with, so a plan
    that validates here is one the applier accepts. A plan that does NOT validate is never
    written: the step treats a missing plan as a deterministic-only night, which is a correct
    (if unproductive) outcome, while a malformed plan would make the applier refuse the whole
    file and take every store's decisions down with it.
    """
    path = _plan_schema_path()
    if path is None:
        return "the judge-plan schema is not deployed beside this script"
    try:
        import jsonschema  # noqa: PLC0415
    except Exception as e:  # noqa: BLE001
        return f"jsonschema is not importable: {e}"
    try:
        schema = json.loads(path.read_text(encoding="utf-8"))
        cls = jsonschema.validators.validator_for(schema)
        errs = sorted(cls(schema).iter_errors(plan), key=lambda e: list(e.path))
    except Exception as e:  # noqa: BLE001
        return f"schema load failed: {e}"
    if errs:
        return f"{list(errs[0].path)}: {errs[0].message}"
    return ""


def _run_deployed(script: str, env: dict | None = None) -> tuple[int, str]:
    """Run a sibling maintenance script with THIS interpreter: the deployed copy under
    ~/apps/mem0-scripts when it exists (never the dev tree at 3 am), else the repo sibling."""
    deployed = Path.home() / "apps" / "mem0-scripts" / script
    target = deployed if deployed.exists() else Path(__file__).resolve().parent / script
    try:
        cp = subprocess.run([sys.executable, str(target)], capture_output=True, text=True, timeout=1800,
                            env=dict(os.environ, **(env or {})))
        return cp.returncode, (cp.stdout + cp.stderr).strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        return 1, str(e)


def _canonize(memory_id: str, reason: str) -> tuple[int, str]:
    """mem0-canonize.sh --actor dream-autopromote (the deployed copy); list argv, no shell quoting.
    Success is judged by the OUTPUT (a tier=canonical body), never the exit code alone."""
    deployed = Path.home() / "apps" / "mem0-scripts" / "mem0-canonize.sh"
    script = deployed if deployed.exists() else Path(__file__).resolve().parent / "mem0-canonize.sh"
    try:
        cp = subprocess.run(["bash", str(script), "--actor", "dream-autopromote", memory_id, reason],
                            capture_output=True, text=True, timeout=120, env=dict(os.environ))
        return cp.returncode, (cp.stdout + cp.stderr).strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        return 1, str(e)


def _real_eval_runner(eval_root: str):
    """Runs retrieval_drift.py subcommands with cwd = its own directory so the argv stays short
    and the harness' sibling imports resolve; env carries the authority URL/key/tenant."""
    cwd = Path(eval_root) / "eval" / "retrieval-drift"

    def run(cmd: list[str]) -> tuple[int, str]:
        env = dict(os.environ, MEM0_URL=ams_env.mem0_url(), MEM0_KEY=ams_env.api_key(),
                   MEM0_DEFAULT_USER_ID=ams_env.user_id())
        try:
            cp = subprocess.run(cmd, capture_output=True, text=True, timeout=600, cwd=str(cwd), env=env)
            return cp.returncode, (cp.stdout + cp.stderr).strip()
        except (OSError, subprocess.TimeoutExpired) as e:
            return 1, str(e)
    return run


# ---------------------------------------------------------------------------------------------
# the cycle
# ---------------------------------------------------------------------------------------------
class Dream:
    def __init__(self, args, mem0, judge, qdrant_http, eval_runner, now, probe=None):
        self.args = args
        self.mem0 = mem0
        self.judge = judge
        self.qdrant_http = qdrant_http
        self.eval_runner = eval_runner
        self.now = _now(now)
        self.probe = probe
        self.dry = bool(args.dry_run)
        self.state = ams_env.state_dir() / "dream"
        self.state.mkdir(parents=True, exist_ok=True)
        self.morning = ams_env.state_dir() / "morning-summary.md"
        self.eval_root = ams_env.eval_root()
        self._drift_state_supported = None
        self.tokens = {"gather": 0, "consolidate": 0, "gate": 0}
        self.ms = {"gather": 0, "consolidate": 0}
        self.posted = 0
        self.promoted = 0
        # What the night lost or did not do, for the step outcome (C1): see outcome().
        self.n_signals = 0
        self.consolidated = 0
        self.spooled = 0
        self.replayed = 0
        self.replay_failed = 0
        self.drift_snapshot_failed = False
        self.canonical_fetch_failed = False
        self.canonical_fetch_truncated = False
        # Phase 3.5, for the step outcome (WG-01): these were locals of the cycle and never reached the receipt.
        self.nominated = 0
        self.structural_rejected = 0
        self.promote_failed = 0
        self.gate_blocked = 0

    # -- receipts -------------------------------------------------------------------------
    def save_phase(self, phase: str, payload: dict) -> None:
        (self.state / f"{phase}.json").write_text(json.dumps(payload, indent=2, ensure_ascii=False, default=str), encoding="utf-8")

    def _judge_call(self, component: str, prompt: str, model: str, effort: str, timeout_s: int, extra: dict | None = None) -> dict:
        t0 = time.monotonic()
        out = self.judge(prompt, effort=effort, timeout_s=timeout_s, model=model)
        ms = int(out.get("duration_ms") or (time.monotonic() - t0) * 1000)
        if out.get("ok"):
            ams_env.write_usage(component, tokens_used=out.get("tokens_used", 0), duration_ms=ms, status="ok",
                                model_requested=model, effort_requested=effort, outcome="ok",
                                model_resolved=out.get("model_resolved"), effort_resolved=out.get("effort_resolved"),
                                **(extra or {}))
        else:
            et = out.get("error_type", "")
            outcome = "timeout" if et == "client_timeout" else "exit_nonzero"
            ams_env.write_usage(component, duration_ms=ms, status="error", model_requested=model,
                                effort_requested=effort, outcome=outcome)
        out["duration_ms"] = ms
        return out

    # -- phase 5 helpers ------------------------------------------------------------------
    def _drift_script(self) -> Path | None:
        if self.dry or not self.eval_root:
            return None
        s = Path(self.eval_root) / "eval" / "retrieval-drift" / "retrieval_drift.py"
        return s if s.exists() else None

    def _drift_state_support(self) -> bool:
        if self._drift_state_supported is None:
            self._drift_state_supported = False
            try:
                rc, out = self.eval_runner([sys.executable, "retrieval_drift.py", "compare", "-h"])
                self._drift_state_supported = "--state" in out
            except Exception:  # noqa: BLE001
                pass
        return self._drift_state_supported

    def _drift_state_path(self) -> Path:
        return Path.home() / ".mem0" / "retrieval-drift-state.json"

    def add_drift_record(self, kind: str, detail: str) -> None:
        p = Path.home() / ".mem0" / "consolidation-drift.jsonl"
        rec = {"ts": self.now.isoformat(), "schema_version": "drift-v1", "kind": kind, "detail": detail}
        p.parent.mkdir(parents=True, exist_ok=True)
        with open(p, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(rec, ensure_ascii=False) + "\n")

    def drift_heartbeat(self, event: str) -> None:
        try:
            if self._drift_state_support():
                self.eval_runner([sys.executable, "retrieval_drift.py", "heartbeat", "--state", str(self._drift_state_path()), "--event", event])
                if event == "snapshot-failure" and self._drift_state_path().exists():
                    st = json.loads(self._drift_state_path().read_text(encoding="utf-8"))
                    if int(st.get("consecutive_snapshot_failures", 0)) >= 2:
                        self.add_drift_record("guard-dead", f"drift guard has not compared for {st['consecutive_snapshot_failures']} consecutive attempts (snapshot failures) -- the canary is not protecting consolidations")
                        log("  !! DRIFT GUARD DEAD -- >=2 consecutive snapshot failures; flagged to consolidation-drift.jsonl")
            elif not self._drift_state_path().exists():
                self._drift_state_path().write_text(json.dumps({"compat_fallback": True, "ts": self.now.isoformat()}) + "\n", encoding="utf-8")
                log("  drift guard running in compat-fallback (deployed retrieval_drift.py predates --state)")
        except Exception as e:  # noqa: BLE001
            log(f"  drift heartbeat ({event}) failed (non-fatal): {e}")

    def drift_snapshot(self, phase: str) -> str | None:
        if self._drift_script() is None:
            return None
        out = self.state / f"drift-{phase}.json"
        try:
            out.unlink(missing_ok=True)   # a FAILED snapshot must not leave an earlier night's file behind
            rc, text = self.eval_runner([sys.executable, "retrieval_drift.py", "snapshot", "--out", str(out)])
            log(f"  drift {phase} snapshot (exit={rc}): {text}")
            if rc != 0 or not out.exists():
                log(f"  drift {phase} snapshot FAILED (exit={rc}) -- skipping drift compare this cycle (no false alarm)")
                self.drift_snapshot_failed = self.drift_snapshot_failed or phase == "before"
                self.drift_heartbeat("snapshot-failure")
                return None
            return str(out)
        except Exception as e:  # noqa: BLE001
            log(f"  drift {phase} snapshot FAILED (non-fatal): {e}")
            self.drift_snapshot_failed = self.drift_snapshot_failed or phase == "before"
            self.drift_heartbeat("snapshot-failure")
            return None

    # -- embedder preflight + insight spool (2026-09-24 night) ------------------------------
    def _wait_for_embedder(self) -> None:
        """Poll /health/embedder before the embed-dependent phases: up to EMBEDDER_WAIT_S in
        EMBEDDER_STEP_S steps, then PROCEED (a dead embedder is then an outcome, not a hang).
        A client with no probe, and a dry run (posts nothing, snapshots nothing), skip it."""
        probe = getattr(self.mem0, "health_embedder", None)
        if self.dry or probe is None:
            return
        probes = EMBEDDER_WAIT_S // EMBEDDER_STEP_S + 1
        for i in range(probes):
            if probe():
                if i:
                    log(f"  embedder ready after {i * EMBEDDER_STEP_S}s")
                return
            if i < probes - 1:
                log(f"  embedder not ready; waiting {EMBEDDER_STEP_S}s ({i + 1}/{probes - 1})")
                _sleep(EMBEDDER_STEP_S)
        log(f"  embedder still not ready after {EMBEDDER_WAIT_S}s; proceeding (failed insight posts will be spooled)")

    def _spool_path(self) -> Path:
        return self.state / SPOOL_NAME

    def _spool_read(self) -> list[dict]:
        entries = []
        try:
            for ln in self._spool_path().read_text(encoding="utf-8").splitlines():
                if not ln.strip():
                    continue
                try:
                    e = json.loads(ln)
                except ValueError:
                    log("  insight spool: dropped an unparsable line")
                    continue
                if isinstance(e, dict) and e.get("text"):
                    entries.append(e)
        except OSError:
            pass
        return entries

    def _spool_write(self, entries: list[dict]) -> None:
        p = self._spool_path()
        if not entries:
            p.unlink(missing_ok=True)
            return
        tmp = p.with_name(p.name + ".tmp")
        tmp.write_text("".join(json.dumps(e, ensure_ascii=False, default=str) + "\n" for e in entries), encoding="utf-8")
        os.replace(tmp, p)

    def _spool_add(self, text: str, metadata: dict, lineage: list) -> bool:
        """Queue an insight whose POST failed. Deduplicated by content hash, so the same insight
        failing on two nights is one line. False when it was already queued."""
        h = _insight_hash(text)
        entries = self._spool_read()
        if any(e.get("hash") == h for e in entries):
            return False
        entries.append({"hash": h, "text": text, "metadata": metadata, "lineage": list(lineage),
                        "spooled_at": self.now.isoformat()})
        try:
            self._spool_write(entries)
        except OSError as e:   # the loss is then visible as posted < consolidated, not a traceback at 3 am
            log(f"  insight spool: write failed, this insight is not queued: {e}")
            return False
        return True

    def _replay_spool(self) -> set:
        """Post last runs' spooled insights before tonight's own. A success removes its line (and touches
        its lineage exactly as the original post would have); a failure keeps it for the next run.
        Returns the hashes that landed, so tonight's regenerated copy of one is not posted twice."""
        landed: set = set()
        entries = self._spool_read()
        if not entries:
            return landed
        log(f"  insight spool: replaying {len(entries)} queued insight(s)")
        keep = []
        for e in entries:
            try:
                ok = self.mem0.add(e["text"], e.get("metadata") or {})
            except Exception as ex:  # noqa: BLE001
                log(f"  insight spool: replay failed (kept): {ex}")
                ok = False
            if not ok:
                keep.append(e)
                self.replay_failed += 1
                continue
            landed.add(e.get("hash") or _insight_hash(e["text"]))
            self.replayed += 1
            for mid in e.get("lineage") or []:
                try:
                    self.mem0.patch_metadata(mid, {"touched_by_dream": self.now.isoformat()}, "dream-consolidator",
                                             "cited as source_memory_id by insight")
                except Exception as ex:  # noqa: BLE001
                    log(f"  PATCH touched_by_dream failed for {mid}: {ex}")
        self._spool_write(keep)
        return landed

    # -- the step outcome (C1) ----------------------------------------------------------------
    def outcome(self, out: dict) -> tuple[str, dict]:
        """`<status>[:<reason>]` and the counts for ams-step.sh's receipt. exit 0 says the dream finished;
        this says whether it did its job: an insight it could not post, a drift guard that could not
        snapshot, a canonical set it could not fetch, a queued insight it could not replay, a backlog it
        never got to. Several reasons join with a comma. `spool_depth` is the post-run line count, read
        from the file, so a standing backlog is visible on every night, replayed or not."""
        spool_depth = len(self._spool_read())
        work = {"signals": self.n_signals, "consolidated": self.consolidated, "posted": self.posted,
                "spooled": self.spooled, "replayed": self.replayed,
                "replay_failed": self.replay_failed, "spool_depth": spool_depth,
                "nominated": self.nominated, "structural_rejected": self.structural_rejected,
                "promoted": self.promoted, "promote_failed": self.promote_failed, "gate_blocked": self.gate_blocked}
        if out.get("failed") or out.get("unreachable"):
            return f"failed:{'mem0-unreachable' if out.get('unreachable') else out.get('phase')}", work
        reasons = []
        if self.posted < self.consolidated:
            reasons.append(f"posted-{self.posted}-of-{self.consolidated}")
        if self.replay_failed:
            reasons.append(f"replay-failed-{self.replay_failed}")
        elif not self.dry and spool_depth > self.spooled:
            # queued insights from earlier nights that this night never tried (no signals, phase 3 not reached);
            # a dry run skips the replay by design, so the queue it left alone is not a degraded night
            reasons.append(f"spool-backlog-{spool_depth - self.spooled}")
        if self.drift_snapshot_failed:
            reasons.append("drift-snapshot-failed")
        if self.canonical_fetch_failed:
            reasons.append("canonical-fetch-failed")
        if self.canonical_fetch_truncated:
            reasons.append("canonical-fetch-truncated")
        if self.promote_failed:
            # a promotion the server refused or could not complete (10-07: HTTP 422 from the imperative canary
            # read as `ok` with no counters). A gate BLOCK is the gate working, so gate_blocked is a count only.
            reasons.append(f"autopromote-failed-{self.promote_failed}")
        return ("degraded:" + ",".join(reasons) if reasons else "ok"), work

    def _write_outcome(self, outcome: str, work: dict) -> None:
        """One line to $AMS_OUTCOME_FILE (ams-step.sh exports it). A night the dream skipped on purpose
        (throttle, quota, lock, dedup mutex) writes none: that reads ok, as before."""
        path = os.environ.get("AMS_OUTCOME_FILE")
        if not path:
            return
        try:
            Path(path).write_text(f"{outcome} {json.dumps(work, separators=(',', ':'))}\n", encoding="utf-8")
        except OSError as e:
            log(f"  outcome file write failed (non-fatal): {e}")

    # -- morning summary ------------------------------------------------------------------
    def _append_morning(self, section: str) -> None:
        self.morning.parent.mkdir(parents=True, exist_ok=True)
        with open(self.morning, "a", encoding="utf-8") as fh:
            fh.write(section)

    def _rotate_morning(self) -> None:
        try:
            if self.morning.exists() and self.morning.stat().st_size > MORNING_ROTATE_BYTES:
                parts = re.split(r"(?m)^(?=## )", self.morning.read_text(encoding="utf-8"))
                if len(parts) > MORNING_KEEP_SECTIONS + 1:
                    old, new = "".join(parts[:-MORNING_KEEP_SECTIONS]), "".join(parts[-MORNING_KEEP_SECTIONS:])
                    with open(self.morning.with_name("morning-summary.archive.md"), "a", encoding="utf-8") as fh:
                        fh.write(old)
                    self.morning.write_text(new, encoding="utf-8")
                    log(f"  morning-summary rotated ({len(parts) - MORNING_KEEP_SECTIONS - 1} old section(s) archived)")
        except OSError as e:
            log(f"  morning-summary rotation failed (non-fatal): {e}")

    # -- the run ----------------------------------------------------------------------------
    # ---- store judge (register P4-1b) ----------------------------------------------------
    def _store_workspaces(self, checkout: str) -> list[str]:
        """Every workspace with a store in the hub checkout, sorted so a night's plan is
        deterministic. A workspace whose memory/ is missing is not a store. Scratch and temp
        workspaces are listed here but offer nothing: `judge-apply --candidates` applies the
        store exclude rules and returns an empty offer set for them."""
        proj = Path(checkout) / "projects"
        try:
            names = [p.name for p in proj.iterdir() if (p / "memory").is_dir()]
        except OSError as e:
            log(f"  store-judge: cannot read {proj}: {e}")
            return []
        return sorted(names)

    def _store_candidates(self, checkout: str, ws: str) -> dict | None:
        """The binary's own offer set for one store: doctrine and sealed lines already
        excluded. None means the call failed, which is an `unavailable` outcome, not empty."""
        proj = Path(checkout) / "projects"
        cmd = [_ams_store_bin(), "judge-apply", "--candidates", "--json",
               "--store", str(proj / ws / "memory"), "--workspace", ws,
               "--projects-root", str(proj), "--state-root", str(Path(checkout) / "state")]
        try:
            cp = subprocess.run(cmd, capture_output=True, text=True,
                                timeout=STORE_JUDGE_CANDIDATES_TIMEOUT_S)
        except Exception as e:  # noqa: BLE001
            log(f"  store-judge {ws}: candidates failed: {e}")
            return None
        if cp.returncode != 0:
            log(f"  store-judge {ws}: candidates exit={cp.returncode}: {_clip((cp.stderr or '').strip(), 200)}")
            return None
        try:
            return json.loads(cp.stdout or "{}")
        except Exception as e:  # noqa: BLE001
            log(f"  store-judge {ws}: candidates output unparseable: {e}")
            return None

    def _sync_checkout(self, checkout: str) -> tuple[bool, str]:
        """`ams-store sync --once` on the hub checkout, so the plan reads TODAY's files.

        The checkout is a PC like any other: it only moves when something syncs it, and until
        P5-10 nothing did between one night's apply and the next night's plan. Exit 0 (pushed
        or up to date) and 6 (a conflict recorded in history: the work tree IS the merge result)
        are a current checkout; anything else - the hub unreachable (5), the per-PC lock held
        (4), a refusal (3) - means the judge would decide on files of unknown age, and no plan
        is the correct plan for that night."""
        proj = Path(checkout) / "projects"
        cmd = [_ams_store_bin(), "sync", "--once", "--json",
               "--projects-root", str(proj), "--state-root", str(Path(checkout) / "state")]
        host = _ams_hub_host()
        if host:
            cmd += ["--hub-host", host]
        try:
            cp = subprocess.run(cmd, capture_output=True, text=True,
                                timeout=STORE_JUDGE_SYNC_TIMEOUT_S)
        except Exception as e:  # noqa: BLE001
            return False, f"checkout sync failed: {e}"
        status = ""
        try:
            status = str(json.loads(cp.stdout or "{}").get("status", ""))
        except Exception:  # noqa: BLE001
            pass
        if cp.returncode not in (0, 6):
            return False, (f"checkout sync exit={cp.returncode} status={status or '?'}: "
                           f"{_clip((cp.stderr or '').strip(), 200)}")
        return True, status or "ok"

    def _store_judge(self) -> dict:
        """Write the nightly judge plan for the hub's checkout. Never raises into the chain:
        every failure ends as an outcome in the plan, or as no plan at all."""
        checkout = _ams_checkout_root()
        if not checkout:
            log("  store-judge: AMS_STORE_CHECKOUT is unset; this box holds no hub checkout (skipped)")
            return {"stores": 0, "decisions": 0, "written": False, "note": "no checkout"}
        if not Path(_ams_store_bin()).exists():
            log(f"  store-judge: {_ams_store_bin()} is not installed (skipped)")
            return {"stores": 0, "decisions": 0, "written": False, "note": "no binary"}

        # P5-10: sync FIRST, so the offer set below is today's store and not last night's.
        synced, why = self._sync_checkout(checkout)
        if not synced:
            log(f"  store-judge: {why}; the plan would decide on stale files - none written")
            return {"stores": 0, "decisions": 0, "written": False, "note": why}
        log(f"  store-judge: checkout synced ({why})")

        workspaces = self._store_workspaces(checkout)
        if not workspaces:
            log(f"  store-judge: no stores under {checkout}/projects (skipped)")
            return {"stores": 0, "decisions": 0, "written": False, "note": "no stores"}

        stores, decided, called = [], 0, 0
        for ws in workspaces:
            cs = self._store_candidates(checkout, ws)
            if cs is None:
                stores.append({"workspace": ws, "outcome": "unavailable",
                               "note": "the candidates call failed", "decisions": []})
                continue
            shorten = list(cs.get("shorten") or [])[:STORE_JUDGE_MAX_CANDIDATES]
            migrate = list(cs.get("migrate") or [])[:STORE_JUDGE_MAX_CANDIDATES]
            if not shorten and not migrate:
                # Nothing to decide is not a failed night: the deterministic work already
                # holds this store, and a judge call here would spend budget to say KEEP.
                #
                # The outcome is `ok` with no decisions, NOT `empty`. Measured against the
                # applier on 2026-09-16: `empty` means "a call answered with whitespace", and
                # on a store that IS over the trigger the applier receipts that as
                # skipped-judge-unavailable - an unproductive night, which is what lint's
                # compactor-unproductive watchdog counts. A store with nothing offered is a
                # judge that kept everything, which is a successful plan; it receipts as
                # no-op and keeps this note.
                stores.append({"workspace": ws, "outcome": "ok",
                               "note": "nothing over the cap and nothing pullable", "decisions": []})
                continue
            called += 1
            r = self._judge_call("store-judge",
                                 store_judge_prompt(ws, shorten, migrate, cs.get("lines"),
                                                    cs.get("line_trigger"), cs.get("line_target")),
                                 ams_env.judge_model("classify"), "medium", STORE_JUDGE_TIMEOUT_S)
            if not r.get("ok"):
                log(f"  store-judge {ws}: judge failed: {r.get('error_type')}")
                stores.append({"workspace": ws, "outcome": "unavailable",
                               "note": f"judge failed: {r.get('error_type')}", "decisions": []})
                continue
            # A call that answered with whitespace and a call whose output will not parse are
            # different facts with different receipts on the applier's side, so they are not
            # collapsed here: `empty` is the first, `parse_fail` the second.
            raw = str(r.get("response") or "")
            if not raw.strip():
                log(f"  store-judge {ws}: the judge returned nothing")
                stores.append({"workspace": ws, "outcome": "empty",
                               "note": "the judge call succeeded and returned nothing", "decisions": []})
                continue
            parsed = extract_json(raw, "decisions")
            if parsed is None:
                log(f"  store-judge {ws}: malformed JSON from the judge")
                stores.append({"workspace": ws, "outcome": "parse_fail",
                               "note": "malformed JSON from the judge", "decisions": []})
                continue
            offered = {str(c.get("Slug")) for c in shorten} | {str(c.get("Slug")) for c in migrate}
            decisions, seen = [], set()
            for d in list(parsed.get("decisions") or []):
                slug = str(d.get("slug") or "").strip()
                verb = str(d.get("verb") or "").strip()
                # A slug the offer set did not contain is a hallucinated edit, and a repeated
                # slug is an ambiguity; both are dropped here so the whole store's plan is not
                # refused by the applier for one bad line.
                if slug not in offered or slug in seen or verb not in ("SHORTEN", "MIGRATE", "KEEP"):
                    log(f"  store-judge {ws}: dropped decision {slug!r}/{verb!r} (not offered, repeated, or unknown verb)")
                    continue
                seen.add(slug)
                item = {"slug": slug, "verb": verb}
                if verb == "SHORTEN":
                    hook = str(d.get("new_hook") or "").strip()
                    if not hook:
                        log(f"  store-judge {ws}: dropped SHORTEN {slug} with no new_hook")
                        continue
                    item["new_hook"] = hook
                decisions.append(item)
            decided += len(decisions)
            stores.append({"workspace": ws, "outcome": "ok",
                           "note": f"{len(shorten)} over-cap, {len(migrate)} pullable offered",
                           "decisions": decisions})

        plan = {"version": PLAN_VERSION,
                "generated_at": self.now.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "stores": stores}
        bad = validate_plan(plan)
        if bad:
            log(f"  store-judge: the plan does NOT validate ({bad}); nothing written")
            return {"stores": len(stores), "decisions": decided, "written": False, "note": f"invalid: {bad}"}
        if self.dry:
            log(f"  store-judge: DryRun -- plan not written ({len(stores)} store(s), {decided} decision(s))")
            return {"stores": len(stores), "decisions": decided, "written": False, "note": "dry-run"}
        self.save_phase(STORE_JUDGE_PHASE, plan)
        log(f"  store-judge: plan written for {len(stores)} store(s), {decided} decision(s), {called} judge call(s)")
        return {"stores": len(stores), "decisions": decided, "written": True, "note": "ok"}

    def run(self) -> dict:
        out = self._cycle()
        outcome, work = self.outcome(out)
        out["outcome"], out["work"] = outcome, work
        if out.get("phase") not in ("throttle", "quota", "lock"):
            self._write_outcome(outcome, work)
        return out

    def _cycle(self) -> dict:
        args = self.args
        if not self.dry and not args.force and not ams_env.throttle_ok("dream", THROTTLE_S):
            log("skipping: nightly throttle (23h) not yet elapsed")
            return {"phase": "throttle", "posted": 0, "promoted": 0, "note": "skipping: nightly throttle (23h) not yet elapsed"}

        # ---- allowance gate. On the Claude API the allowance is the box's monthly spend cap, read
        # from the transport's own ledger; on Codex it is the plan window (spec §4): read the newest
        # window probe and never judge below the reserve. Either skip leaves the throttle unmarked.
        if not self.dry and ams_env.judge_provider() == "anthropic":
            import anthropic_judge
            gate = anthropic_judge.budget_gate()
            if not gate["allow"]:
                log(f"skipping: judge budget gate — {gate['reason']}")
                ams_env.write_usage(COMPONENT, status="ok", outcome="skipped_quota")
                return {"phase": "quota", "posted": 0, "promoted": 0, "note": f"skipping: judge budget gate — {gate['reason']}"}
            log(f"  budget gate: {gate['reason']}")
        elif not self.dry:
            window = codex_usage.last_window()
            if window is None and self.probe is not None:
                try:
                    window = self.probe(ams_env.codex_home())
                except Exception as e:  # noqa: BLE001
                    window = {"used_percent": None, "note": f"probe failed ({e})"}
            gate = codex_usage.quota_gate(window or {"used_percent": None, "note": "no window probe"})
            if not gate["allow"]:
                log(f"skipping: codex quota gate — {gate['reason']}")
                ams_env.write_usage(COMPONENT, status="ok", outcome="skipped_quota")
                return {"phase": "quota", "posted": 0, "promoted": 0, "note": f"skipping: codex quota gate — {gate['reason']}"}
            log(f"  quota gate: {gate['reason']}")

        # ---- phase 1: orient
        log("=== phase 1: orient ===")
        memorymd = self.mem0.read_memory_md()
        # Every orient read degrades to empty on a transient error (the PS helpers each
        # try/catch to ''); the explicit health gate below decides whether to abort.
        # The whole tenant scroll, newest first: the 36 h window, the 30 newest evidence records for
        # the consolidator and the 200 newest promotion candidates are all slices of it.
        all_ev = list(self._soft("store scroll", lambda: self.mem0.all_points()))
        insights = _lines(f"- [{e.get('id')}] {_clip(_mem_text(e), 180)}" for e in all_ev if _tier(e) == "insight")
        # a row that is not complete (in_progress, abandoned) has no goal, and its summary is the prompts
        # typed so far, not an episode summary: skip it rather than fall back to that text
        episodes = [e for e in self._soft("episodes", lambda: self.mem0.episodes(7))
                    if e.get("state", "complete") == "complete"]
        ep_lines = _lines(f"- [{_clip(e.get('ended_at') or '?', 10)}] {e.get('brand') or 'unknown'}: {_clip(e.get('goal_text') or e.get('summary_text') or '', 130)}" for e in episodes)
        open_goals = _lines(f"- [{g.get('brand') or 'unknown'}] [P{g.get('priority') or 3}] {g.get('title')}" for g in self._soft("goals", lambda: self.mem0.goals("open", 5)))
        blocked = _lines(f"- [{g.get('brand') or 'unknown'}] {g.get('title')}" for g in self._soft("blocked goals", lambda: self.mem0.goals("blocked", 3)))
        oqs = _lines(f"- [{q.get('brand') or 'cross-brand'}] {_clip(q.get('question_text') or '', 120)}" for q in self._soft("open questions", lambda: self.mem0.open_questions("open", 5)))
        self.save_phase("orient", {"memorymd_chars": len(memorymd), "existing_insights_count": len(insights.splitlines()),
                                   "recent_episodes_count": len(episodes), "open_goals_count": len(open_goals.splitlines()),
                                   "blocked_goals_count": len(blocked.splitlines()), "open_questions_count": len(oqs.splitlines()),
                                   "timestamp": self.now.isoformat()})
        if not self.mem0.health():
            log("  mem0 unreachable, aborting")
            return {"phase": "orient", "posted": 0, "promoted": 0, "note": "mem0 unreachable, aborting", "unreachable": True}

        # ---- insight cadence: gather + consolidate only when the weekly interval has elapsed
        drift_before = None
        insight_night = self.dry or args.force or INSIGHT_INTERVAL_S <= 0 or ams_env.throttle_ok("dream-insights", INSIGHT_INTERVAL_S)
        if not insight_night:
            log(f"=== phases 2-3 skipped: insights run every {INSIGHT_INTERVAL_S // 3600} h (AMS_DREAM_INSIGHT_INTERVAL_S) ===")
            # The memory-index and drift-guard capability rows read the gather receipt and the drift
            # compare; both stay fresh on the six nights without insights (promotion still writes).
            self.save_phase("gather", {"signals": [], "skipped": "weekly insight cadence", "dry_run": self.dry})
            self._wait_for_embedder()
            if not self.dry:
                self._replay_spool()
            drift_before = self.drift_snapshot("before")
        else:
            # ---- phase 2: gather (store-fed on the authority; local transcripts appended when present)
            log("=== phase 2: gather (surprise-weighted) ===")
            window_ev = evidence_window(all_ev, self.now)
            ev_lines = _lines(f"- [{e.get('id')}] [{(e.get('metadata') or {}).get('source') or 'unsourced'}] {_clip(_mem_text(e), 180)}" for e in window_ev)
            tdir = args.transcripts_dir
            if tdir is None:
                default = Path.home() / ".claude" / "projects"
                tdir = str(default) if default.is_dir() else ""
            transcripts = gather_transcripts(tdir, self.now)
            corpus = ""
            if ev_lines:
                corpus += f"=== evidence captured in the last {EVIDENCE_WINDOW_H}h ({len(window_ev)}) ===\n{ev_lines}\n\n"
            if transcripts:
                corpus += transcripts
            if not corpus.strip():
                log("  no recent evidence or transcripts, skipping gather")
                return {"phase": "gather", "posted": 0, "promoted": 0, "note": "no recent evidence or transcripts, skipping gather"}

            g = self._judge_call("dream-gather", gather_prompt(memorymd, insights, ep_lines, open_goals, blocked, oqs, corpus),
                                 ams_env.judge_model("classify"), "medium", GATHER_TIMEOUT_S)
            self.ms["gather"], self.tokens["gather"] = g["duration_ms"], int(g.get("tokens_used") or 0)
            if not g.get("ok"):
                log(f"  gather judge failed: {g.get('error_type')} {g.get('error', '')}")
                return {"phase": "gather", "posted": 0, "promoted": 0, "note": f"gather judge failed: {g.get('error_type')}", "failed": True}
            parsed = extract_json(g.get("response", ""), "signals")
            signals = list(parsed.get("signals") or []) if parsed else []
            self.n_signals = len(signals)
            self.save_phase("gather", {"signals": signals, "codex_ms": self.ms["gather"], "tokens": self.tokens["gather"], "dry_run": self.dry})
            log(f"  gathered {len(signals)} signals (codex {self.ms['gather']}ms, {self.tokens['gather']} tokens)")
            if not signals:
                log("  no signals; nothing to consolidate")
                if not self.dry:
                    ams_env.mark_throttle("dream")   # a REAL no-op night marks the throttle; a dry run never does
                    ams_env.mark_throttle("dream-insights")
                return {"phase": "gather", "posted": 0, "promoted": 0, "note": "no signals; nothing to consolidate"}

            # ---- dedup mutex: skip WITHOUT marking (AMS-06: a marked skip cost two nights)
            dl = Path.home() / ".mem0" / "dedup.lock"
            if dl.exists():
                age_min = (time.time() - dl.stat().st_mtime) / 60
                if age_min < DEDUP_LOCK_MAX_MIN:
                    note = f"semantic-dedup mutex held (lock {int(age_min)}min old), skipping consolidate phase; throttle NOT marked"
                    log(f"  {note}")
                    return {"phase": "consolidate", "posted": 0, "promoted": 0, "note": note}

            # Phase 3 embeds (the drift snapshot, the insight POSTs): wait for a warm embedder first.
            self._wait_for_embedder()
            drift_before = self.drift_snapshot("before")

            # ---- phase 3: consolidate
            log("=== phase 3: consolidate ===")
            replayed_hashes = self._replay_spool() if not self.dry else set()
            signal_bullets = _lines(f"- [{s.get('kind')} p{s.get('priority')}] {s.get('text')}" for s in signals)
            evidence = [e for e in all_ev if _tier(e) in ("evidence", None)][:30]
            evidence_bullets = _lines(f"- [{e.get('id')}] {_clip(_mem_text(e), 180)}" for e in evidence)
            evidence_ids = [str(e.get("id")) for e in evidence]
            c = self._judge_call("dream-consolidate", consolidate_prompt(signal_bullets, evidence_bullets),
                                 ams_env.judge_model("synthesis"), ams_env.EFFORT_SYNTHESIS, SYNTH_TIMEOUT_S)
            self.ms["consolidate"], self.tokens["consolidate"] = c["duration_ms"], int(c.get("tokens_used") or 0)
            if not c.get("ok"):
                log(f"  consolidate judge failed: {c.get('error_type')} {c.get('error', '')}")
                return {"phase": "consolidate", "posted": 0, "promoted": 0, "note": f"consolidate judge failed: {c.get('error_type')}", "failed": True}
            parsed = extract_json(c.get("response", ""), "insights")
            if parsed is None:
                log("  consolidate: malformed JSON from the judge; skipping throttle mark")
                log(f"  preview: {_clip(c.get('response', ''), 300)}")
                return {"phase": "consolidate", "posted": 0, "promoted": 0, "note": "consolidate: malformed JSON from the judge; throttle NOT marked", "failed": True}
            ins_list = list(parsed.get("insights") or [])
            self.save_phase("consolidate", {"insights": ins_list, "codex_ms": self.ms["consolidate"], "tokens": self.tokens["consolidate"]})

            if ins_list and not self.dry:
                evidence_by_id = {str(e.get("id")): e for e in evidence}
                try:
                    shared_brands = brand_routing.shared_brands(brand_routing.load_brand_map())
                except Exception as e:  # noqa: BLE001 - brand routing must never cost an insight
                    log(f"  brand map unreadable ({e}); insights post brand-neutral")
                    shared_brands = set()
                for ins in ins_list:
                    text = str(ins.get("text") or "").strip()
                    if not text:
                        continue
                    self.consolidated += 1
                    lineage = []
                    for raw in ins.get("source_memory_ids") or []:
                        rid = str(raw or "")
                        if not rid:
                            continue
                        matched = [i for i in evidence_ids if i == rid or i.startswith(rid)]
                        if len(matched) == 1:
                            lineage.append(matched[0])
                        elif len(matched) > 1:
                            log(f"  lineage: prefix {rid} matched {len(matched)} evidence ids (ambiguous, dropping)")
                        else:
                            log(f"  lineage: id {rid} matched no evidence in this window (dropping)")
                    if not lineage:
                        lineage = evidence_ids[:5]
                    try:
                        conf = float(ins.get("confidence")) if ins.get("confidence") is not None else None
                    except (TypeError, ValueError):
                        conf = None
                    if _insight_hash(text) in replayed_hashes:
                        # last night's spooled copy of this very insight landed a moment ago: it is stored
                        log("  insight already stored by the spool replay; not posting a duplicate")
                        self.posted += 1
                        continue
                    metadata = {"tier": "insight", "category": "insight", "confidence": conf,
                                "source_memory_ids": lineage, "window_evidence_count": len(evidence),
                                "window_signal_count": len(signals), "consolidated_at": self.now.isoformat(),
                                "dream_phase": "consolidate", "source": "dream-consolidator"}
                    # C3: the brand goes into `metadata` BEFORE the post, so the same dict reaches the spool
                    # (_spool_add below) and a spooled insight replays the next night with its brand.
                    ib = insight_brand(lineage, evidence_by_id, shared_brands)
                    if ib:
                        metadata["brand"] = ib
                    try:
                        ok = self.mem0.add(text, metadata)
                    except Exception as e:  # noqa: BLE001
                        # 1.32.5: name the one refusal a retry cannot fix, so a backlog is not misread.
                        _resp = getattr(e, "response", None)
                        _why = ""
                        if getattr(_resp, "status_code", 0) == 403 and "service-credential-required" in (getattr(_resp, "text", "") or ""):
                            _why = (" [the server refused the dream-consolidator label: this process holds no service key "
                                    "(the ams-service-key credential, or ~/.mem0/service-key on a WSL brain)]")
                        log(f"  insight post failed (non-fatal; spooled for the next run): {e}{_why}")
                        ok = False
                    if not ok:
                        self.spooled += int(self._spool_add(text, metadata, lineage))
                    if ok:
                        self.posted += 1
                        for mid in lineage:
                            try:
                                self.mem0.patch_metadata(mid, {"touched_by_dream": self.now.isoformat()}, "dream-consolidator",
                                                         "cited as source_memory_id by insight")
                            except Exception as e:  # noqa: BLE001
                                log(f"  PATCH touched_by_dream failed for {mid}: {e}")
            log(f"  consolidated {len(ins_list)} insights, posted {self.posted} (codex {self.ms['consolidate']}ms, {self.tokens['consolidate']} tokens)")
            if not self.dry:
                ams_env.mark_throttle("dream-insights")

        # ---- phase 3.5: autonomous canonical promotion
        log("=== phase 3.5: autonomous canonical promotion ===")
        candidates = [e for e in all_ev if _tier(e) not in ("canonical", "insight") and _mem_text(e).strip()][:200]
        canonical_facts, canonical_norm = [], []
        try:
            canonical_facts = [_mem_text(e) for e in self.mem0.search_canonical()]
            canonical_norm = [" ".join(t.split()).lower().strip() for t in canonical_facts]
            if len(canonical_facts) >= CANONICAL_FETCH_LIMIT:
                # a full page: canonicals past the cap are invisible to the dedup guard below
                log(f"  autopromote: canonical fetch returned a full page ({len(canonical_facts)}); the set may be cut")
                self.canonical_fetch_truncated = True
        except Exception as e:  # noqa: BLE001
            log(f"  autopromote: canonical fetch failed (non-fatal): {e}")
            self.canonical_fetch_failed = True
        bullets = _lines(f"- [{e.get('id')}] {_clip(_mem_text(e), 160)}" for e in candidates[:50])
        codex_json, codex_failed, promote_ms = None, False, None
        if not candidates:
            log("  autopromote: no evidence candidates, skipping the judge")
            ams_env.write_usage("dream-promote", status="ok", outcome="skipped_no_candidates",
                                model_requested=ams_env.judge_model("synthesis"), effort_requested=ams_env.EFFORT_SYNTHESIS)
        else:
            p = self._judge_call("dream-promote", promote_prompt(bullets, canonical_facts), ams_env.judge_model("synthesis"),
                                 ams_env.EFFORT_SYNTHESIS, SYNTH_TIMEOUT_S)
            promote_ms = p["duration_ms"]
            if p.get("ok") and str(p.get("response", "")).strip():
                codex_json = p.get("response")
            else:
                codex_failed = True
                log(f"  autopromote: judge call failed (non-fatal): {p.get('error_type', 'empty')}")
        decision = ap.autopromote_decision(codex_json, codex_failed, candidates, canonical_norm, dry_run=self.dry)
        for line in decision["logs"]:
            log(f"  {line}")
        surviving, deduped, over_cap = decision["surviving"], decision["deduped"], decision["over_cap"]
        self.nominated = len(surviving) + len(deduped) + len(over_cap)
        self.structural_rejected = len(decision["structural_rejects"])   # a standing one recurs nightly: make it countable
        if not self.dry:
            self.save_phase("promote", {"candidates": len(candidates), "nominated": len(surviving) + len(deduped) + len(over_cap),
                                        "surviving": len(surviving), "deduped": len(deduped), "over_cap": len(over_cap),
                                        "codex_ms": promote_ms, "dry_run": False, "timestamp": self.now.isoformat()})
        else:
            log(f"  autopromote: DryRun=true -- phase state not written (candidates={len(candidates)} surviving={len(surviving)} deduped={len(deduped)} over_cap={len(over_cap)})")

        gate_mode = (os.environ.get("MEM0_PROMOTION_GATE_MODE") or ams_env.stack_env().get("MEM0_PROMOTION_GATE_MODE") or "shadow").strip().lower()
        summary = []
        by_id = {str(e.get("id")): e for e in candidates}
        for nom in surviving:
            rec = by_id.get(str(nom.get("memory_id")))
            text = _mem_text(rec) if rec else ""
            short, reason = _clip(text, 120), str(nom.get("reason") or "")
            log(f"  autopromote: nominee id={nom.get('memory_id')} confidence={nom.get('confidence')} reason={reason}")
            gate_blocked = False
            if gate_mode != "off" and text.strip():
                gate_errored, gate_promote = False, False
                try:
                    v = ap.promotion_gate_verdict(str(nom.get("memory_id")), text, rec, judge=self.judge, http=self.qdrant_http)
                    self._gate_log(v, gate_mode)
                    gate_promote = bool(v["gate"]["promote"])
                    self.tokens["gate"] += int(v.get("codexTokens") or 0)
                    log(f"  autopromote: GATE [{gate_mode}] id={nom.get('memory_id')} -> {'PROMOTE' if gate_promote else 'BLOCK'} class={v['gate']['gate_class']} src={v['sourceClass']} N={v['corroborationCount']} contradicts={v['contradicts']} :: {v['gate']['reason']}")
                except Exception as e:  # noqa: BLE001 — the gate must never crash the consolidator
                    log(f"  autopromote: GATE error id={nom.get('memory_id')} (non-fatal): {e}")
                    gate_errored = True
                gate_blocked = ap.resolve_gate_blocked(gate_mode, gate_promote, gate_errored)
            if self.dry:
                summary.append(f"- [DRY-RUN, not promoted] {short} [reason: {reason}]")
                continue
            if gate_blocked:
                self.gate_blocked += 1
                summary.append(f"- [GATE-BLOCKED, not promoted] {short} [reason: {reason}]")
                log(f"  autopromote: GATE ENFORCE blocked id={nom.get('memory_id')} — not promoted to canonical")
                continue
            rc, out = _canonize(str(nom.get("memory_id")), reason)
            if re.search(r"tier.{1,8}canonical", out):
                self.promoted += 1
                summary.append(f"- {short} [reason: {reason}]")
                log(f"  autopromote: promoted id={nom.get('memory_id')} confidence={nom.get('confidence')} transport=autonomous")
            else:
                self.promote_failed += 1
                # the TAIL of the output: mem0-canonize.sh prints its banner first and `curl -f` the refusal
                # (`curl: (22) ... returned error: 422`) last, so the head clipped the cause away.
                log(f"  autopromote: promotion failed (exit={rc}) id={nom.get('memory_id')}: "
                    f"{' '.join((out or '(no output)').split())[-200:]}")
                summary.append(f"- [FAILED] {short} [reason: {reason}]")
            log(f"  autopromote: audit id={nom.get('memory_id')} reason={reason} confidence={nom.get('confidence')} exit={rc} transport=autonomous")
        if not self.dry:
            stamp = self.now.strftime("%Y-%m-%d %H:%M")
            body = _lines(summary) if summary else "- (none promoted this cycle)"
            try:
                self._append_morning(f"\n## Autonomous canonical promotions -- {stamp} (review/demote as needed)\n{body}\n")
            except OSError as e:
                log(f"  autopromote: morning-summary append failed (non-fatal): {e}")
        log(f"  autopromote done: promoted={self.promoted} failed={self.promote_failed} gate_blocked={self.gate_blocked} deduped={len(deduped)} over_cap={len(over_cap)} gate_codex_tokens={self.tokens['gate']} (DryRun={self.dry}, {promote_ms if promote_ms is not None else 'skipped'})")

        # ---- phase 3.7: the store judge (register P4-1b) ---------------------------------
        # The plan only; `ams-step-store-judge` applies it after this step and before
        # index-refresh. A failure here is an outcome in the plan or no plan at all, never an
        # exception into the chain: the store-judge step treats a missing plan as a
        # deterministic-only night, which is exactly what an unjudged store should get.
        log("=== phase 3.7: store judge (plan only) ===")
        try:
            self.store_judge = self._store_judge()
        except Exception as e:  # noqa: BLE001
            log(f"  store-judge failed (non-fatal): {e}")
            self.store_judge = {"stores": 0, "decisions": 0, "written": False, "note": f"error: {e}"}

        # ---- phase 4: prune & index (deployed builder; the throttle marks only after a good build)
        log("=== phase 4: prune & index ===")
        index_exit = 0
        if not self.dry:
            index_exit, out = _run_deployed("memory-index-build.py")
            log(f"  {out}")
            if index_exit != 0:
                log(f"  index build failed (exit={index_exit}); throttle NOT marked")
                return {"phase": "prune", "posted": self.posted, "promoted": self.promoted, "note": f"index build failed (exit={index_exit}); throttle NOT marked", "failed": True}
            ams_env.mark_throttle("dream")
            ams_env.mark_throttle("index-refresh")   # the decoupled refresh step need not rebuild what this just built
            self.save_phase("prune", {"posted_insights": self.posted, "index_rebuilt": True, "index_exit_code": 0,
                                      "skipped_reason": None, "timestamp": self.now.isoformat()})
            rc, out = _run_deployed("brand-scope-audit.py")
            log(f"  brand-scope audit (exit={rc}): {out}")
        else:
            log("  prune receipt not written (DryRun) -- prune.json is the consolidation-completed receipt")

        # ---- phase 5: drift AFTER + compare (only when a BEFORE was taken)
        if drift_before:
            try:
                drift_after = self.drift_snapshot("after")
                if drift_after:
                    cmd = [sys.executable, "retrieval_drift.py", "compare", drift_before, drift_after]
                    if self._drift_state_support():
                        cmd += ["--state", str(self._drift_state_path())]
                    rc, out = self.eval_runner(cmd)
                    log(f"  drift compare (exit={rc}): {out}")
                    if rc == 2:
                        self.add_drift_record("drift", out)
                        log("  !! RETRIEVAL DRIFT ALARM -- a canary became unretrievable (within-run) or the cross-run floor/high-water legs tripped; flagged to consolidation-drift.jsonl")
            except Exception as e:  # noqa: BLE001
                log(f"  drift compare FAILED (non-fatal): {e}")

        # ---- heartbeat section (rotation first)
        if not self.dry:
            try:
                self._rotate_morning()
                hb = []
                deep = self.mem0.health_deep() if hasattr(self.mem0, "health_deep") else None
                if deep is None:
                    hb.append("- /health/deep unreachable from the dream")
                else:
                    hb.append(f"- /health/deep ok: {deep.get('ok')}")
                    cap = (deep.get("checks") or {}).get("capabilities") or {}
                    if cap:
                        dead, unk = list(cap.get("dead_required") or []), list(cap.get("unknown") or [])
                        if dead:
                            hb.append(f"- DEAD required capabilities: {', '.join(map(str, dead))}")
                        hb.append(f"- capabilities: {len(dead)} dead-required, {len(unk)} unknown")
                    rd = (deep.get("checks") or {}).get("retrieval_drift") or {}
                    if rd.get("alarm"):
                        # F-03: name the canary and the nights. Nine mornings read "(before=6/7, hwm=7)" and nothing said which.
                        gone = ",".join(str(x) for x in (rd.get("missing") or [])) or "-"
                        hb.append(f"- DRIFT ALARM standing (before={rd.get('before_retrievable')}/{rd.get('n_total')}, hwm={rd.get('hwm')}, "
                                  f"missing={gone}, nights-below-hwm={rd.get('consecutive_below_hwm')})")
                    if int(rd.get("consecutive_snapshot_failures") or 0) >= 2:
                        hb.append("- DRIFT GUARD DEAD (>=2 consecutive snapshot failures)")
                if len(hb) <= 1 and deep is not None:
                    hb = ["- healthy; no standing alarms visible to the dream"]
                self._append_morning(f"\n## Heartbeat -- {self.now.strftime('%Y-%m-%d %H:%M')}\n{_lines(hb)}\n")
            except Exception as e:  # noqa: BLE001
                log(f"  heartbeat section failed (non-fatal): {e}")

        ams_env.write_usage(COMPONENT, tokens_used=self.tokens["gather"] + self.tokens["consolidate"] + self.tokens["gate"],
                            duration_ms=self.ms["gather"] + self.ms["consolidate"], status="ok", items_posted=self.posted, outcome="ok")
        log(f"=== dream cycle done (DryRun={self.dry}) ===")
        return {"phase": "done", "posted": self.posted, "promoted": self.promoted, "note": "dream cycle done"}

    def _soft(self, what: str, call):
        """One orient read; a failure is logged and reads as empty (never a traceback at 3 am)."""
        try:
            return list(call() or [])
        except Exception as e:  # noqa: BLE001
            log(f"  {what} read failed (non-fatal): {e}")
            return []

    def _gate_log(self, v: dict, mode: str) -> None:
        """One pg-v1 line per gated nominee (the calibration log the enforce flip is read from)."""
        try:
            rec = {"ts": self.now.isoformat(), "schema_version": "pg-v1", "mode": mode, "dry_run": self.dry,
                   "memory_id": v.get("memoryId"), "candidate_preview": v.get("candidatePreview"), "source": v.get("source"),
                   "source_class": v.get("sourceClass"), "sibling_count": v.get("siblingCount"),
                   "sibling_threshold": v.get("siblingThreshold"), "was_reobserved": v.get("wasReObserved"),
                   "corroboration_count": v.get("corroborationCount"), "near_canonical_count": v.get("nearCanonicalCount"),
                   "contradicts": v.get("contradicts"), "contradiction_parsed": v.get("contradictionParsed"),
                   "gate_promote": v["gate"]["promote"], "gate_class": v["gate"]["gate_class"], "gate_reason": v["gate"]["reason"],
                   "codex_ms": v.get("codexMs"), "codex_tokens": v.get("codexTokens")}
            p = Path.home() / ".mem0" / "promotion-gate.jsonl"
            p.parent.mkdir(parents=True, exist_ok=True)
            with open(p, "a", encoding="utf-8") as fh:
                fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
        except Exception as e:  # noqa: BLE001
            log(f"  autopromote: GATE log append failed (non-fatal): {e}")


def parse_args(argv=None):
    p = argparse.ArgumentParser(description="nightly dream consolidator (native authority)")
    p.add_argument("--dry-run", action="store_true", help="no promotions, no writes, no throttle mark")
    p.add_argument("--force", action="store_true", help="bypass ONLY the 23h throttle (the judge lock still applies)")
    p.add_argument("--transcripts-dir", default=None, help="local transcripts to append to the gather corpus (default: ~/.claude/projects when present)")
    return p.parse_args(argv)


def run(args, *, mem0, judge, qdrant_http, eval_runner, now=None, probe=None) -> dict:
    """The cycle with injected collaborators. Holds ~/.mem0/maintenance/dream.lock for its duration
    (a chain re-entry or a hand run overlapping the nightly is a quiet, receipted skip)."""
    lock_path = ams_env.state_dir() / "dream.lock"
    lock = open(lock_path, "w")
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            log("skipping: dream lock held by another cycle")
            return {"phase": "lock", "posted": 0, "promoted": 0, "note": "skipping: dream lock held by another cycle"}
        return Dream(args, mem0, judge, qdrant_http, eval_runner, now, probe=probe).run()
    finally:
        lock.close()


def main(argv=None, **injected) -> None:
    args = parse_args(argv)
    mem0 = injected.get("mem0") or Mem0Client(ams_env.mem0_url(), ams_env.api_key(), ams_env.user_id())
    judge = injected.get("judge")
    if judge is None:
        if _csc is None:
            sys.exit("FAIL: codex_shim_client not importable (deploy the server package beside the scripts)")
        judge = _csc.judge
    qdrant_http = injected.get("qdrant_http") or httpx.Client(timeout=10.0)
    eval_runner = injected.get("eval_runner") or _real_eval_runner(ams_env.eval_root())
    probe = injected.get("probe", codex_usage.probe_window)
    # `now` is threaded too (2026-09-16). It was the one injected collaborator main() read
    # out of **injected and silently dropped, so a caller that pinned the clock got the real
    # one: the exit-code scenarios reached the gather skip instead of the phase under test as
    # soon as the real date passed their fixture's 36 h window, and failed for a reason that
    # had nothing to do with exit codes. A seam that accepts an argument and ignores it is
    # worse than one that does not accept it.
    out = run(args, mem0=mem0, judge=judge, qdrant_http=qdrant_http, eval_runner=eval_runner,
              probe=probe, now=injected.get("now"))
    print(f"dream: {out['note']} (posted={out['posted']} promoted={out['promoted']})", flush=True)
    if out.get("unreachable"):
        sys.exit(4)
    if out.get("failed"):
        sys.exit(5)
    sys.exit(0)


if __name__ == "__main__":
    main()
