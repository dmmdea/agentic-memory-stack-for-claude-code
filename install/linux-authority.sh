#!/usr/bin/env bash
# install/linux-authority.sh — the native Linux AUTHORITY install (no WSL anywhere).
#
# What it does, in order:
#   [0] prerequisites: not root; tools; the two operator systemd-creds files (the service key is made here when missing); bind address is a real
#       non-wildcard IPv4 (the tailscale0 address); ~/apps/mem0-server, ~/apps/mem0-scripts,
#       ~/qdrant-server and ~/.mem0 are symlinks into a data volume (a plain directory is
#       accepted with a WARN: its data lives on the root disk); the local embedder answers on
#       :11436; the judge provider is checked: the codex CLI and its login (WARN only), or the
#       Claude API key credential (refused when absent or undecryptable)
#   [1] ~/.mem0/role=brain, stack.env (MEM0_HOST_KIND=native, MEM0_BIND, MEM0_ROLE=brain,
#       MEM0_SECRETS_DIR), authority-url
#   [2] Python 3.12 via uv (the system Python is untested with the pinned wheel set); when uv is
#       absent the installer fetches it with `curl -LsSf https://astral.sh/uv/install.sh | sh`
#       into ~/.local/bin. Install uv yourself first to skip that download.
#   [3] Qdrant (loopback 6333; ZFS is an accepted storage filesystem)
#   [4] mem0 server venv + modules + VERSION stamp (same lists as the WSL installer)
#   [4b] the store binary (/usr/local/bin/ams-store, from the release asset of the tag in
#       VERSION, checksum-verified) and the HUB CHECKOUT this box judges: <checkout>/projects
#       as the work tree, <checkout>/state as the state root with role=hub, an ssh Match block
#       for the hub user, a seeded known_hosts and one remote named hub. Both are skipped when
#       --ams-checkout/--ams-hub are not configured, and so is the store-judge chain step.
#   [5] units: mem0/qdrant/l10-audit + the ams-nightly chain + the native drop-in;
#       NO per-job timers (one chain); scripts deployed to ~/apps/mem0-scripts. The
#       rtcwake step is rendered only on a box with an RTC wake alarm and passwordless
#       `sudo rtcwake`, the pcloud-copy step only with --pcloud-dir (or an existing
#       ~/pCloudDrive); the syncoid step skips itself while ~/.mem0/scripts/syncoid.sh is absent
#   [6] enable qdrant, mem0, l10-audit.timer, ams-nightly.timer; health probes on the bind ip
#
# Usage:
#   bash install/linux-authority.sh --bind-ip <tailscale0 ipv4> --secrets-dir <dir with *.cred> \
#        [--zfs-dataset <pool/dataset>] [--user-id <tenant>] [--eval-root <dir>] [--pcloud-dir <dir>]
#        [--judge-provider codex|anthropic] [--anthropic-workspace-id <id>]
#        [--dry-run] [--render-only <dir>]
#   --zfs-dataset: the dataset /health/maintenance reads pool usage from (omit on a non-ZFS box).
#   --eval-root:   checkout holding eval/retrieval-drift/retrieval_drift.py (the dream's drift
#                  canary); written to stack.env as MEM0_EVAL_ROOT. Omit -> the canary no-ops.
#   --pcloud-dir:  where the chain's pcloud-copy step mirrors the newest backup set, a cloud-sync
#                  or network folder (stack.env MEM0_PCLOUD_DIR). Omit it and the step is dropped
#                  from the rendered set unless ~/pCloudDrive exists (then the step mirrors to
#                  ~/pCloudDrive/memory-backups/<hostname>, as before).
#   --embed-profile: the embedding space the store lives in (mem0-server/embedder_profile.py:
#                  egemma-300m or egemma2). A space is a model AND a prompt template; two spaces never
#                  share a collection, and a query embedded in the wrong one scores noise with no error.
#                  Taken from stack.env on a re-run. With no recorded profile, a box that already holds
#                  a store (a stack.env, or Qdrant collections on disk) is egemma-300m, the space stores
#                  were built in before profiles existed (embedder_profile.LEGACY_PROFILE); a fresh
#                  install starts on the default, egemma2 since 1.35.0 (EmbeddingGemma-2, multimodal;
#                  docs/systems/embedder-profiles.md). Changing
#                  the profile of an existing store needs the new space built first (scripts/wsl/
#                  embedder-migrate.py): mem0 creates an absent collection EMPTY, so the installer
#                  refuses to rebind a store to a collection that holds no points. Recorded in
#                  stack.env as MEM0_EMBED_PROFILE and rendered into the drop-in.
#   --embed-model: the llama-swap model name whose GGUF the store was embedded with (default: the
#                  profile's own alias, embeddinggemma / embeddinggemma2). A different conversion of
#                  the same model is a different vector space: the restore looked healthy while every
#                  search scored noise. Recorded as MEM0_EMBED_MODEL (egemma-300m) or
#                  MEM0_EMBED_MODEL_<PROFILE> (the other profiles) and checked against /v1/models.
#   --ams-checkout: where this box keeps its own checkout of the store hub (<dir>/projects is
#                  the work tree, <dir>/state the state root). With --ams-hub it enables the
#                  nightly store-judge step; omit BOTH on a box that is not the store hub.
#   --ams-hub:     the hub remote, user@host:repo.git (the MagicDNS form the remote policy
#                  pins). The host is also what the ssh Match block and the sync's --hub-host
#                  are built from; no machine name is compiled into this repo.
#   --ams-store-binary / --ams-store-sums: an OFFLINE drop of the store binary and the
#                  SHA256SUMS it shipped with, for a box that cannot reach the release. Without
#                  them the installer downloads the asset for the tag in VERSION and verifies it.
#   --wiki-sources: user@host list (comma- or space-separated; stored comma-separated, since
#                  stack.env is sourced by bash) of the PCs that mount the operator's LLM
#                  Wiki, tried in order by the nightly wiki-index step (stack.env
#                  MEM0_WIKI_SOURCES; docs/systems/wiki-index.md). Omit -> the step is dropped
#                  from the rendered set, like the store judge without a hub.
#   --wiki-pull-key: the identity the step pulls with (default ~/.ssh/id_ed25519_wiki_pull;
#                  stack.env MEM0_WIKI_PULL_KEY). Pin it on each PC to the forced tar command.
#   --promotion-gate-mode: shadow | enforce, written to stack.env as MEM0_PROMOTION_GATE_MODE
#                  (the dream's canonical promotion gate; the code default is shadow). Omit it and
#                  a recorded value is carried over unchanged; nothing is invented on a first
#                  install, because enforce makes a gate error fail safe and the operator
#                  calibrates first. An explicit empty value drops the line (back to shadow).
#   --judge-provider: codex | anthropic, written to stack.env as MEM0_JUDGE_PROVIDER: who does the
#                  stack's LLM work (the dream, the sweeps, the write gate). codex (the default when
#                  nothing is recorded) is the Codex CLI on a ChatGPT login under <secrets-dir>/codex.
#                  anthropic is the Claude API on a key you supply as one more systemd credential,
#                  <secrets-dir>/ams-anthropic-key.cred, loaded only by the units that judge (one
#                  drop-in per unit). The installer refuses that provider while the file is absent or
#                  does not decrypt on this host, and fails after the restart unless /health/deep shows
#                  the server sees the key. The models and the monthly spend cap are stack.env settings
#                  (docs/systems/judge-provider.md). An explicit empty value goes back to codex.
#   --anthropic-workspace-id: sent as the anthropic-workspace-id header (stack.env
#                  MEM0_ANTHROPIC_WORKSPACE_ID). A key that is not scoped to one workspace needs it.
#   --render-only: write the resolved unit set (units + drop-in) into <dir> and exit; touches
#                  nothing else (the test harness uses it).
#   Re-runs INHERIT: every optional flag you omit (--user-id, --embed-profile, --embed-model,
#                  --eval-root, --pcloud-dir, --zfs-dataset, --judge-provider,
#                  --anthropic-workspace-id) keeps the value already in ~/.mem0/stack.env;
#                  only a first install with no stack.env applies the defaults above. An EXPLICIT
#                  empty value (--eval-root "") clears the inherited value.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# 1.31.1: the ONE stack.env writer (plain-token values only, comma lists); see the file.
. "$SCRIPT_DIR/stack-env.sh"
# The release sha stamp (DEPLOYED_SHA) the backup manifest reads; the deployed tree has no .git.
. "$SCRIPT_DIR/deploy-stamp.sh"
# Shell access to the embedding-space definition (embedder_profile.py): this installer names no
# collection or model alias of its own, it asks the module.
. "$REPO_ROOT/scripts/wsl/embed-profile.sh"
BIND_IP=""; SECRETS_DIR=""; USER_ID=""; DRY_RUN=0; RENDER_ONLY=""; ZFS_DATASET=""; EVAL_ROOT=""; PCLOUD_DIR=""; EMBED_MODEL=""; EMBED_PROFILE=""
# The store hub's own checkout and the binary that judges it.
AMS_CHECKOUT=""; AMS_HUB=""; AMS_BINARY=""; AMS_SUMS=""
WIKI_SOURCES=""; WIKI_PULL_KEY=""; SET_WIKI_SOURCES=0; SET_WIKI_PULL_KEY=0
PROMOTION_GATE_MODE=""; SET_PROMOTION_GATE_MODE=0
# Who does the LLM work: the Codex CLI (default) or the Claude API (mem0-server/anthropic_judge.py).
JUDGE_PROVIDER=""; SET_JUDGE_PROVIDER=0; ANTHROPIC_WORKSPACE_ID=""; SET_ANTHROPIC_WORKSPACE_ID=0
AMS_RELEASE_REPO="${AMS_RELEASE_REPO:-dmmdea/agentic-memory-stack-for-claude-code}"
SET_ZFS_DATASET=0; SET_EVAL_ROOT=0; SET_PCLOUD_DIR=0; SET_EMBED_MODEL=0; SET_EMBED_PROFILE=0
MEM0_DIR="$HOME/.mem0"; MEM0_APP="$HOME/apps/mem0-server"; SCRIPTS_DIR="$HOME/apps/mem0-scripts"
QDRANT_DIR="$HOME/qdrant-server"; SYSTEMD_USER_DIR="$HOME/.config/systemd/user"
WSL_INSTALLER="$REPO_ROOT/install/1-wsl-services.sh"
UV="${UV:-$HOME/.local/bin/uv}"

