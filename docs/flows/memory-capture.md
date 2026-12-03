# The capture pipeline — how conversations become memory

## Purpose

Deep-dive on layer 1 of [`ARCHITECTURE.md`](../../ARCHITECTURE.md): every mechanism that *writes* memory, why each exists, and how each fails safe. The design bet across the whole layer: **capture with skepticism** — it is cheaper to drop a mediocre fact than to pollute a store the agent will trust later.

## Trigger

There is no single trigger — capture happens at five distinct moments, each hung off a different Claude Code hook or schedule:

| Moment | Trigger | What's captured | Code |
|---|---|---|---|
| Session end / compaction | `Stop` / `PreCompact` hooks | facts + the session episode + goals + open questions | `stop-extract.ps1` → `l1a-extract.ps1` |
| Session start | `SessionStart` hook | the same, for the *prior* session: the most recent transcript that is not this one (covers runtimes where `Stop` never fires) | `sessionstart-capture.ps1` → `l1a-extract.ps1` |
| Every prompt | `UserPromptSubmit` | episode checkpoint (the operator-correction and decision captures that rode this hook are retired, 1.37.0) | `mem0-hook-client.exe` → daemon → `user-prompt-lib.ps1` |
| Nightly 3am | `ams-nightly.timer` (native Linux authority) or Task Scheduler (`-WakeToRun`, Windows-hosted brain) | insights + canonical promotions + hygiene (on the native authority the insight phases are weekly since 1.37.0, below) | `dream-consolidate.py` / `dream-consolidate.ps1` |
| Compaction (query capture) | `PreCompact` (WSL side) | a redacted "what were we doing" query for the post-compact resume | `precompact_capture.py` |

## Participants

- **Claude Code hooks** — `Stop`, `PreCompact`, `SessionStart`, and `UserPromptSubmit` are the entry points that fire each capture.
- **The L1a extractor chain** — `stop-extract.ps1` (dispatcher) → `l1a-extract.ps1` (the detached session fact extractor), with shared helpers in `memory-common.ps1`; `sessionstart-capture.ps1` is the second dispatcher, feeding it the prior session at SessionStart.
- **The per-prompt hook client + resident daemon** — the compiled `mem0-hook-client` (`mem0-hook-client.cs`) → `mem0-hook-daemon.ps1` → `user-prompt-lib.ps1` / `user-prompt-extract.ps1`.
- **The dream consolidator** — `dream-consolidate.py` (native Linux authority chain step `dream`) or `dream-consolidate.ps1` (Windows-hosted brain Task Scheduler, with `dream-catchup.ps1` and `memory-index-refresh.ps1` as its resilience spawners).
- **The PreCompact WSL sidecar** — `precompact_capture.py`.
- **The LLM judge** (the Codex CLI on a ChatGPT login by default, or the Claude API; see [judge provider](../systems/judge-provider.md)) — the LLM that performs extraction, consolidation, and nomination; on the Codex provider, one shared lock across all three.
- **The mem0 server** (`:18791`) — the REST authority every write targets; `redact.py` scrubs at its checkpoint chokepoint; `mem0-canonize.sh` is the HMAC door for canonical promotions.

## Step-by-step flow

### L1a — the session fact extractor

