#!/usr/bin/env bash
# stack-restore.sh — v0.17 Phase B (Codex HIGH-4 closure)
#
# Restores an agentic memory stack backup into ALTERNATE targets by default
# (memories-restore collection, episodic-restore.db) to avoid clobbering
# production.
#
# Usage:
#   bash stack-restore.sh --snapshot <TS> [--dry-run]
#                         [--target-collection <name>] [--target-episodic <path>]
#
#   <TS> format: YYYYmmdd-HHMMSS (matches backup filenames, e.g. 20260611-053000)
#
# If --snapshot is omitted, lists available snapshots and exits.
#
# Atomic mode: files are written to .tmp paths first; atomic rename only after
# each integrity check passes.

set -uo pipefail

BACKUP_DIR="$HOME/.mem0/backups"
QDRANT_BASE="http://127.0.0.1:6333"
MEM0_APP="$HOME/apps/mem0-server"
PYTHON="$HOME/apps/mem0-server/.venv/bin/python3"
# v0.20 Phase E (M10): env-overridable so the pytest suite can point its
# synthetic runs at a tmp log — suite-driven entries were exactly the
# "indefinite chain of dry-run drills" R4 used to count as proof, and the new
# failure logging below would otherwise leave a bogus outcome=failed tail
# entry after every test run (the suite probes a nonexistent snapshot).
DRILL_LOG="${DRILL_LOG:-$HOME/.mem0/restore-drill.jsonl}"

# v0.19 M9: every completed run (dry-run AND live) appends one JSONL line here.
# Test-MemoryStack R4 reads this log's freshness — drill proof comes from the
# drill itself, not from git commit-message archaeology (which the commit that
# fixed R4 could satisfy).
log_drill() {
    local mode="$1" outcome="$2"
    printf '{"ts":"%s","mode":"%s","snapshot":"%s","outcome":"%s"}\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$mode" "$SNAPSHOT_TS" "$outcome" \
        >> "$DRILL_LOG" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Parse flags
# ---------------------------------------------------------------------------

SNAPSHOT_TS=""
DRY_RUN=false
TARGET_COLLECTION="memories-restore"
TARGET_EPISODIC="$HOME/.mem0/episodic-restore.db"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --snapshot)
            SNAPSHOT_TS="$2"; shift 2 ;;
        --dry-run)
            DRY_RUN=true; shift ;;
        --target-collection)
            TARGET_COLLECTION="$2"; shift 2 ;;
        --target-episodic)
            TARGET_EPISODIC="$2"; shift 2 ;;
        *)
            echo "Unknown flag: $1" >&2
            echo "Usage: bash stack-restore.sh --snapshot <TS> [--dry-run] [--target-collection <name>] [--target-episodic <path>]" >&2
            exit 1 ;;
    esac
done

# v0.20 Phase E (M10): log FAILED runs too — the outcome field in
# restore-drill.jsonl is only meaningful if failures appear in it. Any nonzero
# exit after this point (with a snapshot selected) appends outcome=failed; the
# two success-path log_drill calls below are unaffected (rc=0 skips this).
MODE=dry-run
[ "$DRY_RUN" = false ] && MODE=live
trap 'rc=$?; [ $rc -ne 0 ] && [ -n "$SNAPSHOT_TS" ] && log_drill "$MODE" failed' EXIT

# ---------------------------------------------------------------------------
# If no snapshot given, list available and exit
# ---------------------------------------------------------------------------

if [ -z "$SNAPSHOT_TS" ]; then
    echo "Available snapshots (manifest files):"
    ls -1t "$BACKUP_DIR"/manifest-*.json 2>/dev/null \
        | while read -r mf; do
            ts=$(basename "$mf" .json | sed 's/manifest-//')
            pts=$(python3 -c "import json; d=json.load(open('$mf')); print(d['counts']['qdrant_points'])" 2>/dev/null || echo '?')
            echo "  $ts  (qdrant_points=$pts)"
          done
    if ! ls "$BACKUP_DIR"/manifest-*.json >/dev/null 2>&1; then
        echo "  (none found in $BACKUP_DIR)"
    fi
    echo ""
    echo "Re-run with --snapshot <TS> to restore."
    exit 0
fi

# ---------------------------------------------------------------------------
# 1. Read + validate manifest
# ---------------------------------------------------------------------------

MANIFEST="$BACKUP_DIR/manifest-$SNAPSHOT_TS.json"
if [ ! -f "$MANIFEST" ]; then
    echo "ERROR: manifest not found: $MANIFEST" >&2
    echo "Run without --snapshot to list available snapshots." >&2
    exit 1
fi
# 2026-08-24 review CRITICAL: an unreadable manifest used to collapse every file
# name to "" and "successfully restore nothing" with outcome=ok. Gate it LOUDLY,
# stderr intact — the traceback names the corrupt byte.
python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$MANIFEST" || {
    echo "ERROR: manifest unreadable/corrupt (or python3 missing): $MANIFEST" >&2
    echo "Pick an older snapshot, or re-run stack-backup.sh." >&2
    exit 1
}