usage() { sed -n '2,/^set -euo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
    case "$1" in
        --bind-ip) BIND_IP="${2:-}"; shift 2 ;;
        --secrets-dir) SECRETS_DIR="${2:-}"; shift 2 ;;
        --zfs-dataset) ZFS_DATASET="${2:-}"; SET_ZFS_DATASET=1; shift 2 ;;
        --user-id) USER_ID="${2:-}"; shift 2 ;;
        --eval-root) EVAL_ROOT="${2:-}"; SET_EVAL_ROOT=1; shift 2 ;;
        --pcloud-dir) PCLOUD_DIR="${2:-}"; SET_PCLOUD_DIR=1; shift 2 ;;
        --embed-model) EMBED_MODEL="${2:-}"; SET_EMBED_MODEL=1; shift 2 ;;
        --embed-profile) EMBED_PROFILE="${2:-}"; SET_EMBED_PROFILE=1; shift 2 ;;
        --ams-checkout) AMS_CHECKOUT="${2:-}"; SET_AMS_CHECKOUT=1; shift 2 ;;
        --ams-hub) AMS_HUB="${2:-}"; SET_AMS_HUB=1; shift 2 ;;
        --ams-store-binary) AMS_BINARY="${2:-}"; shift 2 ;;
        --ams-store-sums) AMS_SUMS="${2:-}"; shift 2 ;;
        --wiki-sources) WIKI_SOURCES="${2:-}"; SET_WIKI_SOURCES=1; shift 2 ;;
        --wiki-pull-key) WIKI_PULL_KEY="${2:-}"; SET_WIKI_PULL_KEY=1; shift 2 ;;
        --promotion-gate-mode) PROMOTION_GATE_MODE="${2:-}"; SET_PROMOTION_GATE_MODE=1; shift 2 ;;
        --judge-provider) JUDGE_PROVIDER="${2:-}"; SET_JUDGE_PROVIDER=1; shift 2 ;;
        --anthropic-workspace-id) ANTHROPIC_WORKSPACE_ID="${2:-}"; SET_ANTHROPIC_WORKSPACE_ID=1; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --render-only) RENDER_ONLY="${2:-}"; shift 2 ;;
        -h|--help) usage 0 ;;
        *) echo "unknown argument: $1" >&2; usage 2 ;;
    esac
done
fail() { echo "FAIL: $*" >&2; exit 1; }
say()  { echo "==> $*"; }
plan() { if [ "$DRY_RUN" = 1 ]; then echo "    [dry-run] $*"; return 0; fi; return 1; }

# ---------------------------------------------------------------- 0. prerequisites
say "[0] prerequisites"
[ "$(id -u)" != 0 ] || fail "run as the service user, not root"
[ -n "$BIND_IP" ] || fail "--bind-ip <tailscale0 ipv4> is required (never 0.0.0.0). Get the address with: tailscale ip -4"
[[ "$BIND_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || fail "--bind-ip must be a plain IPv4 (the tailscale0 address), got '$BIND_IP' — a wildcard, loopback or name is not a bind"
case "$BIND_IP" in 0.0.0.0|127.*) fail "--bind-ip '$BIND_IP' is a wildcard/loopback bind; the authority binds the tailscale0 address only" ;; esac
[ -n "$SECRETS_DIR" ] || fail "--secrets-dir <dir> is required: a private directory (mkdir -m 700 <dir>) that holds ams-api-key.cred and ams-canonical-key.cred, encrypted with systemd-creds"
for c in ams-api-key.cred ams-canonical-key.cred; do
    [ -s "$SECRETS_DIR/$c" ] || fail "missing $SECRETS_DIR/$c. Make the key in memory-backed scratch (never in this checkout), keep a plaintext copy off this box (the canonical key cannot be regenerated; every replica and client needs the API key), then encrypt it (needs systemd >= 256 and a TPM2):
    d=\$(mktemp -d -p \"\${XDG_RUNTIME_DIR:-/dev/shm}\")
    (umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > \$d/${c%.cred}.txt)
    systemd-creds --user encrypt --with-key=host+tpm2 --name=${c%.cred} \$d/${c%.cred}.txt $SECRETS_DIR/$c
    rm -r \$d   # only after the off-box copy exists"
done
# v1.23.1: the tenant INHERITS on a re-run (same rule as the Windows installer's AuthorityUrl /
# EvalRootWsl): an omitted --user-id takes the tenant already in ~/.mem0/stack.env, and only a
# first install with no receipt falls back to the login name. The 2026-09-14 cutover re-ran this
# installer without the flag and silently rewrote the tenant to the Linux login: every search
# ran as the wrong user and the canaries read 0/7 against a healthy store.
if [ -z "$USER_ID" ]; then
    if [ -f "$HOME/.mem0/stack.env" ]; then
        USER_ID="$(sed -n 's/^MEM0_DEFAULT_USER_ID=//p' "$HOME/.mem0/stack.env" | head -n1)"
        [ -n "$USER_ID" ] || USER_ID="$(sed -n 's/^MEM0_WSL_USER=//p' "$HOME/.mem0/stack.env" | head -n1)"
        [ -z "$USER_ID" ] || echo "    tenant inherited from ~/.mem0/stack.env: $USER_ID"
    fi
    [ -n "$USER_ID" ] || USER_ID="${USER:-$(id -un)}"
fi
# v1.23.2: the SAME rule for every other optional flag that lands in stack.env or the drop-in.
# The tenant was only the first flag caught: a re-run without --embed-model reverted the embed
# model to the stock name — the D13 wrong-conversion defect (every search scored noise while
# /health/deep stayed green) re-created by the installer itself; an omitted --eval-root silently
# dropped the drift canary, an omitted --zfs-dataset the pool-usage check, an omitted
# --pcloud-dir a custom mirror path. Explicit flag > stack.env > default.
inherit_from_stack_env() {  # $1 = variable, $2 = stack.env key, $3 = flag (for the message)
    local prev="" setflag="SET_$1"
    # v1.23.5: an EXPLICIT empty value ("--eval-root ''") clears the inherited value instead of
    # inheriting it; inherit applies only to flags that were not given at all.
    if [ "${!setflag:-0}" = 1 ]; then
        [ -n "${!1}" ] || echo "    $3 cleared (explicit empty value; not inherited)"
        return 0
    fi
    [ -z "${!1}" ] || return 0
    [ -f "$HOME/.mem0/stack.env" ] && prev="$(sed -n "s/^$2=//p" "$HOME/.mem0/stack.env" | head -n1)"
    [ -n "$prev" ] || return 0
    printf -v "$1" '%s' "$prev"
    echo "    $3 inherited from ~/.mem0/stack.env: $prev"
}
# The embedding space comes BEFORE the alias: the key the alias is recorded under depends on it.
# One stack.env value ('' when absent), read the way the inherit reads it.
stack_env_value() { [ -f "$HOME/.mem0/stack.env" ] && sed -n "s/^$1=//p" "$HOME/.mem0/stack.env" | head -n1 | tr -d '\r'; return 0; }
# A store already on the box: a receipt from an earlier install, or Qdrant collections on disk (a
# restored data dir with no stack.env yet). "Fresh" means neither.
store_exists() {
    [ -f "$HOME/.mem0/stack.env" ] && return 0
    [ -n "$(ls -A "$QDRANT_DIR/storage/collections" 2>/dev/null)" ]
}
RECORDED_PROFILE="$(stack_env_value MEM0_EMBED_PROFILE)"
inherit_from_stack_env EMBED_PROFILE MEM0_EMBED_PROFILE --embed-profile
PROFILE_BASIS="flag or receipt"
if [ -z "$EMBED_PROFILE" ]; then
    if store_exists; then
        EMBED_PROFILE="$(ep_legacy_profile)" || fail "cannot read the legacy embedding profile from mem0-server/embedder_profile.py"
        PROFILE_BASIS="existing store, no recorded profile"
    else
        EMBED_PROFILE="$(ep_fresh_profile)" || fail "cannot read the default embedding profile from mem0-server/embedder_profile.py"
        PROFILE_BASIS="fresh install"
    fi
fi
# An unknown name is refused here (embedder_profile.get exits with the list of known ones).
ep_field "$EMBED_PROFILE" name >/dev/null || fail "--embed-profile '$EMBED_PROFILE' is not a known embedding profile (see mem0-server/embedder_profile.py)"
LEGACY_PROFILE="$(ep_legacy_profile)" || fail "cannot read the legacy embedding profile"
# The alias is recorded under the variable embedder_profile reads for the profile: the unscoped
# MEM0_EMBED_MODEL predates profiles and counts for the legacy space only (embedder_profile.embed_model),
# every other profile has its own MEM0_EMBED_MODEL_<PROFILE>.
if [ "$EMBED_PROFILE" = "$LEGACY_PROFILE" ]; then EMBED_MODEL_KEY=MEM0_EMBED_MODEL; else EMBED_MODEL_KEY="$(ep_env_key "$EMBED_PROFILE")"; fi
inherit_from_stack_env EMBED_MODEL "$EMBED_MODEL_KEY" --embed-model
inherit_from_stack_env EVAL_ROOT   MEM0_EVAL_ROOT   --eval-root
inherit_from_stack_env PCLOUD_DIR  MEM0_PCLOUD_DIR  --pcloud-dir
inherit_from_stack_env ZFS_DATASET MEM0_ZFS_DATASET --zfs-dataset
inherit_from_stack_env AMS_CHECKOUT MEM0_AMS_CHECKOUT --ams-checkout
inherit_from_stack_env AMS_HUB      MEM0_AMS_HUB      --ams-hub
inherit_from_stack_env WIKI_SOURCES  MEM0_WIKI_SOURCES  --wiki-sources
inherit_from_stack_env WIKI_PULL_KEY MEM0_WIKI_PULL_KEY --wiki-pull-key
inherit_from_stack_env JUDGE_PROVIDER MEM0_JUDGE_PROVIDER --judge-provider
inherit_from_stack_env ANTHROPIC_WORKSPACE_ID MEM0_ANTHROPIC_WORKSPACE_ID --anthropic-workspace-id
case "$JUDGE_PROVIDER" in
    ""|codex|anthropic) ;;
    *) fail "--judge-provider must be codex or anthropic, got '$JUDGE_PROVIDER'" ;;
