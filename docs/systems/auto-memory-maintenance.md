# Auto-Memory Maintenance

## Purpose

Keeps the coding agent's own per-workspace memory stores healthy without human effort. The
agent harness writes a file-backed memory store per workspace; nothing in the harness maintains
it, so an index grows until it silently breaches a hard limit and structural defects (a fact
file nothing links to, an index line pointing at a deleted file) accumulate unseen. This system
lints those stores on every session start, and compacts them nightly under a set of safety
guards, so the store the agent reads at the start of every session stays small, correct and
loaded in full.

## Questions this doc answers

- What are the two memory systems in this stack, and which one does this system own?
- What are the hard limits, and what actually happens when a store breaches one?
- What may the nightly job change, and what is it forbidden to touch?
- How is a memory kept safe when the job removes its index line?
- What happens when a session is writing memories while the job runs?
- How do I see what changed last night, and how do I undo it?

## Scope

The harness-native per-workspace stores at `~/.claude/projects/<workspace>/memory/`: the
`MEMORY.md` Index and its Fact Files. Three pillars: **lint** (read-only health scan),
**write-time lint** (a hook that reports an over-long index line to the agent that just wrote
it), and **compaction** (the nightly maintainer).

## Non-scope

- The mem0 corpus and its own generated index. That is a different store with a different
  lifecycle; see [memory-model.md](memory-model.md). The two are **harmonized, not merged**
  (ADR [auto-memory-system-a-vs-b.md](../architecture/decisions/auto-memory-system-a-vs-b.md)).
- **Fact File bodies.** The compactor rewrites the Index only. An oversized fact file is
  reported and left alone; splitting one is a semantic judgment left to a human.
- Anything the agent writes during a session. Maintenance never runs against a live workspace.

> **v2 direction (decided 2026-09-10, ADR [`fleet-store-sync-and-linux-authority.md`](../architecture/decisions/fleet-store-sync-and-linux-authority.md)).**
> The stores gain a cross-machine replica through a git hub on the always-on authority, the Index
> becomes a function of the fact files after a one-time harvest of every authored hook into
> frontmatter, deterministic maintenance moves to session boundaries on every machine, and the
> judge runs once per night on the hub's checkout. The sections below describe the shipped v1
> behaviour until those phases land; the ADR records what changes and why.

## Key concepts

**Index** — `MEMORY.md`: one pointer line per memory, written as a Markdown list item whose
link text is the title, whose link target is the fact file, and whose trailing dash introduces
the Hook. The whole
Index is injected into every session in that workspace; the Fact Files are not.

**Fact File** — one memory, with frontmatter (`name`, `description`, `metadata.type`,
`metadata.modified`) and a body. Loaded only when the agent follows its pointer.

**Hook** — the text after the link. Its job is to make the agent open the file at the right
moment, so it must keep the distinguishing detail, not merely name the topic.

**Doctrine Entry** — a memory carrying `metadata.type: feedback` (nested, never top-level) or
imperative standing-order phrasing. Untouchable by every job here.

**The two budgets** — the harness loads the first 25,000 bytes or the first 200 Index lines,
whichever comes first, and drops the rest at the next session start; a write over the limit
still succeeds and only returns a warning to the agent that wrote it. (Earlier revisions of this
doc said the store "stops syncing": the harness's auto-memory is machine-local and never syncs;
the breach is a silent load truncation.) Both budgets are enforced.

**Trigger and target** — compaction fires at 20,000 bytes *or* 160 lines and aims below 17,000
bytes *and* 140 lines. The gap is hysteresis: a just-compacted store is not re-processed the
following night.

## How the system works

### Pillar 1 — lint (read-only)

On a cut-over PC (1.25.1, register P4-1c) the session-start spawner runs the store binary's
lint, `ams-store lint --summary-out <state>/lint-summary.json --hub-host <hub>`, on its own
6-hour throttle; `memory-lint.ps1` runs only while the binary is absent. Both write the same
summary file, but only the binary's lint fills the per-store `over_trigger_hours` (the G7
clock: hours continuously over the trigger, from the over-trigger stamp that rides in
the synced tree) and the last run and last decision times, and the session-start banner
(`claude-config/storage-cap-check.sh`) prints it - quiet below 24 h, an `AUTO-MEMORY G7 ALARM` line at
or above that states the store's lines and bytes against the triggers, when this PC last ran and last applied a pass, and that the judge's own decisions are recorded on the authority (the PC's own times are not the judge's, so the line never says the judge or the nightly chain failed). The lint enumerates every populated store (deduplicating alias directories by canonical path so one
store is never processed twice), and recomputes findings from disk: orphan, dangling, duplicate
slug, over-long line, oversized fact file, missing frontmatter, near or over a budget. It writes
one summary file and **never writes inside a store**.

