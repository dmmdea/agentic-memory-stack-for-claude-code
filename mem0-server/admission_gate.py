"""v0.18 Phase C: Admission Gate Phase-1. v0.19 Phase I: Phase-2 dimensions.

Server-side retrieval admission policy. Phase-1 enforces three dimensions:
- scope: brand isolation only (fail-closed since v0.19 M4: a brandless request
  scope admits ONLY null-brand records unless the caller explicitly opts in via
  scope["allow_cross_brand"]; user_id/workspace/project are NOT enforced here —
  user_id is filtered upstream by Qdrant, workspace/project enforcement is
  still deferred)
- tier: tier allowlist by query_class
- recency: age cap by query_class

Phase-2 (v0.19 Phase I) adds:
- supersession-aware filtering (I.1): records stamped superseded_by=<mid> are
  rejected in durable/operational; the new 'history' query_class (forensic=True)
  admits them for forensic queries.
- task-relevance floor (I.2): operational-class results whose rerank_score
  falls below MEM0_RELEVANCE_FLOOR_OPERATIONAL are rejected; fail-open when the
  score is absent; disabled by default (see _relevance_floor_from_env).
- contradiction filtering (I.3): records the offline contradiction sweep
  stamped with contradicts_canonical=<mid> are rejected in durable/operational;
  the history class (forensic=True) admits them.

Decision object:
- admit: True/False
- reason: human-readable string explaining the decision

Rejected results are logged to ~/.mem0/admission-rejected.jsonl for audit."""
from __future__ import annotations

import datetime as _dt
import json
import logging
import math
import os
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable, Optional

log = logging.getLogger(__name__)


@dataclass
class AdmissionDecision:
    admit: bool
    reason: str


# MEM-8 (2026-07-03): retrieval-starvation observability. The gate silently
# eating results was invisible short of grepping admission-rejected.jsonl —
# the exact failure mode behind branded-recall starvation (A2 measured 37.5%
# recall before the v1.0 Phase B fix). In-memory counters per reason FAMILY
# (the prefix before ':' — the suffix carries per-record ids/brands and would
# explode cardinality), reset when the UTC day rolls; /health/deep surfaces
# the snapshot as checks.admission_rejections_today. In-process only — a
# restart zeroes it; admission-rejected.jsonl stays the durable audit record.
admission_rejection_stats: dict = {"date": None, "total": 0, "reasons": {}}


def _count_rejection(reason: str) -> None:
    """Bump the per-family daily counter (lazy day-roll reset)."""
    today = _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%d")
    if admission_rejection_stats["date"] != today:
        admission_rejection_stats["date"] = today
        admission_rejection_stats["total"] = 0
        admission_rejection_stats["reasons"] = {}
    family = (reason or "unknown").split(":", 1)[0]
    admission_rejection_stats["total"] += 1
    admission_rejection_stats["reasons"][family] = (
        admission_rejection_stats["reasons"].get(family, 0) + 1)


def admission_rejections_today(top_n: int = 8) -> dict:
    """Snapshot for /health/deep: {date, total, reasons, stamps} with the top_n reason
    families by count. Zero-I/O; informational — never flips health ok. `stamps` carries the
    contradiction-stamp resolution counters (see resolve_stamp_tiers)."""
    reasons = dict(sorted(
        admission_rejection_stats["reasons"].items(), key=lambda kv: -kv[1])[:top_n])
    return {"date": admission_rejection_stats["date"],
            "total": admission_rejection_stats["total"],
            "reasons": reasons,
            "stamps": {"stamp_target_unresolved": stamp_resolution_stats["stamp_target_unresolved"],
                       "stamp_ignored_not_canonical": stamp_resolution_stats["stamp_ignored_not_canonical"]}}