esac
# a box installed before v1.23.2 carries the dataset only in the rendered drop-in
if [ -z "$ZFS_DATASET" ] && [ "$SET_ZFS_DATASET" != 1 ] && [ -f "$SYSTEMD_USER_DIR/mem0.service.d/native.conf" ]; then
    ZFS_DATASET="$(sed -n 's/^Environment=MEM0_ZFS_DATASET=//p' "$SYSTEMD_USER_DIR/mem0.service.d/native.conf" | head -n1)"
    [ -z "$ZFS_DATASET" ] || echo "    --zfs-dataset inherited from the installed drop-in: $ZFS_DATASET"
fi
[ -n "$EMBED_MODEL" ] || EMBED_MODEL="$(ep_field "$EMBED_PROFILE" model)" || fail "cannot read the model alias of profile $EMBED_PROFILE"
# What the drop-in sets must select exactly this alias through embedder_profile (a scoped key already
# in stack.env, say, would outrank the variable we write and bind the server to another file).
bound_alias="$( export MEM0_EMBED_PROFILE="$EMBED_PROFILE"; export "$EMBED_MODEL_KEY=$EMBED_MODEL"; ep_alias "$EMBED_PROFILE" )" || bound_alias=""
[ "$bound_alias" = "$EMBED_MODEL" ] || fail "embedder_profile resolves profile $EMBED_PROFILE to '${bound_alias:-nothing}', not '$EMBED_MODEL' ($EMBED_MODEL_KEY): another alias override outranks it; remove it from ~/.mem0/stack.env"
echo "    embed profile: $EMBED_PROFILE ($PROFILE_BASIS); llama-swap alias: $EMBED_MODEL"
# 1.31.1: the wiki list is stored comma-separated whatever the flag or an older receipt used
# (a space-separated receipt line is exactly what broke `. stack.env`), so re-runs converge.
[ -z "$WIKI_SOURCES" ] || WIKI_SOURCES="$(stack_env_list "$WIKI_SOURCES")"
[[ "$USER_ID" =~ ^[A-Za-z0-9._-]+$ ]] || fail "--user-id must be a plain tenant name (letters, digits, . _ -), got '$USER_ID'"
[ -z "$EVAL_ROOT" ] || [ -f "$EVAL_ROOT/eval/retrieval-drift/retrieval_drift.py" ] || fail "--eval-root $EVAL_ROOT has no eval/retrieval-drift/retrieval_drift.py"
# The receipt this install will write, resolved ONCE and checked BEFORE anything is touched:
# a value that is not a plain token (whitespace, $ ` ~ ; | & quotes ...) would be misread by
# at least one class of stack.env reader, so the install refuses instead (install/stack-env.sh).
STACK_ENV_ARGS=(MEM0_WSL_USER="$USER_ID" MEM0_WIN_USER= MEM0_DISTRO=native MEM0_HOST_KIND=native
                MEM0_REPO_ROOT_WSL="$REPO_ROOT" MEM0_BIND="$BIND_IP" MEM0_ROLE=brain
                MEM0_SECRETS_DIR="$SECRETS_DIR" MEM0_EMBED_PROFILE="$EMBED_PROFILE" "$EMBED_MODEL_KEY=$EMBED_MODEL")
[ -z "$EVAL_ROOT" ] || STACK_ENV_ARGS+=(MEM0_EVAL_ROOT="$EVAL_ROOT")
[ -z "$PCLOUD_DIR" ] || STACK_ENV_ARGS+=(MEM0_PCLOUD_DIR="$PCLOUD_DIR")
# v1.23.2: recorded so a re-run can inherit it (the drop-in alone is not a receipt)
[ -z "$ZFS_DATASET" ] || STACK_ENV_ARGS+=(MEM0_ZFS_DATASET="$ZFS_DATASET")
# Same inherit rule for the store hub's checkout and remote.
[ -z "$AMS_CHECKOUT" ] || STACK_ENV_ARGS+=(MEM0_AMS_CHECKOUT="$AMS_CHECKOUT")
[ -z "$AMS_HUB" ] || STACK_ENV_ARGS+=(MEM0_AMS_HUB="$AMS_HUB")
# The producer (the dream's store-judge phase) reads BOTH from here: its own unit carries
# the credentials and the transport but not the store variables, so an environment-only
# lookup skipped the phase every night and no plan was ever written.
[ -z "$AMS_CHECKOUT" ] || STACK_ENV_ARGS+=(MEM0_AMS_STORE_BIN=/usr/local/bin/ams-store)
# The wiki-index step reads both from here (docs/systems/wiki-index.md).
[ -z "$WIKI_SOURCES" ] || STACK_ENV_ARGS+=(MEM0_WIKI_SOURCES="$WIKI_SOURCES")
[ -z "$WIKI_PULL_KEY" ] || STACK_ENV_ARGS+=(MEM0_WIKI_PULL_KEY="$WIKI_PULL_KEY")
# The judge reads both from here (mem0-server/anthropic_judge.py: environment first, then this file),
# so no unit needs an Environment= line for them. Nothing recorded and no flag means Codex.
[ -z "$JUDGE_PROVIDER" ] || STACK_ENV_ARGS+=(MEM0_JUDGE_PROVIDER="$JUDGE_PROVIDER")
[ -z "$ANTHROPIC_WORKSPACE_ID" ] || STACK_ENV_ARGS+=(MEM0_ANTHROPIC_WORKSPACE_ID="$ANTHROPIC_WORKSPACE_ID")
# 1.31.3: operator-owned keys (install/stack-env.sh STACK_ENV_OPERATOR_KEYS) have no flag, so
# they are carried over from the existing receipt or a re-run deletes them. Nothing on the brain
# reads MEM0_BRAIN_SSH today (wiki-index.sh is the replica's wrapper), but this re-run is the
# native brain's only deploy path (deploy.sh refuses a native host), and a deploy must never
# drop a line the operator wrote.
# --promotion-gate-mode is the one operator key with a flag: given (even empty, which drops the
# line), it replaces the recorded value, so the carry skips that key and it is written once.
# The profile and the active alias are written from the values above; the carry keeps every OTHER
# embedding-space key (the alias of the space this store is not in is what a rollback needs).
# The judge provider and its workspace id are written above from the flag or the recorded value, so
# the carry skips them too; the model and spend-cap keys have no flag and ride the carry.
CARRY_SKIP=(MEM0_EMBED_PROFILE "$EMBED_MODEL_KEY" MEM0_JUDGE_PROVIDER MEM0_ANTHROPIC_WORKSPACE_ID)
if [ "$SET_PROMOTION_GATE_MODE" = 1 ]; then
    CARRY_SKIP+=(MEM0_PROMOTION_GATE_MODE)
    case "$PROMOTION_GATE_MODE" in
        shadow|enforce) STACK_ENV_ARGS+=(MEM0_PROMOTION_GATE_MODE="$PROMOTION_GATE_MODE") ;;
        "") echo "    --promotion-gate-mode cleared (explicit empty value; not inherited)" ;;
        *) fail "--promotion-gate-mode must be shadow or enforce, got '$PROMOTION_GATE_MODE'" ;;
    esac
