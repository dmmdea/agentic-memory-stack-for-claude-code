#!/usr/bin/env python3
"""Replay the offline operation-outbox to the memory authority. Adds first, then mutations.
Idempotent (replayed-key ledger); failures -> mutation-conflicts.jsonl (never dropped).
Only runs when the authority is reachable; atomic rotation closes the concurrent-writer race."""
from __future__ import annotations
import argparse
import datetime as _dt
import fcntl
import json
import os
import re
import shlex
import subprocess
import sys
import uuid
from pathlib import Path
from urllib.parse import urlparse
import httpx

# Default = loopback (correct on the brain box). A replica MUST set MEM0_URL to the
# brain's URL — travel-mode manages this; the old machine-name default resolved only
# on the developer's tailnet.
def _default_authority() -> str:
    """MEM0_URL env > ~/.mem0/authority-url (per-host file) > loopback — same precedence the shim
    uses, so a standalone run on a replica targets the brain instead of silently probing loopback."""
    env = (os.environ.get("MEM0_URL") or "").strip()
    if env:
        return env.rstrip("/")
    try:
        for line in (Path.home() / ".mem0" / "authority-url").read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                return line.rstrip("/")
    except OSError:
        pass
    return "http://127.0.0.1:18791"

AUTHORITY = _default_authority()
KEY_FILE = Path.home() / ".mem0" / "api-key"

def _read_api_key() -> str:
    """$MEM0_API_KEY_FILE (a systemd credential on the native authority; non-empty) > ~/.mem0/api-key.
    Inlined, not imported from ams_env: that module is not deployed in every client layout."""
    env_path = (os.environ.get("MEM0_API_KEY_FILE") or "").strip()
    if env_path:
        try:
            val = Path(env_path).read_text(encoding="utf-8").strip()
        except (OSError, ValueError):   # unreadable, or not text: fall through to the home key
            val = ""
        if val:
            return val
    if not KEY_FILE.exists():
        raise SystemExit(f"FAIL: mem0 API key not found at {KEY_FILE} (and no readable MEM0_API_KEY_FILE)")
    return KEY_FILE.read_text(encoding="utf-8").strip()

KEY = _read_api_key()

# The signature defaults of the shim and the fallback below carry an operator placeholder that the
# installers substitute; a native authority copies the scripts raw, so a value that still has the
# placeholder SHAPE (double-underscore, upper-case, double-underscore) is resolved at call time.
_UNRESOLVED_TENANT = re.compile(r"__[A-Z0-9_]+__")

def _resolve_tenant(user_id):
    """An unresolved placeholder -> MEM0_DEFAULT_USER_ID env > ~/.mem0/stack.env MEM0_WSL_USER > as given.
    Any other user_id is returned untouched."""
    if not _UNRESOLVED_TENANT.fullmatch(user_id or ""):
        return user_id
    env = (os.environ.get("MEM0_DEFAULT_USER_ID") or "").strip()
    if env:
        return env
    env_default = (os.environ.get("MEM0_DEFAULT_USER_ID") or "").strip()
    if env_default:
        return env_default
    wsl_user = None
    try:
        lines = (Path.home() / ".mem0" / "stack.env").read_text(encoding="utf-8").splitlines()
    except OSError:
        return user_id
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, val = line.partition("=")
        k = key.strip()
        val = val.strip().strip("\"'").strip()
        if k == "MEM0_DEFAULT_USER_ID" and val:
            return val
        if k == "MEM0_WSL_USER" and val and wsl_user is None:
            wsl_user = val
    return wsl_user or user_id
_MUTATION_ORDER = 1  # adds sort before everything else
_ADD_ORDER = 0

def _headers() -> dict:
    return {"X-API-Key": KEY, "Content-Type": "application/json"}

def _authority_reachable(url: str) -> bool:
    try:
        r = httpx.get(f"{url}/health", timeout=httpx.Timeout(connect=1.5, read=8.0, write=8.0, pool=1.5))
        return r.status_code == 200 and r.json().get("ok") is True
    except Exception:
        return False

class TransientSSH(Exception):
    """The authority's ssh endpoint did not answer (exit 255): keep the op, exactly like a 503."""