# WP-4 (session-12 audit): a contradicts_canonical stamp is a bare id. The gate used to enforce it
# forever, without asking whether the target is still canonical, so stamps against targets that had
# since been demoted (or were never canonical-worthy) kept later, correct records hidden from durable
# and operational recall. The gate now resolves each stamp target's CURRENT tier and enforces the
# stamp only while the target is canonical.
#   * ONE batched lookup per search (all stamp targets among the results), cached STAMP_TIER_TTL_S.
#   * fail-open: a target that cannot be resolved (lookup error) ignores the stamp and bumps
#     stamp_target_unresolved. Hiding a live record on a guess is the worse error; the counter is the
#     signal that the lookup is down.
#   * a target that is gone (no such point) is dangling: the stamp is ignored, not counted as an error.
#   * the lookup is injected (set_stamp_tier_fetcher) so this module stays qdrant-free and headless.
#     With no fetcher registered (library use, unit tests) the pre-WP-4 contract holds: a stamp hides.
STAMP_TIER_TTL_S = 600.0
_STAMP_TIER_FETCHER = None
_stamp_tier_cache: dict = {}       # target id -> (monotonic expiry, tier | None)
stamp_resolution_stats: dict = {"date": None, "stamp_target_unresolved": 0,
                                "stamp_ignored_not_canonical": 0}


def set_stamp_tier_fetcher(fn) -> None:
    """Register fn(ids: list[str]) -> {id: tier}, one batched lookup. Ids it does not return are
    treated as missing (dangling). It may raise: the gate then fails open. None unregisters."""
    global _STAMP_TIER_FETCHER
    _STAMP_TIER_FETCHER = fn


def _count_stamp(kind: str) -> None:
    today = _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%d")
    if stamp_resolution_stats["date"] != today:
        stamp_resolution_stats["date"] = today
        stamp_resolution_stats["stamp_target_unresolved"] = 0
        stamp_resolution_stats["stamp_ignored_not_canonical"] = 0
    stamp_resolution_stats[kind] += 1


def resolve_stamp_tiers(target_ids) -> Optional[dict]:
    """Current tier of each stamp target: {id: tier or None (target gone)}.

    Returns None when no fetcher is registered (caller keeps the legacy enforce-any-stamp rule).
    An id whose lookup failed is ABSENT from the result (unresolved -> fail-open by the caller);
    failures are never cached, so the next search retries."""
    if _STAMP_TIER_FETCHER is None:
        return None
    now = time.monotonic()
    out: dict = {}
    missing = []
    for tid in sorted({str(t) for t in target_ids if t}):
        hit = _stamp_tier_cache.get(tid)
        if hit is not None and hit[0] > now:
            out[tid] = hit[1]
        else:
            missing.append(tid)
    if missing:
        try:
            found = _STAMP_TIER_FETCHER(missing) or {}
        except Exception:   # noqa: BLE001 - any lookup failure is fail-open, never a 500 on search
            log.warning("stamp-target tier lookup failed (stamps ignored this search)", exc_info=True)
            return out
        for tid in missing:
            tier = found.get(tid)
            _stamp_tier_cache[tid] = (now + STAMP_TIER_TTL_S, tier)
            out[tid] = tier
    return out