fi
mapfile -t STACK_ENV_CARRY < <(stack_env_carry "$HOME/.mem0/stack.env" ${CARRY_SKIP[@]+"${CARRY_SKIP[@]}"})
for kv in "${STACK_ENV_CARRY[@]}"; do echo "    ${kv%%=*} carried over from ~/.mem0/stack.env: ${kv#*=}"; done
STACK_ENV_ARGS+=("${STACK_ENV_CARRY[@]}")
for kv in "${STACK_ENV_ARGS[@]}"; do
    stack_env_check "${kv%%=*}" "${kv#*=}" || fail "refusing to install: ~/.mem0/stack.env must parse the same for bash, sed and Python (fix the value above)"
done
[ -f "$WSL_INSTALLER" ] || fail "missing $WSL_INSTALLER (run from a repo checkout)"
MEM0_MODULES="$(grep -E '^MEM0_MODULES=' "$WSL_INSTALLER" | head -1 | sed -E 's/^MEM0_MODULES="(.*)"$/\1/')"
QDRANT_VERSION="$(grep -E '^QDRANT_VERSION=' "$WSL_INSTALLER" | head -1 | cut -d= -f2 | tr -d '[:space:]')"
PIP_SPECS="$(grep -E "pip install --quiet 'mem0ai" "$WSL_INSTALLER" | head -1 | sed -E "s/^.*pip install --quiet //")"
[ -n "$MEM0_MODULES" ] && [ -n "$QDRANT_VERSION" ] && [ -n "$PIP_SPECS" ] || fail "could not read MEM0_MODULES / QDRANT_VERSION / the mem0 pip line from $WSL_INSTALLER"
STACK_VERSION="$(tr -d '[:space:]' < "$REPO_ROOT/VERSION")"
UNITS="mem0.service qdrant.service l10-audit.service l10-audit.timer"
for u in "$REPO_ROOT"/systemd/ams-*; do [ -f "$u" ] && UNITS="$UNITS $(basename "$u")"; done
# The store-judge step exists only on the box that HOLDS the hub checkout. Rendering it
# elsewhere would leave __AMS_CHECKOUT__ unresolved (which render_units refuses) and enable a
# nightly step with nothing to judge, so it is dropped from the set instead.
AMS_STORE_JUDGE_UNIT="ams-step-store-judge.service"
if [ -z "$AMS_CHECKOUT" ] || [ -z "$AMS_HUB" ]; then
    UNITS="$(printf '%s\n' $UNITS | grep -vx "$AMS_STORE_JUDGE_UNIT" | tr '\n' ' ')"
fi
# Same rule for the wiki index: the step exists only where a wiki source is configured
# (docs/systems/wiki-index.md); rendered without one it would fail loudly every night.
WIKI_INDEX_UNIT="ams-step-wiki-index.service"
if [ -z "$WIKI_SOURCES" ]; then
    UNITS="$(printf '%s\n' $UNITS | grep -vx "$WIKI_INDEX_UNIT" | tr '\n' ' ')"
    echo "    --wiki-sources not configured: no wiki-index step"
fi
# ams-nft.service is a SYSTEM unit (the root oneshot that loads the nft belt at boot), installed into
# /etc/systemd/system in step [5]. The systemd/ams-* glob above also rendered it into the USER unit
# dir, where it sat disabled and could never load a firewall table.
NFT_UNIT="ams-nft.service"
UNITS="$(printf '%s\n' $UNITS | grep -vx "$NFT_UNIT" | tr '\n' ' ')"
# The wake-from-sleep and cloud-mirror steps exist only where they can work. Rendered anywhere else they
# would fail every night and turn the health stamp red. A box that already has the unit keeps it. A real
# or dry run decides; --render-only (the test harness) renders the full set.
drop_unit() { UNITS="$(printf '%s\n' $UNITS | grep -vx "$1" | tr '\n' ' ')"; }
if [ -z "$RENDER_ONLY" ]; then
    if [ "${SET_PCLOUD_DIR:-0}" = 1 ] && [ -z "$PCLOUD_DIR" ]; then
        drop_unit ams-step-pcloud-copy.service
        echo "    --pcloud-dir explicitly cleared: no pcloud-copy step"
    elif [ -z "$PCLOUD_DIR" ] && [ ! -d "$HOME/pCloudDrive" ] && [ ! -f "$SYSTEMD_USER_DIR/ams-step-pcloud-copy.service" ]; then
        drop_unit ams-step-pcloud-copy.service
        echo "    --pcloud-dir not configured and no ~/pCloudDrive: no pcloud-copy step (the backup set is not mirrored off-box; pass --pcloud-dir <dir> to add it)"
    fi
    if [ ! -f "$SYSTEMD_USER_DIR/ams-step-rtcwake.service" ] \
       && ! { [ -e /sys/class/rtc/rtc0/wakealarm ] && command -v rtcwake >/dev/null 2>&1 && sudo -n -l rtcwake >/dev/null 2>&1; }; then
        drop_unit ams-step-rtcwake.service
        echo "    no RTC wake alarm, or no passwordless 'sudo rtcwake': no rtcwake step (the box is not woken before the nightly chain)"
    fi
    # The units that judge through the Codex CLI run with CODEX_HOME=<secrets-dir>/codex.
    if [ "$JUDGE_PROVIDER" = anthropic ]; then
        echo "    judge provider: the Claude API (no Codex login is needed)"
    elif ! command -v codex >/dev/null 2>&1; then
        echo "    WARN: the codex CLI is not on PATH: the dream, the weekly contradiction sweep and the weekly retrieval-pairs sweep cannot run their Codex judge, so those steps fail or degrade. Install Node 22+ and run: npm i -g @openai/codex; then sign in: mkdir -p $SECRETS_DIR/codex && CODEX_HOME=$SECRETS_DIR/codex codex login"
    elif [ ! -s "$SECRETS_DIR/codex/auth.json" ]; then
        echo "    WARN: no Codex login under $SECRETS_DIR/codex (the CODEX_HOME of the nightly units): the dream, the weekly contradiction sweep and the weekly retrieval-pairs sweep cannot run their Codex judge, so those steps fail or degrade. Sign in once: mkdir -p $SECRETS_DIR/codex && CODEX_HOME=$SECRETS_DIR/codex codex login"
    fi
fi
# The units that call the LLM judge: the server (the write gate), the dream and the two weekly sweeps.
JUDGE_UNITS="mem0.service ams-step-dream.service ams-step-contradiction-sweep.service ams-step-retrieval-pairs.service"
echo "    stack $STACK_VERSION; bind $BIND_IP; secrets $SECRETS_DIR; tenant $USER_ID; judge provider ${JUDGE_PROVIDER:-codex}"
echo "    units: $UNITS"

# Store hub helpers -----------------------------------------------------------------------------
# The hub remote is given as user@host:repo.git, the one form the remote policy accepts besides
# ssh://. The host is parsed out of it rather than taken as its own flag, so the ssh Match block,
# the sync's --hub-host and the git remote can never name three different machines.
ams_hub_user() { printf '%s' "${AMS_HUB%%@*}"; }
ams_hub_host() { local r="${AMS_HUB#*@}"; printf '%s' "${r%%:*}"; }
ams_hub_repo() { local r="${AMS_HUB#*@}"; printf '%s' "${r#*:}"; }