There is deliberately no flag ledger or reviewed-keys watermark. The finding set is under a
dozen items across the whole fleet and is recomputable in milliseconds; a monotone watermark
would silently suppress an issue that was fixed and later recurred.

Two findings watch the maintainer itself: a store above trigger with no run receipt in 48 hours
(the nightly job is not actually running), and a history repository that has gained an unauthorized remote
(these stores hold private material and must only sync with the configured private hub remote, never a public remote).

### Pillar 2 — write-time lint (the source fix)

**2026-09-03 revision — the gate acts at the limit.** The bash advisory (`memory-index-write-lint.sh`) printed a warning and did nothing; live sessions ignored it, one store reached 27.4 KB with 126 of 180 lines over the cap, and the harness loaded only part of the index in another session. The PostToolUse hook is now `scripts/windows/memory-index-write-gate.ps1` (Windows-native, PS 5.1): it keeps the advisory, and **when the index is at/over the 25,000 B sync limit** it truncates the longest non-doctrine hooks to the line cap until the index is back under the compactor trigger (`Invoke-AmConvergenceFloor`, the same rule the nightly job uses), writes atomically behind a compare-and-swap on the content hash it read, receipts to `~/.claude/state/automemory/write-gate-receipts.jsonl`, and tells the session its in-context copy is stale. Doctrine lines are never touched; the full text of every truncated hook still lives in its fact file.


The harness warns when an Index passes its line cap, but nothing checks bytes per line — and
that is what fills the byte budget first. A `PostToolUse` hook on Write/Edit returns instantly
unless the path is a workspace Index, then reports any line over the hook budget so the agent
fixes it in the same turn, while the material is still in context. It is advisory and always
exits 0: a hook must never be able to block a memory write.

### SessionStart hook order, measured 2026-09-15

The harness docs never stated whether SessionStart hooks run BEFORE or AFTER `MEMORY.md`
is read into context, and the v2 design (`fleet-store-sync-and-linux-authority`) left it as
a measurement rather than an assumption. It was measured with a sentinel entry written into
a test workspace's index by a temporary SessionStart hook, across cold, warm and resumed
starts, cross-checked against the stamp file's mtime and the transcript's first write.

**The answer is that there is no fixed order.** Some sessions carry the sentinel, so the
hook's write landed before the read; others answer and exit before the hook has finished,
so it did not. Both happen on the same machine, and which one you get is a race with how
long the hook takes.

What that means operationally: **the SessionStart derive cannot be relied on to protect the
session it runs in.** It protects the NEXT one. The defenses that keep the on-disk index
under cap before a session reads it are the derive at **SessionEnd** and the derive **after
every merge** - those run when nothing is competing with them, and they are what make the
index correct at the moment the next session opens it. The SessionStart derive stays as a
fixed step, but as belt-and-braces rather than a guarantee.

This also raises the value of closing the Bash blind spot: the write gate's matcher is
`Write|Edit` and never sees an index written through Bash or python, so for those writes the
SessionEnd and after-merge derives are the only defense, not a second chance.

### Pillar 3 — compaction (nightly)

**2026-09-10 revision — one compactor per PC, one judge attempt per store per night.** The per-store catch-up below ran at every session start with no cross-instance lock: four instances hit one store in the same second, the history repo's `index.lock` failed, 243 receipts landed in nine hours, and the judge was called 32 times on one store with every result rejected. Two changes, both interim relief ahead of the fleet-store design (ADR `fleet-store-sync-and-linux-authority`): (1) **GUARD 0** — a session-local named mutex (`Local\ams-memory-compact`) taken before anything else; a second instance logs `another compactor instance holds the per-PC lock` and exits 0 with no receipt, and the OS releases the mutex if the holder dies. (2) **One judge attempt per store per 20 h** — every receipt records `judge_called`, `Get-AmStoreRunHistory` exposes `LastJudgeUtc`, and a store whose judge was called inside the window still gets deterministic hygiene and the floors but no judge call; with nothing else to do it receipts `skipped-judge-attempted-today` (not productive, not a skip-streak entry). The window is 20 h, not 24, so a nightly a few minutes earlier than yesterday's does not find that attempt still "today". `-Force` bypasses it. The `-CatchUp` starved check applies the same window, so a session start no longer re-runs a store the judge already decided today. Lint treats the status as neutral: excluded from the `compactor-unproductive` window rather than counted as good, so a store waiting for tomorrow's attempt is not reported as stuck while three rejected runs with such skips between them still are. Found on the way: under pwsh 7 `ConvertFrom-Json` already yields a `[DateTime]` for a receipt's `ts`, and the `[string]` re-parse read it as local time — every receipt age was skewed by the UTC offset whenever the lib ran under pwsh 7; PS 5.1, the scheduled task's runtime, was unaffected. `ConvertTo-AmUtc` handles both.