@dataclass
class AdmissionPolicy:
    allowed_tiers: tuple[str, ...]
    max_age_days: Optional[int]
    # v0.19 Phase I.1: forensic=True disables the supersession check (and the
    # I.3 contradiction check) — set only by the 'history' query_class so
    # superseded/contradicted records stay reachable for forensic queries.
    forensic: bool = False
    # v0.19 Phase I.2: task-relevance floor. Applies ONLY to the operational
    # class and ONLY when the result carries a rerank_score (fail-open
    # otherwise). None = disabled. Populated from the
    # MEM0_RELEVANCE_FLOOR_OPERATIONAL env knob by default_policy_for_class.
    relevance_floor: Optional[float] = None
    # v1.0 Phase 4 / R5: brand-coherence floor. A pragmatic tightening of
    # cross-brand admission "beyond cosine" (MemGate 2606.06054 motivates learned
    # admissibility; this is the score-floor approximation). For a BRANDED result
    # (res_brand truthy) admitted under a brand-scoped request, reject it when its
    # raw cosine (`cosine`) is below this floor — catches a near-but-wrong-domain
    # branded match that the flat cosine boundary would have surfaced. None =
    # disabled (default); fail-open when the result carries no cosine. The
    # fail-CLOSED brand-mismatch / brandless rules below are unchanged — this only
    # ADDS a within-brand weak-match cut. Populated from MEM0_BRAND_COHERENCE_THRESHOLD.
    brand_coherence_floor: Optional[float] = None
    # C3 shared brands (lower-cased labels): a record carrying one of these is written as-is but
    # is NEUTRAL for admission - visible to every scope, brandless included - exactly like a
    # null-brand record. An unlisted brand stays fail-closed. Populated from MEM0_SHARED_BRANDS
    # (env, else ~/.mem0/stack.env) by default_policy_for_class; empty = today's behavior.
    shared_brands: tuple[str, ...] = ()

    def evaluate(self, result: dict, scope: dict, query_class: str,
                 stamp_tiers: Optional[dict] = None) -> AdmissionDecision:
        meta = result.get("metadata") or {}
        # 1. Tier check
        tier = meta.get("tier")
        if tier and tier not in self.allowed_tiers:
            return AdmissionDecision(False, f"tier_disallowed:{tier}")
        # 1b. Supersession check (v0.19 Phase I.1) — a record stamped
        # superseded_by=<newer_mid> (same convention the cascade-delete chain
        # in app.py walks) is rejected so the newer record surfaces instead.
        # forensic policies (history class) skip this: superseded records are
        # exactly what a forensic query wants back. Null/absent -> falsy ->
        # admitted (legacy data carries no supersession pointer).
        if not self.forensic:
            superseded_by = meta.get("superseded_by")
            if superseded_by:
                return AdmissionDecision(False, f"superseded_by:{superseded_by}")
            # 1c. Contradiction check (v0.19 Phase I.3) — the offline
            # contradiction sweep (scripts/wsl/contradiction-sweep.py, trusted
            # actor contradiction-sweep-v019) stamps candidates that contradict a
            # canonical-tier memory with contradicts_canonical=<canonical_mid>. The
            # gate only reads the stamp — no LLM runs at retrieval time.
            # contradiction_checked_at alone (the sweep's NO verdict) never rejects.
            # v0.29.4: ONLY contradicts_canonical (the AUTHORITATIVE judge verdict) is
            # enforced here. contradicts_canonical_pending (a weak LOCAL-judge advisory
            # verdict) is DELIBERATELY NOT read — a local verdict must never hide a live
            # record (model-routing rule: no local judgment on the retrieval path). A
            # authoritative re-judge promotes pending -> contradicts_canonical before it enforces.
            #
            # WP-4: the stamp is a bare id, so it is enforced only while its target is STILL
            # canonical. `stamp_tiers` is the resolved {target id: current tier} map from
            # resolve_stamp_tiers; None means no resolution was attempted (pure/unit use), which
            # keeps the old enforce-any-stamp rule. A target that is not in the map (its lookup
            # failed) or whose tier is anything but canonical (demoted, or gone) ignores the stamp.
            contradicts = meta.get("contradicts_canonical")
            if contradicts and (stamp_tiers is None
                                or stamp_tiers.get(str(contradicts)) == "canonical"):
                return AdmissionDecision(False, f"contradicts_canonical:{contradicts}")
        # 2. Brand match (v0.19 M4+M14: fail-closed + case-insensitive)
        # v0.20 Phase F (M14): brands are stripped BEFORE the falsiness checks —
        # a whitespace-only brand ('  ') now normalizes to the legacy-empty
        # convention on this layer exactly like '' (the client layer mirrors it
        # via [string]::IsNullOrWhiteSpace in user-prompt-lib.ps1).
        req_brand = str(scope.get("brand") or "").strip()
        res_brand = str(meta.get("brand") or "").strip()
        if res_brand and res_brand.lower() in self.shared_brands:
            res_brand = ""   # shared label: neutral for admission (C3)
        if req_brand and res_brand and req_brand.lower() != res_brand.lower():
            # M14: case-insensitive compare aligns with the client layer
            # (PowerShell -eq); empty/whitespace brands are falsy -> legacy, admitted.
            return AdmissionDecision(False, f"brand_mismatch:{res_brand}_vs_{req_brand}")
        # v0.20 L3: allow_cross_brand is strict-parsed — only bool True or a
        # recognized true-string ('1'/'true'/'yes', case-insensitive) opts in.
        # Bare Python truthiness previously let a hand-rolled REST client
        # sending the STRING "false" or "0" silently enable cross-brand.
        _acb = scope.get("allow_cross_brand")
        allow_cross = _acb is True or (
            isinstance(_acb, str) and _acb.strip().lower() in ("1", "true", "yes")
        )
        if not req_brand and res_brand and not allow_cross:
            # v0.19 M4 fail-closed: a request with NO brand scope admits only
            # brand-neutral (null-brand) records. Brand-scoped records require a
            # matching scope["brand"], or the explicit, audited opt-in
            # filters.allow_cross_brand=true. Before v0.19 this path was
            # fail-open (brandless searches returned every brand's records).
            return AdmissionDecision(False, f"brand_scope_required:{res_brand}")
        # 2b. v1.0 R5: brand-coherence floor — a BRANDED result that survived the
        # fail-closed match above is still cut if its raw cosine is below the
        # configured floor (a weak near-but-wrong-domain branded match). Disabled by
        # default (None); fail-open when the result has no cosine. Never relaxes the
        # fail-closed rules above; only tightens within-brand admission. The cosine
        # (`cosine`, stamped by the search from the fusion's legs), never `score`: since
        # 1.34.0 `score` is the rank-fusion score (fusion.py), which is not on the cosine
        # scale the floor is set on.
        if self.brand_coherence_floor is not None and res_brand:
            cscore = result.get("cosine")
            if cscore is not None:
                try:
                    if float(cscore) < self.brand_coherence_floor:
                        return AdmissionDecision(
                            False, f"brand_coherence:{cscore}_below_{self.brand_coherence_floor}")
                except (ValueError, TypeError):
                    pass  # unparseable score -> fail-open, same as relevance_floor
        # 3. Recency for operational/recency-sensitive classes
        if query_class == "operational" and self.max_age_days is not None:
            created = meta.get("created_at") or result.get("created_at")
            if created:
                try:
                    c_dt = _dt.datetime.fromisoformat(str(created).replace("Z", "+00:00"))
                    age = (_dt.datetime.now(_dt.timezone.utc) - c_dt).total_seconds() / 86400
                    if age > self.max_age_days:
                        return AdmissionDecision(False, f"recency:{int(age)}d_exceeds_{self.max_age_days}d_in_class_{query_class}")
                except (ValueError, TypeError):
                    pass
        # 4. Task-relevance floor (v0.19 Phase I.2) — operational class only,
        # and only when the reranker actually scored this result. rerank_score
        # is a raw bge-reranker-v2-m3 cross-encoder logit attached at the top
        # level of the result dict by reranker.rerank(); absent score (rerank
        # off, reranker down, defensive passthrough) fails open. A legitimate
        # score of 0.0 is still compared (explicit None check, mirrors the
        # v0.18 MED-4 convention in app.py).
        if query_class == "operational" and self.relevance_floor is not None:
            rscore = result.get("rerank_score")
            if rscore is not None:
                try:
                    if float(rscore) < self.relevance_floor:
                        return AdmissionDecision(
                            False, f"relevance_floor:{rscore}_below_{self.relevance_floor}")
                except (ValueError, TypeError):
                    pass  # unparseable score -> fail-open, same as recency
        return AdmissionDecision(True, "admitted")


