# mem0-server/tests/test_replay_ops.py
from __future__ import annotations
import importlib.util, json
from pathlib import Path
import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
MOD_PATH = REPO_ROOT / "scripts" / "wsl" / "replay-ops.py"

from _home_isolation import apply_home  # noqa: E402


@pytest.fixture()
def ro():
    try:
        spec = importlib.util.spec_from_file_location("replay_ops_ut", MOD_PATH)
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
    except (Exception, SystemExit) as e:   # 1.32.6: a missing key is a SystemExit, not an OSError
        pytest.skip(f"import needs httpx and an api key: {e}")
    return mod

def test_adds_replay_before_mutations_and_ledger_dedups(ro, tmp_path, monkeypatch):
    ob = tmp_path / "outbox.jsonl"
    entries = [
        {"op": "promote", "args": {"memory_id": "m1", "tier": "stable"}, "key": "k-prom"},
        {"op": "add", "args": {"text": "x", "user_id": "u", "infer": False, "metadata": {}}, "key": "k-add"},
    ]
    ob.write_text("\n".join(json.dumps(e) for e in entries) + "\n", encoding="utf-8")
    order = []
    class R:  # fake response
        status_code = 200
        def raise_for_status(self): pass
        def json(self): return {}
    monkeypatch.setattr(ro, "dispatch", lambda op, args: (order.append(op) or R()))
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)
    stats = ro.replay(ob, "http://authority.invalid", "test-key")
    assert order == ["add", "promote"]           # adds first
    assert stats["replayed"] == 2
    # second run: simulate an interrupted replay re-queueing the SAME entries (same keys);
    # the ledger must dedup them — dispatch is never called again.
    ob.write_text("\n".join(json.dumps(e) for e in entries) + "\n", encoding="utf-8")
    stats2 = ro.replay(ob, "http://authority.invalid", "test-key")
    assert stats2["replayed"] == 0
    assert order == ["add", "promote"]           # ledger-skip: no new dispatch calls

def test_in_batch_duplicate_keys_apply_once(ro, tmp_path, monkeypatch):
    # A crash between the rotating-file fold-in and its unlink can duplicate a whole batch;
    # the same key appearing twice in one replay must dispatch exactly once.
    ob = tmp_path / "outbox.jsonl"
    e = {"op": "delete", "args": {"memory_id": "m1"}, "key": "k-dup"}
    ob.write_text(json.dumps(e) + "\n" + json.dumps(e) + "\n", encoding="utf-8")
    calls = []
    class R:
        status_code = 200
        def raise_for_status(self): pass
    monkeypatch.setattr(ro, "dispatch", lambda op, args: (calls.append(op) or R()))
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)
    stats = ro.replay(ob, "http://authority.invalid", "test-key")
    assert calls == ["delete"]                   # applied exactly once
    assert stats["replayed"] == 1

def test_stranded_replaying_entries_retried_without_live_outbox(ro, tmp_path, monkeypatch):
    ob = tmp_path / "outbox.jsonl"  # never created — only the kept-from-transient file exists
    (tmp_path / "outbox.replaying.jsonl").write_text(
        json.dumps({"op": "delete", "args": {"memory_id": "m9"}, "key": "k-stranded"}) + "\n", encoding="utf-8")
    calls = []
    class R:
        status_code = 200
        def raise_for_status(self): pass
    monkeypatch.setattr(ro, "dispatch", lambda op, args: (calls.append(op) or R()))
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)
    stats = ro.replay(ob, "http://authority.invalid", "test-key")
    assert calls == ["delete"]
    assert stats["replayed"] == 1