**2026-09-08 revision — a live session can no longer starve a store past the sync limit, and starvation is reported.** A store was skipped as "live" on two consecutive nights — legitimately: a session had written memories 33 minutes before the 05:00 run — and grew from 19,032 to 26,424 B with no pass in between; the harness stopped syncing it and another session loaded a partial index. Nothing said so, for three separate reasons. The throttle stamp is **per run**, and a run that skipped this store still marked it because other stores reached a decision, so the SessionStart catch-up exited at every session start until the next 05:00, where the store was live again. `compactor-silent` keys on the receipts *file's* age, and a skip writes a receipt, so a store skipped every night looks alive to it. `compactor-unproductive` needs three consecutive bad receipts, and this store had `applied, skipped, skipped`. Four changes: (1) the liveness guard **escalates at the sync limit** — the quiet window drops from 30 to 5 minutes (a session between turns is not mid-write), and after two consecutive skips the run proceeds regardless and says so in the log and the receipt (`liveness_override`). A lost update is recoverable in one night from the snapshot and the dedangle pass; an index the harness refuses to load is broken for everyone. Under the limit the guard is unchanged. (2) Every receipt carries `skip_streak`. (3) The catch-up is **per store**: a fresh run stamp no longer ends it when a store above trigger has reached no decision in 24 h (`Get-AmStoreRunHistory`). (4) Lint raises **`compactor-starved`** — actionable, rendered by the heartbeat — on two consecutive skips above trigger, or one skip at the limit. Found and deliberately not changed: the write-time gate's matcher is `Write|Edit`, and this index is routinely written through Bash/python, which the gate never sees — it had never fired on any store; probed directly against an over-limit copy it works (29,630 → 24,906 B, receipted). Widening it to `Bash` would spawn `powershell.exe` on every shell call; that trade is the operator's.