def _relevance_floor_from_env() -> Optional[float]:
    """v0.19 Phase I.2: parse MEM0_RELEVANCE_FLOOR_OPERATIONAL.

    Disabled-by-default: absent, empty, '0'/'0.0' sentinel, an unparseable
    value, or a non-finite value (inf/nan) all return None (no floor). The knob
    exists for tuning, never for surprise rejections. (v0.20 Phase F L10:
    float() happily parses 'inf' — a reject-everything floor — and 'nan',
    whose comparisons are always False — a never-fires floor; both now WARN
    and disable.)

    Observed live rerank_score distribution (2026-06-12, bge-reranker-v2-m3 raw
    logits, 4 varied queries x up to 8 results against the production corpus):
      strong on-topic hits:        +0.69 .. +4.24
      weak/tangential matches:     -1.21 .. -4.89
      off-topic vector matches:    -6.77 .. -8.02
      fully irrelevant query hits: -10.23 .. -11.01  (observed minimum)
    A conservative enabling value is -15.0 — well below the observed minimum,
    so it rejects NOTHING in today's distribution and only catches future
    catastrophically-irrelevant scores. Raw logits vary widely per query, so
    the floor ships disabled until tuned against more live data."""
    raw = os.environ.get("MEM0_RELEVANCE_FLOOR_OPERATIONAL", "").strip()
    if not raw:
        return None
    try:
        val = float(raw)
    except ValueError:
        log.warning("MEM0_RELEVANCE_FLOOR_OPERATIONAL=%r is not a float; relevance floor disabled", raw)
        return None
    if val == 0.0:
        return None  # 0 sentinel = disabled
    if not math.isfinite(val):
        log.warning("MEM0_RELEVANCE_FLOOR_OPERATIONAL=%r is non-finite; relevance floor disabled", raw)
        return None
    return val