def test_superseded_update_is_conflict_logged_not_dispatched(ro, tmp_path, monkeypatch):
    """2026-09-01: replay is last-writer-wins with an OLD writer. A stranded update
    whose target was re-updated directly AFTER queuing must go to
    mutation-conflicts.jsonl (reason superseded-by-newer-write), never dispatch —
    replaying it would silently regress the record to the older draft. A NOT-superseded
    update (record older than the queued op) must still dispatch."""
    ob = tmp_path / "outbox.jsonl"
    entries = [
        {"op": "update", "args": {"memory_id": "m-old", "text": "stale draft"},
         "key": "k-stale", "queued_ts": "2026-09-01T04:32:22+00:00"},
        {"op": "update", "args": {"memory_id": "m-fresh", "text": "newest text"},
         "key": "k-fresh", "queued_ts": "2026-09-01T04:32:22+00:00"},
    ]
    ob.write_text("\n".join(json.dumps(e) for e in entries) + "\n", encoding="utf-8")
    dispatched = []
    class R:
        status_code = 200
        def raise_for_status(self): pass
        def json(self): return {}
    # the authority's view: m-old was updated AFTER queuing, m-fresh BEFORE
    updated = {"m-old": "2026-09-01T05:24:35+00:00", "m-fresh": "2026-09-01T00:00:00+00:00"}
    class G:
        def __init__(self, mid): self._mid = mid
        status_code = 200
        def json(self): return {"updated_at": updated[self._mid]}
    monkeypatch.setattr(ro.httpx, "get",
                        lambda url, **kw: G(url.rsplit("/", 1)[1]))
    monkeypatch.setattr(ro, "dispatch", lambda op, args: (dispatched.append(args["memory_id"]) or R()))
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)
    stats = ro.replay(ob, "http://authority.invalid", "test-key")
    assert dispatched == ["m-fresh"], "only the not-superseded update may dispatch"
    assert stats["conflicts"] == 1 and stats["replayed"] == 1
    conflicts = (tmp_path / "mutation-conflicts.jsonl").read_text(encoding="utf-8")
    assert "superseded-by-newer-write" in conflicts and "m-old" in conflicts
    assert not (tmp_path / "outbox.replaying.jsonl").exists(), "nothing kept for a retry loop"


def test_superseded_guard_fails_open_without_queued_ts_or_on_get_failure(ro, tmp_path, monkeypatch):
    """Legacy ops (no queued_ts) and GET hiccups must dispatch as before — a
    fail-closed guard would strand every op behind a flaky GET, recreating the
    stranded-outbox class this fix exists to kill."""
    def boom(url, **kw): raise ro.httpx.ConnectError("down")
    monkeypatch.setattr(ro.httpx, "get", boom)
    assert ro.update_superseded({"memory_id": "m1"}, "2026-09-01T04:32:22+00:00") is False
    assert ro.update_superseded({"memory_id": "m1"}, "") is False


def test_old_format_record_goes_to_conflicts_not_retried_forever(ro, tmp_path, monkeypatch):
    # An old-format record (no 'op' — e.g. written by the retired outbox.py CLI) raises
    # KeyError on dispatch: deterministic, so it must conflict-log, never retry forever.
    ob = tmp_path / "outbox.jsonl"
    ob.write_text(json.dumps({"idempotency_key": "h1", "payload": {"messages": "old"}}) + "\n",
                  encoding="utf-8")
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)
    stats = ro.replay(ob, "http://authority.invalid", "test-key")
    assert stats["conflicts"] == 1 and stats["kept"] == 0 and stats["replayed"] == 0
    rec = json.loads((tmp_path / "mutation-conflicts.jsonl").read_text(encoding="utf-8").splitlines()[0])
    assert "reason" in rec and rec["op"] is None
    assert not (tmp_path / "outbox.replaying.jsonl").exists()   # nothing kept for a retry loop

def test_unknown_op_goes_to_conflicts(ro, tmp_path, monkeypatch):
    # dispatch raises ValueError('unknown op: ...') before any network call — deterministic.
    ob = tmp_path / "outbox.jsonl"
    ob.write_text(json.dumps({"op": "frobnicate", "args": {}, "key": "k-unk"}) + "\n", encoding="utf-8")
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)
    stats = ro.replay(ob, "http://authority.invalid", "test-key")
    assert stats["conflicts"] == 1 and stats["kept"] == 0
    rec = json.loads((tmp_path / "mutation-conflicts.jsonl").read_text(encoding="utf-8").splitlines()[0])
    assert rec["op"] == "frobnicate" and "unknown op" in rec["reason"]

def test_unparseable_line_preserved_in_conflicts(ro, tmp_path, monkeypatch):
    # A torn line (crash mid-append) must land in the conflict log, not be silently
    # destroyed by the replaying-file rewrite. The good line still replays.
    ob = tmp_path / "outbox.jsonl"
    ob.write_text(json.dumps({"op": "delete", "args": {"memory_id": "m1"}, "key": "k-ok"}) + "\n"
                  + '{"op": "add", "args": {"text": "torn', encoding="utf-8")
    class R:
        status_code = 200
        def raise_for_status(self): pass
    monkeypatch.setattr(ro, "dispatch", lambda op, args: R())
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)
    stats = ro.replay(ob, "http://authority.invalid", "test-key")
    assert stats["replayed"] == 1 and stats["conflicts"] == 1
    confs = [json.loads(l) for l in (tmp_path / "mutation-conflicts.jsonl").read_text(encoding="utf-8").splitlines()]
    assert any(c.get("reason") == "unparseable" and "torn" in c.get("raw", "") for c in confs)