def brain_ssh() -> str:
    """BRAIN_SSH from ~/.mem0/replica.env (written by linux-replica.sh / install.ps1 -AuthoritySsh)."""
    try:
        for line in (Path.home() / ".mem0" / "replica.env").read_text(encoding="utf-8").splitlines():
            if line.startswith("BRAIN_SSH="):
                return line.split("=", 1)[1].strip().strip("'\"")
    except OSError:
        pass
    return ""


class _StubResponse:
    status_code = 200
    def raise_for_status(self): pass
    def json(self): return {}


def _dispatch_canonize(args: dict) -> _StubResponse:
    """v1.23 P2-8 (spec §7 Y7): a queued canonization executes ON THE AUTHORITY over SSH; the HMAC
    token is minted there at execution time, so nothing stale is ever replayed and nothing runs
    on a replica. Confirmed per fact in ~/.mem0/canonize-confirmations.jsonl (the banner's source)."""
    alias = brain_ssh()
    if not alias:
        raise ValueError("canonize: ~/.mem0/replica.env has no BRAIN_SSH")
    argv = [str(a) for a in (args.get("argv") or [])]
    quoted_argv = [shlex.quote(a) for a in argv]
    p = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", alias,
                        "bash", "~/apps/mem0-scripts/ams-canonize.sh", *quoted_argv],
                       capture_output=True, text=True, timeout=90)
    if p.returncode == 255:
        raise TransientSSH(p.stderr[-300:])
    if p.returncode != 0:
        raise ValueError(f"authority refused rc={p.returncode}: {p.stderr[-300:]}")
    conf = Path.home() / ".mem0" / "canonize-confirmations.jsonl"
    conf.parent.mkdir(parents=True, exist_ok=True)
    with conf.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps({"argv": argv, "requester": args.get("requester", ""),
                             "requested_ts": args.get("requested_ts", ""),
                             "confirmed_ts": _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                             "stdout_tail": p.stdout[-300:]}) + "\n")
    return _StubResponse()


def dispatch(op: str, args: dict) -> httpx.Response:
    """Map a queued op to its authority call. Raises httpx.HTTPStatusError on 4xx/5xx."""
    if op == "canonize":
        return _dispatch_canonize(args)
    t = httpx.Timeout(connect=1.5, read=30.0, write=30.0, pool=1.5)
    h = _headers()
    if op == "add":
        body = {"messages": args["text"], "user_id": _resolve_tenant(args.get("user_id", "__WSL_USER__")),
                "infer": args.get("infer", False), "metadata": args.get("metadata") or {},
                "hook_contract_version": "17.0"}
        r = httpx.post(f"{AUTHORITY}/v1/memories", json=body, headers=h, timeout=t)
    elif op == "update":
        r = httpx.put(f"{AUTHORITY}/v1/memories/{args['memory_id']}", json={"text": args["text"]}, headers=h, timeout=t)
    elif op == "delete":
        r = httpx.delete(f"{AUTHORITY}/v1/memories/{args['memory_id']}", headers=h, timeout=t)
    elif op == "supersede":
        # 1.32.4: the memory_supersede tool queued offline; the door enforces its refusal matrix on the
        # replay too, so a permanent 4xx (a winner retired meanwhile, a canonical loser) is a conflict.
        r = httpx.post(f"{AUTHORITY}/v1/memories/{args['memory_id']}/supersede",
                       json={"winner_id": args["superseded_by"], "scope": args.get("scope") or "full",
                             "detail": args.get("detail"), "reason": args.get("reason"),
                             "source": "memory_supersede"}, headers=h, timeout=t)
    elif op == "unsupersede":
        params = {"scope": args.get("scope") or "full"}
        if args.get("reason"):
            params["reason"] = args["reason"]
        r = httpx.delete(f"{AUTHORITY}/v1/memories/{args['memory_id']}/supersede",
                         params=params, headers=h, timeout=t)
    elif op in ("promote", "demote"):
        r = httpx.patch(f"{AUTHORITY}/v1/memories/{args['memory_id']}/tier",
                        json={"tier": args["tier"], "actor": "claude-autonomous", "reason": args.get("reason")}, headers=h, timeout=t)
    elif op == "goal_create_manual":
        r = httpx.post(f"{AUTHORITY}/v1/goals", json=args, headers=h, timeout=t)
    elif op in ("goal_complete", "goal_abandon"):
        verb = op.split("_", 1)[1]
        r = httpx.patch(f"{AUTHORITY}/v1/goals/{args['goal_id']}/{verb}",
                        json={"actor": args.get("actor", "claude-autonomous"), "reason": args["reason"]}, headers=h, timeout=t)
    elif op == "goal_set_priority":
        r = httpx.patch(f"{AUTHORITY}/v1/goals/{args['goal_id']}/priority", json=args, headers=h, timeout=t)
    elif op == "goal_link_episode":
        r = httpx.post(f"{AUTHORITY}/v1/goals/{args['goal_id']}/link_episode", json=args, headers=h, timeout=t)
    elif op == "goal_merge":
        r = httpx.post(f"{AUTHORITY}/v1/goals/{args['source_goal_id']}/merge", json=args, headers=h, timeout=t)
    elif op == "open_question_resolve":
        r = httpx.patch(f"{AUTHORITY}/v1/open_questions/{args['open_question_id']}/resolve", json=args, headers=h, timeout=t)
    else:
        raise ValueError(f"unknown op: {op}")
    r.raise_for_status()
    return r