**Chain:** the hook dispatcher (`stop-extract.ps1`) reads the hook JSON from stdin, snapshots the transcript (PreCompact mutates it), and spawns `l1a-extract.ps1` **detached** — session close is never blocked. The extractor gates on the time since the last **successful** extraction (the stamp is written only on success, so a transient failure doesn't burn the window; the scope of the gate depends on the LLM provider, see [the cursor, the windows and the throttle scope](#l1a--the-cursor-the-windows-and-the-throttle-scope)), drains the dead-letter queue, health-checks mem0, then reads the next **12 000 chars** of text turns past the session's cursor (a transcript with no cursor yet gets the last 24 turns / 12 000 chars from its last 512 KB; any single record > 256 KB is skipped unparsed — a pathological-giant-line guard — unless its head shows a user or assistant turn, see [over-size records](#l1a--the-cursor-the-windows-and-the-throttle-scope)).

**Redaction before the LLM.** `Redact-Secrets` strips credential shapes *before* the text reaches the LLM judge (Codex CLI or Claude API); `redact.py` applies the identical set server-side at the checkpoint chokepoint (and on model-facing reads); `precompact_capture.py` applies it again before the resume marker hits disk. Redaction covers the three capture entrances above (transcript, checkpoint `prompt_text`, resume marker); it is deliberately **not** applied at the server `add()` path (count-only telemetry, an operator decision), to episode `summary` text or to the judge's automemory migration, so a credential arriving through those is masked on model reads, caught after the fact by the L10 possible-credential flag (which scans retired points too), and handled by the operator (retire or scrub the point, rotate the credential), not scrubbed in place.

**One pattern set, four copies — not three.** Three live in this repo (`memory-common.ps1 Redact-Secrets`, `mem0-server/redact.py`, `claude-config/precompact_capture.py`); the fourth is the SkillOpt reader, which lives on the offline replica host, is outside this repo's test reach, and adopts the set on that machine's next return. Earlier revisions of this page and of `redact.py`'s own docstring said *three runtimes* — the count was wrong, and the uncounted copy is precisely the one that can drift unobserved. `user-prompt-lib.ps1` also carries a comment-stripped copy of `Redact-Secrets` (the per-prompt hook and the daemon load that lib alone, and the corrections queue must redact at write time); it is the same PowerShell function, pinned to the `memory-common.ps1` copy by `AuthorityResolution.Tests.ps1` and run against the shared fixture by `UserPromptExtract.Tests.ps1`, so it does not count as a fifth pattern set. The operator-side hooks that queue subagent results carry their own port and are outside this repo.

**Families covered.** Each pattern is anchored on the left with `(?<![A-Za-z0-9])` (not `\b`, because `_` is a word character) and carries an explicit case flag:

| Family | Shape |
|---|---|
| OpenAI-style key | `sk-` + 10 or more key characters |
| Authorization header | `Authorization: Bearer <token>` / `Authorization: Basic <token>` |
| Prefix-tolerant assignment | `<vendor>_<api_key\|token\|password\|passwd\|secret>` + `:`/`=` + a quoted or bare value |
| Labelled value line | a `Value:` / `Key:` line (optionally bulleted or back-ticked) whose value is a 32+ character unbroken alphanumeric run |
| Provider families | `gh[pousr]_` + 36, `github_pat_` + 60 or more, `xox[baprs]-`, `nvapi-` + 60 or more, `AKIA`/`ASIA` + 16 uppercase, a double-`eyJ` JWT |
| URL user-info | `scheme://user:pass@host` |
| PEM block | `-----BEGIN … PRIVATE KEY-----` through its `END` |
| Session-12 provider families (appended) | `vcp_`, `sbp_`, `cfut_` + 20 or more, `sk_live_` + 16, `whsec_` + 16, `tskey-` + 20, `AIza` + 30, `re_` + 24 (needs a digit and an uppercase letter), a Telegram bot token (`<8-10 digits>:AA` + 30) |
| Keyword with a space | `API key <tok>` / `API key: <tok>` (also `access`/`auth`/`secret`/`private` + `key`/`token`): a 20+ character alphanumeric token containing a digit |
| `<label> is <tok>` | `CRON_SECRET value is <tok>`, `WEBHOOK_SECRET (rotated) is <tok>`: same token class |
| `login <user> / <password>` | an `@` in the user is enough; a bare user needs a digit or symbol in the password, so `login page / logout flow` survives |

The prefix tolerance is the load-bearing part: a `\b`-anchored keyword **cannot** match `API_KEY` inside `MEM0_API_KEY=` at all, so every `FOO_API_KEY=`, `CRON_SECRET=` and `GITHUB_TOKEN=` in the corpus used to be invisible. The separator is matched with `[ \t]*`, never `\s*`, because `\s*` spans the `\n\n` turn break in a joined transcript and ate the following `[role]` tag. Value classes never cross a newline, are length-bounded, and consume backslash escapes, so one unbalanced quote cannot swallow the rest of a transcript window and a value like `"abc\"def12345"` cannot leak its tail.

**Deliberately not covered**, because each would corrupt live stored content: a bare-hex rule (live git SHAs and 32-hex zone ids), a bare `Bearer <word>` rule (a stored fact whose text reads "THREE Vercel Bearer API tokens embedded plaintext"), and a bare `token <word>` / `password <word>` rule ("the password reset email"). Three limits are accepted and pinned as such in the fixture rather than left implicit: a plain English word after a keyword is kept (`password: never store passwords in mem0` — an unquoted value counts as a credential only at 16+ characters or with a digit in it); a non-credential JSON value with spaces (`"secret": "sauce of the design"`) stays intact while JSON key-value credentials (including multi-segment prefixes such as `"CLOUDFLARE_API_TOKEN": "..."`) are redacted; and a single-line quoted value longer than 200 characters has its first 200 redacted and its tail left behind, the 200 being a deliberate blast-radius cap. Quoted assignment values stop at their own unescaped closing quote so later quoted prose on the same line survives intact.

**Fixture-enforced parity.** The four copies were born identical in a single commit with **no binding test**, and had already drifted (PowerShell's `-replace` is case-insensitive by default and Python's `re` is not, so `SK-UPPER` was redacted in one runtime and kept in the other) before anyone noticed. The structural fix is one shared fixture, [`../../tests/fixtures/redaction-cases.jsonl`](../../tests/fixtures/redaction-cases.jsonl), iterated by all three in-repo suites — pytest parametrize on the two Python copies, Pester `It -ForEach` (cases loaded in `BeforeDiscovery`) on the PowerShell copy. Its conventions each exist for a reason: the field is `text` and never `input` (`$input` is a PowerShell automatic variable that `-ForEach` binding would silently shadow); the file is ASCII-only (PS 5.1 `Get-Content` defaults to ANSI); assertions are literal substrings and never exact-output equality (so `$1`-vs-`\1` and marker rewording cannot turn the fixture into a tripwire); and a `|+|` split marker is stripped at load time so realistic credential prefixes never sit contiguously on disk — an unsplit fixture is flagged by secret scanners and therefore unpushable.

**The inferability gate** is the extraction prompt's rule #1 and the reason the store stays high-signal. Verbatim core: *"before keeping a fact, ask: could a competent engineer who knows general software/tools but has NEVER worked on THIS project infer or guess this? If YES, DROP it."* Only genuinely project-specific facts survive — ports, paths, collection names, config values, decisions, IDs, flags, versions, locked-in choices. Generic best practices are noise by definition.

**The ephemera gate** is rule #2, equally binding, and exists by measurement (gate verdict 2026-08-19: ~22% of path-naming memories were point-in-time work pointers that should never have been stored — 81% of the staleness "problem" once hand-labelled). It drops work-state the next session's events supersede even when project-specific: one-off task/PR/branch/worktree pointers, session checkpoints and progress markers, temp/scratch locations (`AppData\Local\Temp`, scratchpads, Desktop exports, render dirs), and point-in-time counts ("the ledger had 19,883 lines"). Its test: *would this still be true AND worth retrieving in 30 days, by someone with no memory of this session?* The gate carries an explicit KEEP clause because the same hand-label found 23 VALID accused memories whose substance was durable and whose path was incidental. The boundary is stated as a decidable test, not a vibe: KEEP only when the sentence asserts a decision, rule, or measured finding that stays true without re-checking the path ("worktrees live under `<work-root>\worktrees`" is a rule; "the egemma migration was rolled back because X" is a finding); a sentence whose **only** claim is "artifact X lives at path P" is a pointer and drops, however important the artifact feels in the moment.

The other shape rules (all enforced in-prompt, all consequential downstream):

- **Fewer over quota** — max 5 facts, `[]` is a valid output.
- **Atomic** — one fact = one claim about one topic; multi-topic dumps must be split *before* output, because retrieval returns records individually.
- **Specific beats short** — ≤ 30 words preferred, 60 hard max, but never at the cost of the distinguishing value/name/path/number.
- **Verbatim tokens** — proper nouns, dates, numbers, paths, IDs, flags, versions unchanged.
- **Procedures as rules** — `IF <situation> THEN <action>`, which is the retrievable form of a lesson.
- **Durability filter** — drop pleasantries, hypotheticals, code blocks, one-off transient specifics.

**The ship-log split.** Facts are then partitioned (`Split-FactsByShipLog`): evergreen atomics POST to mem0 as `tier=evidence`; ship-log narratives ("shipped X, fixed Y, merged Z") fold into the **episode summary** instead. This single rule keeps release-note noise — the largest class of junk a coding agent generates — out of semantic memory while preserving it as history.

**Facts and the episode are independent.** The extraction prompt asks for the episode whenever the conversation has substantive turns, even when no fact passes the gates; only a truly trivial exchange may return `episode: null`. Each posted fact carries the brand its transcript path (or, in a content-rule workspace, its own text) routes to; an unrouted path posts none ([`brands.md`](../systems/brands.md)).

**Beyond facts**, the same judge call extracts the episode (goal: 1–2 sentences; summary: 2–4), **0–3 advanced goals** (with a one-sentence delta), **0–2 blocked goals** (with the blocker), and **0–5 open questions** — declarative uncertainties raised but unanswered, "NOT idle wondering". These feed the prospective-memory surfaces (session banners, the bundle).

### L1a — the cursor, the windows and the throttle scope

**The forward cursor.** `~/.claude/state/l1a-cursor-<transcript file name>.txt` holds a byte offset into the append-only JSONL transcript: everything before it has been extracted. A run reads **forward** from the cursor (`Get-TranscriptWindowSince`), record by record, collecting text turns until the next one would push the joined text past 12 000 characters, and the cursor becomes the window's `ConsumedTo`, the offset just past the last record scanned. Properties the reader guarantees: `ConsumedTo` is always a record boundary (just past a newline) and never beyond the length seen when the file was opened; a trailing partial line (a write in flight, or a snapshot cut mid-line) is never consumed; a record with no text (a tool result, most of a transcript's bytes) costs nothing against the budget; one scan covers at most 16 MB, and a window that scans its bound without finding text still returns its `ConsumedTo`, so a tool-only stretch is passed without a model call; a single turn larger than the budget is included alone, truncated to its last 12 000 characters, and consumed, so a window can never stall. Text is redacted (`Redact-Secrets`) before it is truncated or sent anywhere. The cursor moves only when a window completes (model call, facts posted, usage row), so a failed run re-reads the same window.

The reader replaced a tail read that took the last 24 records of the gap and then set the cursor to the end of the file: everything between the old cursor and that tail was never extracted. A transcript with **no** cursor yet is read forward from byte 0 when the run may take more than one window (the Claude API provider), so a session whose first extraction comes late, after a long first turn or at its first compaction, is extracted from its beginning: the first-run tail read once passed 187 of some 84,000 characters of a 7.6 MB transcript whose last 24 records were tool calls, and moved the cursor to the end. A first run limited to **one** window (the Codex provider, or `AMS_L1A_MAX_WINDOWS=1`) keeps the tail read (the last 24 turns, cursor to the length seen), because a walk from zero at one window per throttle period could not catch up with a live session; a shrunk file (the cursor is past the end) takes the tail read on any provider. `Get-L1aReadMode` makes that choice.

**What counts as a turn.** A transcript record reaches the extractor only when it is a conversation turn (`Test-TranscriptTurnRecord`): its top-level `type` is `user` or `assistant` (or absent, in older transcripts), its `message.role` is `user` or `assistant`, and it is not flagged `isMeta`. Claude Code also writes records that carry a role and text but are not turns: request payloads kept for debugging (`type: api-request-blob`, holding the system prompt and copies of earlier turns) and text the harness injects (`isMeta`: skill bodies, command caveats). Read as turns they were 65 to 80 percent of the text the readers passed in 45 of 46 recent transcripts, and each window of them cost a model call that could only return facts about the prompt itself. A compaction summary is a turn and is kept. The same rule applies in the tail read (`Get-RecentTranscriptTurns`), in the PreCompact capture (`precompact_capture.py`) and in the dream's transcript reader.

**Over-size records.** A record longer than 256 KB of text is the pathological-giant-line case and is skipped unparsed (the cursor still moves past it), with one exception added in 1.42.0. A user record that carries a pasted image is megabytes long because of the base64 image block, and the text typed beside it used to be lost with the image (2 of 64 typed prompts in five days). When the first few KB of an over-size line show a top-level `type` of `user` or `assistant`, the reader buffers it, up to its 16 MB scan bound, blanks the base64 `data` payloads and, when what is left fits the 256 KB ceiling, parses it and keeps only its text blocks, exactly as for any record (a record that is still over the ceiling without its image data, such as a very large tool result or paste, stays skipped: the JSON parser of Windows PowerShell is quadratic on large input); image, document, `tool_use` and `tool_result` blocks are still ignored and `Test-TranscriptTurnRecord` still applies. Everything else over-size (request payloads, a record with no top-level type, a record whose type is not in its head) stays skipped. The byte arithmetic does not change: the record is consumed whole and `ConsumedTo` is still a record boundary. The tail read (`Get-RecentTranscriptTurns`) applies the same rule to the lines inside its 512 KB.

**Episode time.** Each window posts one episode, and its `ended_at` is when the window's **last record was written** (the top-level `timestamp` of the last record the reader consumed; the file's last write time, then the time of the run, when no record carries a usable one), not when the extractor ran. Two defects came from stamping "now". A catch-up run extracts sessions hours or days after they ended (48 of 431 windows were read more than a day after their last record), so old sessions sorted as recent. And the server treats a complete episode of the same session that ends within 10 s of the previous one as a repeated Stop and overwrites it, so the second and third window of one run replaced the first one's goal and summary (92 of 396 episode posts in five days). Inside one run each later window therefore ends at least 11 s after the previous one (`Resolve-L1aEpisodeEnd` bumps it), and no episode ends later than now, which wins when both cannot hold. The one-window tail read stamps the last record of the tail the same way.

**The summary line.** `l1a.log` ends a window's fact pass with `posted N to mem0 (X new, Y already stored; codex …ms, … tokens)`. The server answers a hash-identical fact with HTTP 200, event `NOOP_DUPLICATE` and `deduplicated: true`; `Add-Mem0Memory` reports that as the outcome `duplicate` (`$script:Mem0LastPostOutcome`; its return value is unchanged) and the line counts it under "already stored" instead of "new". N is still every fact the server accepted.

**Several windows in one run.** When a processed window leaves the cursor short of the length seen at the start of the run, the next window runs, each one a complete pass of the pipeline in order: model call, facts posted, episode, usage row, cursor advance. A run processes at most **3 windows on the Claude API provider and 1 on the Codex provider** (each window is a Codex call against the shared quota); `AMS_L1A_MAX_WINDOWS` (1 to 5) overrides either. A run stops early when a window has nothing to give: no new bytes, no complete new record, an empty or failed model reply.

**Throttle scope.** Who does the LLM work decides who waits for whom.

| Provider | Gate | Lock |
|---|---|---|
| Codex CLI (default) | box-wide: one successful extraction per 600 s (`last-l1a`) | the shared Codex mutex (`codex.lock`), around each model call |
| Claude API | per session: a stamp named for the session (`last-l1a-session-<id>`), 90 s | a per-session lock (`l1a-session-<id>.lock`), held across the run's windows; the shared mutex is not taken |

On the Claude API there is no shared quota (about 0.0006 USD a call), so one session's success no longer silences every other session; a run throttled at its own session's gate leaves the turns past the cursor for that session's next run (or the SessionStart catch-up below). The box-wide `last-l1a` stamp is still **written** on every success, whatever the scope, because the health and verifier rows read it; it just no longer gates the Claude API provider. The per-session lock means two events of one session (Stop and PreCompact, parallel Stops) cannot extract the same window twice; a run that waited for it re-checks the gate afterwards and gives way to the run that finished. The `throttled:` log line names the scope (`scope=session` or `scope=box`). Per-session stamps and lock files older than 7 days are pruned in one cheap pass per run.

**PreCompact keys the cursor on the real transcript.** `stop-extract.ps1` hands a PreCompact run a snapshot (`precompact-snap-<PID>.jsonl`, a byte-for-byte copy of the transcript taken before compaction); the cursor is keyed on the real transcript's file name (`-OriginTranscriptPath`), not the snapshot's, so a PreCompact run moves the same cursor the next Stop reads and the Stop does not re-extract what PreCompact just posted as paraphrased duplicates. `ConsumedTo` from a snapshot never exceeds the snapshot's length. The snapshot is the worker's own copy and it deletes it when it finishes (a `finally`), and only when `-OriginTranscriptPath` was passed, the file is named `precompact-snap-*.jsonl` and it sits directly in the temp directory the hook uses; before it makes a new snapshot `stop-extract.ps1` also removes `precompact-snap-*.jsonl` files there that are more than 24 hours old (what a crashed worker leaves), at most 50 a pass. Until 1.42.0 nothing deleted them (15 files, 2.4 GB at the audit). Cursor files an older release keyed on a snapshot name (`l1a-cursor-precompact-snap-*`) are pruned after 7 days.

**SessionStart catch-up (Claude API only).** After it has extracted the prior session, the SessionStart run picks at most **2 other transcripts** under `~/.claude/projects` that have a cursor, have bytes past it, and were last written between 15 minutes and 7 days ago (a younger one may still be live), most recent first, and runs **one window** for each under its own session id behind the same gate and lock. It exists for the sessions a throttled Stop, a crash or a closed laptop left with bytes past their cursor. There is no scheduler, no new hook and no cross-session marker file.

| Variable | Effect | Default |
|---|---|---|
| `AMS_L1A_THROTTLE_SCOPE` | `box` forces the box-wide 600 s gate on any provider (the off-switch for the per-session gate; it also makes the catch-up skip, since the run that just succeeded stamped the box). | per provider |
| `AMS_L1A_THROTTLE_SECONDS` | the per-session interval, 10 to 3600; a value outside that range is ignored. Not used by the box-wide gate. | `90` |
| `AMS_L1A_MAX_WINDOWS` | windows per run, 1 to 5. | `3` Claude API, `1` Codex |
| `AMS_L1A_CATCHUP` | `0` turns the SessionStart catch-up off. | on |
| `AMS_L1A_LOCK_WAIT_SECONDS` | how long a run waits for a held lock (shared or per-session) before it skips. | `20` |

### SessionStart — capturing the prior session

The per-turn hooks fire in every current runtime (the VS Code extension and Agent SDK once dropped them; that was fixed in 1.18.0), but a session can still end without its `Stop` running: a crash, a killed window, a closed laptop. The `SessionStart` hook is the backstop at the session boundary: `sessionstart-capture.ps1` picks the most recently modified transcript that is not the current session's, spawns the same detached `l1a-extract.ps1` on it (event name `SessionStart`) and exits 0 at once, so starting a session is never blocked.

**Which transcript.** It globs `~/.claude/projects/*/*.jsonl` (two levels, no `-Recurse`) and takes the newest non-empty one by mtime. A directory junction under `projects` is an *alias* of another project directory (a directory symlink carries the same `ReparsePoint` attribute the hook reads, but only junctions were exercised), and the glob lists every transcript behind it a second time, at the same mtime, under a different path — while `Sort-Object` does not order ties. So the tie is broken on purpose: newest mtime first, then a file under a real directory before one reached through an alias, then the path. The path the extractor is handed, and the workspace label and brand it infers from that path, are therefore the same every time for the same file. The alias flag is read once per directory (cached by directory name), not once per file, because this runs on every session start over a listing of a thousand files or more. Aliases stay in the listing: a transcript that exists only behind a junction must still be captured.

**The watermark.** `~/.claude/state/last-sessionstart-capture` holds the file name and mtime ticks of the transcript last handed to the extractor (`<file name>|<ticks>`), and the same file at the same mtime is not captured again. It is keyed by **file name + mtime, never by path**. The file name is the session uuid, so it identifies a transcript across workspaces, and the mtime says whether the session has grown since. The directory is only how one start happened to reach the file, and an alias changes it while nothing else changes: a watermark keyed by the full path took that change for a new transcript and spawned the extractor on it again. That cost one extra detached spawn per flip, not a second extraction: the extractor's transcript cursor is keyed by file name, so both paths share it, and once an extraction of those bytes has completed it exits before any Codex call. The visible damage was the other half of the flip: when the alias won the first capture, the extractor was handed the alias path, and that path (with the workspace label read from it) reached the session row; the tie-break above fixes that half. A watermark an earlier release wrote (`<full path>|<ticks>`) still counts, matched by its tail after a directory separator, so upgrading costs no extra capture. The watermark is stamped when the extractor is **spawned**, not when it succeeds: a spawn that exits at the extractor's own throttle or loses the lock is not retried for that transcript until its mtime changes (a known follow-up: the extractor, which knows whether it succeeded, should own the watermark). Beside it, a per-session marker in the same directory drops the second of two hooks that fire for one session in the same second.

### Per-prompt capture

The compiled `UserPromptSubmit` client (exec-form hook entry — a Windows concurrent-spawn race killed the shell form; see the v1.11.0 notes) checkpoints an **in-progress episode** on every prompt (a partial unique index guarantees at most one per session; the server appends only what a person typed to its running summary, so a task notification or a relayed agent message moves `ended_at` and the message count but adds no text) and does nothing else. Two per-prompt captures were **retired in 1.37.0** (operator decision from the 2026-10 usability audit). The **real-time correction capture** (`Test-CorrectionLikePrompt` then `Add-LearnRuleCapture` into `~/.mem0/learn-rules.jsonl`) had a recall of at most 4 % on hand-labelled corrections, and half of what it stored was pasted handoffs. **Phase 0.B decision capture** (the `user-decision` records) stored mostly bare answers ("ok", "1", "done") and some machine turns. The daemon's bundle response now always carries `needs_0b: false` (the field stays so an older client exe reads a plain false and never spawns the 0.B pass), and `user-prompt-extract.ps1` exits after the checkpoint and the memory block. The predicates (`Test-CorrectionLikePrompt`, `Test-DecisionLikePrompt`) and `Add-LearnRuleCapture` still live in the lib, but nothing on the hook path calls them. A correction or a decision now reaches memory the way every other fact does, through the L1a extractor at session end and the dream.

**The drain.** Nothing queues new lines since 1.37.0, but `learn-rules-drain.ps1` still exists and empties whatever an older client left in the queue. It is spawned detached at SessionStart by `memory-maintenance-spawn.ps1` on every role (before 1.37.0 a replica queued corrections too), with its own one-hour throttle and an exclusive lock on `learn-rules.jsonl.lock`. Per run it stamps `test-failure` lines `dropped` (they are not corrections), stamps `dropped` any queued `correction` whose text is a machine turn (capture before 1.32.2 queued task notifications; the rule is the shared C10 machine-turn rule and corpus) or a relayed agent message (queued before 1.32.3; the drain's copy of that rule is pinned to `Test-RelayedAgentMessage`), redacts each pending `correction` again (older lines predate capture-time redaction) and POSTs it to `/v1/memories` with `infer` off and metadata `tier=evidence, source=learn-rules, kind=correction, captured_at, session_id, brand` (the brand comes from the brand map applied to the capture's transcript path and to the correction's own text, so a transcript under a content-rule workspace is classified by its words exactly as L1a classifies a fact, else the brand the capture recorded; see [`brands.md`](../systems/brands.md)), then stamps the line `drained` with the returned `mem0_id`. A connect failure, a 401/403/429 or a 5xx stops the run and leaves every unposted line `pending`; a 400/413/422 marks that line `rejected` so it cannot block the queue. At most 50 corrections go out per run. The file is rewritten by temp file + replace, keeping one `.bak`, and the commit step re-reads the queue so a correction typed while the drain was posting is carried forward. If the swap fails after the POSTs succeeded (capture's append handle is open without delete-share, or an AV or ACL lock), the commit is retried a few times, re-reading the queue each time; each accepted POST is also journaled at once to `learn-rules.jsonl.pending-commit`, and the next run applies that journal before it posts anything, so an already-accepted correction is never posted twice. The run reports `aborted` with reason `commit-failed` until a commit succeeds, then deletes the journal. Finished lines are pruned after 30 days; pending lines never are.

### The dream — nightly consolidation

`dream-consolidate.ps1`, 3:00 am via Task Scheduler (`-WakeToRun`), 23 h-throttled, holding, on the Codex provider, the shared Codex lock (extractor / dream / judgment shim never run Codex concurrently — one ChatGPT subscription). Four phases, each leaving an audit artifact:

1. **Orient** — load state, decide whether there is anything worth consolidating.
2. **Gather (surprise-weighted)** — read the last 36 h of transcripts (≤ 10 files) and weight signals by information gain: corrections, decisions, surprises, contradictions rank far above routine progress.
3. **Consolidate** — the judge (medium effort) synthesizes **1–3 lineage-tracked insights** (`tier=insight`, source-evidence links kept). Zero insights is a normal outcome on an uneventful day — re-running on unchanged evidence would only produce near-duplicates.
4. **Prune + index** — rebuild the semantic index; run the **retrieval-drift canary** (a zero-Codex before/after snapshot of canary-fact retrievability; a benign consolidation must not change what's findable) and brand-scope audits.

**Insight cadence (1.37.0).** In `dream-consolidate.py` (the native authority's chain step) phases 2 and 3, gather and consolidate (about 25k Codex tokens a night), run once a week: `INSIGHT_INTERVAL_S` is 6.5 days (561600 s, so the stamp that lands a minute after 03:00 never pushes the run to the eighth night), set with `AMS_DREAM_INSIGHT_INTERVAL_S` in the dream process's environment (`0` = every night, as before; `stack.env` is not read for it), and its throttle marker is `dream-insights` (`~/.mem0/maintenance/last-dream-insights`). Autonomous promotion (phase 3.5), the store judge (3.7) and prune + index (phase 4) still run every night, and the 23 h `dream` throttle is unchanged. The retrieval-drift canary brackets the night's write phases: inside phase 3 on an insight night, around promotion on the others (which also write the gather receipt, marked `skipped: weekly insight cadence`, so the capability rows stay fresh). A `--force` or `--dry-run` run always takes the insight phases, so a by-hand `ams-dream-now.sh` (which passes `--force`) does too. The Windows-hosted brain's `dream-consolidate.ps1` was not changed.

**Autonomous canonical promotion** (phase 3.5): the judge nominates evidence that reads as evergreen, declarative, ground-truth-grade, cross-session, high-confidence — precision over recall. The pipeline then applies *structural* controls the LLM can't override: nominees are **sorted by confidence, capped at 3/night** (over-cap deferred to the next night), deduped against the existing canonical set, and pushed through the **4C contradiction/corroboration gate** (shadow-calibration by default; in enforce mode a blocked nominee stays evidence). The surviving few are promoted via the same HMAC door the operator uses (`mem0-canonize.sh --actor dream-autopromote`), so even autonomous promotion is cryptographically uniform and ledgered.

### PreCompact query capture

A tiny WSL sidecar (`precompact_capture.py`) with one job: when the context is about to compact, tail the transcript's last 256 KB, distill the last 6 turns into a **redacted ≤ 800-char query**, and atomically write a marker file. The very next SessionStart consumes it to fetch a *conversation-relevant* memory bundle (K = 2) — so the resume after compaction knows what you were doing, not just what you did recently. Fail-silent, dependency-free.

## Data and state changes

| Write / derived state | When | Where |
|---|---|---|
| Evergreen atomic facts | L1a extraction | mem0 `tier=evidence` (POST) |
| Episode summary + advanced/blocked goals + open questions | L1a extraction | mem0 episodic / goals / open-questions collections |
| In-progress episode checkpoint | every prompt | mem0 (partial-unique-indexed, at most one per session) |
| Operator corrections (retired 1.37.0) | none new; a leftover queue from an older client | `~/.mem0/learn-rules.jsonl`, drained hourly to mem0 `tier=evidence` by `learn-rules-drain.ps1` |
| 1–3 insights (weekly on the native authority) + ≤ 3 canonical promotions/night | dream | mem0 `tier=insight`; canonical via the HMAC-signed ledger |
| Rebuilt memory index | nightly, plus a decoupled 6 h refresh | `~/.mem0/MEMORY.md` |
| PreCompact resume query | PreCompact | `precompact-query.json` marker, consumed at the next SessionStart |
| Failed POSTs | on write failure | DLQ `~/.claude/state/mem0-post-failures.jsonl`; poison → `mem0-post-poison.jsonl` |
| Throttle markers | after each successful run | `~/.claude/state/` (`l1a`, `dream`, `dream-catchup`, `index-refresh`, `learn-rules-drain`) |
| Per-session L1a stamp and lock (Claude API provider) | stamp after each successful window, lock for the length of a run; both pruned after 7 days | `~/.claude/state/last-l1a-session-<id>`, `~/.claude/state/l1a-session-<id>.lock` |
| L1a cursor | after each processed window, to the window's `ConsumedTo` | `~/.claude/state/l1a-cursor-<transcript file name>.txt` (a PreCompact run keys it on the real transcript, not the snapshot) |
| SessionStart watermark | each time the prior session is handed to the extractor | `~/.claude/state/last-sessionstart-capture` — the transcript's file name and mtime ticks, never its path |

## Success behavior

When the pipeline succeeds: only genuinely project-specific facts reach mem0 as `tier=evidence` (max 5 per extraction, atomic, secret-free); the session episode, advanced/blocked goals, and open questions are recorded for the prospective-memory surfaces; ship-log narratives are folded into history rather than semantic memory; and — on an eventful night (the native authority runs the insight phases weekly since 1.37.0) — 1–3 lineage-tracked insights and at most 3 gate-checked canonical promotions are added. Every hook exits 0 regardless, so the operator is never blocked and session close is never delayed.

## Failure behavior

**L1a writes** — a failed mem0 POST dead-letters to `~/.claude/state/mem0-post-failures.jsonl` and retries on the next run — poison codes (413/401/422) quarantine immediately, everything else retries up to 5 attempts, ship-logs are dropped on drain by policy. Atomicity is enforced at write time in two rings: the extractor splits any fact over ~700 chars at sentence boundaries *before* POSTing (the MEM-10 guard), and the server rejects anything still oversize (`413` at `MAX_MEMORY_CHARS = 4000`); the prompt's atomicity rules exist so neither fires often. A connection-level failure (`status_code == 0`) deliberately does **not** count toward the 5-attempt quarantine cap, so a multi-day offline stretch never quarantines good writes.

**Dream (missed-run recovery, brain only since 1.28.4)** — a SessionStart spawner (`dream-catchup.ps1`) re-runs a missed dream (fresh < 30 h → skip; a queued promotion or > 48 h gap → run — pending learn-rules are no longer debt, the drain owns them; its own 6 h throttle; the dream's internal 24 h throttle + Codex lock make double-runs impossible). The MEMORY.md index refresh is decoupled (`memory-index-refresh.ps1`, 6 h throttle) so a down dream cannot freeze the index. A manual run belongs to the authority: `dream-consolidate.ps1 -Force` bypasses the throttle only on a box whose role is `brain`, and exits on a replica (`skipping: role=replica`), so a forced dream on the native authority is `ssh <brain-alias> 'bash ~/apps/mem0-scripts/ams-dream-now.sh'` (`scripts/wsl/ams-dream-now.sh`: one dream under the chain step's own credentials and environment, without the chain guard, receipted as step `dream`; it marks the 23 h throttle when it completes, so a run that finishes after 04:00 makes the next 03:00 dream skip; see [operations](../operations.md#the-nightly-dream-didnt-run)).

**Per-prompt and PreCompact** — both are fail-open by contract: the per-prompt hook always exits 0 and never blocks the prompt, and `precompact_capture.py` is fail-silent and dependency-free, so a capture miss degrades the next resume rather than breaking the session.

## External dependencies

- **The LLM judge** (the Codex CLI on a ChatGPT login by default, or the Claude API) — the extraction / consolidation / nomination LLM; on the Codex provider, one shared Codex lock serializes all three.
- **mem0 REST server** on `:18791` — the write authority; `mem0-canonize.sh` for the HMAC-signed canonical promotion.
- **Windows Task Scheduler** — hosts the nightly dream (`-WakeToRun`).
- **WSL2** — hosts `precompact_capture.py`, the mem0 server, and the canonize CLI.
- **EmbeddingGemma + Qdrant** (via mem0) — index the written records so they are retrievable.

## Invariants and assumptions

1. **Skeptical by default** — inferability gate, atomicity, ship-log split: the store's value is precision, not volume.
2. **Never block the operator** — every capture is detached/throttled/fail-open; hooks always exit 0.
3. **Secrets never enter** — the same pattern set runs at the reader, the PreCompact sidecar, and the server chokepoint, and one shared fixture keeps the three copies from drifting apart.
4. **Autonomy is structurally bounded** — the dream can act alone, but only through confidence sort + cap 3 + dedup + 4C gate + HMAC + ledger.
5. **Everything self-heals** — DLQ retries, dream catch-up, decoupled indexing, poison quarantine.

## Security and privacy notes

Secrets are redacted at the three capture entrances (the server `add()`, episode `summary` and judge-migration paths are not redacted; L10 flags what lands there): `Redact-Secrets` scrubs credential shapes before the transcript reaches Codex, `precompact_capture.py` scrubs the resume query before the marker is written, and `redact.py` re-scrubs server-side at the checkpoint chokepoint — one pattern set, held identical by a shared fixture (see the L1a step above for the families covered, the shapes deliberately left alone, and the two accepted misses). Autonomous canonical promotion does **not** bypass the canonical write gate — it signs the same HMAC token via `mem0-canonize.sh --actor dream-autopromote`, so an attacker who could only run the consolidator still cannot forge canonical without the HMAC signing key. All capture state lives under `~/.mem0/` (WSL) and `~/.claude/state/` (Windows); nothing here opens a LAN listener, and the shipped scripts carry no real host or operator value.

## Observability and debugging

- The component logs (via `Write-MemoryLog`, e.g. `l1a.log`) record extraction decisions, throttle skips (`throttled: ... scope=session|box`), each window (`window 2/3: cursor=... consumed_to=... length=... chars=...`), catch-up runs, and DLQ quarantine events at WARN.
- The DLQ (`mem0-post-failures.jsonl`) and poison quarantine (`mem0-post-poison.jsonl`) are the durable record of failed writes and why they were dropped.
- The dream's morning summary lists what was promoted, gate-blocked, deduped, or over-cap; `~/.claude/logs/codex-usage.jsonl` tracks Codex token/duration/status per call.
- Throttle markers under `~/.claude/state/` (`dream-last-run`, etc.) show when each stage last ran successfully.

## Testing notes

- [`../../scripts/windows/tests/SessionStartCapture.Junction.Tests.ps1`](../../scripts/windows/tests/SessionStartCapture.Junction.Tests.ps1) — the SessionStart pick and watermark against real directory junctions built in a temp tree: the real path always wins a tie, an alias-only transcript is still captured, and a new-format or legacy watermark suppresses a re-capture through any path. [`SessionStartCapture.Tests.ps1`](../../scripts/windows/tests/SessionStartCapture.Tests.ps1) covers the same-second guard.
- [`../../scripts/windows/tests/DrainDeadLetter.Tests.ps1`](../../scripts/windows/tests/DrainDeadLetter.Tests.ps1) — DLQ drain, poison-code quarantine, and the attempt cap.
- [`../../scripts/windows/tests/MemoryCommon.Tests.ps1`](../../scripts/windows/tests/MemoryCommon.Tests.ps1) — the ship-log split, redaction, and transcript-windowing helpers.
- [`../../scripts/windows/tests/UserPromptExtract.Tests.ps1`](../../scripts/windows/tests/UserPromptExtract.Tests.ps1) — correction detection and per-prompt admission.
- [`../../scripts/windows/tests/DreamAutopromote.Tests.ps1`](../../scripts/windows/tests/DreamAutopromote.Tests.ps1), [`../../scripts/windows/tests/DreamGateVerdict.Tests.ps1`](../../scripts/windows/tests/DreamGateVerdict.Tests.ps1), [`../../scripts/windows/tests/DreamCatchup.Tests.ps1`](../../scripts/windows/tests/DreamCatchup.Tests.ps1) — the nomination pipeline, the 4C gate verdict, and the catch-up debt logic.
- [`../../claude-config/tests/test_precompact_capture.py`](../../claude-config/tests/test_precompact_capture.py) — the PreCompact query capture.
- [`../../mem0-server/tests/test_redact.py`](../../mem0-server/tests/test_redact.py) — server-side redaction.
- [`../../tests/fixtures/redaction-cases.jsonl`](../../tests/fixtures/redaction-cases.jsonl) — the shared redaction fixture all three in-repo suites iterate (`test_redact.py`, `test_precompact_capture.py`, `MemoryCommon.Tests.ps1`). Adding a rule to one copy without the others turns its case red in the other two.

## Source map

- [`../../scripts/windows/stop-extract.ps1`](../../scripts/windows/stop-extract.ps1) — the Stop/PreCompact dispatcher that snapshots the transcript and spawns the extractor detached.
- [`../../scripts/windows/sessionstart-capture.ps1`](../../scripts/windows/sessionstart-capture.ps1) — the SessionStart dispatcher for the prior session: the candidate pick (real directory before alias), the file-name + mtime watermark, and the same-second guard.
- [`../../scripts/windows/l1a-extract.ps1`](../../scripts/windows/l1a-extract.ps1) — the session fact extractor (throttle scope, per-session lock, DLQ drain, forward transcript windows, inferability-gated extraction, MEM-10 split, SessionStart catch-up).
- [`../../scripts/windows/memory-common.ps1`](../../scripts/windows/memory-common.ps1) — shared helpers: `Split-FactsByShipLog`, `Redact-Secrets`, the forward transcript window and cursor (`Get-TranscriptWindowSince`, `Get-L1aCursor`), the L1a throttle scope and catch-up helpers, the DLQ drain, the Codex lock/throttle.
- [`../../scripts/windows/mem0-hook-client.cs`](../../scripts/windows/mem0-hook-client.cs) — the compiled `UserPromptSubmit` client (exec-form entry).
- [`../../scripts/windows/mem0-hook-daemon.ps1`](../../scripts/windows/mem0-hook-daemon.ps1) — the resident daemon behind the client.
- [`../../scripts/windows/user-prompt-lib.ps1`](../../scripts/windows/user-prompt-lib.ps1) — the per-prompt admission library; `Test-CorrectionLikePrompt` and the redacting learn-rules append still live here, but the hook path no longer calls them (1.37.0).
- [`../../scripts/windows/learn-rules-drain.ps1`](../../scripts/windows/learn-rules-drain.ps1) — the correction-queue drain (posts pending corrections to the authority, drops test-failure lines and queued machine turns).
- [`../../scripts/windows/user-prompt-extract.ps1`](../../scripts/windows/user-prompt-extract.ps1) — the per-prompt checkpoint path (the correction and 0.B decision capture it carried were retired in 1.37.0).
- [`../../scripts/windows/dream-consolidate.ps1`](../../scripts/windows/dream-consolidate.ps1) — the nightly consolidator (all phases + autopromote + drift canary).
- [`../../scripts/windows/autopromote-lib.ps1`](../../scripts/windows/autopromote-lib.ps1) — the 4C promotion gate + nomination decision logic.
- [`../../scripts/windows/dream-catchup.ps1`](../../scripts/windows/dream-catchup.ps1) — the missed-run catch-up spawner.
- [`../../scripts/windows/memory-index-refresh.ps1`](../../scripts/windows/memory-index-refresh.ps1) — the decoupled `MEMORY.md` refresh.
- [`../../claude-config/precompact_capture.py`](../../claude-config/precompact_capture.py) — the PreCompact query-capture sidecar.
- [`../../scripts/wsl/mem0-canonize.sh`](../../scripts/wsl/mem0-canonize.sh) — the HMAC-signed canonical door the dream autopromotion uses.
- [`../../mem0-server/redact.py`](../../mem0-server/redact.py) — server-side secret scrubbing at the checkpoint chokepoint.

## Related docs

- [`../systems/codex-hooks.md`](../systems/codex-hooks.md) — the shared Codex mutex and the hook wiring behind extraction.
- [`../systems/dream-skill.md`](../systems/dream-skill.md) — the nightly consolidation in depth (phases, 4C gate, autopromotion).
- [`../systems/memory-model.md`](../systems/memory-model.md) — the tiers and the promotion lifecycle these writes feed.
- [`../systems/mem0-api.md`](../systems/mem0-api.md) — the REST write surface and the tier PATCH gate.
- [`../systems/episodic.md`](../systems/episodic.md) — the episode summaries captured here.
- [`../systems/admission-gate.md`](../systems/admission-gate.md) — the server-side write admission.
- [`../systems/offline-travel.md`](../systems/offline-travel.md) — how these writes queue when the brain is unreachable.
- [`./memory-retrieval.md`](./memory-retrieval.md) — the read side that consumes what this captures.
- [`../glossary.md`](../glossary.md) · [`../../ARCHITECTURE.md`](../../ARCHITECTURE.md)