def test_conflict_is_logged_not_dropped(ro, tmp_path, monkeypatch):
    import httpx
    ob = tmp_path / "outbox.jsonl"
    ob.write_text(json.dumps({"op": "delete", "args": {"memory_id": "gone"}, "key": "k1"}) + "\n", encoding="utf-8")
    def boom(op, args):
        req = httpx.Request("DELETE", "http://x/v1/memories/gone")
        raise httpx.HTTPStatusError("404", request=req, response=httpx.Response(404, request=req))
    monkeypatch.setattr(ro, "dispatch", boom)
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)
    stats = ro.replay(ob, "http://authority.invalid", "test-key")
    assert stats["conflicts"] == 1
    assert (tmp_path / "mutation-conflicts.jsonl").exists()


# --- 2026-07-21: authority resolution + the One-Brain refusal guard --------------------------
# These cover the paths added when the replica was found to be silently losing every write.

@pytest.mark.parametrize("url,expected_local", [
    ("http://127.0.0.1:18791", True),
    ("http://localhost:18791", True),
    ("http://0.0.0.0:18791", True),
    ("http://[::1]:18791", True),
    ("", True),                      # empty
    ("not a url", True),             # malformed -> fails CLOSED (treated as local, refuse)
    ("http://brain-host:18791", False),
    ("https://brain.example.net", False),
])
def test_is_local_url_fails_closed(ro, url, expected_local):
    assert ro._is_local_url(url) is expected_local


@pytest.mark.parametrize("role", ["replica", "client"])
def test_replica_refuses_to_replay_into_its_own_loopback(ro, tmp_path, monkeypatch, role):
    """One-Brain Rule: replaying a replica's outbox into loopback would write the queued
    mutations to its DISPOSABLE local store and ledger them as delivered — they then vanish on
    teardown with nothing reporting a loss. The outbox must survive untouched. A thin client
    (no local store) gets the same refusal: loopback is never its authority."""
    ob = tmp_path / "outbox.jsonl"
    rec = {"op": "add", "args": {"text": "x", "user_id": "u"}, "key": "k-1"}
    ob.write_text(json.dumps(rec) + "\n", encoding="utf-8")
    monkeypatch.setattr(ro, "_role", lambda: role)
    called = []
    monkeypatch.setattr(ro, "dispatch", lambda op, args: called.append(op))
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)

    stats = ro.replay(ob, "http://127.0.0.1:18791", "test-key")

    assert "refused" in stats and stats["replayed"] == 0
    assert stats["refused"].startswith(role)
    assert called == []                                   # nothing was dispatched
    assert json.loads(ob.read_text().strip()) == rec      # outbox preserved byte-identical


def test_brain_may_replay_into_loopback(ro, tmp_path, monkeypatch):
    """The guard is role-scoped: on the brain, loopback IS the authority, so refusing there
    would break the single-machine install."""
    ob = tmp_path / "outbox.jsonl"
    ob.write_text(json.dumps({"op": "add", "args": {"text": "x"}, "key": "k-2"}) + "\n", encoding="utf-8")
    monkeypatch.setattr(ro, "_role", lambda: "brain")
    class R:
        status_code = 200
        def raise_for_status(self): pass
        def json(self): return {}
    monkeypatch.setattr(ro, "dispatch", lambda op, args: R())
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)

    stats = ro.replay(ob, "http://127.0.0.1:18791", "test-key")

    assert "refused" not in stats and stats["replayed"] == 1


def test_unmarked_box_defaults_to_brain(ro, tmp_path, monkeypatch):
    """A box with no ~/.mem0/role is a single-machine install, where loopback is correct."""
    apply_home(monkeypatch, tmp_path)
    (tmp_path / ".mem0").mkdir()
    assert ro._role() == "brain"

