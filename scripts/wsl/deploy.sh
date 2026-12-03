#!/usr/bin/env bash
# deploy.sh — THE single deploy path from this repo to the live runtime (v1.12, MEM-7).
#
# Before this existed, production spanned three roots (hand-copied app dir, systemd
# timers exec'ing the live dev working tree, a third copy under the Windows .claude
# dir) and the v1.11.0 P0 shipped exactly through that gap: a module hand-copied to
# the runtime but never added to the installer. One deploy path, gated, kills the class.
#
# What it does (in order):
#   1. rsync server modules + tests + requirements.txt  -> ~/apps/mem0-server/
#   2. rsync maintenance scripts                        -> ~/apps/mem0-scripts/
#   3. install sentinel-resolved systemd units          -> ~/.config/systemd/user/
#   4. import-smoke the server IN ITS VENV — refuses to restart on failure
#   5. restart mem0.service, wait for /health, assert /health/deep ok:true
#
# Hosts: WSL brains and replicas. A native Linux authority (stack.env MEM0_HOST_KIND=native)
#        is refused before any write; its deploy is a re-run of install/linux-authority.sh.
#
# Usage:  bash deploy.sh [--dry-run]
# Rollback: previous module bytes are in the stack backup (~/.mem0/backups/) and git;
#           `git checkout <last-good> && bash deploy.sh` is the restore path.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP_DIR="$HOME/apps/mem0-server"
SCRIPTS_DIR="$HOME/apps/mem0-scripts"
SYSTEMD_DIR="$HOME/.config/systemd/user"
DRY=""
[ "${1:-}" = "--dry-run" ] && DRY="--dry-run"
# The release sha stamp (DEPLOYED_SHA) is written by ONE contract, install/deploy-stamp.sh, the one the
# installers use: a 40-hex sha or the word "unknown", never the empty file that a bare
# `git rev-parse HEAD > DEPLOYED_SHA || true` leaves when git cannot read the checkout.
. "$REPO_ROOT/install/deploy-stamp.sh"

# Operator receipt (WIN_USER / DISTRO for unit sentinels); WSL user is always $USER.
# shellcheck disable=SC1091
[ -f "$HOME/.mem0/stack.env" ] && . "$HOME/.mem0/stack.env"
WSL_USER="$USER"
WIN_USER="${MEM0_WIN_USER:-$USER}"
# stack.env (written by install/1-wsl-services.sh) defines MEM0_DISTRO; an earlier
# version read only MEM0_WSL_DISTRO and therefore always fell back to the literal
# 'Ubuntu', mis-resolving __WSL_DISTRO__ in unit sentinels on any other distro name.
# Read both, preferring the receipt's own spelling.
DISTRO="${MEM0_DISTRO:-${MEM0_WSL_DISTRO:-Ubuntu}}"
# v1.23.2: the health gate probes the address the server BINDS (stack.env MEM0_BIND); a
# wildcard or unset bind answers on loopback, a native authority bound to its tailnet address
# does not (the same rule stack-promote.sh gained in v1.23.1).
case "${MEM0_BIND:-}" in
    ""|0.0.0.0) MEM0_HEALTH_URL="http://127.0.0.1:18791" ;;
    *)          MEM0_HEALTH_URL="http://${MEM0_BIND}:18791" ;;
esac

# --- -1. host-kind gate (1.31.2): this is the WSL deploy path; a native authority is refused ---
# A native Linux authority (stack.env MEM0_HOST_KIND=native, written by install/linux-authority.sh)
# needs sentinels, drop-ins and a unit set this script does not render: run here it wrote the ams-*
# units with a literal __SECRETS_DIR__ (every step unit's credentials broken), put the WSL DPAPI
# ExecStartPre back into mem0.service, and laid the WSL per-job timers beside the one nightly chain.
# Its --dry-run passed and listed that damage as "unit CHANGED". The native path is a re-run of the
# installer, which inherits every other flag from stack.env. Refused here, before any write and on
# --dry-run too, so nothing below this line ever runs on a native box.
#
# The value is compared the way the other readers compare it (job_liveness.py and
# codex_shim_client.py: .strip().lower()). A CRLF receipt (hand-edited, copied over SMB/SCP) sources
# as "native\r", and a quoted value can carry spaces; without the strip either one fell through to
# the WSL pipeline and --dry-run exited 0 with the unit CHANGED list. Pure parameter expansion:
# every CR is dropped, then leading and trailing whitespace is trimmed.
_strip() {  # $1 = value -> printed without CR and without leading/trailing whitespace
    local v="${1//$'\r'/}"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}