# AMS-28: the shim's retryable set, mirrored here so the two halves of the
# offline path agree on what "try again later" means (the shim queues on
# these; the drainer must not then discard them as conflicts).
_RETRYABLE_STATUS = {429, 500, 502, 503, 504}

_LOCAL_HOSTS = {"127.0.0.1", "localhost", "0.0.0.0", "::1", "[::1]", ""}


def update_superseded(args: dict, queued_ts: str) -> bool:
    """True when the target record was updated AFTER this op was queued.

    2026-09-01: replay is last-writer-wins with an OLD writer. A stranded update
    (queued 04:32Z during an embedder-contention 503 window) targeted a record the
    session then successfully re-updated directly at 05:24Z; replaying the queued
    draft later would have silently regressed the record to the older text. Before
    dispatching an update, read the record's updated_at from the authority and
    skip ops the world has moved past (they go to mutation-conflicts.jsonl with
    reason 'superseded-by-newer-write' — preserved, never dropped).

    Fail-open on anything unverifiable (no queued_ts on legacy ops, GET failure,
    unparseable timestamp): the op dispatches as before, and the existing
    retryable/conflict handling owns any error. Fail-closed here would strand
    every op behind a flaky GET, recreating the exact class this file exists for.
    """
    if not queued_ts:
        return False
    try:
        import datetime as _dt
        r = httpx.get(f"{AUTHORITY}/v1/memories/{args['memory_id']}",
                      headers=_headers(), timeout=httpx.Timeout(10.0, connect=1.5))
        if r.status_code != 200:
            return False
        updated_at = (r.json() or {}).get("updated_at")
        if not updated_at:
            return False
        u = _dt.datetime.fromisoformat(str(updated_at).replace("Z", "+00:00"))
        q = _dt.datetime.fromisoformat(str(queued_ts).replace("Z", "+00:00"))
        if u.tzinfo is None or q.tzinfo is None:
            return False  # naive timestamp: incomparable across zones, dispatch as before
        return u > q
    except Exception:
        return False


def _is_local_url(url: str) -> bool:
    """True for loopback/unspecified/malformed. Mirrors offline-watcher.ps1's Test-IsLocalUrl —
    a malformed URL counts as local so it fails CLOSED (refuse to replay) rather than open."""
    try:
        host = urlparse(url).hostname
    except ValueError:
        return True
    return (host or "") in _LOCAL_HOSTS


def _role() -> str:
    """This box's One-Brain role, written by the installer beside the authority file."""
    try:
        return (Path.home() / ".mem0" / "role").read_text(encoding="utf-8").strip().lower() or "brain"
    except OSError:
        return "brain"   # unmarked boxes are single-machine installs, where loopback IS the authority