render_units() {  # $1 = destination dir
    local dst="$1"; mkdir -p "$dst/mem0.service.d"
    for unit in $UNITS; do
        # /home/__WSL_USER__ is the WSL layout, where the Linux user IS the tenant. On a native box
        # they differ (the first live l10-audit run failed 203/EXEC on /home/<tenant>/...), so every
        # home-relative path renders as %h FIRST; the bare sentinel then becomes the tenant id.
        sed -e "s|/home/__WSL_USER__|%h|g" -e "s|__WSL_USER__|$USER_ID|g" -e "s|__WIN_USER__||g" -e "s|__WSL_DISTRO__|native|g" \
            -e "s|__MEM0_BIND__|$BIND_IP|g" -e "s|__REPO_ROOT_WSL__|$REPO_ROOT|g" -e "s|__SECRETS_DIR__|$SECRETS_DIR|g" \
            -e "s|__AMS_CHECKOUT__|$AMS_CHECKOUT|g" -e "s|__AMS_HUB_HOST__|$(ams_hub_host)|g" "$REPO_ROOT/systemd/$unit" > "$dst/$unit"
        # The shared mem0.service keeps its WSL ExecStartPre (the DPAPI fetch) so the WSL install is
        # untouched; a native box must not carry it. The drop-in below supplies the native pre-start.
        sed -i '/dpapi-fetch-key\.sh/d' "$dst/$unit"
        grep -q "__[A-Z_]*__" "$dst/$unit" && fail "unresolved sentinel in $unit"
    done
    sed -e "s|__MEM0_BIND__|$BIND_IP|g" -e "s|__SECRETS_DIR__|$SECRETS_DIR|g" -e "s|__ZFS_DATASET__|$ZFS_DATASET|g" -e "s|__EMBED_MODEL__|$EMBED_MODEL|g" \
        -e "s|__EMBED_PROFILE__|$EMBED_PROFILE|g" -e "s|__EMBED_MODEL_VAR__|$EMBED_MODEL_KEY|g" \
        "$REPO_ROOT/systemd/mem0-native.conf" > "$dst/mem0.service.d/native.conf"
    # no dataset given: the endpoint falls back to the disk usage of the home filesystem
    [ -n "$ZFS_DATASET" ] || sed -i '/^Environment=MEM0_ZFS_DATASET=$/d' "$dst/mem0.service.d/native.conf"
    # The Claude API key reaches a unit as one more credential, in a drop-in of its own, so the unit
    # files are the same for both providers. On the Codex provider no unit may name the credential: a
    # LoadCredentialEncrypted= whose file is absent stops the unit from starting.
    for unit in $JUDGE_UNITS; do
        case " $UNITS " in *" $unit "*) ;; *) continue ;; esac
        if [ "$JUDGE_PROVIDER" = anthropic ]; then
            mkdir -p "$dst/$unit.d"
            sed -e "s|__SECRETS_DIR__|$SECRETS_DIR|g" "$REPO_ROOT/systemd/judge-anthropic.conf" > "$dst/$unit.d/judge-anthropic.conf"
            grep -q "__[A-Z_]*__" "$dst/$unit.d/judge-anthropic.conf" && fail "unresolved sentinel in $unit.d/judge-anthropic.conf"
        elif [ -e "${dst:?}/${unit:?}.d/judge-anthropic.conf" ]; then
            rm -f "${dst:?}/${unit:?}.d/judge-anthropic.conf"
            rmdir "${dst:?}/${unit:?}.d" 2>/dev/null || true
        fi
    done
    # l10-audit runs on its own timer outside the chain and needs the key credential itself.
    mkdir -p "$dst/l10-audit.service.d"
    sed -e "s|__SECRETS_DIR__|$SECRETS_DIR|g" "$REPO_ROOT/systemd/l10-audit-native.conf" > "$dst/l10-audit.service.d/native.conf"
    grep -q "__[A-Z_]*__" "$dst/l10-audit.service.d/native.conf" && fail "unresolved sentinel in l10-audit native.conf"
    grep -q "__[A-Z_]*__" "$dst/mem0.service.d/native.conf" && fail "unresolved sentinel in native.conf"
    local bad
    bad="$(grep -lE '/mnt/c|cmd\.exe|powershell\.exe|dpapi-fetch-key\.sh|/run/WSL' "$dst"/* "$dst"/mem0.service.d/native.conf "$dst"/l10-audit.service.d/native.conf 2>/dev/null || true)"
    [ -z "$bad" ] || fail "a rendered unit still carries a WSL-only line: $bad"
    return 0
}
if [ -n "$RENDER_ONLY" ]; then
    render_units "$RENDER_ONLY"
    # the receipt too (1.31.1), so its shape is testable without an install
    stack_env_write "$RENDER_ONLY/stack.env" "${STACK_ENV_ARGS[@]}" || fail "could not render stack.env"
    echo "    rendered $(find "$RENDER_ONLY" -type f | wc -l) file(s) into $RENDER_ONLY"
    exit 0
fi

if [ "$DRY_RUN" = 0 ]; then
    for t in python3 curl jq systemctl ip systemd-creds; do command -v "$t" >/dev/null || fail "$t is required (Debian/Ubuntu: sudo apt install -y python3 curl jq iproute2 systemd)"; done
    # A symlink into a data volume passes silently. A plain directory, or none yet, is allowed: the install
    # creates what it needs, and the data then lives on the root disk. Not with a ZFS dataset configured:
    # there a missing symlink means the volume is not mounted, and going on would start an empty store on
    # the root disk that diverges from the real one.
    for p in "$HOME/apps/mem0-server" "$HOME/apps/mem0-scripts" "$HOME/qdrant-server" "$HOME/.mem0"; do
        [ -L "$p" ] && continue
        [ -z "$ZFS_DATASET" ] || fail "$p is not a symlink into the data volume, but --zfs-dataset $ZFS_DATASET is configured: is the volume mounted? Restore the symlink (ln -s <volume>/$(basename "$p") $p) and re-run"
        if [ -e "$p" ] && [ ! -d "$p" ]; then fail "$p exists and is not a directory; move it away and re-run"; fi
        if [ ! -e "$p" ]; then
            echo "    WARN: $p does not exist; the install creates it as a plain directory, so its data lives on the root disk. To use a separate volume, make the symlink first: ln -s <volume>/$(basename "$p") $p"
            continue
        fi
        echo "    WARN: $p is a plain directory, not a symlink into a data volume: its data lives on the root disk. To keep it on a separate volume, move the directory there and symlink it back (mv $p <volume>/$(basename "$p"); ln -s <volume>/$(basename "$p") $p), then re-run."
    done
    ip -4 -o addr show | grep -q " inet ${BIND_IP}/" || fail "$BIND_IP is not present on any interface. Start tailscale (sudo tailscale up) and take the address from: tailscale ip -4"
    # the body first, then the match: `curl | grep -q` under pipefail can read a served alias as missing
    models_json="$(curl -sf -m 5 http://127.0.0.1:11436/v1/models || true)"
    printf '%s' "$models_json" | grep -q "\"$EMBED_MODEL\"" || fail "llama-swap on :11436 does not list the embed model '$EMBED_MODEL' (profile $EMBED_PROFILE; --embed-model). Set llama-swap up per install/llama-swap-setup.md; check with: curl -s http://127.0.0.1:11436/v1/models. EmbeddingGemma-2 needs llama.cpp b11452 or later (the gemma-embedding2 architecture) and the entries install/1-wsl-services.sh prints"
    # Rebinding an existing store to another space: mem0 CREATES an absent collection empty and then
    # writes into it, so the new space must already hold the store (scripts/wsl/embedder-migrate.py).
    PREV_PROFILE="$RECORDED_PROFILE"
    if [ -z "$PREV_PROFILE" ] && store_exists; then PREV_PROFILE="$LEGACY_PROFILE"; fi
    if [ -n "$PREV_PROFILE" ] && [ "$PREV_PROFILE" != "$EMBED_PROFILE" ]; then
        new_mem="$(ep_py 'print(ep.collection("memories", ep.get(sys.argv[1])))' "$EMBED_PROFILE")" || fail "cannot read the collections of profile $EMBED_PROFILE"
        # 1.35.1: ep.collection() honours a MEM0_QDRANT_COLLECTION / MEM0_COLLECTION pin, and a pin on the old
        # space's collection would pass the points check below while mem0 keeps searching the old vectors with
        # the new model (both 768-d, nothing errors). A profile change binds the new space's own collection.
        own_mem="$(ep_py 'print(ep.get(sys.argv[1]).memories)' "$EMBED_PROFILE")" || fail "cannot read the collections of profile $EMBED_PROFILE"
        [ "$new_mem" = "$own_mem" ] || fail "profile change $PREV_PROFILE -> $EMBED_PROFILE: MEM0_QDRANT_COLLECTION / MEM0_COLLECTION pins the memories collection to '$new_mem', not $EMBED_PROFILE's own '$own_mem'. Remove that line from ~/.mem0/stack.env (or set it to '$own_mem') and re-run"
        # The episodes collection is bound the same way (MEM0_EPISODES_COLLECTION), and a pin on the old space's
        # keeps the raw-trace fallback searching the old vectors with the new model.
        new_epi="$(ep_py 'print(ep.collection("episodes", ep.get(sys.argv[1])))' "$EMBED_PROFILE")" || fail "cannot read the collections of profile $EMBED_PROFILE"
        own_epi="$(ep_py 'print(ep.get(sys.argv[1]).episodes)' "$EMBED_PROFILE")" || fail "cannot read the collections of profile $EMBED_PROFILE"
        [ "$new_epi" = "$own_epi" ] || fail "profile change $PREV_PROFILE -> $EMBED_PROFILE: MEM0_EPISODES_COLLECTION pins the episodes collection to '$new_epi', not $EMBED_PROFILE's own '$own_epi'. Remove that line from ~/.mem0/stack.env (or set it to '$own_epi') and re-run"
        new_pts="$(curl -sf -m 10 "http://127.0.0.1:6333/collections/$new_mem" | jq -r '.result.points_count // 0' 2>/dev/null || echo 0)"
        [ "${new_pts:-0}" -gt 0 ] || fail "profile change $PREV_PROFILE -> $EMBED_PROFILE: collection '$new_mem' holds no points (or Qdrant is down). Build the new space first with scripts/wsl/embedder-migrate.py; binding mem0 to an empty collection starts a second, empty store"
        echo "    profile change $PREV_PROFILE -> $EMBED_PROFILE: '$new_mem' holds $new_pts points"
    fi
    # The same rule judged from the store itself, whatever stack.env records (a hand edit can make the
    # recorded profile equal the new one): never bind an existing store to an empty space while another
    # space's memories collection holds its points.
    if store_exists; then
        eff_mem="$(ep_py 'print(ep.collection("memories", ep.get(sys.argv[1])))' "$EMBED_PROFILE")" || fail "cannot read the collections of profile $EMBED_PROFILE"
        eff_pts="$(curl -sf -m 10 "http://127.0.0.1:6333/collections/$eff_mem" | jq -r '.result.points_count // 0' 2>/dev/null || echo 0)"
        if [ "${eff_pts:-0}" -eq 0 ]; then
            for other in $(ep_py 'print(" ".join(n for n in ep.PROFILES if n != sys.argv[1]))' "$EMBED_PROFILE"); do
                o_mem="$(ep_py 'print(ep.collection("memories", ep.get(sys.argv[1])))' "$other")" || continue
                o_pts="$(curl -sf -m 10 "http://127.0.0.1:6333/collections/$o_mem" | jq -r '.result.points_count // 0' 2>/dev/null || echo 0)"
                [ "${o_pts:-0}" -gt 0 ] && fail "profile $EMBED_PROFILE binds mem0 to '$eff_mem', which holds no points, while '$o_mem' (profile $other) holds $o_pts: build the space first (scripts/wsl/embedder-migrate.py) or keep --embed-profile $other"
            done
        fi
    fi