def test_canonize_op_runs_over_ssh_and_confirms(ro, tmp_path, monkeypatch):
    # v1.23 P2-8: a queued canonization executes on the authority over SSH (token minted there)
    apply_home(monkeypatch, tmp_path); (tmp_path / ".mem0").mkdir()
    (tmp_path / ".mem0" / "replica.env").write_text("BRAIN_SSH='fakebrain'\n", encoding="utf-8")
    calls = []
    class P:  # fake CompletedProcess
        def __init__(self, rc): self.returncode = rc; self.stdout = "ok\n"; self.stderr = ""
    monkeypatch.setattr(ro.subprocess, "run", lambda argv, **kw: (calls.append(argv) or P(0)))
    ro.dispatch("canonize", {"argv": ["m1", "why"], "requester": "pc1", "requested_ts": "2026-09-14T00:00:00Z"})
    assert calls and calls[0][:5] == ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5"] and calls[0][5] == "fakebrain"
    assert calls[0][6:8] == ["bash", "~/apps/mem0-scripts/ams-canonize.sh"] and calls[0][-2:] == ["m1", "why"]
    conf = json.loads((tmp_path / ".mem0" / "canonize-confirmations.jsonl").read_text(encoding="utf-8").strip())
    assert conf["argv"] == ["m1", "why"] and conf["requester"] == "pc1" and conf["confirmed_ts"].endswith("Z")

def test_canonize_op_unreachable_is_kept_not_conflicted(ro, tmp_path, monkeypatch):
    apply_home(monkeypatch, tmp_path); (tmp_path / ".mem0").mkdir()
    (tmp_path / ".mem0" / "replica.env").write_text("BRAIN_SSH='fakebrain'\n", encoding="utf-8")
    class P:
        returncode = 255; stdout = ""; stderr = "unreachable"
    monkeypatch.setattr(ro.subprocess, "run", lambda argv, **kw: P())
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)
    ob = tmp_path / "outbox.jsonl"
    # an HTTP op queued BEHIND the canonize must still drain: ssh being down says nothing about HTTP,
    # and a second canonize is parked untried (no 5 s connect timeout burned per op)
    order = []
    class R:
        status_code = 200
        def raise_for_status(self): pass
        def json(self): return {}
    real_dispatch = ro.dispatch
    def fake_dispatch(op, args):
        if op == "canonize":
            return real_dispatch(op, args)   # -> the fake subprocess -> TransientSSH
        order.append(op); return R()
    monkeypatch.setattr(ro, "dispatch", fake_dispatch)
    entries = [
        {"op": "canonize", "args": {"argv": ["m1", "w"]}, "key": "k1"},
        {"op": "delete", "args": {"memory_id": "m9"}, "key": "k2"},
        {"op": "canonize", "args": {"argv": ["m2", "w"]}, "key": "k3"},
    ]
    ob.write_text("\n".join(json.dumps(e) for e in entries) + "\n", encoding="utf-8")
    stats = ro.replay(ob, "http://authority.invalid", "k")
    assert stats["kept"] == 2 and stats["conflicts"] == 0 and stats["replayed"] == 1
    assert order == ["delete"]
    assert stats["ssh_unreachable"]["status"] == "ssh-255"
    kept = [json.loads(l)["key"] for l in (tmp_path / "outbox.replaying.jsonl").read_text(encoding="utf-8").splitlines() if l.strip()]
    assert kept == ["k1", "k3"]
    assert not (tmp_path / ".mem0" / "canonize-confirmations.jsonl").exists()

def test_canonize_op_refused_by_authority_is_a_conflict(ro, tmp_path, monkeypatch):
    apply_home(monkeypatch, tmp_path); (tmp_path / ".mem0").mkdir()
    (tmp_path / ".mem0" / "replica.env").write_text("BRAIN_SSH='fakebrain'\n", encoding="utf-8")
    class P:
        returncode = 4; stdout = ""; stderr = "Error: memory not found"
    monkeypatch.setattr(ro.subprocess, "run", lambda argv, **kw: P())
    monkeypatch.setattr(ro, "_authority_reachable", lambda url: True)
    ob = tmp_path / "outbox.jsonl"
    ob.write_text(json.dumps({"op": "canonize", "args": {"argv": ["m1", "w"]}, "key": "k1"}) + "\n", encoding="utf-8")
    stats = ro.replay(ob, "http://authority.invalid", "k")
    assert stats["conflicts"] == 1 and stats["replayed"] == 0
    assert "authority refused rc=4" in (tmp_path / "mutation-conflicts.jsonl").read_text(encoding="utf-8")


# ---- 1.32.5: queued writes never carry, and never borrow, the service key -------------------------

def test_replay_never_sends_the_service_key():
    """replay-ops drains the Outbox for every session on the box. Sending the service key here would
    vouch for a forged, shim-queued insight add; the legitimate insight writers keep their own
    spool (Python dream) or the dead-letter file (PowerShell dream), never the Outbox."""
    src = (Path(__file__).resolve().parents[2] / "scripts" / "wsl" / "replay-ops.py").read_text(encoding="utf-8")
    assert "X-AMS-Service-Key" not in src and "service_key" not in src