_host_kind="$(_strip "${MEM0_HOST_KIND:-}")"
case "$(printf '%s' "$_host_kind" | tr '[:upper:]' '[:lower:]')" in
    native)
        # the same strip for the two values the printed command carries, so it is runnable as shown
        MEM0_BIND="$(_strip "${MEM0_BIND:-}")"
        MEM0_SECRETS_DIR="$(_strip "${MEM0_SECRETS_DIR:-}")"
        {
            echo "==> REFUSED: this box is a native Linux authority (~/.mem0/stack.env MEM0_HOST_KIND=native)."
            echo "    scripts/wsl/deploy.sh is the WSL deploy path; it cannot render this box's units"
            echo "    (__SECRETS_DIR__, the native mem0.service drop-in, the single ams-nightly chain)."
            echo "    Deploy by re-running the native installer from this checkout (every other flag"
            echo "    is inherited from stack.env; add --dry-run first to preview):"
            echo "      bash $REPO_ROOT/install/linux-authority.sh --bind-ip ${MEM0_BIND:-<tailnet ipv4>} --secrets-dir ${MEM0_SECRETS_DIR:-<dir with the .cred files>}"
            echo "==> DEPLOY ABORTED before writing anything."
        } >&2
        exit 5
        ;;
esac

echo "==> deploy: $REPO_ROOT -> live runtime ${DRY:+(DRY RUN)}"
if [ -n "$(git -C "$REPO_ROOT" status --porcelain -- mem0-server scripts/wsl systemd 2>/dev/null)" ]; then
    echo "  WARN: deploying a DIRTY working tree (uncommitted changes in the deployed surface)"
fi

# --- 0. PRE-FLIGHT: launch-path parity (audit 2026-08-07: AMS-02/AMS-03) ---
# This script brands itself THE single deploy path, but it writes only the WSL copies.
# The MCP tool surface Claude Code actually launches is the WINDOWS copy under the
# operator's .claude/scripts, refreshed exclusively by install/2-windows-config.ps1.
# Deploying the WSL side and printing "deploy complete" is how two shipped fixes (503
# write-queueing, deep memory_health) stayed dead in production for 12 days while the
# parity check agreed everything matched.
#
# PRE-FLIGHT on purpose: an earlier revision ran this AFTER step 2, so a stale launch
# path aborted mid-deploy -- new server modules already rsynced onto disk, but the
# import smoke, restart and health gate skipped. The next reboot would then activate
# ungated bytes: the exact divergence class this script exists to prevent. Nothing is
# written before this point, so aborting here is clean.
#
# This block deliberately does NOT deploy the Windows-side files (that is the
# installer's job, on the Windows side); it refuses to let a half-shipped fix wave
# look like a completed one, and names the command that fixes it.
LAUNCH_SCRIPTS="mem0-mcp-shim.py l10-audit.py replay-ops.py"
launch_stale=""
launch_checked=""
launch_dir=""

# `set -e` + a failing command substitution aborts the script, and `2>/dev/null` would
# eat the only diagnostic: on a headless / interop-less WSL session (no WSL_INTEROP, an
# sshd-spawned shell) or a plain Linux host, cmd.exe is not invocable and this deploy
# previously died silently right here. `|| true` keeps the skip branch reachable.
win_home="$(cmd.exe /c 'echo %USERPROFILE%' 2>/dev/null | tr -d '\r' || true)"
if [ -n "$win_home" ]; then
    launch_dir="$(wslpath "$win_home" 2>/dev/null || true)/.claude/scripts"
fi

if [ -z "$win_home" ] || [ ! -d "$launch_dir" ]; then
    echo "    launch-path: SKIPPED (no Windows side reachable from this shell)"