fi

# 1.32.5: the SERVICE key (ams-service-key) proves a server-side job label (the dream's and the
# sweep's) to the server; without it every such label is refused. Unlike the two keys above it is
# regenerable — only this box's units and the server hold it, nothing outside needs a copy — so
# the installer makes it when it is missing. The plaintext only crosses a pipe into systemd-creds,
# bound to this host's TPM like the others; it never lands on disk. A present key is kept.
# Once mem0.service carries LoadCredentialEncrypted=ams-service-key, a .cred that is missing OR does
# not decrypt on this host (one restored from another box's backup) stops the unit from starting
# at all, so the test is a real decrypt, not a file check; a key that fails it is set aside (never
# deleted) and replaced.
SERVICE_CRED="$SECRETS_DIR/ams-service-key.cred"
svc_cred_decrypts() { systemd-creds --user decrypt --name=ams-service-key "$1" - >/dev/null 2>&1; }
# The decrypt probe is read-only, so the dry run runs it too and reports what it found.
if [ -s "$SERVICE_CRED" ] && command -v systemd-creds >/dev/null && svc_cred_decrypts "$SERVICE_CRED"; then
    echo "    service key: $SERVICE_CRED present and decrypts on this host (kept)"
elif [ "$DRY_RUN" = 1 ] && [ -s "$SERVICE_CRED" ] && ! command -v systemd-creds >/dev/null; then
    echo "    [dry-run] service key: $SERVICE_CRED present; no systemd-creds here to probe it"
elif plan "generate $SERVICE_CRED (32 random bytes -> systemd-creds --user encrypt --with-key=host+tpm2 --name=ams-service-key)$([ -e "$SERVICE_CRED" ] && echo "; the present file does NOT decrypt on this host and would be set aside")"; then :; else
    # Make and prove the NEW key first; only then move a non-decrypting old one aside. A failure on
    # the way leaves the old file exactly where it was, so a later mem0 restart is no worse off.
    ( umask 077
      python3 -c 'import secrets; print(secrets.token_hex(32))' \
        | systemd-creds --user encrypt --with-key=host+tpm2 --name=ams-service-key - "$SERVICE_CRED.tmp" ) \
        || { rm -f "$SERVICE_CRED.tmp"; fail "could not create $SERVICE_CRED: systemd-creds --user encrypt --with-key=host+tpm2 failed; the existing file, if any, is untouched. It needs systemd >= 256 (check: systemctl --version), a TPM2 (check: systemd-creds has-tpm2) and access to it for this user (check: ls -l /dev/tpmrm0; if it is group-owned, add yourself: sudo usermod -aG tss \$USER, then log in again). Fix that and re-run"; }
    svc_cred_decrypts "$SERVICE_CRED.tmp" || { rm -f "$SERVICE_CRED.tmp"; fail "systemd-creds wrote $SERVICE_CRED.tmp but it does not decrypt; the existing file, if any, is untouched"; }
    if [ -e "$SERVICE_CRED" ]; then
        aside="$SERVICE_CRED.undecryptable-$(date -u +%Y%m%dT%H%M%SZ)"
        mv -f "$SERVICE_CRED" "$aside"
        echo "    service key: $SERVICE_CRED did not decrypt on this host; set aside as $aside"
    fi
    mv -f "$SERVICE_CRED.tmp" "$SERVICE_CRED"
    echo "    service key: generated $SERVICE_CRED"
fi

# The Claude API key of the judge provider. Unlike the service key it cannot be made here: the
# operator issues it. The test is a real decrypt, because every unit that judges loads the
# credential and a unit whose credential does not decrypt on this host does not start. It runs
# before anything is written, so a refusal leaves the box as it was.
ANTHROPIC_CRED="$SECRETS_DIR/ams-anthropic-key.cred"
if [ "$JUDGE_PROVIDER" = anthropic ]; then
    anthropic_cred_help="Store the key with no plaintext copy on this box (paste the key, press Enter, then Ctrl-D):
    systemd-creds --user encrypt --with-key=host+tpm2 --name=ams-anthropic-key - $ANTHROPIC_CRED"
    if [ ! -s "$ANTHROPIC_CRED" ]; then
        fail "--judge-provider anthropic needs the Claude API key as a systemd credential, and $ANTHROPIC_CRED is missing. $anthropic_cred_help"
    elif ! command -v systemd-creds >/dev/null; then
        [ "$DRY_RUN" = 1 ] || fail "systemd-creds is required to check $ANTHROPIC_CRED"
        echo "    [dry-run] Claude API key: $ANTHROPIC_CRED present; no systemd-creds here to probe it"
    elif systemd-creds --user decrypt --name=ams-anthropic-key "$ANTHROPIC_CRED" - >/dev/null 2>&1; then
        echo "    Claude API key: $ANTHROPIC_CRED present and decrypts on this host"
    else
        fail "$ANTHROPIC_CRED does not decrypt on this host (a file made on another box never does). Replace it. $anthropic_cred_help"
    fi
fi

# ---------------------------------------------------------------- 1. role + receipts
say "[1] role=brain, stack.env (MEM0_HOST_KIND=native), authority-url"
if plan "write $MEM0_DIR/role=brain, stack.env, authority-url=http://$BIND_IP:18791"; then :; else
    mkdir -p "$MEM0_DIR"; umask 077
    printf 'brain\n' > "$MEM0_DIR/role"
    stack_env_write "$MEM0_DIR/stack.env" "${STACK_ENV_ARGS[@]}" || fail "could not write $MEM0_DIR/stack.env"
    printf 'http://%s:18791\n' "$BIND_IP" > "$MEM0_DIR/authority-url"
    umask 022; echo "    written"
fi

# ---------------------------------------------------------------- 2. python 3.12 via uv
say "[2] python 3.12 (uv-managed)"
SERVER_PY=""
if plan "uv python install 3.12; uv python find 3.12"; then SERVER_PY="<uv python3.12>"; else
    if [ ! -x "$UV" ]; then
        curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null
        UV="$HOME/.local/bin/uv"
    fi
    "$UV" python install 3.12 >/dev/null
    SERVER_PY="$("$UV" python find 3.12)"
fi
echo "    server python: $SERVER_PY"

# ---------------------------------------------------------------- 3. qdrant
say "[3] qdrant $QDRANT_VERSION at $QDRANT_DIR (127.0.0.1:6333)"
qdrant_fs_ok() { case "$(stat -f -c %T "$1" 2>/dev/null)" in ext2/ext3|ext4|xfs|btrfs|tmpfs|zfs) return 0 ;; esac; return 1; }
if plan "download qdrant, write config.yaml (127.0.0.1:6333)"; then :; else
    mkdir -p "$QDRANT_DIR/config" "$QDRANT_DIR/storage" "$QDRANT_DIR/snapshots"
    qdrant_fs_ok "$QDRANT_DIR/storage" || fail "qdrant storage is on $(stat -f -c %T "$QDRANT_DIR/storage"); accepted: ext4/xfs/btrfs/tmpfs/zfs"
    if [ ! -x "$QDRANT_DIR/qdrant" ]; then
        curl -fsSL -o /tmp/qdrant.tar.gz "https://github.com/qdrant/qdrant/releases/download/v${QDRANT_VERSION}/qdrant-x86_64-unknown-linux-gnu.tar.gz"
        tar -xzf /tmp/qdrant.tar.gz -C "$QDRANT_DIR"; rm -f /tmp/qdrant.tar.gz; chmod +x "$QDRANT_DIR/qdrant"
    fi
    cat > "$QDRANT_DIR/config/config.yaml" <<YAML
storage:
  storage_path: $QDRANT_DIR/storage
  snapshots_path: $QDRANT_DIR/snapshots
service:
  host: 127.0.0.1
  http_port: 6333
log_level: INFO
YAML
    echo "    $("$QDRANT_DIR/qdrant" --version 2>/dev/null | head -1)"
fi

# ---------------------------------------------------------------- 4. mem0 server
say "[4] mem0 server at $MEM0_APP"
if plan "venv with $SERVER_PY; pip install $PIP_SPECS; deploy $(echo "$MEM0_MODULES" | wc -w) modules; warm BM25"; then :; else
    mkdir -p "$MEM0_APP"
    for mod in $MEM0_MODULES; do cp "$REPO_ROOT/mem0-server/$mod" "$MEM0_APP/$mod"; done
    # Stamp the release beside app.py (see linux-replica.sh: a runtime that cannot say which
    # release it runs is how a missed deploy step hides).
    cp "$REPO_ROOT/VERSION" "$MEM0_APP/VERSION"
    # (The release sha stamp, DEPLOYED_SHA, is written once by deploy_stamp_write further down.)
    [ -x "$MEM0_APP/.venv/bin/python" ] || "$SERVER_PY" -m venv "$MEM0_APP/.venv"
    "$MEM0_APP/.venv/bin/pip" install --quiet --disable-pip-version-check --upgrade pip
    eval "\"$MEM0_APP/.venv/bin/pip\" install --quiet --disable-pip-version-check $PIP_SPECS"
    export FASTEMBED_CACHE_PATH="${FASTEMBED_CACHE_PATH:-$HOME/.cache/fastembed}"; mkdir -p "$FASTEMBED_CACHE_PATH"
    "$MEM0_APP/.venv/bin/python" - <<'PYEOF' || fail "server post-conditions not satisfied (fastmcp importable, fastembed BM25 encoder loadable)"