def replay(outbox: Path, authority: str, key: str) -> dict:
    global AUTHORITY
    AUTHORITY = authority  # dispatch must target the same authority the probe checked
    stats = {"replayed": 0, "conflicts": 0, "kept": 0}
    # ONE-BRAIN GUARD. On a replica, loopback is the DISPOSABLE travel store — replaying into it
    # would write the queued mutations to a store that is torn down on reconnect AND ledger their
    # keys as done, so the real authority never receives them and nothing reports a loss.
    # offline-watcher.ps1 guards its own authority choice for this reason; this guards every
    # caller, including the shim's unattended startup drain. Refuse, keep the outbox intact.
    # A thin CLIENT (install/linux-client.sh) has no local store at all: loopback there is
    # nothing, and a replay "succeeding" against a stray local server would be the same silent
    # loss. Same refusal, both roles.
    role = _role()
    if role in ("replica", "client") and _is_local_url(authority):
        stats["refused"] = role + " authority is loopback — refusing to replay into a local store that is not the authority (One-Brain Rule)"
        return stats
    replaying = outbox.with_suffix(".replaying.jsonl")
    tmp = outbox.with_suffix(".rotating.jsonl")
    live_pending = outbox.exists() and outbox.read_text(encoding="utf-8").strip()
    kept_pending = replaying.exists() and replaying.read_text(encoding="utf-8").strip()
    tmp_pending = tmp.exists() and tmp.read_text(encoding="utf-8").strip()
    if not live_pending and not kept_pending and not tmp_pending:
        return stats  # nothing queued, kept from a transient failure, or mid-rotation from a crash
    if not _authority_reachable(authority):
        return stats
    ledger = outbox.parent / "outbox.replayed.jsonl"
    conflicts = outbox.parent / "mutation-conflicts.jsonl"
    # atomic rotation: os.replace() renames the live outbox out of the way in one atomic step
    # (a concurrent writer either lands in the old inode we now own, or in a fresh outbox.jsonl
    # that survives this replay untouched), then its content is folded into the replaying file.
    if tmp.exists():  # leftover from a crash between replace and fold — never drop it
        with replaying.open("a", encoding="utf-8") as rp:
            rp.write(tmp.read_text(encoding="utf-8"))
        tmp.unlink()
    if outbox.exists():
        os.replace(outbox, tmp)
        with replaying.open("a", encoding="utf-8") as rp:
            rp.write(tmp.read_text(encoding="utf-8"))
        tmp.unlink()
    done_keys = set()
    if ledger.exists():
        bad = 0
        for ln in ledger.read_text(encoding="utf-8").splitlines():
            try: done_keys.add(json.loads(ln)["key"])
            except (ValueError, KeyError, TypeError): bad += 1   # torn or foreign line: not a done key
        if bad:
            print(f"replay-ops: skipped {bad} unreadable ledger line(s) in {ledger}", file=sys.stderr)
    recs = []
    for ln in replaying.read_text(encoding="utf-8").splitlines():
        if ln.strip():
            try: recs.append(json.loads(ln))
            except Exception:
                # torn/unparseable line: the rewrite below would silently destroy it —
                # preserve the raw bytes in the conflict log for manual recovery instead
                with conflicts.open("a", encoding="utf-8") as cf:
                    cf.write(json.dumps({"raw": ln, "reason": "unparseable"}) + "\n")
                stats["conflicts"] += 1
    recs.sort(key=lambda r: _ADD_ORDER if r.get("op") == "add" else _MUTATION_ORDER)  # stable: adds first
    kept = []
    ssh_down = False   # v1.23 P2-8: one ssh exit 255 parks every LATER canonize op without trying it
    for idx, rec in enumerate(recs):
        k = rec.get("key") or str(uuid.uuid4())
        if k in done_keys:
            continue
        if ssh_down and rec.get("op") == "canonize":
            kept.append(rec); stats["kept"] += 1
            continue
        try:
            if rec.get("op") == "update" and update_superseded(rec.get("args") or {}, rec.get("queued_ts") or ""):
                with conflicts.open("a", encoding="utf-8") as cf:
                    cf.write(json.dumps({"op": rec["op"], "args": rec.get("args"), "key": k,
                                         "queued_ts": rec.get("queued_ts"),
                                         "reason": "superseded-by-newer-write"}) + "\n")
                stats["conflicts"] += 1
                continue
            dispatch(rec["op"], rec.get("args") or {})
            with ledger.open("a", encoding="utf-8") as lf:
                lf.write(json.dumps({"key": k, "op": rec["op"]}) + "\n")
            done_keys.add(k)  # in-batch dedup: a duplicated key later in this batch must skip
            stats["replayed"] += 1
        except TransientSSH:
            # v1.23 P2-8: the authority's ssh did not answer. Unlike a 503 this says nothing about
            # the HTTP authority, so only the canonize ops are parked (this one and every later one,
            # untried — each attempt would burn the 5 s connect timeout); adds, updates, deletes and
            # goal ops queued behind it still drain over HTTP in this run.
            kept.append(rec)
            stats["kept"] += 1
            stats["ssh_unreachable"] = {"status": "ssh-255", "op": rec["op"]}
            ssh_down = True
        except httpx.HTTPStatusError as e:
            # AMS-28 (2026-08-08): a RETRYABLE status is not a conflict. The
            # drainer treated every HTTP error as terminal, so a 503 (the
            # authority still coming up — precisely the condition the outbox
            # exists for) sent the write to mutation-conflicts.jsonl, which
            # nothing alarms on: the queued write was silently abandoned.
            # Mirror the shim's _RETRYABLE_STATUS: keep the record, stop the
            # drain (a 503 now means the rest will 503 too), honour
            # Retry-After when the server sends one.
            if e.response.status_code in _RETRYABLE_STATUS:
                kept.append(rec)
                stats["kept"] += 1
                retry_after = e.response.headers.get("retry-after")
                stats["stopped_retryable"] = {
                    "status": e.response.status_code, "op": rec["op"],
                    "retry_after": retry_after,
                }
                # everything after this record stays queued, in order
                tail = recs[idx + 1:]
                kept.extend(tail)
                stats["kept"] += len(tail)
                break
            with conflicts.open("a", encoding="utf-8") as cf:
                cf.write(json.dumps({"op": rec["op"], "args": rec.get("args"), "key": k,
                                     "status": e.response.status_code}) + "\n")
            stats["conflicts"] += 1
        except (KeyError, ValueError) as e:
            # deterministic dispatch failure (old-format record with no 'op', unknown op):
            # retrying can never succeed, so keeping it would loop forever — conflict-log it
            with conflicts.open("a", encoding="utf-8") as cf:
                cf.write(json.dumps({"op": rec.get("op"), "args": rec.get("args"), "key": k,
                                     "reason": str(e)}) + "\n")
            stats["conflicts"] += 1
        except Exception:
            kept.append(rec)   # transient — keep for next run
            stats["kept"] += 1
    if kept:
        tmp_replaying = replaying.with_suffix(f".jsonl.{os.getpid()}.tmp")
        tmp_replaying.write_text("\n".join(json.dumps(r) for r in kept) + "\n", encoding="utf-8")
        os.replace(tmp_replaying, replaying)
    else:
        replaying.unlink(missing_ok=True)
    # AMS-28: a non-empty conflicts file is an abandoned WRITE — surface its
    # depth in the stats every caller already prints/logs, so it can never sit
    # there unnoticed again.
    try:
        if conflicts.exists():
            stats["conflicts_total"] = sum(
                1 for ln in conflicts.read_text(encoding="utf-8").splitlines()
                if ln.strip())
    except OSError:
        pass
    return stats

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--outbox", default=str(Path.home() / ".mem0" / "outbox.jsonl"))
    ap.add_argument("--authority", default=AUTHORITY)
    a = ap.parse_args()
    # SINGLE-DRAINER LOCK. The idempotency ledger makes replay safe SEQUENTIALLY, not
    # concurrently: two drainers both read done_keys before either appends to it, so both
    # dispatch the same records, and the loser's `replaying.write_text(kept)` overwrites the
    # winner's kept set. Concurrency is now routine — the shim drains at every session start,
    # so parallel sessions plus the watcher's go_online can easily overlap. A non-blocking
    # flock means the second drainer exits immediately instead of queueing; whatever it would
    # have replayed is still in the outbox for the holder's pass or the next start.
    lock_path = Path(a.outbox).parent / "replay-ops.lock"
    try:
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        lock_fh = open(lock_path, "w", encoding="utf-8")
        fcntl.flock(lock_fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print(json.dumps({"replayed": 0, "conflicts": 0, "kept": 0, "skipped": "another drain holds the lock"}))
        sys.exit(0)
    try:
        s = replay(Path(a.outbox), a.authority, KEY)
    finally:
        fcntl.flock(lock_fh, fcntl.LOCK_UN)
        lock_fh.close()
    print(json.dumps(s))
    sys.exit(0)