echo "=== stack-restore v0.17 Phase B ==="
echo "Snapshot   : $SNAPSHOT_TS"
echo "Manifest   : $MANIFEST"
echo "Dry run    : $DRY_RUN"
echo "Target Qdrant collection : $TARGET_COLLECTION"
echo "Target episodic.db       : $TARGET_EPISODIC"
echo ""

# The embedding space the set was made in (mem0-server/embedder_profile.py through embed-profile.sh).
# A manifest written before profiles records none: it is the default space, the one every store was
# built in until then. The staging restore below is safe in ANY space (it only uploads a snapshot), so a
# mismatch with this box's own profile is a WARN here; the replica restores refuse (restore-replica.sh).
EP_LIB="$(dirname "$0")/embed-profile.sh"
LOCAL_PROFILE=""
if [ -f "$EP_LIB" ]; then
    # shellcheck disable=SC1090
    . "$EP_LIB"
    if ep_load 2>/dev/null && [ "$EP_STATUS" = ok ]; then LOCAL_PROFILE="$EP_PROFILE"; fi
fi
mkey() {  # <key> [<subkey>]: a manifest string ('' for a null, an absent key or a manifest older than the key)
    python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
v = d.get(sys.argv[2])
if len(sys.argv) > 3 and isinstance(v, dict):
    v = v.get(sys.argv[3])
print(v if isinstance(v, str) else '')" "$MANIFEST" "$@" 2>/dev/null || echo ""
}
MANIFEST_EMBED_PROFILE=$(mkey embed_profile)
MANIFEST_EMBED_MODEL=$(mkey embed_model)
MANIFEST_TEMPLATE=$(mkey template_version)
MANIFEST_COLLECTION=$(mkey collections memories)
if [ -z "$MANIFEST_EMBED_PROFILE" ]; then
    MANIFEST_EMBED_NOTE="none recorded (a set from before embedding profiles: the legacy space)"
    if declare -F ep_legacy_profile >/dev/null 2>&1; then
        MANIFEST_EMBED_PROFILE_EFFECTIVE=$(ep_legacy_profile 2>/dev/null || echo "")
        [ -z "$MANIFEST_COLLECTION" ] && [ -n "$MANIFEST_EMBED_PROFILE_EFFECTIVE" ] && MANIFEST_COLLECTION=$(ep_field "$MANIFEST_EMBED_PROFILE_EFFECTIVE" memories 2>/dev/null || echo "")
    fi
else
    MANIFEST_EMBED_NOTE="$MANIFEST_EMBED_PROFILE"
    MANIFEST_EMBED_PROFILE_EFFECTIVE="$MANIFEST_EMBED_PROFILE"
fi

# Parse manifest fields with python3
MANIFEST_APP_VERSION=$(python3 -c "import json; print(json.load(open('$MANIFEST'))['app_version'])"           2>/dev/null || echo "unknown")
MANIFEST_SCHEMA_VER=$(python3  -c "import json; print(json.load(open('$MANIFEST'))['schema_version'])"        2>/dev/null || echo "unknown")
MANIFEST_GIT_SHA=$(python3     -c "import json; print(json.load(open('$MANIFEST'))['git_sha'])"               2>/dev/null || echo "unknown")
MANIFEST_QDRANT_PTS=$(python3  -c "import json; print(json.load(open('$MANIFEST'))['counts']['qdrant_points'])" 2>/dev/null || echo 0)
MANIFEST_EP_SESSIONS=$(python3 -c "import json; print(json.load(open('$MANIFEST'))['counts']['episodic_sessions'])" 2>/dev/null || echo 0)
MANIFEST_EP_EPISODES=$(python3 -c "import json; print(json.load(open('$MANIFEST'))['counts']['episodic_episodes'])" 2>/dev/null || echo 0)
MANIFEST_EP_GOALS=$(python3    -c "import json; print(json.load(open('$MANIFEST'))['counts']['episodic_goals'])"    2>/dev/null || echo 0)

# 2026-08-24: manifests now write JSON null for artifacts absent from a snapshot;
# python prints that as "None" — normalize both spellings to empty so every
# [ -n ] guard below stays truthful. get() with a default also tolerates keys
# that pre-date this manifest version.
mfile() {
    python3 -c "import json,sys; v=(json.load(open(sys.argv[1])).get('files') or {}).get(sys.argv[2]); print(v if isinstance(v,str) else '')" \
        "$MANIFEST" "$1" 2>/dev/null || echo ""
}
QDRANT_SNAP_FILE=$(mfile qdrant_snapshot)
HISTORY_FILE=$(mfile history_db)
LEDGER_FILE=$(mfile tier_ledger)
MEMORY_FILE=$(mfile memory_md)
AUDIT_FILE=$(mfile audit_baseline)
EPISODIC_FILE=$(mfile episodic_db)
L10FLAGS_FILE=$(mfile l10_flags)
L10STATE_FILE=$(mfile l10_state)
PRQ_FILE=$(mfile promote_review)
DISMISSED_FILE=$(mfile contradiction_dismissed)
WS_FILE=$(mfile stale_worksheet)
CLAUDE_SETTINGS_FILE=$(mfile claude_settings)
MEDIA_FILE=$(mfile media)
QDRANT_ENTITIES_FILE=$(mfile qdrant_entities)