from fastmcp import FastMCP  # noqa: F401
from fastembed import SparseTextEmbedding
SparseTextEmbedding(model_name="Qdrant/bm25")
print("    server deps OK; BM25 cache warm")
PYEOF
fi

# ---------------------------------------------------------------- 5. units + scripts
# ---------------------------------------------------------------- 4b. store binary + hub checkout
# Ordered BEFORE the units on purpose (the Windows installer's rule): the chain step must never be
# enabled on a box where the binary or the checkout it judges is missing.
say "[4b] store binary + hub checkout"
ams_install_binary() {
    local tag="v$STACK_VERSION" asset="ams-store-linux-amd64" dest="/usr/local/bin/ams-store"
    local src="" want="" have="" sums="" cleanup=""
    if [ -n "$AMS_BINARY" ]; then
        [ -r "$AMS_BINARY" ] || fail "--ams-store-binary $AMS_BINARY is not readable"
        src="$AMS_BINARY"
        if [ -n "$AMS_SUMS" ]; then
            [ -r "$AMS_SUMS" ] || fail "--ams-store-sums $AMS_SUMS is not readable"
            want="$(awk -v a="$asset" '{ n=$2; sub(/^\*/,"",n); if (n==a) print $1 }' "$AMS_SUMS" | head -n1)"
            [ -n "$want" ] || fail "--ams-store-sums has no entry for $asset"
        else
            echo "    WARN: --ams-store-binary without --ams-store-sums: the drop is installed UNVERIFIED"
        fi
    else
        local base="https://github.com/$AMS_RELEASE_REPO/releases/download/$tag"
        sums="$(mktemp)"; src="$(mktemp)"; cleanup="$sums $src"
        curl -fsSL -o "$sums" "$base/SHA256SUMS" \
            || fail "cannot fetch $base/SHA256SUMS; pass --ams-store-binary <file> --ams-store-sums <file> for an offline drop"
        want="$(awk -v a="$asset" '{ n=$2; sub(/^\*/,"",n); if (n==a) print $1 }' "$sums" | head -n1)"
        [ -n "$want" ] || fail "release $tag: SHA256SUMS has no entry for $asset"
        if [ -x "$dest" ] && [ "$(sha256sum "$dest" | awk '{print $1}')" = "$want" ]; then
            echo "    ams-store already current ($("$dest" --version 2>/dev/null | head -n1))"
            rm -f $cleanup; return 0
        fi
        curl -fsSL -o "$src" "$base/$asset" || fail "cannot fetch $base/$asset"
    fi
    have="$(sha256sum "$src" | awk '{print $1}')"
    if [ -n "$want" ] && [ "$have" != "$want" ]; then
        [ -z "$cleanup" ] || rm -f $cleanup
        fail "checksum mismatch for $asset ($tag): SHA256SUMS says $want, the file is $have - not installed"
    fi
    sudo -n install -m 0755 "$src" "$dest" || { [ -z "$cleanup" ] || rm -f $cleanup; fail "sudo -n install to $dest failed (passwordless sudo is required, or install it by hand)"; }
    [ -z "$cleanup" ] || rm -f $cleanup
    echo "    installed: $("$dest" --version 2>/dev/null | head -n1) (sha256 ${have:0:12}...)"
}

ams_ssh_block() {  # $1 = hub host, $2 = hub user
    local cfg="$HOME/.ssh/config" begin="# >>> ams-store hub (managed by linux-authority.sh)" end="# <<< ams-store hub"
    mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"; touch "$cfg"; chmod 600 "$cfg"
    if grep -qF "$begin" "$cfg"; then
        awk -v b="$begin" -v e="$end" 'index($0,b){skip=1} !skip{print} index($0,e){skip=0}' "$cfg" > "$cfg.ams.tmp"
        mv "$cfg.ams.tmp" "$cfg"; chmod 600 "$cfg"
    fi
    printf '\n%s\nMatch host %s user %s\n    IdentityFile ~/.ssh/id_ed25519_ams_hub\n    IdentitiesOnly yes\n%s\n' \
        "$begin" "$1" "$2" "$end" >> "$cfg"
}

ams_setup_checkout() {
    local root="$AMS_CHECKOUT" host user repo proj state
    host="$(ams_hub_host)"; user="$(ams_hub_user)"; repo="$(ams_hub_repo)"
    [ -n "$host" ] && [ -n "$user" ] && [ -n "$repo" ] || fail "--ams-hub must be user@host:repo.git, got '$AMS_HUB'"
    case "$host" in *.*) fail "--ams-hub host '$host' is dotted; reach is the tailnet MagicDNS name only" ;; esac
    proj="$root/projects"; state="$root/state"
    mkdir -p "$proj" "$state"
    # The role file is what makes judge-apply willing to run here at all; a PC stays roleless.
    printf 'hub\n' > "$state/role"
    ams_ssh_block "$host" "$user"
    # The binary pins UserKnownHostsFile=<state>/known_hosts with StrictHostKeyChecking=yes, so
    # an unseeded checkout fails every sync silently. Seed it from the user's known_hosts, and
    # refuse loudly rather than leave a chain step that can only fail.
    if ssh-keygen -F "$host" -f "$HOME/.ssh/known_hosts" 2>/dev/null | grep -v '^#' > "$state/known_hosts"; then :; fi
    [ -s "$state/known_hosts" ] || fail "the hub's host key is not in ~/.ssh/known_hosts (accept it once: ssh $user@$host) - the checkout is not usable without it"
    [ -r "$HOME/.ssh/id_ed25519_ams_hub" ] || fail "the hub identity key ~/.ssh/id_ed25519_ams_hub is absent (provision this box's key on the hub first)"
    if [ ! -f "$state/history.git/HEAD" ]; then
        git --git-dir "$state/history.git" --work-tree "$proj" init -q -b main
        echo "    history repo created at $state/history.git (branch main)"
    fi
    local want="$user@$host:$repo" have
    have="$(git --git-dir "$state/history.git" --work-tree "$proj" remote get-url hub 2>/dev/null || true)"
    # Exactly one remote, named hub: any other makes every sync refuse with exit 3.
    for r in $(git --git-dir "$state/history.git" --work-tree "$proj" remote 2>/dev/null); do
        [ "$r" = hub ] || { git --git-dir "$state/history.git" --work-tree "$proj" remote remove "$r"; echo "    removed remote '$r' (the remote policy allows only hub)"; }
    done
    if [ -z "$have" ]; then
        git --git-dir "$state/history.git" --work-tree "$proj" remote add hub "$want"
    elif [ "$have" != "$want" ]; then
        git --git-dir "$state/history.git" --work-tree "$proj" remote set-url hub "$want"
    fi
    echo "    checkout $root ready (role=hub, remote hub=$want, known_hosts seeded)"
}

if [ -z "$AMS_CHECKOUT" ] || [ -z "$AMS_HUB" ]; then
    echo "    --ams-checkout/--ams-hub not configured: no store binary, no checkout, no store-judge step"
elif plan "install /usr/local/bin/ams-store (v$STACK_VERSION) and prepare the hub checkout at $AMS_CHECKOUT"; then :; else
    ams_install_binary
    ams_setup_checkout
fi