**2026-09-06 revision — the nightly actually runs every night, and lines converge too.** An audit found two silent nights in one week and a store at 174 lines against the 200-line injection cutoff. Three changes: (1) the compactor's throttle is **12 h** (was 23 h), so an operator's daytime hand run can no longer make the 05:00 task declare itself too early; (2) the SessionStart spawner now launches `memory-compact.ps1 -CatchUp`, a debt gate that runs the nightly only when the newest receipt is older than 24 h (the case where the box was off at 05:00 and the scheduler's missed-start retry found no user logged on); (3) a **line floor**: when an index is over its line trigger after hygiene and the judge's decisions, the oldest pullable facts the judge did not migrate or shorten are migrated deterministically — same write-then-verify path, same blast cap, doctrine excluded — until the store is back at its line target (`line_floored` in the receipt). A KEEP does not shield a pullable fact from the floor (the judge keeps by default, so counting a KEEP as a decision left the floor nothing to take). The judge is told about the line budget so its own MIGRATE choices come first. Also: a fact file with no frontmatter (a session re-created a migrated slug with only an addendum) is re-indexed with a hook made from its first line of prose instead of "recovered orphan; no description". And the doctrine rule gained a third test: an **attributed statement** (`Owner: …`, `Owner (CANONICAL): …`) is a standing order whatever verb follows — the first live line-floor run migrated one that was typed `project` and did not open with an imperative. The catch-up gate reads the **throttle stamp**, not the receipts file: a quiet night is productive and marks the stamp but writes no receipt by design.

**2026-09-03 revision (b) — hygiene runs on every store.** Deterministic hygiene (orphan re-index, dangling and duplicate-slug removal) used to run only for stores over the size trigger, so a small store carried orphaned facts for days while the lint reported them every session. Every populated store is now a nightly candidate; below the trigger it gets hygiene only (no judge, no migration, no floor) and writes a receipt only when something changed.

**2026-09-03 revision — convergence is guaranteed or reported.** The judge-driven shortening ("KEEP is the safe default") converged ~13 lines a night while sessions added more, and the run still stamped `applied` at 25,219 B. Three changes: (1) a deterministic **convergence floor** runs after the judge pass — if the projected index is still at/over the sync limit, the longest non-doctrine lines are truncated to the cap until it is under the trigger; (2) a held codex lock no longer aborts the run — only the judge is skipped, hygiene and the floor still run (the wake-up catch-up fires dream, dedup and compactor in the same second); (3) fact bodies over the server's storage cap (`$script:AmMem0MaxChars`, 4,000 chars) are never offered for or applied as migrations — they 413'd nightly forever. A run whose store is still at/over the sync limit after the floor is **`applied-unconverged`** (or `unconverged` when nothing changed), exits **1** so the scheduled task records the failure, leaves the throttle open, and turns the `auto-memory maintenance liveness` row red. Only doctrine-only overflow can produce it, and doctrine is re-homed by hand by design.


`memory-compact.ps1` runs from a scheduled task at 05:00, offset from the other nightly jobs so
the shared judge mutex is free. Per store, in order:

1. **Liveness gate.** Skip if a session in that workspace has written recently.
2. **Snapshot.** Commit the store to the history repository.
3. **Deterministic hygiene.** Remove dangling and duplicate lines; re-index orphans from their
   own frontmatter. No model involved — this is correctness, and it applies unconditionally.
4. **Feasibility.** If Doctrine Entries alone exceed the target budget, stop and report. The
   hard rule is never loosened to make room.
5. **Judgment on the delta only.** One model call per store, over long lines and migration
   candidates — never the whole Index, and never a Doctrine Entry.
6. **Apply**, under the guards below.
7. **Compare-and-swap**, then write, then verify invariants, then commit and write a receipt
   with an annotated diff.

Decisions available to the judge are `SHORTEN` (rewrite the hook shorter), `MIGRATE` (move a
pullable lookup fact into the mem0 corpus and drop its line), and `KEEP` — the safe default
(the migration posts, the by-id read-back and the undo delete all go to the box's resolved authority — `Get-Mem0AuthorityUrl`, i.e. `~\.mem0\authority-url` — never loopback, so a replica migrates into the Brain, not into its dormant local store; v1.23.2)
whenever the call is unclear, because a wrongly-kept line costs bytes while a wrongly-migrated
one removes steering the agent needed before it knew to ask.

## Important flows

**A memory leaving the Index (migration).** The fact is posted verbatim (never paraphrased, so
a retry deduplicates instead of creating a variant) with `source: automemory:<workspace>/<file>`,
then read back **by id** and compared byte-for-byte. Only then are the line and file removed.
If the write returns no id, that is unverifiable and the line stays. The source tag also exempts
the record from semantic dedup, which deletes the newer of a near-duplicate pair — without the
exemption a fact verified at 05:02 could be evicted the next morning, since a migration is
always the newer side.

**A night's changes, reviewed in thirty seconds.** Each run appends a receipt (counts, byte
delta, mem0 ids with the original line verbatim) and writes an annotated diff of the Index. The
session banner surfaces a receipt while it is fresh.

**Undo.** Every state the store passed through is a commit in the history repository. Restore
is always per-file, never a directory-level revert.

## Data and state

All maintainer state lives **outside** the stores, under `~/.claude/state/automemory/`: the
history repository (its git directory out of tree, work tree pointed at the projects root, no
remote), the lint summary, run receipts, per-workspace diffs and seal records. Nothing but
`MEMORY.md` and Fact Files may exist inside a store — the harness syncs that directory and
agents glob it, so a maintenance folder there would resurface removed facts in every search.

## Interfaces and entry points

| Entry point | Trigger | Writes |
|---|---|---|
| `scripts/windows/memory-lint.ps1` | session start, 6h throttle | lint summary only |
| `scripts/windows/memory-index-write-gate.ps1` | `PostToolUse` Write/Edit (until 1.25.0; replaced by `ams-store gate` on a cut-over PC) | MEMORY.md (only at/over the sync limit, CAS-guarded) + `write-gate-receipts.jsonl` |
| `scripts/windows/memory-compact.ps1` | scheduled task, 05:00, 12h throttle (until 1.25.0; the task is removed on a cut-over PC) | Index, history, receipts |
| `scripts/windows/memory-store-lib.ps1` | dot-sourced library | nothing |

The compactor accepts `-DryRun` (decide and report, write nothing), `-Force` (bypass throttle,
trigger and liveness gate — for rehearsal) and `-Workspace <name>`.

**2026-09-16 revision — the cutover to the store binary begins (1.25.0, register P4-1a).** On a
PC the Windows installer has cut over, PostToolUse runs `ams-store gate` instead of the PowerShell
gate, the session boundaries run `ams-store sync --once`, a resident watcher carries every local
commit to the hub, the 05:00 compactor task is removed and the spawner no longer launches the
`-CatchUp` child; the judge's SHORTEN/MIGRATE decisions move to the hub's nightly (P4-1b). The
installer does this only behind a proven hub path — a box that cannot reach the hub keeps the
rows above exactly as they are — and the PowerShell scripts stay deployed everywhere until the
Phase 5 gate deletes them. The receipt readers here (`Get-AmStoreRunHistory`, the lint) read
the Go binary's rows in the same `compact-receipts.jsonl` during the overlap; a Pester scenario
pins that. The binary is documented in `ams-store.md`.

## Dependencies

The shared helper library (throttle, judge mutex, judge invocation, memory write), the judge CLI,
the memory server for migrations, and `git` for history. Every one of them is optional at
runtime: a missing judge or server degrades the run to deterministic hygiene, and the job skips
rather than guessing.

## Downstream effects

Compaction changes what every future session in that workspace reads at startup. Migration moves
a fact from always-injected to retrieved-on-demand. The dedup job's keep/delete decision now
depends on the migration source tag.

## Invariants and assumptions

- Every populated Index stays under both hard caps, and **maintenance never grows a store** past
  one — re-indexing an orphan is skipped rather than crossing the sync limit.
- No orphans, no dangling links, no duplicate slugs after a run.
- Reachability is decided by "is this file linked from any line", never by whether a line
  matched the entry pattern — otherwise an unparseable pointer makes its file look like an
  orphan and earns it a second, duplicate pointer.
- A Doctrine Entry is never shortened by a model, merged, migrated or dropped.
- No file is ever deleted without its content existing either in the memory corpus (verified by
  id) or in the history repository.
- The job writes exactly one file per store: the Index. Fact files are deleted only *after*
  that write **and its invariant check** succeed — in that order — so an abort or a revert
  leaves every file in place. (The first fix round deleted between the write and the check,
  which reverted an Index onto files already gone.)
- A ghost is an **entry** link to a missing file; a mention in a heading or prose counts for
  reachability but is never a ghost, because the job never rewrites such lines.
- Ambiguous lines (a checkbox-style item whose bracketed text is followed later by a pointer)
  are never removed and never ghosts.
- A model-driven edit must strictly shrink the Index; hygiene is exempt from that rule, because
  correctness must never be gated on saving bytes.
- Every line the job constructs must parse back to the same single pointer.
- Each line may be rewritten by the model at most once, ever.
- No run removes more than a fifth of the lines — hygiene removals included.

## Error handling

| Failure | Behaviour |
|---|---|
| A session is live in the workspace (or cannot be probed) | skip that store; receipt records why |
| An entry still links to a missing file after hygiene (unrepairable ghost) | abort **before** the judge runs: nothing written, nothing posted |
| The store changed during the run | abort before anything is written **or deleted**; migration writes already made are undone |
| The write succeeded but post-write verification itself failed | `applied-unverified`: no file deleted, migrated files retained (they re-index as orphans and converge on the next run) |
| The fact directory cannot be read, or enumerates empty under a non-empty Index | abort; never treat every line as dangling |
| Hygiene wants to remove more than a fifth of the lines | abort and report; never silently gut an Index |
| Judge unreachable or unparseable | deterministic hygiene only; status says so; throttle **not** marked |
| The judge was already called for this store in the last 20 h | judge withheld; hygiene and floors still run; `skipped-judge-attempted-today` when nothing else changed; throttle **not** marked |
| Another compactor instance is running on this PC | exit 0 at once, no receipt, one log line (GUARD 0 mutex) |
| Memory server returns no id, or the read-back does not match | migration not performed, the line stays, and the unverified record is deleted — **unless the server reported it as a pre-existing (deduplicated) record, which is never deleted** |
| Post-write invariants fail | nothing has been deleted yet: restore the Index alone, undo the migration writes; if the restore fails, say so loudly with the recovery command |
| Doctrine set alone exceeds the budget | stop and report; never loosen the rule |
| No verified pre-run snapshot | skip the store; never mutate without a restore point |
| One store throws | that store is recorded as an error; the others continue |

There is no local fallback for judgment work. A run that only skipped does not mark the
throttle, so it is retried rather than silently counted as done. Each store's receipt is written
the moment that store finishes, never buffered to the end of the run — a job killed by its
execution time limit must not lose the record of what it already did.

## Security and privacy notes

These stores contain credentials, endpoints and private brand facts. Consequences: the history
repository must never point at an unauthorized remote (asserted by lint; only the configured private
hub remote is permitted on cut-over PCs), maintainer state stays out of the synced
store directory, and migrated records carry their workspace tag so they cannot be read as
belonging to another brand.

## Observability and debugging

The component log records every decision and skip with its reason. Receipts are the audit trail;
the diff beside them shows exactly what changed. Two health-check rows cover this system: an
invariants row asserting the budgets and structural cleanliness of every store, and a recovery
row asserting both that the task is registered against the deployed script and that a store
above trigger has produced a receipt within 48 hours.

Freshness is not progress, and both surfaces say so: a compactor that aborts every night still
writes a receipt every night, so the lint additionally reports a store above trigger whose last
three runs all ended in a non-productive status. The banner reports the lint summary's own age
rather than presenting stale counts as current.

To rehearse safely: run with `-DryRun` (decides, writes nothing), or with `-Workspace` against a
throwaway store.

## Testing notes

`MemoryStoreLib.Tests.ps1` covers the primitives: byte-exact round-trip of a real index
including multi-byte characters, index parse/regenerate fidelity, nested-frontmatter reading,
doctrine classification (including the case a human review caught during design, where a
doctrine entry was misfiled as a location fact), alias deduplication, stateless lint findings,
the liveness probe, and history snapshot/restore including that a per-file restore leaves a
concurrently-created file alone.

`MemoryCompact.Tests.ps1` runs the shipped compactor against synthetic stores with a scripted
judge and memory server — one scenario per guard, each written so that removing the guard makes
it fail: liveness skip, concurrent-write abort, doctrine untouched (and never even offered to
the judge), a hook that does not shrink or that drops every anchor token rejected, a sealed line
never re-offered, migration kept on unverifiable or mismatched read-back, hygiene still applied
when the judge is down, feasibility failing loud, idempotence, and dry-run purity.

## Common pitfalls

- **`type` is nested.** A top-level `^type:` match finds nothing; the doctrine rule would be
  inert and every standing order eligible for deletion.
- **Two different `MEMORY.md` files.** One belongs to the harness (this system), one is
  generated from the memory corpus. Editing the wrong one is a silent no-op.
- **A store is not quiescent at night.** A box that sleeps runs its catch-up at the next logon,
  which is exactly when sessions start.
- **Encoding.** Store files are UTF-8 without a BOM. Writing them through a shell default that
  adds a BOM or rewrites line endings corrupts every line and defeats change detection.
- **Verification by search is not verification.** Ranking a record top for its own text can be
  satisfied by a pre-existing near-duplicate; only read-back by id proves the write landed.

## Source map

- [`scripts/windows/memory-store-lib.ps1`](../../scripts/windows/memory-store-lib.ps1) — primitives
- [`scripts/windows/memory-lint.ps1`](../../scripts/windows/memory-lint.ps1) — pillar 1
- [`scripts/windows/memory-index-write-gate.ps1`](../../scripts/windows/memory-index-write-gate.ps1) — pillar 2 (legacy PowerShell gate; superseded on cut-over PCs by `ams-store gate`)
- [`scripts/windows/memory-compact.ps1`](../../scripts/windows/memory-compact.ps1) — pillar 3
- [`scripts/wsl/semantic-dedup.py`](../../scripts/wsl/semantic-dedup.py) — migration exemption

## Related docs

- [memory-model.md](memory-model.md) — the memory corpus this system migrates into
- [auto-memory-system-a-vs-b.md](../architecture/decisions/auto-memory-system-a-vs-b.md) — why harmonize rather than merge
- [installer-and-deploy.md](installer-and-deploy.md) — how these scripts and the task are deployed
- [tier-policy.md](tier-policy.md) — the tier migrated records are written at
- [glossary.md](../glossary.md)