else
    for f in $LAUNCH_SCRIPTS; do
        src="$REPO_ROOT/scripts/wsl/$f"
        dst="$launch_dir/$f"
        if [ ! -f "$src" ]; then
            # A trio file absent from the repo is itself a defect: claiming parity over a
            # file that was never compared is how this class hides.
            launch_stale="$launch_stale $f(NO-REPO-COPY)"
            continue
        fi
        launch_checked="$launch_checked $f"
        if [ ! -f "$dst" ]; then
            launch_stale="$launch_stale $f(MISSING)"
        elif ! diff -q <(sed -e "s|__WSL_USER__|$WSL_USER|g" \
                             -e "s|__WIN_USER__|$WIN_USER|g" \
                             -e "s|__WSL_DISTRO__|$DISTRO|g" "$src") "$dst" >/dev/null 2>&1; then
            launch_stale="$launch_stale $f(STALE)"
        fi
    done

    if [ -n "$launch_stale" ]; then
        echo "==> LAUNCH-PATH STALE:$launch_stale" >&2
        echo "    The MCP tool surface launches the WINDOWS copies, not the WSL ones this" >&2
        echo "    script writes. Fix from Windows PowerShell, then restart the session:" >&2
        echo "      pwsh -NoProfile -File install/2-windows-config.ps1" >&2
        if [ -n "$DRY" ]; then
            # Dry-run's contract is report-only: warn, then continue so the operator still
            # sees everything else that would change.
            echo "    (dry run: continuing so the rest of the report is still produced)" >&2
        else
            echo "==> DEPLOY ABORTED before writing anything." >&2
            exit 3
        fi
    else
        # Name only what was actually compared -- never claim verification not performed.
        echo "    launch-path parity OK ($launch_checked )"
    fi
fi

# --- 1. server: top-level modules + requirements (never deletes runtime extras) ---
rsync -rc $DRY -v --include='*.py' --include='requirements.txt' --exclude='*' \
    "$REPO_ROOT/mem0-server/" "$APP_DIR/" | grep -v '^$' | sed 's/^/    server: /'
# NOTE: tests/ deliberately NOT deployed — the suite's home is the repo (it resolves
# scripts/wsl/ relative to the repo layout). The full gate runs: cd REPO_ROOT/mem0-server && pytest.
rsync -c $DRY -v "$REPO_ROOT/scripts/wsl/dpapi-fetch-key.sh" "$APP_DIR/dpapi-fetch-key.sh" | sed 's/^/    dpapi: /'
# MEM-17 (2026-07-03): stamp the app dir with the repo VERSION so /health can
# report the ACTUAL stack release (app.py reads ./VERSION beside app.py at
# startup; without this stamp a deployed runtime falls back to "unknown").
rsync -c $DRY -v "$REPO_ROOT/VERSION" "$APP_DIR/VERSION" | sed 's/^/    version: /'

# --- 2. maintenance scripts runtime root ---
mkdir -p "$SCRIPTS_DIR"
rsync -rc $DRY -v --include='*.py' --include='*.sh' --exclude='*' \
    "$REPO_ROOT/scripts/wsl/" "$SCRIPTS_DIR/" | grep -v '^$' | sed 's/^/    scripts: /'