def test_powershell_insight_adds_stay_out_of_the_outbox():
    src = (Path(__file__).resolve().parents[2] / "scripts" / "windows" / "memory-common.ps1").read_text(encoding="utf-8")
    body = src[src.index("function Add-Mem0Memory"):src.index("function Drain-Mem0DeadLetter")]
    i_insight, i_outbox = body.index("if ($isInsight) {\n"), body.index("Add-Mem0OutboxOp")
    assert i_insight < i_outbox, "an insight add must be routed away BEFORE the Outbox call"
    assert "$poisonCodes += 403" in body


# ---------------------------------------------------------------------------------------------
# 1.32.6: the replay script on a native Linux authority (key = a systemd credential named by
# MEM0_API_KEY_FILE; the scripts are copied raw, so the tenant placeholder default is resolved at
# call time). The shim's twin of these tests lives in test_shim_offline.py.
# ---------------------------------------------------------------------------------------------

import sys, types  # noqa: E402

_SENTINEL = "__WSL_USER__"   # tests are never deployed, so the literal may appear here
_TOKENS = ("__WSL_USER__", "__WIN_USER__", "__WSL_DISTRO__")


@pytest.fixture()
def nhome(monkeypatch, tmp_path):
    """A redirected home with an empty ~/.mem0 and none of the resolver's env inputs set."""
    for var in ("MEM0_API_KEY_FILE", "MEM0_DEFAULT_USER_ID", "MEM0_KEY", "MEM0_API_KEY"):
        monkeypatch.delenv(var, raising=False)
    try:
        import fcntl  # noqa: F401
    except ImportError:   # the script imports it at module scope; only its lock helpers use it
        monkeypatch.setitem(sys.modules, "fcntl", types.ModuleType("fcntl"))
    h = apply_home(monkeypatch, tmp_path / "home")
    (h / ".mem0").mkdir(parents=True)
    return h


def _load_native():
    pytest.importorskip("httpx")
    spec = importlib.util.spec_from_file_location("replay_native_ut", MOD_PATH)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _credential(tmp_path, text="credential-key"):
    p = tmp_path / "creds" / "ams-api-key"
    p.parent.mkdir(exist_ok=True)
    p.write_text(text + "\n", encoding="utf-8")
    return p


def test_replay_credential_file_beats_the_home_key(nhome, monkeypatch, tmp_path):
    (nhome / ".mem0" / "api-key").write_text("home-key", encoding="utf-8")
    monkeypatch.setenv("MEM0_API_KEY_FILE", str(_credential(tmp_path)))
    assert _load_native()._headers()["X-API-Key"] == "credential-key"


def test_replay_import_succeeds_with_only_the_credential_file(nhome, monkeypatch, tmp_path):
    assert not (nhome / ".mem0" / "api-key").exists()
    monkeypatch.setenv("MEM0_API_KEY_FILE", str(_credential(tmp_path)))
    assert _load_native()._headers()["X-API-Key"] == "credential-key"


@pytest.mark.parametrize("bad", ["empty", "blank", "missing", "unreadable-dir", "not-utf8"])
def test_replay_unusable_credential_file_falls_back_to_the_home_key(bad, nhome, monkeypatch, tmp_path):
    (nhome / ".mem0" / "api-key").write_text("home-key\n", encoding="utf-8")
    p = tmp_path / "creds" / "ams-api-key"
    p.parent.mkdir()
    if bad == "empty":
        p.write_text("", encoding="utf-8")
    elif bad == "blank":
        p.write_text("  \n", encoding="utf-8")
    elif bad == "unreadable-dir":
        p.mkdir()                      # reading a directory raises OSError on every platform
    elif bad == "not-utf8":
        p.write_bytes(bytes([0xFF, 0xFE, 0x80]) + b" not text")
    monkeypatch.setenv("MEM0_API_KEY_FILE", str(p))
    assert _load_native()._headers()["X-API-Key"] == "home-key"


def test_replay_no_key_anywhere_is_a_fail_exit(nhome):
    with pytest.raises(SystemExit) as ei:
        _load_native()
    assert "mem0 API key not found" in str(ei.value)


def test_replay_empty_credential_and_no_home_key_is_a_fail_exit(nhome, monkeypatch, tmp_path):
    monkeypatch.setenv("MEM0_API_KEY_FILE", str(_credential(tmp_path, text="")))
    with pytest.raises(SystemExit):
        _load_native()


