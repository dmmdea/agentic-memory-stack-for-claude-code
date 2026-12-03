"""Unit tests for server-side secret redaction (the stored-text chokepoint).

prompt_text is persisted in the in_progress episode checkpoint from BOTH /v1/episodes/checkpoint
and /v1/context/bundle (via _checkpoint_core). Credentials pasted into a prompt must be scrubbed
before storage. Mirrors the L1a/PreCompact/SkillOpt reader pattern set — one canonical set, FOUR
copies (three in this repo, plus SkillOpt on the offline replica host). The three in-repo copies
are pinned to each other by the shared fixture iterated at the bottom of this file.
"""
import importlib.util
import json
import os
from pathlib import Path

import pytest

_HERE = os.path.dirname(os.path.abspath(__file__))
_MOD = os.path.normpath(os.path.join(_HERE, "..", "redact.py"))
_spec = importlib.util.spec_from_file_location("redact", _MOD)
redact = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(redact)


def test_count_redactions_counts_without_mutating():
    """W5 T6.1: count-only telemetry — runtime-derived keys, zero mutation."""
    text = ("deploy sk-ABCD1234567890efgh and a token gh" "p_" +
            "A" * 36 + " plus api_key=supersecret123")
    before = text
    counts = redact.count_redactions(text)
    assert text == before                       # count NEVER mutates
    assert counts.get("REDACTED_OPENAI_KEY") == 1
    assert counts.get("REDACTED_GITHUB_TOKEN") == 1
    assert sum(counts.values()) >= 3            # + the assignment rule
    # generic [REDACTED] rules get positional keys — never the bare marker
    assert "REDACTED" not in counts
    assert redact.count_redactions("plain prose, no secrets") == {}
    assert redact.count_redactions("") == {}
    assert redact.count_redactions(None) == {}


def test_scrubs_credential_shapes():
    out = redact.redact_secrets(
        "deploy sk-ABCD1234567890efgh; Authorization: Bearer tok_xyz; api_key=supersecret123"
    )
    assert "sk-ABCD1234567890efgh" not in out
    assert "tok_xyz" not in out
    assert "supersecret123" not in out
    assert "REDACTED" in out


def test_keeps_benign_prose_with_trigger_words():
    # regression guard: only the [:=] assignment shape is a secret — bare trigger words survive
    for safe in ("the password reset email", "token bucket algorithm", "the secret sauce"):
        assert redact.redact_secrets(safe) == safe


def test_none_and_empty_pass_through():
    assert redact.redact_secrets(None) is None
    assert redact.redact_secrets("") == ""


# --------------------------------------------------------------------------------------
# The shared cross-runtime fixture.
#
# ONE file, THREE suites: this one, claude-config/tests/test_precompact_capture.py, and
# scripts/windows/tests/MemoryCommon.Tests.ps1. That is the whole structural fix for AMS-12:
# the four copies of the pattern set were born identical in a single commit with NO binding
# test, and had already drifted on case sensitivity before anyone noticed.
#
# Fixture conventions, each one load-bearing:
#   * field name is `text`, never `input` — Pester's `-ForEach` collides with `$input`.
#   * ASCII-only — PS 5.1 `Get-Content` defaults to ANSI, so any non-ASCII byte would decode
#     differently in the PowerShell suite than in the Python ones.
#   * assertions are SUBSTRINGS, never exact output equality — that absorbs `$1` vs `\1` and
#     any future marker rewording without turning the fixture into a tripwire.
#   * `|+|` is a split marker stripped at load time. Realistic credential prefixes written
#     contiguously make the fixture unpushable (gitleaks flags them, and this repo's commit
#     path runs a gitleaks pre-commit hook); splitting them keeps the file scanner-clean while
#     the assembled string still exercises the real quantifiers.
# --------------------------------------------------------------------------------------
_JOIN = "|+|"
_FIXTURE = Path(__file__).resolve().parents[2] / "tests" / "fixtures" / "redaction-cases.jsonl"


def _unsplit(s):
    return s.replace(_JOIN, "")


def _load_cases():
    return [json.loads(ln) for ln in _FIXTURE.read_text(encoding="ascii").splitlines() if ln.strip()]


_CASES = _load_cases()


def test_fixture_is_present_ascii_and_populated():
    _FIXTURE.read_bytes().decode("ascii")  # raises if a non-ASCII byte ever sneaks in
    assert len(_CASES) >= 20
    for c in _CASES:
        assert set(c) == {"name", "text", "must_redact", "must_keep"}


@pytest.mark.parametrize("case", _CASES, ids=[c["name"] for c in _CASES])
def test_redaction_fixture_case(case):
    out = redact.redact_secrets(_unsplit(case["text"]))
    for needle in case["must_redact"]:
        assert _unsplit(needle) not in out, "%s: leaked %r -> %r" % (case["name"], needle, out)
    for needle in case["must_keep"]:
        assert _unsplit(needle) in out, "%s: lost %r -> %r" % (case["name"], needle, out)