def _brand_coherence_floor_from_env() -> Optional[float]:
    """v1.0 R5: parse MEM0_BRAND_COHERENCE_THRESHOLD (the within-brand weak-match
    cut). Disabled-by-default: absent / empty / '0' / unparseable / non-finite ->
    None (no floor). Mirrors _relevance_floor_from_env's safety so a bad value can
    never cause surprise rejections. Operates on the result's raw cosine (`cosine`,
    stamped by the search), never the rank-fusion `score`."""
    raw = os.environ.get("MEM0_BRAND_COHERENCE_THRESHOLD", "").strip()
    if not raw:
        return None
    try:
        val = float(raw)
    except ValueError:
        log.warning("MEM0_BRAND_COHERENCE_THRESHOLD=%r is not a float; brand-coherence floor disabled", raw)
        return None
    if val == 0.0:
        return None
    if not math.isfinite(val):
        log.warning("MEM0_BRAND_COHERENCE_THRESHOLD=%r is non-finite; brand-coherence floor disabled", raw)
        return None
    return val


import threading as _threading

_ADMISSION_LOG_LOCK = _threading.Lock()
_stack_env_cache: dict = {}


def _stack_env_value(key: str) -> Optional[str]:
    """KEY from ~/.mem0/stack.env (KEY=VALUE lines, '#' comments), or None when the file or the
    key is absent. The server unit does not load stack.env into its environment, so the operator
    keys the gate reads are fetched here. Cached on the file's (mtime, size): a search request
    builds a policy per call and must not re-read the file each time."""
    path = Path.home() / ".mem0" / "stack.env"
    try:
        st = path.stat()
    except OSError:
        return None
    global _stack_env_cache
    stamp = (str(path), st.st_mtime_ns, st.st_size)
    cur = _stack_env_cache
    if cur.get("stamp") != stamp:
        kv: dict = {}
        try:
            for line in path.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    k, _, v = line.partition("=")
                    kv.setdefault(k.strip(), v.strip())
        except OSError:
            return None
        cur = {"stamp": stamp, "kv": kv}
        _stack_env_cache = cur
    return cur["kv"].get(key)


_brand_map_cache: dict = {}


def _brand_map_path() -> Path:
    """The brand map's path: MEM0_BRAND_MAP (process environment, then stack.env), else the
    default ~/.claude/scripts/brands.json. Same order scripts/wsl/brand_routing.py uses; the server
    imports nothing from scripts/wsl, so the rule is restated here and pinned by a test."""
    raw = (os.environ.get("MEM0_BRAND_MAP") or "").strip() or (_stack_env_value("MEM0_BRAND_MAP") or "").strip()
    return Path(raw) if raw else Path.home() / ".claude" / "scripts" / "brands.json"


def _map_shared_brands() -> tuple[str, ...]:
    """The brand map's `shared_brands` list (lower-cased), or () when the file is missing,
    unreadable, not a JSON object or has no such list. Cached on the file's (path, mtime, size)
    so a search request does not re-parse the map on every policy build."""
    path = _brand_map_path()
    try:
        st = path.stat()
    except OSError:
        return ()
    global _brand_map_cache
    stamp = (str(path), st.st_mtime_ns, st.st_size)
    cur = _brand_map_cache
    if cur.get("stamp") != stamp:
        found: tuple[str, ...] = ()
        try:
            data = json.loads(path.read_text(encoding="utf-8-sig"))
            listed = data.get("shared_brands") if isinstance(data, dict) else None
            if isinstance(listed, list):
                found = tuple(str(b).strip().lower() for b in listed if isinstance(b, str) and b.strip())
        except (OSError, ValueError):
            log.warning("brand map %s is unreadable or malformed; its shared_brands are ignored", path)
        cur = {"stamp": stamp, "value": found}
        _brand_map_cache = cur
    return cur["value"]


def _shared_brands_from_env() -> tuple[str, ...]:
    """C3: the labels every scope may see: the brand map's `shared_brands` UNION the
    comma-separated MEM0_SHARED_BRANDS (process environment wins over stack.env for that key; an
    explicitly empty env clears the stack.env list but not the map's). The same union
    scripts/wsl/brand_routing.shared_brands computes, so a label configured in either place
    behaves the same here and in the resolver. Neither set -> () (no shared brands)."""
    raw = os.environ.get("MEM0_SHARED_BRANDS")
    if raw is None:
        raw = _stack_env_value("MEM0_SHARED_BRANDS") or ""
    listed = {b.strip().lower() for b in raw.split(",") if b.strip()}
    return tuple(sorted(listed | set(_map_shared_brands())))