echo "--- Manifest contents ---"
echo "  app_version    : $MANIFEST_APP_VERSION"
echo "  schema_version : $MANIFEST_SCHEMA_VER"
echo "  git_sha        : $MANIFEST_GIT_SHA"
echo "  qdrant_points  : $MANIFEST_QDRANT_PTS"
echo "  episodic: sessions=$MANIFEST_EP_SESSIONS episodes=$MANIFEST_EP_EPISODES goals=$MANIFEST_EP_GOALS"
echo "  embed_profile  : $MANIFEST_EMBED_NOTE${MANIFEST_EMBED_MODEL:+ (model alias $MANIFEST_EMBED_MODEL${MANIFEST_TEMPLATE:+, template $MANIFEST_TEMPLATE})}"
echo "  qdrant_collection: ${MANIFEST_COLLECTION:-unknown} (what qdrant_snapshot holds)"
if [ -n "$LOCAL_PROFILE" ] && [ -n "${MANIFEST_EMBED_PROFILE_EFFECTIVE:-}" ] && [ "$MANIFEST_EMBED_PROFILE_EFFECTIVE" != "$LOCAL_PROFILE" ]; then
    echo "WARN: this snapshot was made in embedding profile '$MANIFEST_EMBED_PROFILE_EFFECTIVE' but this box is configured for '$LOCAL_PROFILE'. The staging restore below is safe, but a server bound to '$LOCAL_PROFILE' cannot serve these vectors: before promoting, switch the box (install/linux-authority.sh --embed-profile $MANIFEST_EMBED_PROFILE_EFFECTIVE, or MEM0_EMBED_PROFILE in ~/.mem0/stack.env) and serve that profile's model on llama-swap." >&2
fi
echo ""

# Verify all REQUIRED files exist — and a null/empty manifest entry for a required
# artifact is itself a missing artifact (review C1: the [ -n ] guard was written
# for optionals; applied to required files it let an all-null manifest skip every
# check and restore nothing with a clean exit).
MISSING=0
for pair in "qdrant_snapshot:$QDRANT_SNAP_FILE" "history_db:$HISTORY_FILE" \
            "tier_ledger:$LEDGER_FILE" "episodic_db:$EPISODIC_FILE"; do
    key="${pair%%:*}"; fname="${pair#*:}"
    if [ -z "$fname" ]; then
        echo "ERROR: manifest lists no $key — this snapshot lacks a REQUIRED artifact (pick an older snapshot)" >&2
        MISSING=$((MISSING+1))
    elif [ ! -s "$BACKUP_DIR/$fname" ]; then
        echo "WARN: backup file missing or EMPTY: $BACKUP_DIR/$fname"
        MISSING=$((MISSING+1))
    fi
done
# MEMORY, audit and the 2026-08-24 additions are optional (may not exist in older backups)
for fname in "$MEMORY_FILE" "$AUDIT_FILE" "$L10FLAGS_FILE" "$L10STATE_FILE" "$PRQ_FILE" "$WS_FILE" "$CLAUDE_SETTINGS_FILE" "$MEDIA_FILE"; do
    if [ -n "$fname" ] && [ ! -f "$BACKUP_DIR/$fname" ]; then
        echo "INFO: optional file absent: $BACKUP_DIR/$fname (non-fatal)"
    fi
done

if [ "$MISSING" -gt 0 ]; then
    echo "ERROR: $MISSING required backup file(s) missing — aborting." >&2
    exit 1
fi