def test_find_credentials_reports_rule_key_and_value_without_the_label():
    """S12: the L10 detector needs WHAT matched (to veto env refs and paths), not just a count.
    Keys match count_redactions; `<label><sep><value>` rules report only the value part."""
    tok = "AAAABBBBCCCCDDDDEEEEFFFFGGGGHHHH1234"
    text = "Vercel token v" + "cp_" + tok + " and Authorization: Bearer Ab" + "Cd1234 and plain prose"
    found = redact.find_credentials(text)
    assert ("REDACTED_VERCEL_TOKEN", "v" + "cp_" + tok) in found
    generic = [v for k, v in found if k.startswith("pattern_")]
    assert generic == ["Ab" + "Cd1234"]
    assert redact.find_credentials("nothing secret here") == []
    assert redact.find_credentials(None) == [] and redact.find_credentials("") == []
    assert set(redact.count_redactions(text)) == {k for k, _ in found}


def test_read_path_masking_flags_credential_items_and_leaves_clean_ones_untouched():
    """Security contract: the memories search/bundle hand to a model come back masked and flagged when
    they hold a credential-shaped span; an item without one is the same object, unflagged; the input is
    never mutated (a by-id read followed by a PUT must still see the stored text)."""
    secret = "sk-" + "ABCD1234567890efghIJ"
    dirty = {"id": "a", "memory": "deploy key is " + secret + " ok", "score": 0.9}
    clean = {"id": "b", "memory": "the brain box runs the memory service", "score": 0.5}
    items = [dirty, clean]
    out, n = redact.mask_memory_items(items)
    assert n == 1
    assert secret not in out[0]["memory"] and out[0]["redacted"] is True
    assert out[0]["id"] == "a" and out[0]["score"] == 0.9
    assert out[1] is clean and "redacted" not in out[1]
    assert secret in dirty["memory"] and "redacted" not in dirty      # input untouched
    snip, n2 = redact.mask_memory_items([{"snippet": "token: " + secret}], key="snippet")
    assert n2 == 1 and secret not in snip[0]["snippet"]


def test_json_text_columns_of_an_episode_are_masked_leaf_by_leaf():
    """A quote inside a JSON-text column is stored as backslash-quote, so redact_secrets over the JSON
    text misses `password: "..."` there. The read path masks the string leaves instead and re-serializes.
    app.py cannot be imported headless, so the helper is lifted from its source."""
    import ast
    src = (Path(_HERE).parent / "app.py").read_text(encoding="utf-8")
    want = {"_JSON_TEXT_KEYS", "_mask_json_leaves", "_mask_json_text", "_mask_items_json_aware"}
    nodes = [n for n in ast.parse(src).body
             if (isinstance(n, ast.FunctionDef) and n.name in want)
             or (isinstance(n, ast.Assign) and getattr(n.targets[0], "id", None) in want)]
    assert len(nodes) == len(want)
    ns = {"json": json, "redact_secrets": redact.redact_secrets}
    exec(compile(ast.Module(body=nodes, type_ignores=[]), "app.py", "exec"), ns)
    secret = "Zq9" + "x7Lm2Qw8Rt5"
    cell = json.dumps([{"goal_title": "g", "delta_text": 'rotate: password: "' + secret + '" today'}])
    assert secret in cell and secret in json.dumps(cell)                      # shape of the stored column
    assert redact.redact_secrets(cell) == cell                                # the old text-level mask missed it
    row = {"id": 1, "advanced_goals": cell, "blocked_goals": "not json: token: " + secret,
           "open_questions": json.dumps(["plain question"])}
    out, n = ns["_mask_items_json_aware"]([row], ("advanced_goals", "blocked_goals", "open_questions"))
    assert n == 1 and out[0]["redacted"] is True
    assert secret not in out[0]["advanced_goals"] and secret not in out[0]["blocked_goals"]
    assert json.loads(out[0]["advanced_goals"])[0]["goal_title"] == "g"      # still valid JSON, same shape
    assert out[0]["open_questions"] == row["open_questions"]                   # an unchanged column is untouched


def test_introduces_redaction_marker_counts_additional_markers():
    """A stored record that already carries one redaction marker must still reject a PUT
    introducing a second marker (count-based check, not boolean presence)."""
    secret = "sk-" + "ABCD1234567890efgh"
    stored = f"token A is [REDACTED] and token B is {secret}"
    assert redact.introduces_redaction_marker("token A is [REDACTED] and token B is [REDACTED_OPENAI_KEY]", stored) is True
    assert redact.introduces_redaction_marker("token A is [REDACTED] and note updated", stored) is False
    assert redact.introduces_redaction_marker("new [REDACTED_AWS_KEY]", "plain text") is False
    assert redact.introduces_redaction_marker("new [REDACTED_OPENAI_KEY]", f"key {secret}") is True