def default_policy_for_class(query_class: str) -> AdmissionPolicy:
    """v0.18 default policy mapping by query_class.

    durable: stable+evidence+insight, no recency cap (knowledge facts age well;
        insight is consolidator-distilled durable knowledge — before the v0.18
        fix-pass NO class admitted it, making the tier unreachable read-side)
    operational: stable+evidence+insight, 180d max age (operational notes go
        stale; insight added in v0.19 M2-residual — consolidator insights are
        durable knowledge and the recency cap still applies)
    canonical: stable+canonical, no recency cap (explicit canonical query)
    history: durable allowlist + canonical, no recency cap, forensic=True — the
        v0.19 Phase I.1 escape hatch that admits superseded (and, with I.3,
        contradiction-stamped) records for forensic/audit queries.
        v0.20 Phase F (M13): canonical joined the history allowlist — before
        that, a superseded/contradiction-stamped CANONICAL record was
        unreachable in EVERY class (durable/operational reject the tier,
        canonical class rejects the stamp, history rejected the tier), so the
        documented forensic escape hatch silently excluded exactly the records
        whose history matters most. No trust-boundary change: the same API key
        already reads canonical via query_class="canonical" (the gate is not an
        authorization layer — see the admission-gate.md threat model).
    """
    qc = (query_class or "durable").lower()
    # v1.0 R5: the brand-coherence floor applies to the everyday retrieval classes
    # (durable/operational/canonical), NOT history (forensic queries want weak
    # branded matches back too). Default None -> no behavior change.
    _bcf = _brand_coherence_floor_from_env()
    _shared = _shared_brands_from_env()
    if qc == "operational":
        return AdmissionPolicy(allowed_tiers=("stable", "evidence", "insight"), max_age_days=180,
                               relevance_floor=_relevance_floor_from_env(), brand_coherence_floor=_bcf, shared_brands=_shared)
    if qc == "canonical":
        return AdmissionPolicy(allowed_tiers=("stable", "canonical"), max_age_days=None,
                               brand_coherence_floor=_bcf, shared_brands=_shared)
    if qc == "history":
        return AdmissionPolicy(allowed_tiers=("stable", "evidence", "insight", "canonical"),
                               max_age_days=None, forensic=True, shared_brands=_shared)
    return AdmissionPolicy(allowed_tiers=("stable", "evidence", "insight"), max_age_days=None,
                           brand_coherence_floor=_bcf, shared_brands=_shared)


def log_rejected(memory_id: str, reason: str, layer: str, target_path: Optional[Path] = None) -> None:
    """Append a rejection event to ~/.mem0/admission-rejected.jsonl.

    v0.19 M6/M11: the audit log is advisory — a write failure must NEVER break
    retrieval (matches the app.py retrieval logger and the PS client's "never
    let audit failure break the hook" intent). Any OSError is downgraded to a
    python-logging WARN and the caller proceeds.
    v0.19 L5: rotated at 10MB with the same .1-.5 scheme as retrieval-log.jsonl
    (app.py) — the admission log previously grew unbounded."""
    if target_path is None:
        target_path = Path.home() / ".mem0" / "admission-rejected.jsonl"
    entry = {
        "ts": _dt.datetime.now(_dt.timezone.utc).isoformat(),
        "memory_id": memory_id,
        "reason": reason,
        "layer": layer,
        "schema_version": "v18",
    }
    try:
        target_path.parent.mkdir(parents=True, exist_ok=True)
        # Rotate at 10MB — move to .1 through .5, drop .5 if it exists
        # (mirrors the retrieval-log rotation in app.py). Serialized across
        # FastAPI worker threads so concurrent requests never race on rename().
        with _ADMISSION_LOG_LOCK:
            if target_path.exists() and target_path.stat().st_size > 10 * 1024 * 1024:
                for i in range(5, 0, -1):
                    src = target_path.with_suffix(f".jsonl.{i - 1}") if i > 1 else target_path
                    dst = target_path.with_suffix(f".jsonl.{i}")
                    if i == 5:
                        dst.unlink(missing_ok=True)
                    if src.exists():
                        src.rename(dst)
            with target_path.open("a", encoding="utf-8") as f:
                f.write(json.dumps(entry) + "\n")
    except (OSError, NotImplementedError):
        log.warning("admission rejection logging failed (non-fatal)", exc_info=True)
        return
    # chmod 600 (closes v0.17 SEC MED on missing log permissions)
    try:
        os.chmod(target_path, 0o600)
    except (OSError, NotImplementedError):
        pass