echo "--- Intended actions ---"
echo "  1. Qdrant restore  : upload $QDRANT_SNAP_FILE to collection '$TARGET_COLLECTION'"
echo "  2. history.db      : $BACKUP_DIR/$HISTORY_FILE -> $HOME/.mem0/history-restore.db"
echo "  3. tier-ledger     : $BACKUP_DIR/$LEDGER_FILE -> $HOME/.mem0/tier-ledger-restore.jsonl"
if [ -n "$MEMORY_FILE" ] && [ -f "$BACKUP_DIR/$MEMORY_FILE" ]; then
echo "  4. MEMORY.md       : $BACKUP_DIR/$MEMORY_FILE -> $HOME/.mem0/MEMORY-restore.md"
fi
if [ -n "$AUDIT_FILE" ] && [ -f "$BACKUP_DIR/$AUDIT_FILE" ]; then
echo "  5. audit-baseline  : $BACKUP_DIR/$AUDIT_FILE -> $HOME/.mem0/audit-flags-restore.baseline"
fi
if [ -n "$L10FLAGS_FILE" ] && [ -f "$BACKUP_DIR/$L10FLAGS_FILE" ]; then
echo "  5b. L10 flags      : $BACKUP_DIR/$L10FLAGS_FILE -> $HOME/.mem0/audit-flags-restore.jsonl"
fi
if [ -n "$L10STATE_FILE" ] && [ -f "$BACKUP_DIR/$L10STATE_FILE" ]; then
echo "  5c. L10 state      : $BACKUP_DIR/$L10STATE_FILE -> $HOME/.mem0/l10-state-restore.json (parse-checked)"
fi
if [ -n "$PRQ_FILE" ] && [ -f "$BACKUP_DIR/$PRQ_FILE" ]; then
echo "  5d. promote-review : $BACKUP_DIR/$PRQ_FILE -> $HOME/.mem0/contradiction-promote-review-restore.jsonl"
fi
if [ -n "$WS_FILE" ] && [ -f "$BACKUP_DIR/$WS_FILE" ]; then
echo "  5e. worksheet      : $BACKUP_DIR/$WS_FILE -> $HOME/.mem0/stale-paths-worksheet-restore.jsonl"
fi
if [ -n "$MEDIA_FILE" ] && [ -f "$BACKUP_DIR/$MEDIA_FILE" ]; then
echo "  5g. media          : $BACKUP_DIR/$MEDIA_FILE -> ${MEM0_MEDIA_DIR:-$HOME/.mem0/media} (additive; files are content-addressed)"
fi
echo "  6. episodic.db     : $BACKUP_DIR/$EPISODIC_FILE -> $TARGET_EPISODIC"
echo "     (integrity_check + schema migration to current version)"
echo "  7. post-restore health: count comparison against manifest"
echo ""

if [ "$DRY_RUN" = true ]; then
    log_drill dry-run ok   # v0.19 M9: dry-run drill completed (manifest validated, files verified)
    echo "DRY RUN complete — no files written."
    echo "Drill logged to: $DRILL_LOG"
    exit 0
fi

WARNS=0   # optional-staging failures: reported, and the drill logs outcome=partial
# A media tar is looked at before it is extracted (step 5g): stack-backup.sh tars the media directory, so a set holds
# regular files and directories under relative names and nothing else, and tar would extract whatever a tampered one
# holds: a link entry plants a link that points outside the media directory (GNU tar 1.35 will not write a file
# through it, but the link is created and the server could later read through it), and an absolute or '..' name has
# no place in a tar of one directory. Prints why and returns 0 when the tar must NOT be extracted; returns 1,
# silently, when every entry is fine. tar's own diagnostics (lines starting 'tar:') are not entries.
media_tar_problem() {
    local listing line name
    listing="$(tar -tvf "$1" 2>&1)" || { echo "tar could not list it: $listing"; return 0; }
    while IFS= read -r line; do
        case "$line" in ''|'tar: '*) continue ;; esac
        case "${line:0:1}" in -|d) ;; *) echo "it holds an entry that is not a regular file or directory: $line"; return 0 ;; esac
        # 'mode owner/group size date time name'; a line this does not fit is not trusted
        if [[ "$line" =~ ^[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+[0-9]{2}:[0-9]{2}(:[0-9]{2})?[[:space:]]+(.+)$ ]]; then
            name="${BASH_REMATCH[2]}"
        else
            echo "tar listed an entry this script cannot read: $line"; return 0
        fi
        case "/$name/" in //*|*/../*) echo "it holds an entry with an absolute or '..' name: $line"; return 0 ;; esac
    done <<< "$listing"
    return 1
}
echo "=== Starting live restore ==="

# ---------------------------------------------------------------------------
# 2. Qdrant restore
# ---------------------------------------------------------------------------

echo ""
echo "--- Step 1: Qdrant snapshot upload ---"

# Check if target collection already exists
existing=$(curl -fsS "$QDRANT_BASE/collections/$TARGET_COLLECTION" 2>/dev/null || true)
if echo "$existing" | python3 -c "import sys,json; d=json.load(sys.stdin); exit(0 if d.get('status')=='ok' else 1)" 2>/dev/null; then
    echo "ERROR: target collection '$TARGET_COLLECTION' already exists." >&2
    echo "Pick a different name with --target-collection or delete it first:" >&2
    echo "  curl -X DELETE $QDRANT_BASE/collections/$TARGET_COLLECTION" >&2
    exit 1
fi

SNAP_PATH="$BACKUP_DIR/$QDRANT_SNAP_FILE"