# --- 2b. orphan guard (AMS-50) --------------------------------------------
# This rsync is add-only by design (deleting from here would have destroyed
# scripts whose only copies lived deployed). The cost of add-only is silent
# drift: a script deleted from the repo persists live forever and never
# updates. So every deploy prints the orphan set. WARN-only, never deletes;
# pruning is an operator action.
#
# Maintainer-side scripts are expected here without being in THIS repo: they
# are versioned and deployed from the operator's private maintenance repo
# (deliberately not public — they carry operator-specific data patterns and
# vault paths). Extend the allowlist only for scripts with a named home.
MAINTAINER_SIDE="test-debris-purge.py _debris_patterns.py"
orphans=""
for f in "$SCRIPTS_DIR"/*.py "$SCRIPTS_DIR"/*.sh; do
    [ -f "$f" ] || continue
    b="$(basename "$f")"
    case " $MAINTAINER_SIDE " in *" $b "*) continue ;; esac
    if [ ! -f "$REPO_ROOT/scripts/wsl/$b" ]; then
        orphans="$orphans $b"
    fi
done
if [ -n "$orphans" ]; then
    echo "    WARN: orphaned in $SCRIPTS_DIR (live but not in repo):$orphans"
    echo "    WARN: these never update on deploy; adopt into scripts/wsl/ or delete deliberately."
else
    echo "    orphan guard: clean (non-maintainer scripts all match scripts/wsl/)"
fi

# --- 3. systemd units (same sentinel resolution as the installer) ---
# The ams-* units (the native authority's chain, its nft belt) carry LoadCredentialEncrypted lines and
# __SECRETS_DIR__ sentinels only install/linux-authority.sh resolves; on a WSL brain or replica they
# are not part of the install (1-wsl-services.sh keeps a fixed list) and must not land here. The one
# host that owns them (native) is refused by the gate at the top, so they are skipped unconditionally.
for src in "$REPO_ROOT"/systemd/*.service "$REPO_ROOT"/systemd/*.timer; do
    [ -f "$src" ] || continue
    unit="$(basename "$src")"
    case "$unit" in ams-*) continue ;; esac
    case "$unit" in offline-watcher.*) continue ;; esac
    resolved="$(sed -e "s|__WSL_USER__|$WSL_USER|g" \
                    -e "s|__WIN_USER__|$WIN_USER|g" \
                    -e "s|__WSL_DISTRO__|$DISTRO|g" \
                    -e "s|__MEM0_BIND__|${MEM0_BIND:-127.0.0.1}|g" \
                    -e "s|__REPO_ROOT_WSL__|$REPO_ROOT|g" "$src")"
    if [ -n "$DRY" ]; then
        if ! diff -q <(printf '%s\n' "$resolved") "$SYSTEMD_DIR/$unit" >/dev/null 2>&1; then
            echo "    unit CHANGED: $unit"
        fi
    else
        printf '%s\n' "$resolved" > "$SYSTEMD_DIR/$unit"
    fi
done

if [ -n "$DRY" ]; then
    echo "==> dry-run complete (nothing written, no restart)"
    exit 0
fi

chmod +x "$SCRIPTS_DIR"/*.sh "$APP_DIR/dpapi-fetch-key.sh" 2>/dev/null || true
systemctl --user daemon-reload

# --- 3b. v1.23.2/v1.23.3: the one-brain rule on the deploy path ---
# A replica's local mem0 is DORMANT by design (the offline watcher starts it only during an
# outage). The restart in step 5 would START it — the v1.23.1 deploy on the first demoted box did
# exactly that (started 10:38, stopped by hand at 10:41) — and then health-gate a store nobody
# reads. The import smoke below opens the Qdrant connection at import time, so it can never pass
# while the replica's stack is dormant either (v1.23.2 put this gate AFTER the smoke and both
# replicas stopped there with their files already synced). A dormant replica therefore gets a
# byte-compile of the synced modules here and stops; its real smoke is the /health/deep gate
# restore-replica runs when the watcher brings it up. A replica whose mem0 is UP (travel mode)
# goes through the smoke and the restart like a brain, on its loopback bind, but skips the
# retrieval-families gate, which judges the AUTHORITY's store.
if [ "${MEM0_ROLE:-brain}" = "replica" ]; then
    if ! systemctl --user is-active --quiet mem0.service; then
        _cerr="$(mktemp)"
        if ! "$APP_DIR/.venv/bin/python" -m py_compile "$APP_DIR"/*.py 2>"$_cerr"; then
            echo "==> BYTE-COMPILE FAILED for the synced server modules (files are on disk; nothing is running them):"
            cat "$_cerr"; rm -f "$_cerr"; exit 1
        fi
        rm -f "$_cerr"
        deploy_stamp_write "$REPO_ROOT" "$APP_DIR"
        echo "    replica (dormant): server modules byte-compile OK; import smoke deferred to the watcher's /health/deep gate"
        echo "==> replica with a dormant local mem0: files synced, NO restart, no health gate (this box reads the authority)"
        echo "==> deploy complete (replica, local mem0 left dormant)."
        exit 0
    fi
    echo "    replica: local mem0 is UP (travel mode) — restarting it on the new code; retrieval gate skipped (it judges the authority's store)"
    MEM0_SKIP_RETRIEVAL_GATE=1
fi

# --- 4. import smoke in the LIVE venv — a bad module never reaches a restart ---
if ! (cd "$APP_DIR" && ./.venv/bin/python -c "import app" >/dev/null 2>&1); then
    echo "==> IMPORT SMOKE FAILED — mem0.service NOT restarted. Runtime still running the previous code."
    (cd "$APP_DIR" && ./.venv/bin/python -c "import app") || true
    exit 1
fi
echo "    import smoke OK"

# --- 4a2. W5 T4.4: remember what is being replaced, for the rollback hint ---
# The retrieval gate (5b) can only fire AFTER the restart, when new code is
# already live — the honest remedy on a red gate is a rollback, and the hint
# must name a real ref. DEPLOYED_SHA is written on every successful deploy: a 40-hex sha, or the
# word "unknown" (install/deploy-stamp.sh), and only a sha is a ref to roll back to.
PREV_SHA="$(head -n1 "$APP_DIR/DEPLOYED_SHA" 2>/dev/null | tr -d '[:space:]' || true)"
[[ "$PREV_SHA" =~ ^[0-9a-f]{40}$ ]] || PREV_SHA='<previous-main>'

# --- 4b. AMS-09b (W5 review F2): idempotent durable fastembed-cache seed ---
# The unit pins FASTEMBED_CACHE_PATH to a reboot-surviving dir and runs
# HF_HUB_OFFLINE=1, so the SERVER can never download the BM25 model itself —
# this seed is the only thing standing between the next reboot and the leg's
# third death. No-op (~1s) when the dir is already populated. Runs BEFORE the
# restart so the fresh process loads from the durable dir on first encode.
FASTEMBED_CACHE="$HOME/.cache/fastembed"
mkdir -p "$FASTEMBED_CACHE"
if ! FASTEMBED_CACHE_PATH="$FASTEMBED_CACHE" "$APP_DIR/.venv/bin/python" -c \
    "from fastembed import SparseTextEmbedding; SparseTextEmbedding(model_name='Qdrant/bm25')" >/dev/null 2>&1; then
    echo "==> FASTEMBED SEED FAILED — durable cache at $FASTEMBED_CACHE could not be populated."
    echo "    The next reboot would kill the BM25 leg (the offline server cannot re-download)."
    echo "    Check network reachability, then re-run. Deploy ABORTED before restart."
    exit 1
fi
echo "    fastembed durable cache seeded OK ($FASTEMBED_CACHE)"

# --- 4c. 1.32.5: the service key (brain only) ---
# The server accepts a server-side job label (the dream's, the sweep's) only with this key, and it
# reads the key once at start, so it must exist BEFORE the restart below. Regenerable: only this
# box holds it. install/1-wsl-services.sh makes it on a full install; this is the upgrade path.
if [ "${MEM0_ROLE:-brain}" = "brain" ]; then
    if [ ! -s "$HOME/.mem0/service-key" ]; then
        ( umask 077; python3 -c "import secrets; print(secrets.token_hex(32))" > "$HOME/.mem0/service-key" )
        echo "    service-key generated at ~/.mem0/service-key (proves the dream's and the sweep's job labels)"
    fi
    # Every deploy, a kept key included: a restored or hand-made file never keeps a broader mode.
    chmod 600 "$HOME/.mem0/service-key"
fi

# --- 5. restart + health gate ---
systemctl --user restart mem0.service
for i in $(seq 1 30); do
    curl -sf "$MEM0_HEALTH_URL/health" >/dev/null 2>&1 && break
    sleep 1
    [ "$i" = 30 ] && { echo "==> HEALTH GATE FAILED after 30s — check: journalctl --user -u mem0.service -n 50"; exit 1; }
done
# W4 (review F11): --max-time 60. This gate runs SECONDS after a restart, when the
# embedder/BM25 encoder may still be cold (an idle unload is a cold load), and /health/deep has no server-side
# deadline of its own — an unbounded curl here means one slow check hangs the deploy
# indefinitely with no output. 60s is ~2x the verifier's own 30s budget for the same
# endpoint, so a merely-cold box still passes; a wedged one now ABORTS the deploy
# (curl exits non-zero and `set -o pipefail` propagates it) instead of hanging forever.
# (It is also why no ACTIVE reranker probe may ever be added to /health/deep.)
curl -sf --max-time 60 "$MEM0_HEALTH_URL/health/deep" | MEM0_ROLE="${MEM0_ROLE:-brain}" python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d.get('ok'), f'/health/deep not ok: {d}'
# checks values are HETEROGENEOUS: sub-dicts with an 'ok' key AND bare scalars
# (e.g. pending_contradiction_reviews: 0) — .get on an int crashed this print
# (2026-07-17 cutover) and failed an otherwise-green deploy.
print('    /health/deep OK — ' + ', '.join(
    k + ':' + str(v.get('ok', v) if isinstance(v, dict) else v)
    for k, v in d.get('checks', {}).items()))
# 1.32.5: on a brain the service key must be loaded, or every night's insight writes and sweep
# stamps are refused. It never flips ok (a replica has none by design), so assert it here.
import os
if os.environ.get('MEM0_ROLE', 'brain') == 'brain':
    sk = (d.get('checks') or {}).get('service_key') or {}
    assert sk.get('present'), f'brain did not load the service key (checks.service_key={sk}); is ~/.mem0/service-key readable?'
    print('    service key loaded')
"
# --- 5b. W5 T4.4 (AMS-24): retrieval families gate — the honor-system era ends ---
# Runs the PUBLIC families suite only (review F5: the private findability
# floors would file-not-found on adopter boxes and train the escape hatch).
# Sequencing truth (review R5): /health/deep was green seconds ago, so a red
# gate here is a RETRIEVAL REGRESSION (floor breach), not infrastructure —
# and new code is already live, so the remedy is the printed rollback.
if [ "${MEM0_SKIP_RETRIEVAL_GATE:-0}" = "1" ]; then
    echo "==> retrieval gate SKIPPED (MEM0_SKIP_RETRIEVAL_GATE=1) — record why in the deploy notes"
else
    echo "==> retrieval families gate (post-restart; repo suite + app venv; 300s bound)"
    _gate_out="$(mktemp)"
    _gate_red=0
    # The suites refuse a non-loopback MEM0_URL (mem0-server/tests/_live_guard.py). This gate's
    # target is the box's OWN authority, which binds MEM0_BIND (a tailnet address on some hosts),
    # and the families suite writes test-* tenants only - so the opt-in is stated here, not implied.
    (cd "$REPO_ROOT/mem0-server" && MEM0_KEY="$(cat "$HOME/.mem0/api-key")" \
          MEM0_URL="$MEM0_HEALTH_URL" AMS_ALLOW_LIVE_PROD_TESTS=1 \
          timeout 300 "$APP_DIR/.venv/bin/python" -m pytest -q tests/test_retrieval_families.py) \
          > "$_gate_out" 2>&1 || _gate_red=1
    tail -20 "$_gate_out"
    # Review fix 3: pytest exits 0 on an ALL-SKIP run — a server regression
    # that breaks seeding would skip every family loudly and green-light the
    # deploy. A green gate must have EXERCISED at least one family.
    if [ "$_gate_red" = "0" ] && ! grep -qE '[1-9][0-9]* passed' "$_gate_out"; then
        echo "==> RETRIEVAL GATE VACUOUS: zero families actually ran (all skipped)."
        _gate_red=1
    fi
    rm -f "$_gate_out"
    if [ "$_gate_red" != "0" ]; then
        echo "==> RETRIEVAL GATE RED. /health/deep was GREEN moments ago, so this is a retrieval"
        echo "    REGRESSION (family floor breach), not infrastructure. New code IS live. Roll back:"
        echo "      git checkout $PREV_SHA && bash scripts/wsl/deploy.sh"
        echo "    Or, deliberately and recorded: MEM0_SKIP_RETRIEVAL_GATE=1 bash scripts/wsl/deploy.sh"
        exit 4
    fi
    echo "    retrieval families gate OK"
fi
deploy_stamp_write "$REPO_ROOT" "$APP_DIR"

_full_gate_opt=""
case "$MEM0_HEALTH_URL" in http://127.0.0.1:*) ;; *) _full_gate_opt="AMS_ALLOW_LIVE_PROD_TESTS=1 " ;; esac   # the suites refuse a non-loopback target otherwise
echo "==> deploy complete. Full gate: cd $REPO_ROOT/mem0-server && MEM0_KEY=\$(cat ~/.mem0/api-key) MEM0_URL=$MEM0_HEALTH_URL ${_full_gate_opt}$APP_DIR/.venv/bin/python -m pytest -q"