say "[5] units (native drop-in; no per-job timers) + maintenance scripts"
if plan "render $UNITS + mem0.service.d/native.conf into $SYSTEMD_USER_DIR; deploy scripts/wsl/*.{py,sh} to $SCRIPTS_DIR"; then :; else
    mkdir -p "$SYSTEMD_USER_DIR" "$SCRIPTS_DIR"
    render_units "$SYSTEMD_USER_DIR"
    if [ -f "$SYSTEMD_USER_DIR/$NFT_UNIT" ]; then   # the copy earlier installs left behind
        rm -f "$SYSTEMD_USER_DIR/$NFT_UNIT"
        echo "    removed the stale user-unit copy of $NFT_UNIT (it is a system unit)"
    fi
    for f in "$REPO_ROOT"/scripts/wsl/*.py "$REPO_ROOT"/scripts/wsl/*.sh; do
        [ -f "$f" ] || continue
        tr -d "\r" < "$f" > "$SCRIPTS_DIR/$(basename "$f")"
    done
    chmod +x "$SCRIPTS_DIR"/*.sh
    cp "$REPO_ROOT/scripts/wsl/l10-audit.py" "$MEM0_DIR/l10-audit.py"
    # The store-judge phase validates the nightly plan against this schema BEFORE writing it and
    # refuses to write when the schema is absent - so the schema must travel WITH the scripts.
    # It lives under docs/ rather than scripts/wsl/ (it is the published contract, generated from
    # the Go types), so the glob above does not carry it: measured on the authority after the
    # first install, `validate_plan` returned "the judge-plan schema is not deployed beside this
    # script" and no plan would ever have been written.
    cp "$REPO_ROOT/docs/schemas/judge-plan.schema.json" "$SCRIPTS_DIR/judge-plan.schema.json"
    # The release sha, beside the app's VERSION and beside the scripts: stack-backup-manifest.sh runs
    # from here and the tree has no .git, so its git_sha reads this stamp (it was "unknown").
    deploy_stamp_write "$REPO_ROOT" "$MEM0_APP" "$SCRIPTS_DIR"
    systemctl --user daemon-reload
    # One chain: any per-job timer a previous install enabled is turned off, never deleted.
    for t in decay-scan stack-backup goals-stale-sweep contradiction-sweep retrieval-pairs episodic-reconcile goal-recurrence-promote egemma-rollback-prune offline-watcher; do
        systemctl --user disable --now "$t.timer" >/dev/null 2>&1 || true
    done
    echo "    units rendered; per-job timers off"
    # Bind belt persistence: a ROOT oneshot loading the AMS table from its own
    # file. Never nftables.service (its conf flushes the iptables-nft tables tailscale/docker own).
    if [ -s /etc/nftables.d/ams.nft ] && sudo -n true 2>/dev/null; then
        sudo -n install -m 0644 "$REPO_ROOT/systemd/ams-nft.service" /etc/systemd/system/ams-nft.service \
            && sudo -n systemctl daemon-reload && sudo -n systemctl enable --now ams-nft.service >/dev/null 2>&1 \
            && echo "    nft belt: $(sudo -n nft list table inet ams 2>/dev/null | grep -c dport) rule(s) live, ams-nft.service enabled" \
            || echo "    WARN: ams-nft.service install failed; run: sudo install -m 0644 systemd/ams-nft.service /etc/systemd/system/ && sudo systemctl enable --now ams-nft.service"
    else
        echo "    WARN: nft belt not persisted (no /etc/nftables.d/ams.nft or no passwordless sudo); run: sudo install -m 0644 systemd/ams-nft.service /etc/systemd/system/ && sudo systemctl enable --now ams-nft.service"
    fi
fi

# ---------------------------------------------------------------- 6. enable + probes
say "[6] enable qdrant, mem0, l10-audit.timer, ams-nightly.timer"
if plan "systemctl --user enable --now qdrant mem0 l10-audit.timer ams-nightly.timer; probe http://$BIND_IP:18791/health and /health/deep"; then exit 0; fi
if [ "$(loginctl show-user "$USER" --property=Linger 2>/dev/null)" != "Linger=yes" ]; then
    sudo -n loginctl enable-linger "$USER" 2>/dev/null || echo "    WARN: linger not enabled (run once: sudo loginctl enable-linger $USER)"
fi
systemctl --user enable qdrant.service mem0.service l10-audit.timer
systemctl --user start qdrant.service l10-audit.timer
# v1.23.3: a re-run ships new server modules and a new VERSION stamp, and `enable --now` leaves
# an already-running server on the OLD code (the v1.23.2 re-run left /health reporting 1.23.1).
# restart starts an inactive unit too, so the first install is unchanged.
systemctl --user restart mem0.service
systemctl --user enable --now ams-nightly.timer 2>/dev/null || echo "    (ams-nightly.timer not present in this checkout)"
# The step services attach to the target through their [Install] WantedBy=; that symlink only
# exists once each step is ENABLED (not started). The first live chain run started the target
# and pulled in nothing because only the timer had been enabled.
# 1.43.0: disable and remove any previously-installed ams-step-*.service that was dropped
# from $UNITS (e.g. cleared --wiki-sources / --ams-checkout / --pcloud-dir), then enable
# only the units in $UNITS instead of globbing stale leftovers.
for u in "$SYSTEMD_USER_DIR"/ams-step-*.service; do
    [ -f "$u" ] || continue
    ubase="$(basename "$u")"
    case " $UNITS " in
        *" $ubase "*) ;;
        *)
            systemctl --user disable "$ubase" >/dev/null 2>&1 || true
            rm -f "$u"
            echo "    removed dropped step unit: $ubase"
            ;;
    esac
done
systemctl --user daemon-reload
for u in "$SYSTEMD_USER_DIR"/ams-step-*.service; do
    [ -f "$u" ] && systemctl --user enable "$(basename "$u")" >/dev/null 2>&1
done
echo "    chain steps enabled: $(ls "$SYSTEMD_USER_DIR"/ams-nightly.target.wants/ 2>/dev/null | tr "\n" " ")"
for i in $(seq 1 60); do curl -sf -m 2 "http://$BIND_IP:18791/health" >/dev/null && break; sleep 2; done
curl -sf -m 5 "http://$BIND_IP:18791/health" | jq -c . || fail "mem0 did not answer on http://$BIND_IP:18791/health (journalctl --user -u mem0)"
deep_json="$(curl -sf -m 60 "http://$BIND_IP:18791/health/deep" || true)"
printf '%s' "$deep_json" | jq -c '{ok, stack, canonical_key: .checks.canonical_key, service_key: .checks.service_key, embedder: .checks.embedder, judge_transport: .checks.judge_transport}' 2>/dev/null \
    || echo "    WARN: /health/deep not ok yet (an empty store is expected before the staging restore)"
# 1.32.5 post-condition: a server that did not load the service key refuses the dream's insight
# writes and the sweep's stamps, quietly, every night. Fail the install instead.
svc_present="$(printf '%s' "$deep_json" | jq -r '.checks.service_key.present // false' 2>/dev/null || echo false)"
[ "$svc_present" = true ] || fail "mem0 did not load the service key (checks.service_key.present=${svc_present:-false}): is LoadCredentialEncrypted=ams-service-key in ~/.config/systemd/user/mem0.service.d/native.conf and $SECRETS_DIR/ams-service-key.cred readable? (journalctl --user -u mem0)"
echo "    service key loaded by mem0"
# The same kind of post-condition for the embedding space: the drop-in rendered above must have bound
# the server to the profile resolved here, and to that profile's memories collection. A server that came
# up on another space answers from the wrong collections with /health/deep otherwise green.
bound_profile="$(printf '%s' "$deep_json" | jq -r '.embed_profile.profile // empty' 2>/dev/null || true)"
bound_collection="$(printf '%s' "$deep_json" | jq -r '.collection // empty' 2>/dev/null || true)"
want_collection="$(ep_py 'print(ep.collection("memories", ep.get(sys.argv[1])))' "$EMBED_PROFILE")" || want_collection=""
[ "$bound_profile" = "$EMBED_PROFILE" ] || fail "mem0 is bound to embedding profile '${bound_profile:-none reported}', not '$EMBED_PROFILE': is Environment=MEM0_EMBED_PROFILE in ~/.config/systemd/user/mem0.service.d/native.conf, and did the server restart? (journalctl --user -u mem0)"
[ -z "$want_collection" ] || [ "$bound_collection" = "$want_collection" ] || fail "mem0 is bound to collection '${bound_collection:-none reported}', not '$want_collection' (profile $EMBED_PROFILE)"
echo "    embedding profile $EMBED_PROFILE bound (collection ${bound_collection:-?}, alias $EMBED_MODEL)"
# 1.34.0 post-condition: every search ranks by rank fusion (docs/systems/fusion.md). A mem0 the fusion
# cannot bind to ranks with its own formula while every other check is green; MEM0_FUSION=mem0 in a
# mem0.service drop-in of your own runs that formula on purpose and passes.
fusion_ok="$(printf '%s' "$deep_json" | jq -r '.checks.fusion.ok // false' 2>/dev/null || echo false)"
[ "$fusion_ok" = true ] || fail "mem0's search is not bound to the rank fusion: $(printf '%s' "$deep_json" | jq -c '.checks.fusion' 2>/dev/null) (docs/systems/fusion.md; journalctl --user -u mem0)"
echo "    search fusion: $(printf '%s' "$deep_json" | jq -r '.checks.fusion.mode // "?"' 2>/dev/null)"
# The judge provider: a server that cannot see the API key answers every judge call with no_key, and
# the dream then skips its judged phases every night while the chain stays green. The spend cap is
# not part of this check: a month that has reached its cap must not fail a deploy.
if [ "$JUDGE_PROVIDER" = anthropic ]; then
    judge_ready="$(printf '%s' "$deep_json" | jq -r 'if (.checks.judge.key_present and .checks.judge.sdk) then "true" else "false" end' 2>/dev/null || echo false)"
    [ "$judge_ready" = true ] || fail "mem0 cannot judge on the Claude API: $(printf '%s' "$deep_json" | jq -c '.checks.judge' 2>/dev/null). Is ~/.config/systemd/user/mem0.service.d/judge-anthropic.conf present, does $ANTHROPIC_CRED decrypt, and is the anthropic package in the server venv? (journalctl --user -u mem0)"
    echo "    judge provider: the Claude API ($(printf '%s' "$deep_json" | jq -r '.checks.judge | "synthesis \(.model_synthesis), classify \(.model_classify), cap \(.budget.budget_usd) USD a month"' 2>/dev/null))"
fi
echo
echo "Native authority installed. Bind $BIND_IP:18791; secrets via systemd-creds; timers: systemctl --user list-timers ams-nightly.timer l10-audit.timer"