def apply_admission(results: Iterable[dict], scope: dict, query_class: str, layer: str = "server-search",
                    stats_out: Optional[dict] = None) -> list[dict]:
    """Apply default policy to a result list. Admitted results returned;
    rejected ones logged. Tier and recency checks apply regardless of scope.
    Brand (v0.19 M4, fail-closed): with scope['brand'] set, mismatched-brand
    records are rejected; with scope['brand'] absent, ONLY null-brand records
    are admitted unless scope['allow_cross_brand'] is True or a recognized
    true-string ('1'/'true'/'yes', case-insensitive — v0.20 L3 strict parse).

    v0.19 L4/L8: query_class is normalized ONCE here (strip+lower) so the
    policy lookup and evaluate's recency branch can never disagree —
    'Operational' previously selected the 180d policy but silently skipped
    the recency rejection (raw-string compare in evaluate).
    v0.19 M11: log_rejected is guarded — an unwritable audit file logs a WARN
    and the search continues; it must never turn a rejecting search into a 500.
    MEM-8 (2026-07-03): every rejection bumps the in-memory daily counters
    (_count_rejection, surfaced at /health/deep). `stats_out`, when passed,
    receives per-CALL counts. W5 T1.4/T2.1 (ADOPT-2/3): counts are now
    per-FAMILY, increment-only (a key is absent until its family rejects —
    callers .get() with a default). app.py echoes rejected_brand_scoped /
    rejected_superseded / rejected_contradicted on the search response and
    forwards them on the bundle so the MCP shim can hint; the explain trace
    reads the whole dict."""
    qc = (query_class or "durable").strip().lower() or "durable"
    policy = default_policy_for_class(qc)
    results = list(results)
    stamp_tiers = None
    if not policy.forensic:
        targets = [(r.get("metadata") or {}).get("contradicts_canonical") for r in results]
        targets = [t for t in targets if t]
        if targets:
            stamp_tiers = resolve_stamp_tiers(targets)
    admitted = []
    for r in results:
        d = policy.evaluate(r, scope, qc, stamp_tiers=stamp_tiers)
        if d.admit:
            admitted.append(r)
            stamp = (r.get("metadata") or {}).get("contradicts_canonical")
            if stamp and stamp_tiers is not None and not policy.forensic:
                # an admitted stamped record: its stamp was ignored, either because the target is no
                # longer canonical (the fix working) or because the lookup failed (fail-open)
                _count_stamp("stamp_ignored_not_canonical" if str(stamp) in stamp_tiers
                             else "stamp_target_unresolved")
        else:
            _count_rejection(d.reason)
            if stats_out is not None:
                fam = _stats_family(d.reason)
                if fam:
                    stats_out[fam] = stats_out.get(fam, 0) + 1
            try:
                log_rejected(memory_id=r.get("id") or "unknown", reason=d.reason, layer=layer)
            except Exception:
                log.warning("admission rejection logging failed (non-fatal)", exc_info=True)
    return admitted


# W5 T1.4: reason-prefix -> per-call stats_out key. Table-driven and pinned by
# a one-rejection-per-family test (review R6) — a typo'd mapping here would be
# a counter that never increments, the W1 vacuous-guard class.
_STATS_FAMILIES = (
    ("brand_scope_required", "rejected_brand_scoped"),   # pre-W5 name kept (shim contract)
    ("superseded_by",        "rejected_superseded"),
    ("contradicts_canonical", "rejected_contradicted"),
    ("tier_disallowed",      "rejected_tier_disallowed"),
    ("brand_mismatch",       "rejected_brand_mismatch"),
    ("brand_coherence",      "rejected_brand_coherence"),
    ("recency",              "rejected_recency"),
    ("relevance_floor",      "rejected_relevance_floor"),
)


def _stats_family(reason: str) -> Optional[str]:
    for prefix, key in _STATS_FAMILIES:
        if reason.startswith(prefix):
            return key
    return None