def test_replay_never_reads_the_key_from_a_plaintext_env_var(nhome, monkeypatch):
    monkeypatch.setenv("MEM0_KEY", "env-key")
    monkeypatch.setenv("MEM0_API_KEY", "env-key")
    with pytest.raises(SystemExit):
        _load_native()


class _Resp:
    status_code = 200

    def raise_for_status(self):
        pass


@pytest.fixture()
def nreplay(nhome):
    (nhome / ".mem0" / "api-key").write_text("home-key", encoding="utf-8")
    return _load_native()


@pytest.fixture()
def nposted(nreplay, monkeypatch):
    bodies = []
    monkeypatch.setattr(nreplay.httpx, "post", lambda url, json=None, **kw: (bodies.append(json) or _Resp()))
    return bodies


def _stack_env(home, text):
    (home / ".mem0" / "stack.env").write_text(text, encoding="utf-8")


def test_replay_add_without_a_user_id_uses_the_stack_env_tenant(nreplay, nposted, nhome):
    _stack_env(nhome, "# installer\nMEM0_WSL_USER = 'tenant-a'\n")
    nreplay.dispatch("add", {"text": "x"})
    assert [b["user_id"] for b in nposted] == ["tenant-a"]


def test_replay_env_tenant_beats_stack_env(nreplay, nposted, nhome, monkeypatch):
    _stack_env(nhome, "MEM0_WSL_USER=tenant-a\n")
    monkeypatch.setenv("MEM0_DEFAULT_USER_ID", "tenant-env")
    nreplay.dispatch("add", {"text": "x"})
    assert [b["user_id"] for b in nposted] == ["tenant-env"]


def test_replay_resolves_a_placeholder_user_id_that_an_unresolved_shim_queued(nreplay, nposted, nhome):
    _stack_env(nhome, "MEM0_WSL_USER=tenant-a\n")
    nreplay.dispatch("add", {"text": "x", "user_id": _SENTINEL})
    assert [b["user_id"] for b in nposted] == ["tenant-a"]


def test_replay_explicit_user_id_is_untouched(nreplay, nposted, nhome, monkeypatch):
    _stack_env(nhome, "MEM0_WSL_USER=tenant-a\n")
    monkeypatch.setenv("MEM0_DEFAULT_USER_ID", "tenant-env")
    nreplay.dispatch("add", {"text": "x", "user_id": "explicit-tenant"})
    assert [b["user_id"] for b in nposted] == ["explicit-tenant"]


def test_replay_unresolvable_placeholder_passes_through(nreplay, nposted):
    nreplay.dispatch("add", {"text": "x"})
    assert [b["user_id"] for b in nposted] == [_SENTINEL]


def test_replay_keeps_the_placeholder_literal_once_and_no_other_token():
    """install/linux-client.sh substitutes it (test_linux_client_installer pins that); runtime
    resolution must not remove what the installers substitute."""
    text = MOD_PATH.read_text(encoding="utf-8")
    assert text.count(_SENTINEL) == 1
    assert text.count("__WIN_USER__") == 0 and text.count("__WSL_DISTRO__") == 0


def test_the_linux_client_substitution_leaves_no_sentinel_in_replay_ops():
    deployed = MOD_PATH.read_text(encoding="utf-8").replace(_SENTINEL, "someuser")
    assert not any(tok in deployed for tok in _TOKENS)


def test_canonize_op_shell_quotes_metacharacters_over_ssh(ro, tmp_path, monkeypatch):
    import shlex
    apply_home(monkeypatch, tmp_path); (tmp_path / ".mem0").mkdir()
    (tmp_path / ".mem0" / "replica.env").write_text("BRAIN_SSH='fakebrain'\n", encoding="utf-8")
    calls = []
    class P:
        returncode = 0; stdout = "ok\n"; stderr = ""
    monkeypatch.setattr(ro.subprocess, "run", lambda argv, **kw: (calls.append(argv) or P()))
    poison = "why; $(touch /tmp/pwn) `id`"
    ro.dispatch("canonize", {"argv": ["m1", poison]})
    remote_tokens = calls[0][6:]
    # OpenSSH concatenates remote argv with spaces and hands to the remote shell;
    # parsing that joined command must recover the exact literal argument without splitting.
    assert shlex.split(" ".join(remote_tokens)) == ["bash", "~/apps/mem0-scripts/ams-canonize.sh", "m1", poison]
