# The retrieval pipeline — how the right memory reaches the agent

## Purpose

Deep-dive on layers 2 + 4 of [`ARCHITECTURE.md`](../../ARCHITECTURE.md): embedding, hybrid scoring, the calibration story, and the four delivery channels. The design bet across the layer: **precision first** — a wrong or irrelevant injected memory costs more than a missed one, because the consuming model treats injected context as signal.

## Trigger

Retrieval fires through four channels, each with its own trigger:

- **Per prompt** — every substantive human `UserPromptSubmit` fires one `POST /v1/context/bundle` (Channel 1, working memory). A trivial (including a bare continuation, one-token probe or image-only), rate-limited or machine-turn prompt (a background task notification) sends the checkpoint-only `POST /v1/episodes/checkpoint` instead.
- **Deliberate recall** — an agent calls `memory_recall` before acting (Channel 2).
- **Deliberate search** — an agent calls `memory_search` with explicit `limit`/`threshold`/`query_class`/`brand` control (Channel 3).
- **Session start** — `sessionstart_bundle.py` runs at SessionStart, consuming a fresh PreCompact marker or building a cold-boot recency query (Channel 4).

## Participants

- **The `UserPromptSubmit` client + resident daemon** — issues the per-prompt bundle round-trip and applies client-side admission and placement.
- **The mem0 server** (`:18791`) — the bundle / search / recall endpoints, the semantic gate, the K-cap, and the insight filter.
- **The embedding profile's model** on llama-swap (`:11436`) — EmbeddingGemma-2 by default, EmbeddingGemma-300m on the legacy profile ([embedder profiles](../systems/embedder-profiles.md)): the asymmetric 768-d embedder, with the `egemma_embedder.py` prefix shim.
- **Qdrant** — the vector store the dense / BM25 / entity legs query.
- **The bge cross-encoder reranker** on `:11436` (`reranker.py`) — the deliberate-path reorder.
- **`sessionstart_bundle.py`** — the session-start précis.
- **The mem0 MCP shim** (`mem0-mcp-shim.py`) — where `memory_recall` / `memory_search` and the separate canonical-class search live.

## Step-by-step flow

### Embedding: the prefix shim

The embedder (EmbeddingGemma-2 by default, EmbeddingGemma-300m on the legacy profile; llama-swap, GPU, 768-d) is **asymmetric**: queries and documents must be embedded with different task prefixes (`task: search result | query: …` vs `title: none | text: …`). Neither llama.cpp nor stock mem0 applies them — `egemma_embedder.py` is the shim, installed onto the mem0 embedding model at server start. This detail is load-bearing: an earlier EmbeddingGemma trial was *wrongly rejected* as worse-on-domain because the test predated the shim; with correct prefixes it beats the English-only predecessor decisively on the EN+ES corpus (ES recall@1 0.33 → 0.93; English at parity).

### Hybrid scoring — and the trap every maintainer must know

mem0's search runs three legs: dense cosine (semantic), BM25 (keyword), entity boosts.

The BM25 leg is not free-standing: mem0 encodes sparse vectors with **fastembed**, an optional dependency that is now explicitly installed — and post-condition-checked — by the installer. When the encoder is missing at runtime, mem0 **fail-softs to dense-only search silently** (one one-shot log warning, no error), so exact-identifier lookups keep returning answers — confidently wrong ones. That fallback is now loud: `/health/deep` runs a **GATING `sparse_leg` check** — a deterministic canary that derives a token from the *oldest* BM25-bearing point and requires that point back in the top keyword results — so a dead lexical leg fails the health gate (and the deploy gate) instead of staying green. Check shape: [`../systems/mem0-api.md`](../systems/mem0-api.md).

The subtlety that has caused real miscalibration:

> **The relevance gate applies to the raw SEMANTIC cosine; the `score` the API returns is the rank-fusion score ([fusion](../systems/fusion.md), 1.34.0; before it, mem0's COMBINED (semantic+bm25+entity)/max value) — not a cosine at all.** Each result also carries its raw `cosine`, the value the gate compared.

Calibrate thresholds against the *semantic* scale (binary-search the highest threshold at which a query still returns, or read `cosine`), never against the returned score. A first calibration pass measured the returned score, chose 0.50, and the live bundle abstained on *everything* — a relevant prompt whose combined score was 0.71 had semantic ≈ 0.42.

**The calibration record** (measured with an external eval harness on the legacy EmbeddingGemma-300m): on its compressed cosine scale, off-domain prompts top out ≈ 0.12; genuinely relevant ones run 0.25–0.57 (median ≈ 0.33). The gate is the active profile's calibration: **0.70** on the default EmbeddingGemma-2, **0.30** on the legacy 300m profile. On the 300m scale the 0.30 gate rejects everything clearly-irrelevant with margin, while 0.35 was measured to crater recall to ≈ 0.47 and 0.50 to zero. A replay of 20 real prompts showed what the gate does and does not do: it separated off-domain prompts (which abstain) and nothing else, because useful and useless hits sat in the same cosine band. Tightening it therefore costs recall without buying precision; what is injected after the gate is bounded by admission, tiers and the per-tier memory cap ([model-aware-injection](../systems/model-aware-injection.md)).

**Reranking** (bge cross-encoder, `reranker.py`) re-orders candidates at a measured 2–7 s (a cold load after the five-minute unload adds to that; one budget-bounded retry (12 s at the shipped values) absorbs it before search falls back to dense order, see [`reranker.md`](../systems/reranker.md)) — worth it only where latency doesn't matter: auto-on for deliberate `memory_search` at `limit ≥ 5`, overridable per call, **never** on the per-prompt bundle. Measured: it changes the top-2 on ~92 % of rerankable probes and improves blind-judged relevance — the win is real, just not affordable on the hot path.

### Channel 1 — the per-prompt bundle (working memory)

One `POST /v1/context/bundle` round-trip per prompt (checkpoint + gated memories), rendered as the `[MEMORY CONTEXT]` block. Policy (`TIER_BUNDLE_POLICY`; since 1.37.0 the goal and open-question caps are 0, so those sections are off in the per-prompt block):

| Model tier | Memories (K) | Goals | Open questions | Gate |
|---|---|---|---|---|
| frontier | 2 | 0 | 0 | the profile's gate (0.70 on EmbeddingGemma-2, 0.30 on EmbeddingGemma-300m) |
| small | 1 | 0 | 0 | the profile's gate |

The properties that keep it trustworthy:

- **Abstention-first.** If no memory clears the gate, *no block renders at all* — goals/questions alone never trigger injection. Off-domain prompts get silence, which is the correct answer.
- **No self-echo, recency-ranked (WP-4).** The goals and open questions the bundle serves leave out rows whose `first_seen_session_id` is the *requesting* session (the extractor mints open questions from the session you are in, and they used to come straight back on the next prompt), and are ordered by how recently an episode touched them (a goal's episode links; a question's raising episode), then priority, instead of priority alone. The `/v1/goals` and `/v1/open_questions` listings and the MCP tools keep their priority ordering. With both caps at 0 since 1.37.0 the bundle serves neither (it skips the queries), so this rule applies only if a cap is raised again.
- **Placement is deliberate (R6).** The memory section renders **last** in the block, and the list is **reversed** so the single most-relevant memory is the final line — immediately above the user's prompt, at the recency peak of attention rather than the low-attention middle (grounded in Found-in-the-Middle 2406.16008 / Attention-Basin 2508.05128). A cheap complement to gating, not a lever.
- **Human prompts only (C10).** Claude Code raises `UserPromptSubmit` for background task notifications too, and before C10 the block rode about 91% of them. A prompt that starts with `<task-notification>` (after leading whitespace) is a **machine turn**: the client sends the checkpoint-only POST (the same path a trivial prompt takes) and renders nothing. A notification queued behind a running turn arrives with the same wrapper. The verdict is applied at three points that share one test corpus: the lib's `Test-MachineTurnPrompt` (daemon and inline paths), the compiled client, which walks the stdin JSON so that only the top-level `prompt` counts (it skips leading whitespace with no length cap and reads truncated stdin as human). The client withholds, and logs with its byte count, any block the daemon returns for a machine turn. It relays the inline fallback's output unchanged, because that child already decided with a real JSON parse, and the server (`hook_contract.is_machine_turn_prompt`: the checkpoint lands, the sections come back empty with `machine_turn: true`, no search runs). Peer messages from another session are not task notifications and keep the human path for the block; the episode's running summary leaves them out, with the task notifications ([`../systems/continuity.md`](../systems/continuity.md)).
- **Hygiene on repeat content.** The `insight` tier is filtered out of this hot path server-side (insights are for deliberate recall). Within a session, the client does not repeat itself (C10). It records what each emitted block showed in a per-session state file (`~/.claude/state/mem0-injected-<session_id>.json`, holding only hashes of the rendered lines), and both the daemon and the inline path read that file. A memory line already shown in the session is dropped. The goals and frontier-questions sections render only when their content differs from what the session was last shown (with the caps at 0 since 1.37.0 they are empty and never render). If every admitted memory was already shown, the R2 rule applies and no block renders at all. A compaction resets the state: `stop-extract.ps1` clears it on `PreCompact` (synchronous, so no prompt can slip in between), and `mem0-hook-daemon-spawn.ps1` clears it again on `SessionStart` with source `compact` (or `clear`) as a backstop. `resume` keeps the state, because a resumed context still holds its blocks. The first prompt after a compaction therefore re-surfaces everything. None of this can fail silently, and no failure can leave content suppressed. Every reset also writes a compaction marker (`mem0-injected-<session_id>.compacted`) holding the reset time, and the reader ignores any state saved before it. Each save is stamped with its request's start time, captured before the bundle POST. So a save that was already in flight when the reset landed reads as stale, and the daemon's cache does not keep it. A reset that cannot delete the file overwrites it with an empty state; if that also fails, the marker alone invalidates the stale file. The 7-day sweep removes a marker only when its state is gone or was saved after it. A marker that still guards a surviving stale file is kept, and each marker removal is logged. Each reset logs its outcome: `absent`, `removed`, `truncated`, `invalidated` or `FAILED`. An unreadable state reads as empty and is logged, and a failed save is logged with its path and exception. The log is `~/.claude/logs/user-prompt-extract.log`, or `~/.mem0/hook-daemon.log` for lines written inside the resident daemon; each line starts with `C10 injection-state:`. If the logs directory is unwritable, the line goes to stderr, which Claude Code shows in the hook's error output. The daemon keeps each session's state in memory and reloads it only when the file's mtime, its length or the marker changes, so a warm prompt pays no file read. Dedupe only removes lines, so any block that is emitted is byte-identical to the pre-C10 render of the reduced bundle, and the caps, the gate and the R6 placement are unchanged. This replaces the daemon-only goals/questions blanking (HK-5) and its fixed 25-prompt refresh, which stood in for the compaction signal.
- **Client-side defense-in-depth** (`Select-AdmittedMemoryResults`): a tier allowlist (only stable+evidence surface here; canonical/insight never echo through this path), a fail-closed brand guard (an unknown-brand session sees only brand-neutral rows), a top-3 cap and a per-memory cut (a memory over 320 characters is cut at its last sentence end after character 120, and ends with `... [cut; full text: memory_get_by_id <id>]` so the agent can fetch the rest) — rejections logged for observability.
- **Fail-open, bounded.** The hook never blocks the prompt; the daemon path has an 8 s internal budget and the whole chain exits 0 on any failure.
- **A cold embedder is waited out when the client allows it, and abstained on at once when it does not.** The embedder unloads after 300 s idle (a fixed rule: there is no keep-alive and no longer TTL), and llama-swap holds a request for an unloaded model until the load has finished (about 3.5 s for the embedding model on a warm disk, 5.75 s measured once with the projector, against 0.38 s warm). Before any check, such a prompt timed out with no block at all, 22–27 % of typed prompts in real use; the first check turned those into an instant abstain, and in five days of real use 20 of 90 typed prompts (22 %) still got no memory that way. So the bundle first reads llama-swap's model listing (`embedder_503.bundle_embed_gate`, a loopback call of a few ms): an embedder listed as not loaded gets one background warm (single flight; a second bundle joins the running one). **The bundle now waits for that load when the client says it can**: the request's optional `cold_wait_ms` (capped by the server's `MEM0_BUNDLE_COLD_WAIT_S`, default 6 s) is how long the bundle waits for the warm. A warm that finishes in time lets the bundle run its normal search, and the response carries `embedder: {state: "warmed", waited_ms}`. The Windows hook asks for 5,500 ms, with a 7 s request timeout inside its 10 s hook timeout. If the warm does not finish in time or fails, and for **an older client that sends no `cold_wait_ms`**, the bundle gets the fast abstain it always had: it skips the dense search and the raw-trace fallback and returns no memories and `embedder: {state: "warming"}` (plus `waited_ms` when it waited), so a prompt never costs more than its budget. The checkpoint has already landed and the next prompt finds the embedder warm. Each abstained bundle leaves one retrieval-log row (`route: "bundle"`, `degraded: "cold-embedder"`) so the rate can be measured. Only the hook path is affected: `memory_recall` and the session-start précis send `checkpoint: false` and wait for the load (the shim reads for up to 30 s; the précis's 6 s is a thin margin over a 5.75 s load), because an empty answer there would read as "nothing relevant is stored". A listing that cannot be read, or reports no state, searches as before. Counted on `/health/deep` as `bundle_cold_today` (`degraded`, `warms_started`, and `waited_ok` for the cold bundles that waited and then searched).
- **Raw-trace fallback.** When the condensed search admits *nothing*, one past-episode snippet may surface instead — gated on raw episode-summary cosine ≥ 0.20 (its own dedicated collection), fail-closed on brand. Recall of lived history without breaking abstention.

### Channel 2 — `memory_recall` (deliberate pull)

The curated "what do we know before I act" call: the same gated bundle (checkpoint off) **plus a separate `canonical`-class search** — locked ground truth arrives through its own channel rather than competing with evidence in one ranking. Branded recall returns that brand's facts plus the brand-neutral set; brandless recall is fail-closed to neutral only.

### Channel 3 — `memory_search` (deliberate search)

Free-text semantic search with explicit `limit`/`threshold`/`query_class`/`brand` control and the reranker auto-on at `limit ≥ 5`. This is also where the forensic `history` class is used (see [`../systems/memory-model.md`](../systems/memory-model.md)) — hidden records stay reachable on purpose.

### Channel 4 — the session-start précis

`sessionstart_bundle.py` restores "where was I" at the moment it's most valuable: right after a compaction it consumes the **PreCompact-captured conversation query** (marker ≤ 5 min old → frontier policy, K = 2); on a cold boot it builds a recency pseudo-query from the most recent brand-scoped episode goal (precision-first: small policy, K = 1). Facts render as a ≤ 120-char-per-fact advisory block — or nothing. Fail-silent by contract.

### End-to-end (one prompt)

```mermaid
sequenceDiagram
    participant U as user prompt
    participant H as UserPromptSubmit client
    participant M as mem0 :18791
    participant Q as Qdrant
    participant E as EmbeddingGemma
    U->>H: prompt text
    H->>M: POST /v1/context/bundle (one round-trip)
    M->>E: embed query (task-prefixed)
    M->>Q: dense + BM25 + entity candidates
    M->>M: semantic gate (profile: 0.70) → admission gate → K cap → insight filter
    M-->>H: memories only, goal and OQ caps are 0 (or empty)
    H->>H: client admission (tier/brand/cap/truncate) → R6 placement
    H-->>U: [MEMORY CONTEXT] block above the prompt — or nothing (abstain)
```

## Data and state changes

Retrieval is predominantly read-only. The one write on the hot path is the **episode checkpoint** side effect of the per-prompt bundle (an in-progress episode upsert; see [`./memory-capture.md`](./memory-capture.md)). Client-side, each emitted block updates the session's injection state (`~/.claude/state/mem0-injected-<session_id>.json`: 16-hex hashes of the memory lines shown plus a hash per goals/questions section, never memory text). A compaction deletes it, and files older than 7 days are swept. The bundle *derives* the `[MEMORY CONTEXT]` block injected above the prompt; the session-start précis *consumes and deletes* the PreCompact marker (`precompact-query.json`) whether fresh, stale, or corrupt. Client-side admission **rejections are logged** to `admission-rejected.jsonl` (memory id + reason) for observability; nothing else is persisted.

## Success behavior

The single most-relevant admitted memory — or a correct silence — reaches the agent, placed at the recency peak immediately above the prompt. Off-domain prompts render no block at all. Deliberate recall separates locked `canonical` ground truth from ranked evidence, and no cross-brand row ever surfaces. The hot path stays within its 8 s daemon budget and never blocks typing; the session-start précis restores "where was I" or renders nothing.

## Failure behavior

The hook never blocks the prompt: the daemon path has an 8 s internal budget and the whole chain exits 0 on any failure; the session-start précis is fail-silent by contract. The named failure modes and the guard that catches each:

| Failure | Guard |
|---|---|
| Off-domain prompt pulls in noise | the profile's semantic gate + block-level abstention |
| Embedder unloaded after its idle TTL (a load outlasts the hook budget) | the bundle's listing check: background warm, then wait for it when the client sent `cold_wait_ms`, else (or on timeout) abstain on memories (`bundle_cold_today` on `/health/deep`) |
| Stale fact outranks its correction | operational recency decay; reconciliation hides the superseded record (human-gated) |
| Cross-brand leak | fail-closed brand policy at server *and* client |
| Slow retrieval blocks typing | fail-open hook, 8 s daemon budget, rerank off the hot path |
| Search silently degrades after a change | the multi-hop/temporal eval guard + retrieval-drift canary (private eval harness) re-baseline retrieval deterministically, for free |
| BM25 encoder (fastembed) vanishes → silent dense-only fallback | the GATING `sparse_leg` check on `/health/deep` (deterministic oldest-point canary) fails the health and deploy gates |

## External dependencies

- **llama-swap on `:11436`** — the profile's embedder (EmbeddingGemma-2 by default) and bge-reranker-v2-m3 (deliberate-path rerank).
- **mem0 server on `:18791`** — the bundle / recall / search endpoints and all gating.
- **Qdrant** — the dense / keyword / entity candidate store the search legs query.
- **fastembed** (in the server venv) — the BM25 sparse encoder; explicit in the installer with a loadability post-condition, and watched by the GATING `sparse_leg` health check (mem0 silently degrades to dense-only without it).

## Invariants and assumptions

- **Calibrate on the semantic scale, never the returned `score`** — the trap above; the gate applies to the raw semantic cosine (a result's `cosine`), and `score` is the rank-fusion score.
- **Abstention-first** — no memory clears the gate → no block renders; goals/questions alone never inject.
- **The relevance gate is an off-domain filter, not a precision lever** — on a replay of real prompts it separated off-domain prompts and nothing else (useful and useless hits shared the same cosine band), so tightening it does not make what is injected more relevant.
- **Memory text handed to a model on a search or bundle read is credential-masked** (`redacted: true` on a changed item; `MEM0_READ_REDACT=0` turns it off): see [mem0-api](../systems/mem0-api.md#the-read-path).
- **Rerank never runs on the hot path** — only on deliberate `memory_search` at `limit ≥ 5`.
- **Brand is fail-closed** at server *and* client — an unknown-brand session sees only brand-neutral rows.
- **Only `stable` + `evidence` echo through the per-prompt path** — `canonical` and `insight` never do (insight is filtered server-side; canonical arrives only via `memory_recall`).
- **A machine turn gets no block** (C10). A prompt that starts with `<task-notification>` is gated by the lib, the compiled client and the server, which are held to one shared corpus.
- **A session is never shown the same memory line twice between compactions** (C10). Dedupe only removes content: an emitted block is byte-identical to the pre-C10 render of the reduced bundle, and R2 abstention covers the case where nothing novel is left.

## Security and privacy notes

- **Brand isolation is fail-closed** at both the server gate and the client `Select-AdmittedMemoryResults` guard: an unknown-brand session receives only brand-neutral rows, never another brand's memory.
- **Tier allowlist on the injected path** — only `stable` + `evidence` surface in the per-prompt bundle; `canonical` and `insight` never echo through it. Locked ground truth reaches an agent only through the deliberate `memory_recall` channel.
- **Read-path credential masking** — capture redacts upstream ([`./memory-capture.md`](./memory-capture.md)), and the server's search, bundle, list, and `?mask=true` detail routes mask credential-shaped spans again on read (`redacted: true`; `MEM0_READ_REDACT=0` disables it) so secrets that bypassed capture still never reach a model.
- **Operator-neutral** — brand is resolved from session context, never hard-coded, and the retrieval path opens no LAN listener (mem0 and the embedder are reached on loopback).

## Observability and debugging

- Client-side admission rejections are logged to `admission-rejected.jsonl` (memory id + reason) — the record of what was gated out and why.
- The absence of a `[MEMORY CONTEXT]` block on an off-domain prompt is the expected, correct signal, not a bug — abstention is the design.
- The retrieval-drift canary and the multi-hop/temporal eval guard (private eval harness) re-baseline retrieval deterministically to catch a silent degradation after a change.

## Testing notes

- [`../../mem0-server/tests/test_context_bundle.py`](../../mem0-server/tests/test_context_bundle.py) — the per-prompt bundle contract (caps, gate, abstention).
- [`../../mem0-server/tests/test_r2_injection_gating.py`](../../mem0-server/tests/test_r2_injection_gating.py) — injection gating and tier policy on the bundle path.
- [`../../mem0-server/tests/test_tier_policy.py`](../../mem0-server/tests/test_tier_policy.py) — the `TIER_BUNDLE_POLICY` caps/thresholds.
- [`../../mem0-server/tests/test_egemma_embedder.py`](../../mem0-server/tests/test_egemma_embedder.py) — the asymmetric query/document prefix shim.
- [`../../mem0-server/tests/test_reranker.py`](../../mem0-server/tests/test_reranker.py) — the reorder helper and its fail-open policy.
- [`../../mem0-server/tests/test_raw_fallback.py`](../../mem0-server/tests/test_raw_fallback.py) — the raw-episode fallback gating (cosine floor).
- [`../../mem0-server/tests/test_machine_turn_gate.py`](../../mem0-server/tests/test_machine_turn_gate.py) — the server's machine-turn verdict over the shared corpus, and a bundle that serves a task notification nothing but its checkpoint.
- [`../../scripts/windows/tests/MachineTurnDedupe.Tests.ps1`](../../scripts/windows/tests/MachineTurnDedupe.Tests.ps1) — machine turns and in-session dedupe on the daemon path and the real inline fallback, the PreCompact and SessionStart-compact resets, and byte-parity of an emitted block. The compiled client's gate is covered in `HookClient.Tests.ps1`, and the corpus is [`../../scripts/windows/tests/fixtures/machine-turn-prompts.json`](../../scripts/windows/tests/fixtures/machine-turn-prompts.json).
- [`../../claude-config/tests/test_sessionstart_bundle.py`](../../claude-config/tests/test_sessionstart_bundle.py) — the session-start précis query/param selection.

## Source map

- [`../../mem0-server/app.py`](../../mem0-server/app.py) — the `POST /v1/context/bundle` endpoint, `TIER_BUNDLE_POLICY`, the semantic gate, the K-cap, and the insight filter.
- [`../../mem0-server/egemma_embedder.py`](../../mem0-server/egemma_embedder.py) — the asymmetric query/document prefix shim.
- [`../../mem0-server/reranker.py`](../../mem0-server/reranker.py) — the bge cross-encoder reorder helper.
- [`../../scripts/wsl/mem0-mcp-shim.py`](../../scripts/wsl/mem0-mcp-shim.py) — the `memory_recall` / `memory_search` tools, the separate canonical-class search, and rerank auto-on at `limit ≥ 5`.
- [`../../scripts/windows/user-prompt-lib.ps1`](../../scripts/windows/user-prompt-lib.ps1) — client-side `Select-AdmittedMemoryResults` (tier allowlist, brand guard, cap, truncation) and R6 placement.
- [`../../claude-config/sessionstart_bundle.py`](../../claude-config/sessionstart_bundle.py) — the session-start précis (marker consume, frontier/small policy selection).
- [`../../claude-config/precompact_capture.py`](../../claude-config/precompact_capture.py) — the PreCompact query the précis consumes.

## Related docs

- [`../systems/model-aware-injection.md`](../systems/model-aware-injection.md) — the tier → bundle-policy mapping (frontier / small).
- [`../systems/reranker.md`](../systems/reranker.md) — the cross-encoder in depth.
- [`../systems/tier-policy.md`](../systems/tier-policy.md) — the tiers and what surfaces where.
- [`../systems/admission-gate.md`](../systems/admission-gate.md) — the server-side admission gate.
- [`../systems/mem0-api.md`](../systems/mem0-api.md) — the endpoints these channels call.
- [`../systems/llama-swap-binding.md`](../systems/llama-swap-binding.md) — the EmbeddingGemma + reranker binding on `:11436`.
- [`../systems/reconciliation.md`](../systems/reconciliation.md) — how a superseded record is hidden behind its correction.
- [`./memory-capture.md`](./memory-capture.md) — the write side that produced what is retrieved here.
- [`../glossary.md`](../glossary.md) · [`../../ARCHITECTURE.md`](../../ARCHITECTURE.md)

## The keyword-recall union leg

mem0's internal hybrid re-scores ONLY candidates from the dense window, so an exact-token target (a port, id, or slug) whose dense rank sits past the window is structurally unreachable no matter how strong its BM25 score. On the DELIBERATE path only (`rerank: true` — the per-prompt bundle and the NLI gate hardcode `rerank: false` and are structurally excluded), the server unions `keyword_search` hits absent from the dense pool into the candidate list BEFORE the retired/intent filters, rerank, and admission, hydrated to the standard result shape with `lexical_only: true` and NO score or cosine key (a BM25 magnitude in either would poison the ordering and the brand-coherence floor, which reads `cosine` and fails open without one). The rerank is FORCED when lexical candidates are present, and the fail-closed rule is binding: a `lexical_only` item either carries a real `rerank_score` or is dropped. The leg stands down at `limit > 50` (latency guardrail) and never breaks dense search (whole-leg try/except). Receipts: `lexical_candidates` / `lexical_added` / `lexical_kept` in the retrieval log, plus the `route` field discriminating search/bundle/nli callers.