if [ -f "$SNAP_PATH" ] && [ -s "$SNAP_PATH" ]; then
    echo "Uploading snapshot $SNAP_PATH to collection $TARGET_COLLECTION ..."
    upload_resp=$(curl -sS \
        -X POST \
        "$QDRANT_BASE/collections/$TARGET_COLLECTION/snapshots/upload?priority=snapshot" \
        -H 'Content-Type: multipart/form-data' \
        -F "snapshot=@$SNAP_PATH" \
        2>&1)

    upload_status=$(echo "$upload_resp" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('status',''))" 2>/dev/null || echo "error")
    if [ "$upload_status" = "ok" ]; then
        echo "Qdrant snapshot upload: OK"
    else
        echo "ERROR: Qdrant snapshot upload failed: $upload_resp" >&2
        exit 1
    fi
    if [ -n "$QDRANT_ENTITIES_FILE" ] && [ -f "$BACKUP_DIR/$QDRANT_ENTITIES_FILE" ] && [ -s "$BACKUP_DIR/$QDRANT_ENTITIES_FILE" ]; then
        ENT_COL="${TARGET_COLLECTION}_entities"
        echo "Uploading secondary entities snapshot $QDRANT_ENTITIES_FILE to $ENT_COL ..."
        ent_resp=$(curl -sS -X POST "$QDRANT_BASE/collections/$ENT_COL/snapshots/upload?priority=snapshot" \
            -H 'Content-Type: multipart/form-data' -F "snapshot=@$BACKUP_DIR/$QDRANT_ENTITIES_FILE" 2>&1)
        ent_st=$(echo "$ent_resp" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('status',''))" 2>/dev/null || echo "error")
        if [ "$ent_st" = "ok" ]; then
            echo "Qdrant entities snapshot upload: OK ($ENT_COL)"
        else
            echo "WARN: Qdrant entities snapshot upload failed: $ent_resp" >&2
            WARNS=$((WARNS+1))
        fi
    fi

    # Verify restored point count (allow +-10 tolerance for in-flight writes)
    sleep 1
    restored_pts=$(curl -fsS "$QDRANT_BASE/collections/$TARGET_COLLECTION" 2>/dev/null \
        | python3 -c "import sys,json; print(json.load(sys.stdin).get('result',{}).get('points_count',0))" \
        2>/dev/null || echo 0)
    delta=$(( restored_pts - MANIFEST_QDRANT_PTS ))
    abs_delta=${delta#-}
    if [ "$abs_delta" -le 10 ]; then
        echo "Qdrant point count: restored=$restored_pts manifest=$MANIFEST_QDRANT_PTS delta=$delta (within tolerance)"
    else
        # NOT a WARNS++ (review R3): the manifest samples the LIVE collection after
        # the snapshot was cut, so dream/dedup writes in that window make a legitimate
        # drift - flipping a healthy drill to outcome=partial would mask the drill credit.
        echo "WARN: Qdrant point count drift: restored=$restored_pts manifest=$MANIFEST_QDRANT_PTS delta=$delta (>10; manifest counts the LIVE collection post-snapshot, drift is expected when writers ran)" >&2
    fi
else
    echo "WARN: Qdrant snapshot file not found or empty: $SNAP_PATH (skipping)" >&2
    restored_pts=0
    WARNS=$((WARNS+1))
fi

# ---------------------------------------------------------------------------
# 3. history.db restore
# ---------------------------------------------------------------------------

echo ""
echo "--- Step 2: history.db restore ---"
HIST_DST="$HOME/.mem0/history-restore.db"
cp "$BACKUP_DIR/$HISTORY_FILE" "$HIST_DST.tmp" && mv "$HIST_DST.tmp" "$HIST_DST" || {
    rm -f "$HIST_DST.tmp"
    echo "ERROR: history.db staging FAILED — aborting (a required artifact did not copy)" >&2
    exit 1
}
echo "history.db restored to: $HIST_DST"

# ---------------------------------------------------------------------------
# 4. tier-ledger restore
# ---------------------------------------------------------------------------

echo ""
echo "--- Step 3: tier-ledger restore ---"
LEDGER_DST="$HOME/.mem0/tier-ledger-restore.jsonl"
cp "$BACKUP_DIR/$LEDGER_FILE" "$LEDGER_DST.tmp" && mv "$LEDGER_DST.tmp" "$LEDGER_DST" || {
    rm -f "$LEDGER_DST.tmp"
    echo "ERROR: tier-ledger staging FAILED — aborting (a required artifact did not copy)" >&2
    exit 1
}
LEDGER_LINES=$(wc -l < "$LEDGER_DST" 2>/dev/null || echo 0)
echo "tier-ledger restored to: $LEDGER_DST ($LEDGER_LINES lines)"

# ---------------------------------------------------------------------------
# 5. MEMORY.md restore (optional)
# ---------------------------------------------------------------------------

if [ -n "$MEMORY_FILE" ] && [ -f "$BACKUP_DIR/$MEMORY_FILE" ]; then
    echo ""
    echo "--- Step 4: MEMORY.md restore ---"
    MEMORY_DST="$HOME/.mem0/MEMORY-restore.md"
    if cp "$BACKUP_DIR/$MEMORY_FILE" "$MEMORY_DST.tmp" && mv "$MEMORY_DST.tmp" "$MEMORY_DST"; then
        echo "MEMORY.md restored to: $MEMORY_DST"
    else
        rm -f "$MEMORY_DST.tmp"; echo "WARN: MEMORY.md staging FAILED" >&2; WARNS=$((WARNS+1))
    fi
fi

# ---------------------------------------------------------------------------
# 6. audit-baseline restore (optional)
# ---------------------------------------------------------------------------

if [ -n "$AUDIT_FILE" ] && [ -f "$BACKUP_DIR/$AUDIT_FILE" ]; then
    echo ""
    echo "--- Step 5: audit-baseline restore ---"
    AUDIT_DST="$HOME/.mem0/audit-flags-restore.baseline"
    if cp "$BACKUP_DIR/$AUDIT_FILE" "$AUDIT_DST.tmp" && mv "$AUDIT_DST.tmp" "$AUDIT_DST"; then
        echo "audit-baseline restored to: $AUDIT_DST"
    else
        rm -f "$AUDIT_DST.tmp"; echo "WARN: audit-baseline staging FAILED" >&2; WARNS=$((WARNS+1))
    fi
fi

# ---------------------------------------------------------------------------
# 6b. L10 review state + flags, promote-review queue, worksheet (optional,
#     2026-08-24) — staged to *-restore names like everything else; the
#     l10-state copy is parse-checked before it can masquerade as reviewable
#     state (a torn JSON restored over l10-state.json would wipe reviewed_keys).
# ---------------------------------------------------------------------------

if [ -n "$L10FLAGS_FILE" ] && [ -f "$BACKUP_DIR/$L10FLAGS_FILE" ]; then
    echo ""
    echo "--- Step 5b: L10 audit-flags restore ---"
    DST="$HOME/.mem0/audit-flags-restore.jsonl"
    if cp "$BACKUP_DIR/$L10FLAGS_FILE" "$DST.tmp" && mv "$DST.tmp" "$DST"; then
        echo "audit-flags.jsonl restored to: $DST ($(wc -l < "$DST" 2>/dev/null || echo 0) flags)"
    else
        rm -f "$DST.tmp"; echo "WARN: L10 flags staging FAILED" >&2; WARNS=$((WARNS+1))
    fi
fi
if [ -n "$L10STATE_FILE" ] && [ -f "$BACKUP_DIR/$L10STATE_FILE" ]; then
    echo ""
    echo "--- Step 5c: L10 review-state restore ---"
    DST="$HOME/.mem0/l10-state-restore.json"
    if cp "$BACKUP_DIR/$L10STATE_FILE" "$DST.tmp" \
       && python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$DST.tmp" 2>/dev/null; then
        mv "$DST.tmp" "$DST"
        echo "l10-state.json restored to: $DST"
    else
        rm -f "$DST.tmp"
        echo "WARN: l10-state backup copy does not parse — NOT staged (reviewed_keys would be lost)" >&2
        WARNS=$((WARNS+1))
    fi
fi
if [ -n "$PRQ_FILE" ] && [ -f "$BACKUP_DIR/$PRQ_FILE" ]; then
    echo ""
    echo "--- Step 5d: promote-review queue restore ---"
    DST="$HOME/.mem0/contradiction-promote-review-restore.jsonl"
    if cp "$BACKUP_DIR/$PRQ_FILE" "$DST.tmp" && mv "$DST.tmp" "$DST"; then
        echo "promote-review queue restored to: $DST"
    else
        rm -f "$DST.tmp"; echo "WARN: promote-review staging FAILED" >&2; WARNS=$((WARNS+1))
    fi
fi
if [ -n "$WS_FILE" ] && [ -f "$BACKUP_DIR/$WS_FILE" ]; then
    echo ""
    echo "--- Step 5e: stale-paths worksheet restore ---"
    DST="$HOME/.mem0/stale-paths-worksheet-restore.jsonl"
    if cp "$BACKUP_DIR/$WS_FILE" "$DST.tmp" && mv "$DST.tmp" "$DST"; then
        echo "stale-paths worksheet restored to: $DST"
    else
        rm -f "$DST.tmp"; echo "WARN: worksheet staging FAILED" >&2; WARNS=$((WARNS+1))
    fi
fi
if [ -n "$DISMISSED_FILE" ] && [ -f "$BACKUP_DIR/$DISMISSED_FILE" ]; then
    echo ""
    echo "--- Step 5d2: contradiction-dismissed ledger restore ---"
    DST="$HOME/.mem0/contradiction-dismissed-restore.jsonl"
    if cp "$BACKUP_DIR/$DISMISSED_FILE" "$DST.tmp" && mv "$DST.tmp" "$DST"; then
        echo "contradiction-dismissed ledger restored to: $DST"
    else
        rm -f "$DST.tmp"; echo "WARN: contradiction-dismissed staging FAILED" >&2; WARNS=$((WARNS+1))
    fi
fi
if [ -n "$CLAUDE_SETTINGS_FILE" ] && [ -f "$BACKUP_DIR/$CLAUDE_SETTINGS_FILE" ]; then
    echo ""
    echo "--- Step 5f: claude settings.json restore ---"
    DST="$HOME/.mem0/claude-settings-restore.json"
    if cp "$BACKUP_DIR/$CLAUDE_SETTINGS_FILE" "$DST.tmp" && mv "$DST.tmp" "$DST"; then
        echo "claude settings.json restored to: $DST (copy to the Windows ~/.claude after review)"
    else
        rm -f "$DST.tmp"; echo "WARN: claude settings staging FAILED" >&2; WARNS=$((WARNS+1))
    fi
fi
# 5g. media memories (1.35.0): the files are named by their sha256, so extracting into the live
# directory is additive and safe — a name that already exists holds the same bytes, and
# --skip-old-files never rewrites it. The vectors that point at them come back with the snapshot.
if [ -n "$MEDIA_FILE" ] && [ -f "$BACKUP_DIR/$MEDIA_FILE" ]; then
    echo ""
    echo "--- Step 5g: media restore ---"
    MEDIA_DST="${MEM0_MEDIA_DIR:-$HOME/.mem0/media}"
    if MEDIA_PROBLEM="$(media_tar_problem "$BACKUP_DIR/$MEDIA_FILE")"; then
        echo "WARN: media restore REFUSED, nothing extracted ($MEDIA_PROBLEM); memories keep their captions; their media cannot be fetched" >&2; WARNS=$((WARNS+1))
    elif mkdir -p "$MEDIA_DST" && tar -C "$MEDIA_DST" --skip-old-files --no-same-owner -xf "$BACKUP_DIR/$MEDIA_FILE"; then
        echo "media restored into: $MEDIA_DST ($(find "$MEDIA_DST" -type f ! -name '*.tmp' | wc -l) file(s) present)"
    else
        echo "WARN: media restore FAILED (memories keep their captions; their media cannot be fetched)" >&2; WARNS=$((WARNS+1))
    fi
fi

# ---------------------------------------------------------------------------
# 7. episodic.db restore
# ---------------------------------------------------------------------------

echo ""
echo "--- Step 6: episodic.db restore ---"

# Atomic copy to .tmp first — MUST be checked (review C1: sqlite3 integrity_check
# on a nonexistent .tmp CREATES an empty DB and prints "ok", promoting a 0-byte
# episodic store as a "successful" restore).
cp "$BACKUP_DIR/$EPISODIC_FILE" "$TARGET_EPISODIC.tmp" || {
    rm -f "$TARGET_EPISODIC.tmp"
    echo "ERROR: episodic.db staging copy FAILED — aborting" >&2
    exit 1
}

# Integrity check before rename (prefer sqlite3 CLI, fall back to python3)
integrity="ok"
if command -v sqlite3 >/dev/null 2>&1; then
    integrity=$(sqlite3 "$TARGET_EPISODIC.tmp" 'PRAGMA integrity_check' 2>&1)
else
    integrity=$(python3 -c "
import sqlite3, sys
conn = sqlite3.connect('$TARGET_EPISODIC.tmp')
rows = conn.execute('PRAGMA integrity_check').fetchall()
conn.close()
result = rows[0][0] if rows else 'ok'
print(result)
" 2>&1 || echo "check_failed")
fi
if [ "$integrity" != "ok" ]; then
    rm -f "$TARGET_EPISODIC.tmp"
    echo "ERROR: episodic.db integrity_check FAILED: $integrity" >&2
    echo "Aborting restore — backup copy may be corrupt." >&2
    exit 1
fi
echo "episodic.db integrity_check: ok"

# A live or previously-initialised episodic.db leaves -wal/-shm files beside the target; SQLite
# replays that foreign WAL onto the freshly restored file and reports "database disk image is
# malformed" (2026-09-10, first restore onto a native authority whose server had already
# created an empty store). Remove them before the atomic rename.
rm -f "$TARGET_EPISODIC-wal" "$TARGET_EPISODIC-shm"
mv "$TARGET_EPISODIC.tmp" "$TARGET_EPISODIC"
echo "episodic.db restored to: $TARGET_EPISODIC"

# Run schema migration (idempotent — brings 16.0 -> 17.0 if needed)
if [ -f "$PYTHON" ] && [ -f "$MEM0_APP/episodic.py" ]; then
    echo "Running schema migration on restored episodic.db ..."
    "$PYTHON" -c "
import sys
sys.path.insert(0, '$MEM0_APP')
import sqlite3
from episodic import init_schema

conn = sqlite3.connect('$TARGET_EPISODIC')
conn.row_factory = sqlite3.Row
init_schema(conn)
conn.close()
print('schema migration: ok')
" 2>&1 || echo "WARN: schema migration failed (non-fatal if schema already current)"
fi

# Verify restored episodic counts (prefer sqlite3 CLI, fall back to python3)
_query_episodic() {
    local db="$1" sql="$2" default="${3:-0}"
    if command -v sqlite3 >/dev/null 2>&1; then
        sqlite3 "$db" "$sql" 2>/dev/null || echo "$default"
    else
        python3 -c "
import sqlite3
conn = sqlite3.connect('$db')
try:
    row = conn.execute(\"$sql\").fetchone()
    print(row[0] if row is not None else '$default')
except Exception:
    print('$default')
conn.close()
" 2>/dev/null || echo "$default"
    fi
}

r_sessions=$(_query_episodic "$TARGET_EPISODIC" "SELECT COUNT(*) FROM sessions")
r_episodes=$(_query_episodic "$TARGET_EPISODIC" "SELECT COUNT(*) FROM episodes")
r_goals=$(_query_episodic    "$TARGET_EPISODIC" "SELECT COUNT(*) FROM goals")
r_schema=$(_query_episodic   "$TARGET_EPISODIC" "SELECT value FROM schema_meta WHERE key='schema_version'" "unknown")

echo "Restored episodic counts:"
echo "  schema_version : $r_schema"
echo "  sessions       : $r_sessions (manifest: $MANIFEST_EP_SESSIONS)"
if [ "${r_sessions:-0}" != "$MANIFEST_EP_SESSIONS" ]; then
    echo "WARN: episodic session count ${r_sessions:-?} != manifest $MANIFEST_EP_SESSIONS" >&2
    WARNS=$((WARNS+1))
fi
echo "  episodes       : $r_episodes (manifest: $MANIFEST_EP_EPISODES)"
echo "  goals          : $r_goals (manifest: $MANIFEST_EP_GOALS)"

# ---------------------------------------------------------------------------
# 8. Post-restore health summary
# ---------------------------------------------------------------------------

echo ""
echo "=== Post-restore health summary ==="
echo ""
echo "Qdrant ($TARGET_COLLECTION):"
echo "  restored_points : $restored_pts"
echo "  manifest_points : $MANIFEST_QDRANT_PTS"
if [ "$restored_pts" -gt 0 ]; then
    echo "  status          : OK"
else
    echo "  status          : WARN (0 points — verify Qdrant upload)"
fi
echo ""
echo "episodic.db ($TARGET_EPISODIC):"
echo "  schema_version  : ${r_schema:-?}"
echo "  sessions        : ${r_sessions:-?} / manifest: $MANIFEST_EP_SESSIONS"
echo "  episodes        : ${r_episodes:-?} / manifest: $MANIFEST_EP_EPISODES"
echo "  goals           : ${r_goals:-?} / manifest: $MANIFEST_EP_GOALS"
echo ""
echo "Restored files:"
echo "  $HOME/.mem0/history-restore.db"
echo "  $HOME/.mem0/tier-ledger-restore.jsonl"
[ -f "$HOME/.mem0/MEMORY-restore.md" ]              && echo "  $HOME/.mem0/MEMORY-restore.md"
[ -f "$HOME/.mem0/audit-flags-restore.baseline" ]   && echo "  $HOME/.mem0/audit-flags-restore.baseline"
[ -f "$HOME/.mem0/audit-flags-restore.jsonl" ]      && echo "  $HOME/.mem0/audit-flags-restore.jsonl"
[ -f "$HOME/.mem0/l10-state-restore.json" ]         && echo "  $HOME/.mem0/l10-state-restore.json"
[ -f "$HOME/.mem0/contradiction-promote-review-restore.jsonl" ] && echo "  $HOME/.mem0/contradiction-promote-review-restore.jsonl"
[ -f "$HOME/.mem0/contradiction-dismissed-restore.jsonl" ]      && echo "  $HOME/.mem0/contradiction-dismissed-restore.jsonl"
[ -f "$HOME/.mem0/stale-paths-worksheet-restore.jsonl" ]        && echo "  $HOME/.mem0/stale-paths-worksheet-restore.jsonl"
echo "  $TARGET_EPISODIC"
echo ""
echo "Next steps:"
echo "  - Validate manually before promoting to production paths."
echo ""
echo "  H10: To promote episodic.db to production use stack-promote.sh (NOT cp):"
echo "    bash scripts/wsl/stack-promote.sh --snapshot $SNAPSHOT_TS   # from your stack repo"
echo ""
echo "  WARNING: Do NOT manually 'cp $TARGET_EPISODIC $HOME/.mem0/episodic.db' —"
echo "  use stack-promote.sh which stops services, backs up the live DB, runs integrity_check,"
echo "  promotes atomically, restarts services, and logs to the ledger."
echo ""
echo "  - To promote Qdrant: data is already in collection '$TARGET_COLLECTION'."
echo "    It holds the set's ${MANIFEST_COLLECTION:-memories} collection (embedding profile ${MANIFEST_EMBED_PROFILE_EFFECTIVE:-unknown}):"
echo "    swap alias or rename it to that name after validation, with the server bound to that profile."
echo "  - Cleanup drill artifacts:"
echo "    curl -X DELETE $QDRANT_BASE/collections/$TARGET_COLLECTION"
echo "    rm $TARGET_EPISODIC $HOME/.mem0/history-restore.db $HOME/.mem0/tier-ledger-restore.jsonl"
echo "    rm -f $HOME/.mem0/MEMORY-restore.md $HOME/.mem0/audit-flags-restore.baseline"
echo ""
if [ "${WARNS:-0}" -gt 0 ]; then
    echo ""
    echo "NOTE: $WARNS restore check(s) FAILED (see WARN lines above: core upload/copy failures AND optional stagings both count) — drill logged as outcome=partial"
    log_drill live partial
else
    log_drill live ok   # v0.19 M9: live restore completed
fi
trap - EXIT         # v0.21 Phase A (L4): success logged — disarm the failure trap so a trailing stdout write error (or a signal during the two echos below) cannot append a bogus outcome=failed tail entry
echo "Drill logged to: $DRILL_LOG"
echo "=== Restore complete ==="
