#Requires -Version 7.0
# Test-MemoryStack.ps1 - memory-stack health verifier. Mostly read-only; the
# INVARIANTS dimension writes SELF-CLEANING probe records (canonical-immutability
# and PUT-survival canaries) under user_id 'test-inv-healthcheck' and deletes
# them before exit. (The old "non-mutating" claim was false since v0.19 — W2.)
# NOTE: pwsh-only (uses PS7 syntax incl. `&&`). Run manually under pwsh; it is NOT invoked by any
# hook or scheduled task (those run powershell.exe 5.1). The #Requires gives a clean error if ever
# run under 5.1 instead of a cryptic parse-death. The PS51Compat parse-guard auto-skips it.
#
# v0.17 Phase F.2.1: reorganized into THREE dimensions with subtotals:
#   LIVENESS   — services up, ports listening, models loaded
#   INVARIANTS — security gates hold, tier policy enforced, search filters correct
#   RECOVERY   — backup + schedule freshness, restore drill within last 30 days
#
# v1.20.5: ROLE-AWARE. The receipt's Role decides what "healthy" means: a brain
# probes loopback and owns every nightly job; a replica probes the AUTHORITY
# (~/.mem0/authority-url) for the shared-store rows, never runs mutation probes,
# and reports brain-only machinery as absent by design (see $TmsAuthorityUrl).
#
# Top-line summary:
#   "Memory stack: HEALTHY (3/3 dimensions GREEN; N checks PASS)" if all 3 green
#   "Memory stack: DEGRADED (LIVENESS GREEN, INVARIANTS WARN, RECOVERY GREEN; ...)" etc.
#
# Exits 0 if no FAIL in any dimension, 1 if any FAIL.

param([switch]$Quiet)

$ErrorActionPreference = 'Continue'
# wsl.exe maps the caller's current directory into the distro and prints "wsl: Failed to translate '<path>'"
# on stderr for a drive it cannot map (a cloud-synced or removable drive). Run from the user profile, which
# it always maps, and put the caller's directory back before the script ends.
$script:TmsStartLocation = (Get-Location).Path
try { Set-Location -LiteralPath $env:USERPROFILE } catch { $script:TmsStartLocation = $null }

# --------------------------------------------------------------------------
# v1.0 Phase 7A: operator receipt — resolve the four operator-specific
# dimensions so this verifier is fully operator-agnostic (no hardcoded
# developer handle / distro / repo path). The receipt is written by
# install/2-windows-config.ps1 to the deployed scripts dir; this script reads
# it whether it runs from the repo or the deployed copy. Live fallback keeps it
# working pre-install / if the receipt is absent.
# --------------------------------------------------------------------------
$TmsCfgPath = Join-Path $env:USERPROFILE '.claude\scripts\mem0-stack.config.psd1'
$TmsCfg = $null
try { if (Test-Path $TmsCfgPath) { $TmsCfg = Import-PowerShellDataFile $TmsCfgPath } } catch { $TmsCfg = $null }
# Distro first (the user/uid fallbacks below target it).
$TmsDistro  = if ($TmsCfg -and $TmsCfg.Distro)  { $TmsCfg.Distro } else {
    $prevEnc = [Console]::OutputEncoding
    try { [Console]::OutputEncoding = [System.Text.Encoding]::Unicode; (wsl.exe -l -q | Where-Object { $_.Trim() } | Select-Object -First 1).Trim() } finally { [Console]::OutputEncoding = $prevEnc }
}
$TmsWslUser = if ($TmsCfg -and $TmsCfg.WslUser) { $TmsCfg.WslUser } else { try { ([string](wsl.exe -d $TmsDistro -e bash -lc 'printf %s "$USER"')).Trim() } catch { '' } }
$TmsWinUser = if ($TmsCfg -and $TmsCfg.WinUser) { $TmsCfg.WinUser } else { $env:USERNAME }
$TmsRepoWin = if ($TmsCfg -and $TmsCfg.RepoRootWin) { $TmsCfg.RepoRootWin } else { Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
# Runtime UID for the tmpfs canonical-key path (/run/user/<uid>) — not always 1000.
$TmsUid = try { ([string](wsl.exe -d $TmsDistro -e id -u)).Trim() } catch { '1000' }
if (-not ($TmsUid -match '^\d+$')) { $TmsUid = '1000' }
$TmsDistroUnc = "\\wsl.localhost\$TmsDistro"
$TmsHomeUnc   = "$TmsDistroUnc\home\$TmsWslUser"
# W3/F3: the box role gates the brain-only rows (dream cycle, drift guard) — a
# replica never runs the dream, and a permanent FAIL there is alarm fatigue.
$TmsRole = if ($TmsCfg -and $TmsCfg.Role) { [string]$TmsCfg.Role } else { '' }
$TmsIsReplica = ($TmsRole -eq 'replica')
# v1.20.5: the memory authority this box talks to. Resolved exactly as
# install/3-verify.ps1 does — the live per-host file ~/.mem0/authority-url inside
# WSL (what the MCP shim and replay-ops actually read), then the receipt's
# AuthorityUrl, then loopback. Every mem0 probe below targets $TmsAuthorityUrl,
# never a loopback literal: on a replica the local mem0/Qdrant are deliberately
# dormant (offline read-replica, started only during an outage), so a loopback
# probe there is a manufactured failure — 14 of them, permanently, on the first
# replica this ran on. Loopback is still the right answer on the brain.
#
# Replica principle for the rows below: rows that READ the shared store run
# against the authority as they always did; rows that MUTATE it (the canonical
# probe, PUT-survival canary, insight write, PATCH /metadata) are the brain's
# own health run to prove and are not exercised from a replica; rows that watch
# brain-local machinery (dream/dedup tasks, WSL timers, backups, sweeps, the
# local mem0 journal) report "by design" — the same convention L9 set.
$TmsAuthorityUrl = 'http://127.0.0.1:18791'
try {
    $af = (wsl.exe -d $TmsDistro -e bash -lc 'cat ~/.mem0/authority-url 2>/dev/null' 2>$null |
        Where-Object { "$_".Trim() } | Select-Object -First 1)
    if ("$af".Trim()) { $TmsAuthorityUrl = "$af".Trim().TrimEnd('/') }
    elseif ($TmsCfg -and $TmsCfg.AuthorityUrl) { $TmsAuthorityUrl = ([string]$TmsCfg.AuthorityUrl).Trim().TrimEnd('/') }
} catch {}
$TmsAuthorityIsLoopback = $TmsAuthorityUrl -match '^https?://(127\.0\.0\.1|localhost|0\.0\.0\.0|\[::1\])(:|/|$)'

# --------------------------------------------------------------------------
# Check registry: each dimension accumulates into its own list
# --------------------------------------------------------------------------
$livenessRows  = @()
$invariantRows = @()
$recoveryRows  = @()

function Add-Check {
    param(
        [string]$Dimension,   # LIVENESS | INVARIANTS | RECOVERY
        [string]$Component,
        [string]$Status,      # OK | WARN | FAIL
        [string]$Detail = ''
    )
    $obj = [PSCustomObject]@{ Component = $Component; Status = $Status; Detail = $Detail }
    switch ($Dimension) {
        'LIVENESS'   { $script:livenessRows  += $obj }
        'INVARIANTS' { $script:invariantRows += $obj }
        'RECOVERY'   { $script:recoveryRows  += $obj }
    }
}

# --------------------------------------------------------------------------
# v0.22 Phase E: dot-source the hook lib for the Pillar-2 verification helpers
# (Test-OffloadNoBlockInvariant, Measure-MemoryContextBudget) used by the
# R-offload + R-budget INVARIANTS checks below. The lib has no side effects at
# load. Prefer the deployed copy (beside this script's deployed home) and fall
# back to the repo copy; either way, fail-open if it cannot be sourced.
# --------------------------------------------------------------------------
$script:OffloadLibLoaded = $false
try {
    $libCandidates = @(
        (Join-Path $PSScriptRoot 'user-prompt-lib.ps1'),
        (Join-Path $TmsRepoWin 'scripts\windows\user-prompt-lib.ps1')
    )
    foreach ($lc in $libCandidates) {
        if ($lc -and (Test-Path $lc)) { . $lc; $script:OffloadLibLoaded = $true; break }
    }
} catch { $script:OffloadLibLoaded = $false }

# --------------------------------------------------------------------------
# Read API key once (used by multiple checks)
# --------------------------------------------------------------------------
$keyPath = "$TmsHomeUnc\.mem0\api-key"
$key = $null
try { $key = (Get-Content $keyPath -Raw -ErrorAction Stop).Trim() } catch {}

# ==========================================================================
# DIMENSION 1: LIVENESS
# Services up, ports listening, models loaded
# ==========================================================================

# L1: mem0 :18791 basic health
try {
    $h = Invoke-RestMethod -Uri "$TmsAuthorityUrl/health" -TimeoutSec 5
    $authNote = if ($TmsAuthorityIsLoopback) { '' } else { " (authority $TmsAuthorityUrl)" }
    if ($h.ok) { Add-Check 'LIVENESS' 'mem0 :18791' 'OK' "version=$($h.version) stack=$($h.stack)$authNote" }
    else        { Add-Check 'LIVENESS' 'mem0 :18791' 'WARN' "health.ok=false$authNote" }
} catch { Add-Check 'LIVENESS' 'mem0 :18791' 'FAIL' "$($_.Exception.Message) [$TmsAuthorityUrl]" }

# L2: mem0 deep health (Qdrant + embedder probe)
# W4: $hdTried records that L2 ALREADY attempted the call. Four downstream rows
# reuse $hd, and their `if ($hd -and $hd.checks)` guard could not tell "L2 has
# not run yet" from "L2 tried and failed" — so a single slow/hung /health/deep
# was re-probed four more times, each with its own timeout (worst case grew to
# ~120s once W4 raised I12 to 30s). A downstream row must now report the
# outage, never re-run into it.
$hdTried = $false
try {
    # W2: /health/deep now runs the sparse-leg canary (filtered scroll + a
    # keyword probe, first call may load the bm25 model) and the mojibake
    # scroll — 6s flapped on cold starts; 30 matches L8/R10.
    $hdTried = $true
    $hd = Invoke-RestMethod -Uri "$TmsAuthorityUrl/health/deep" -TimeoutSec 30
    if ($hd.ok) {
        # The embedding space the authority is bound to (embed_profile), when its server reports one.
        $hdSpace = if ($hd.embed_profile) { " profile=$($hd.embed_profile.profile) model=$($hd.embed_profile.model) template=$($hd.embed_profile.template_version) collection=$($hd.collection)" } else { '' }
        Add-Check 'LIVENESS' 'mem0 /health/deep' 'OK' "qdrant_points=$($hd.checks.qdrant.points) embed_dim=$($hd.checks.embedder.dim)$hdSpace"
    } else {
        $errs = @()
        if (-not $hd.checks.qdrant.ok)   { $errs += "qdrant:$($hd.checks.qdrant.error)" }
        if (-not $hd.checks.embedder.ok) { $errs += "embedder:$($hd.checks.embedder.error)" }
        # v0.20 Phase D (M6): keyless-degraded server flips /health/deep ok=false
        if ($hd.checks.canonical_key -and -not $hd.checks.canonical_key.ok) { $errs += 'canonical_key: not loaded (dpapi-fetch-key ExecStartPre failed - restart mem0)' }
        # AMS-09 (W2): a dead BM25 sparse leg also flips ok=false — name it here
        # so the L2 FAIL row is never an empty error list.
        if ($hd.checks.sparse_leg -and -not $hd.checks.sparse_leg.ok) { $errs += "sparse_leg: $(if ($hd.checks.sparse_leg.error) { $hd.checks.sparse_leg.error } else { 'BM25 leg dead (fastembed/slot/canary)' })" }
        # 1.34.0: search not bound to the rank fusion (mem0 ranks with its own formula) flips ok=false too.
        if ($hd.checks.fusion -and -not $hd.checks.fusion.ok) { $errs += "fusion: not bound (mode=$($hd.checks.fusion.mode), bypassed=$($hd.checks.fusion.searches.bypassed)$(if ($hd.checks.fusion.error) { ", $($hd.checks.fusion.error)" }); docs/systems/fusion.md)" }
        Add-Check 'LIVENESS' 'mem0 /health/deep' 'FAIL' ($errs -join '; ')
    }
} catch { Add-Check 'LIVENESS' 'mem0 /health/deep' 'FAIL' $_.Exception.Message }

# L3: Qdrant :6333 direct (bind check in INVARIANTS; liveness only here)
# Replica: the brain's Qdrant is loopback-bound (I1 FAILs anything else), so it
# is unreachable from here by design; its state is read from the authority's
# /health/deep (L2 already fetched it) instead of a probe that cannot succeed.
if ($TmsIsReplica) {
    if ($hd -and $hd.checks -and $hd.checks.qdrant) {
        if ($hd.checks.qdrant.ok) { Add-Check 'LIVENESS' 'Qdrant :6333' 'OK'   "replica role: local Qdrant dormant by design; authority qdrant ok, points=$($hd.checks.qdrant.points) (via /health/deep)" }
        else                      { Add-Check 'LIVENESS' 'Qdrant :6333' 'FAIL' "authority qdrant NOT ok: $($hd.checks.qdrant.error) (via /health/deep)" }
    } else {
        Add-Check 'LIVENESS' 'Qdrant :6333' 'WARN' 'replica role: local Qdrant dormant by design; authority /health/deep unavailable so its Qdrant state was not read (see the mem0 /health/deep row)'
    }
} else {
try {
    $qh = Invoke-RestMethod -Uri 'http://127.0.0.1:6333/healthz' -TimeoutSec 3 -ErrorAction Stop
    Add-Check 'LIVENESS' 'Qdrant :6333' 'OK' 'healthz OK'
} catch {
    # Try /collections as fallback (older Qdrant versions)
    try {
        Invoke-RestMethod -Uri 'http://127.0.0.1:6333/collections' -TimeoutSec 3 | Out-Null
        Add-Check 'LIVENESS' 'Qdrant :6333' 'OK' 'collections endpoint reachable'
    } catch { Add-Check 'LIVENESS' 'Qdrant :6333' 'FAIL' $_.Exception.Message }
}
}

# v1.12 F1 (file-wide pattern): PS 5.1 Invoke-RestMethod encodes a STRING -Body as
# Latin-1, so any non-ASCII byte (Spanish text, em-dashes) reaches FastAPI as invalid
# UTF-8 -> 400. EVERY -Body in this file therefore sends
# ([System.Text.Encoding]::UTF8.GetBytes($x)); GETs are untouched. Same fix as
# pre-tool-check.ps1 (719 silent 400s, 06-10..07-03).

# L4: the EmbeddingGemma embedder on llama-swap :11436 (v0.22 migration: replaced the
# Ollama :11435 nomic-embed-text backend; Ollama fully decommissioned 2026-06-13).
# Must return a vector of the authority's width via the OpenAI-compatible /v1/embeddings endpoint,
# under the alias of the embedding space the authority is bound to (see Get-TmsEmbedderExpectation).
# 2026-07-22: these two probes hit llama.cpp upstreams that were CPU-only at the time, which were
# slow for two legitimate reasons: a lazy first load after any llama-swap restart (measured
# ~7.4s) and box-wide CPU contention (embeddings latency has been observed spiking from a
# ~15-40ms baseline to 12s). The old 20s client timeout aborted such runs and reported FAIL,
# i.e. the health check manufactured its own failure. llama-swap's own healthCheckTimeout is
# 300s, so 20s was also stricter than the server it is checking. Raised to 90s.
#
# A timeout is now reported as WARN, not FAIL: "slow/cold" and "broken" are different states
# and only the second should read as a stack fault. A real HTTP error still FAILs, and now
# carries the RESPONSE BODY — llama-swap puts the actual cause there (e.g. an Application
# Control policy blocking the upstream binary), which a bare status code hides.
$probeTimeoutSec = 90
function Get-ProbeFailure {
    param($ErrorRecord)
    $msg = $ErrorRecord.Exception.Message
    $isTimeout = ($msg -match 'timed out|timeout|canceled|cancelled') -or
                 ($ErrorRecord.Exception -is [System.Threading.Tasks.TaskCanceledException])
    $detail = $null
    try { $detail = $ErrorRecord.ErrorDetails.Message } catch {}
    if ($detail) { $msg = "$msg | response: $detail" }
    return [pscustomobject]@{ IsTimeout = $isTimeout; Message = $msg }
}

# The embedding space the memory authority is bound to (mem0-server/embedder_profile.py is the one
# definition of it). Vectors from different models are different spaces even at the same 768
# width, so "an embedder answered with 768 numbers" does not say WHICH model answered. The
# identity that counts is the profile plus the llama-swap alias the vectors come from; the
# authority reports both on /health/deep (embed_profile: profile, model, template_version,
# collections) and this verifier reads them there instead of carrying names of its own.
#
# A replica embeds with ITS OWN llama-swap (wiki builds, the offline replica), so for a replica
# the authority's profile must be served locally under the alias this box's stack.env resolves
# for that profile. The authority's own alias cannot stand in for it: the native authority
# serves a private copy of the GGUF under a name of its own (embeddinggemma-ams).
#
# $TmsProfileStockModel is the last resort for that alias, used only when this box has no
# embedder_profile module to ask. It mirrors embedder_profile.py's `model=` per profile;
# EmbedderProfile.Tests.ps1 parses that file and fails when the two drift.
$TmsProfileStockModel = @{ 'egemma-300m' = 'embeddinggemma'; 'egemma2' = 'embeddinggemma2' }

function Get-TmsEmbedProfilePy {
    # Ask this box's deployed server venv (embedder_profile, the one definition) for a binding:
    # profile, llama-swap alias and memories collection, under this box's own env and stack.env.
    # -Profile asks for THAT profile's alias/collection (a replica asking about the authority's);
    # without it the answer is this box's active profile. $null when the venv or the module is
    # absent (a pre-profile deploy), the profile is unknown to it, or WSL does not answer.
    param([string]$Profile = '')
    if ($Profile -and $Profile -notmatch '^[a-z0-9][a-z0-9-]*$') { return $null }   # interpolated into a shell line
    $srv = "/home/$TmsWslUser/apps/mem0-server"
    $pre = if ($Profile) { "MEM0_EMBED_PROFILE=$Profile " } else { '' }
    $code = "import embedder_profile as ep; p = ep.active(); print('TMS-EMBED|%s|%s|%s' % (p.name, ep.embed_model(p), ep.collection('memories', p)))"
    try { $out = wsl.exe -d $TmsDistro -e bash -lc "cd $srv && $pre$srv/.venv/bin/python -c ""$code"" 2>/dev/null" } catch { return $null }
    foreach ($l in @($out)) {
        if ("$l" -match '^TMS-EMBED\|([a-z0-9-]+)\|([A-Za-z0-9._-]+)\|([A-Za-z0-9._-]+)\s*$') {
            return [pscustomobject]@{ Profile = $Matches[1]; Model = $Matches[2]; Collection = $Matches[3] }
        }
    }
    return $null
}

function Get-TmsEmbedderExpectation {
    # What the local :11436 embedder must be. $Hd is the authority's /health/deep (or $null);
    # $Remote is true when the authority is another box (a replica). Returns Profile, Model (the
    # alias to probe locally), Dim, Template, Collection, Source and Notes (WARN texts).
    param($Hd, [bool]$Remote = $false)
    # Source 'pre-profile literal': neither /health/deep nor the venv could name the space, so the
    # request is the one this verifier sent before profiles existed (EmbeddingGemma-300m, 768).
    $x = [pscustomobject]@{ Profile = $null; Model = 'embeddinggemma'; Dim = 768; Template = ''; Collection = ''; Source = 'pre-profile literal'; Notes = @() }
    $ap = if ($Hd) { $Hd.embed_profile } else { $null }
    if ($ap -and $ap.profile -and $ap.model) {
        $x.Profile  = [string]$ap.profile
        $x.Model    = [string]$ap.model
        $x.Template = [string]$ap.template_version
        $x.Source   = 'authority /health/deep'
        $x.Collection = [string]$(if ($Hd.collection) { $Hd.collection } else { $ap.collections.memories })
        if ($Hd.checks.embedder.ok -and $Hd.checks.embedder.dim) { $x.Dim = [int]$Hd.checks.embedder.dim }
        if ($Hd.checks.embedder.model -and [string]$Hd.checks.embedder.model -ne $x.Model) {
            $x.Notes += "authority probed its embedder as '$($Hd.checks.embedder.model)' but its profile names '$($x.Model)'"
        }
        if ($Hd.collection -and $ap.collections.memories -and [string]$Hd.collection -ne [string]$ap.collections.memories) {
            $x.Notes += "authority is bound to collection '$($Hd.collection)' but its profile '$($x.Profile)' names '$($ap.collections.memories)' (an env override, or a store from another space)"
        }
        if ($Remote) {
            $mine = Get-TmsEmbedProfilePy -Profile $x.Profile
            if ($mine) { $x.Model = $mine.Model }
            elseif ($TmsProfileStockModel.ContainsKey($x.Profile)) { $x.Model = $TmsProfileStockModel[$x.Profile] }
            $x.Source = 'authority /health/deep, alias resolved on this box'
            $own = Get-TmsEmbedProfilePy
            if ($own -and $own.Profile -ne $x.Profile) {
                $x.Notes += "this box's own embedder profile is '$($own.Profile)' but the authority is bound to '$($x.Profile)' (wiki builds and the offline replica would embed in another space)"
            }
        }
        return $x
    }
    $own = Get-TmsEmbedProfilePy
    if ($own) {
        $x.Profile = $own.Profile; $x.Model = $own.Model; $x.Collection = $own.Collection
        $x.Source = 'this box server venv (authority reported no embed_profile)'
    }
    return $x
}

$embExp = Get-TmsEmbedderExpectation -Hd $hd -Remote ($TmsIsReplica -or -not $TmsAuthorityIsLoopback)
if ($embExp.Notes.Count -gt 0) { Add-Check 'LIVENESS' 'embedder identity' 'WARN' ($embExp.Notes -join '; ') }
try {
    # 'title: none | text: ' is the document prefix both EmbeddingGemma generations use
    # (embedder_profile._EG_DOC; EmbedderProfile.Tests.ps1 pins it).
    $embBody = @{model=$embExp.Model; input='title: none | text: ping'} | ConvertTo-Json
    $e = Invoke-RestMethod -Uri 'http://127.0.0.1:11436/v1/embeddings' -Method Post -Body ([System.Text.Encoding]::UTF8.GetBytes($embBody)) -ContentType 'application/json' -TimeoutSec $probeTimeoutSec
    $dim = @($e.data[0].embedding).Count
    $embId = if ($embExp.Profile) { "$($embExp.Profile)/$($embExp.Model)" } else { $embExp.Model }
    $embWhy = if ($embExp.Profile) { " [profile+alias from $($embExp.Source)$(if ($embExp.Template) { ", template $($embExp.Template)" })]" } else { '' }
    if ($dim -eq $embExp.Dim) { Add-Check 'LIVENESS' 'EmbeddingGemma :11436' 'OK'   "$embId live, dim=$dim$embWhy" }
    else                      { Add-Check 'LIVENESS' 'EmbeddingGemma :11436' 'WARN' "$embId responded but dim=$dim (expected $($embExp.Dim))$embWhy" }
} catch {
    $f = Get-ProbeFailure $_
    if ($f.IsTimeout) { Add-Check 'LIVENESS' 'EmbeddingGemma :11436' 'WARN' "no response in ${probeTimeoutSec}s (model cold or contended, not necessarily down)" }
    elseif ($embExp.Profile) { Add-Check 'LIVENESS' 'EmbeddingGemma :11436' 'FAIL' "probe as alias '$($embExp.Model)' failed - this box's llama-swap must serve it for profile $($embExp.Profile): $($f.Message)" }
    else                     { Add-Check 'LIVENESS' 'EmbeddingGemma :11436' 'FAIL' $f.Message }
}

# L5: bge-reranker-v2-m3 on llama-swap :11436.
# W4 (review F11): THIS is the reranker capability's active exerciser, and it stays
# here on purpose. /health/deep must NOT run an active rerank probe — deploy.sh gates
# on that endpoint immediately after a restart, and this is a cross-encoder that
# routinely needs the full 90s budget below on a cold or contended box; an active
# probe there would hang deploys. The server therefore exposes only PASSIVE counters
# (checks.reranker, bumped by real search traffic) and the `reranker` manifest row
# reads those. This row is where 90s is affordable, so it is where the real call lives.
# The passive counters are echoed below when L2 already fetched /health/deep — read
# from the EXISTING $hd only, never a fresh call (see the amplification note at L2).
try {
    $rerankBody = @{model='bge-reranker-v2-m3'; query='ping'; documents=@('a','b','c'); top_n=3} | ConvertTo-Json
    $r = Invoke-RestMethod -Uri 'http://127.0.0.1:11436/v1/rerank' -Method Post -Body ([System.Text.Encoding]::UTF8.GetBytes($rerankBody)) -ContentType 'application/json' -TimeoutSec $probeTimeoutSec
    $rrStats = ''
    if ($hd -and $hd.checks -and $hd.checks.reranker) {
        $rrStats = " (server passive: ok_total=$($hd.checks.reranker.ok_total) consecutive_failures=$($hd.checks.reranker.consecutive_rerank_failures))"
    }
    if ($r.results -and $r.results.Count -eq 3) { Add-Check 'LIVENESS' 'bge-reranker :11436' 'OK' "live + ordered 3 docs$rrStats" }
    else                                         { Add-Check 'LIVENESS' 'bge-reranker :11436' 'WARN' "responded but unexpected shape$rrStats" }
} catch {
    $f = Get-ProbeFailure $_
    if ($f.IsTimeout) { Add-Check 'LIVENESS' 'bge-reranker :11436' 'WARN' "no response in ${probeTimeoutSec}s (model cold or contended, not necessarily down)" }
    else              { Add-Check 'LIVENESS' 'bge-reranker :11436' 'FAIL' $f.Message }
}

# L6: mem0 list pagination (> default cap of 20 returned when limit=100)
if ($key) {
    try {
        $r = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories?user_id=$TmsWslUser&limit=100" -Headers @{'X-API-Key'=$key} -TimeoutSec 10
        $n = @($r.results).Count
        if    ($n -gt 20) { Add-Check 'LIVENESS' 'mem0 list pagination' 'OK'   "limit=100 returned $n records" }
        elseif ($n -eq 20){ Add-Check 'LIVENESS' 'mem0 list pagination' 'WARN' "limit=100 returned exactly 20 — top_k bug may have regressed" }
        else               { Add-Check 'LIVENESS' 'mem0 list pagination' 'OK'   "returned $n (small store — inconclusive)" }
    } catch { Add-Check 'LIVENESS' 'mem0 list pagination' 'FAIL' $_.Exception.Message }
}

# L7: MEMORY.md exists and is fresh
# Replica: the index is rebuilt on the brain; the copy under this box's WSL home is dormant (frozen at
# the cutover to the authority), and memory-index-refresh.ps1 skips on a replica by design. Its age is
# read from the authority's health (job_liveness.gather_age_h, the age of the gather receipt) instead.
try {
    $memPath = "$TmsHomeUnc\.mem0\MEMORY.md"
    if ($TmsIsReplica) {
        $jlM = if ($hd -and $hd.checks) { $hd.checks.job_liveness } else { $null }
        $gatherH = if ($jlM) { $jlM.gather_age_h } else { $null }
        if ($null -ne $gatherH) {
            if ($gatherH -lt 192) { Add-Check 'LIVENESS' 'MEMORY.md' 'OK'   "replica role: index is rebuilt on the brain; authority's last gather $([int]$gatherH)h ago (job_liveness.gather_age_h via /health/deep); the local copy is dormant and not read" }
            else                  { Add-Check 'LIVENESS' 'MEMORY.md' 'WARN' "replica role: authority's index gather is $([int]($gatherH / 24))d old (job_liveness.gather_age_h via /health/deep) - the brain's memory-index step is not completing" }
        } else {
            Add-Check 'LIVENESS' 'MEMORY.md' 'WARN' 'replica role: index is rebuilt on the brain; the authority did not report its gather age (/health/deep unavailable or no job_liveness.gather_age_h), so it was not read - the local copy is dormant and is not judged'
        }
    } elseif (Test-Path $memPath) {
        $age   = (Get-Date) - (Get-Item $memPath).LastWriteTime
        $lines = (Get-Content $memPath | Measure-Object -Line).Lines
        if ($age.TotalDays -lt 8) { Add-Check 'LIVENESS' 'MEMORY.md' 'OK'   "${lines} lines, $([int]$age.TotalHours)h old" }
        # W3/F19: MEMORY.md is rebuilt by memory-index-refresh.ps1 on its own 6h
        # throttle, DECOUPLED from the dream — the old "dream-consolidator may be
        # failing" hint misdiagnosed this row for months. The dream has its own
        # row now (L9).
        else                      { Add-Check 'LIVENESS' 'MEMORY.md' 'WARN' "${lines} lines but $([int]$age.TotalDays)d old (memory-index-refresh.ps1 is not running at SessionStart - it is decoupled from the dream)" }
    } else { Add-Check 'LIVENESS' 'MEMORY.md' 'WARN' 'not yet generated' }
} catch { Add-Check 'LIVENESS' 'MEMORY.md' 'WARN' $_.Exception.Message }

# L8 (W2, AMS-09): BM25 sparse-leg liveness. The lexical leg died silently for
# 33 days behind mem0's fastembed fail-soft while every health surface stayed
# green. /health/deep now runs a GATING sparse_leg check (encoder importable +
# collection slot + deterministic oldest-point retrieval canary); this row
# surfaces it and additionally WARNs when sparse coverage < 95% (a
# half-backfilled corpus is degraded, not dead — the server does not gate on
# coverage).
try {
    $slHd = if ($hd -and $hd.checks) { $hd } elseif ($hdTried) { $null } else { Invoke-RestMethod -Uri "$TmsAuthorityUrl/health/deep" -TimeoutSec 30 }
    $sl = $slHd.checks.sparse_leg
    if (-not $sl) {
        Add-Check 'LIVENESS' 'bm25 sparse leg' 'FAIL' '/health/deep has no sparse_leg check — server predates W2 (redeploy mem0-server)'
    } elseif (-not $sl.ok) {
        $why = @()
        if (-not $sl.fastembed) { $why += 'fastembed not importable (venv missing the dep - re-run install/1-wsl-services.sh)' }
        if (-not $sl.bm25_slot) { $why += 'collection has no bm25 sparse slot' }
        if ($sl.canary -and $sl.canary.ran -and -not $sl.canary.hit) { $why += "canary token '$($sl.canary.token)' did not retrieve its point (encoder/tokenizer drift?)" }
        if ($sl.error) { $why += [string]$sl.error }
        if (-not $why) { $why = @('sparse_leg ok=false') }
        Add-Check 'LIVENESS' 'bm25 sparse leg' 'FAIL' ($why -join '; ')
    } elseif ($sl.coverage -lt 0.95) {
        Add-Check 'LIVENESS' 'bm25 sparse leg' 'WARN' "leg alive (canary '$($sl.canary.token)' hit) but coverage $($sl.with_bm25)/$($sl.points) = $([Math]::Round(100*$sl.coverage,1))% < 95% - run the bm25 backfill"
    } else {
        Add-Check 'LIVENESS' 'bm25 sparse leg' 'OK' "canary '$($sl.canary.token)' hit; coverage $($sl.with_bm25)/$($sl.points) = $([Math]::Round(100*$sl.coverage,1))%"
    }
} catch { Add-Check 'LIVENESS' 'bm25 sparse leg' 'FAIL' $_.Exception.Message }

# L9 (W3, AMS-06): dream-cycle liveness from ARTIFACTS, never task history —
# tonight's installer re-run wiped LastTaskResult to "never ran" hours after a
# successful cycle, so Get-ScheduledTaskInfo is structurally untrustworthy.
# Sources: last-dream stamp (cycle reached a legitimate terminal state),
# prune.json (consolidation actually completed phase 4), gather.json (quiet-
# night disambiguator — review F5). FAIL needs corroboration (review F6): the
# nightly is fragile by design (sleep/travel) and dream-catchup self-heals.
try {
    if ($TmsRole -eq 'replica') {
        Add-Check 'LIVENESS' 'dream cycle' 'OK' 'replica role: dream not scheduled here by design (one-brain rule)'
    } elseif (-not $TmsRole) {
        # Diff-review fix 2 (bound F3): an unknown role cannot convict — a
        # receipt-less box may be a replica that never schedules the dream.
        Add-Check 'LIVENESS' 'dream cycle' 'WARN' 'role unknown (no Role in mem0-stack.config.psd1) - cannot judge dream liveness; re-run install/2-windows-config.ps1 to write the receipt'
    } else {
        $ldPath = Join-Path $env:USERPROFILE '.claude\state\last-dream'
        $dreamDir = Join-Path $env:USERPROFILE '.claude\state\dream'
        if (-not (Test-Path $ldPath)) {
            Add-Check 'LIVENESS' 'dream cycle' 'WARN' 'no last-dream stamp - the dream has never completed on this box'
        } else {
            $ldEpoch = [long]((Get-Content $ldPath -Raw).Trim())
            $ldAgeH  = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $ldEpoch) / 3600.0
            $pruneP  = Join-Path $dreamDir 'prune.json'
            $gatherP = Join-Path $dreamDir 'gather.json'
            $pruneAgeH = if (Test-Path $pruneP) { ((Get-Date) - (Get-Item $pruneP).LastWriteTime).TotalHours } else { $null }
            $quietNight = $false
            if (Test-Path $gatherP) {
                try {
                    $g = Get-Content $gatherP -Raw | ConvertFrom-Json
                    $gAgeH = ((Get-Date) - (Get-Item $gatherP).LastWriteTime).TotalHours
                    # dry_run receipts cannot vouch for a quiet night (fix 5).
                    if ($gAgeH -lt 30 -and @($g.signals).Count -eq 0 -and -not $g.dry_run) { $quietNight = $true }
                } catch {}
            }
            if ($ldAgeH -lt 30) {
                if ($null -ne $pruneAgeH -and $pruneAgeH -lt 30) {
                    Add-Check 'LIVENESS' 'dream cycle' 'OK' "cycle + consolidation completed $([int]$ldAgeH)h ago (prune receipt fresh)"
                } elseif ($quietNight) {
                    Add-Check 'LIVENESS' 'dream cycle' 'OK' "cycle ran $([int]$ldAgeH)h ago; nothing to consolidate (quiet night - gather.json 0 signals)"
                } elseif ($null -ne $pruneAgeH -and $pruneAgeH -gt 72) {
                    Add-Check 'LIVENESS' 'dream cycle' 'FAIL' "cycles are running (stamp $([int]$ldAgeH)h) but NOT consolidating (prune receipt $([int]($pruneAgeH/24))d old, nights not quiet) - the AMS-06 signature; check dream.log for mutex/malformed-JSON skips"
                } else {
                    $pruneDesc = if ($null -ne $pruneAgeH) { "$([int]$pruneAgeH)h old" } else { 'absent' }
                    Add-Check 'LIVENESS' 'dream cycle' 'WARN' "cycle ran $([int]$ldAgeH)h ago but the consolidation receipt is $pruneDesc - one skipped night is tolerable; investigate if it repeats"
                }
            } elseif ($ldAgeH -le 48) {
                Add-Check 'LIVENESS' 'dream cycle' 'WARN' "last cycle $([int]$ldAgeH)h ago (box likely slept) - dream-catchup should self-heal at the next session; re-check in 30m"
            } else {
                $debt = $false
                foreach ($f in 'promote-queue.jsonl') {
                    $fp = Join-Path $env:USERPROFILE ".claude\state\$f"
                    if ((Test-Path $fp) -and ((Get-Item $fp).Length -gt 0)) { $debt = $true }
                }
                $failedRecovery = $false
                $lcPath = Join-Path $env:USERPROFILE '.claude\state\last-dream-catchup'
                if (Test-Path $lcPath) {
                    try {
                        $lcEpoch = [long]((Get-Content $lcPath -Raw).Trim())
                        $lcAgeMin = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $lcEpoch) / 60.0
                        # Diff-review fix 1: the catchup stamp records a DECISION
                        # (every 6h-throttled pass, including "fresh, skip"), so
                        # ">30min old" is true ~always and convicted every long
                        # sleep as "genuinely stuck". Failed-recovery evidence
                        # needs a RECENT decision (<=6h) that MUST have invoked
                        # (catchup force-invokes at >72h regardless of debt) with
                        # the stamp still stale afterward.
                        if ($lcAgeMin -gt 30 -and $lcAgeMin -le 360 -and $ldAgeH -gt 72) { $failedRecovery = $true }
                    } catch {}
                }
                if ($debt -or $failedRecovery) {
                    Add-Check 'LIVENESS' 'dream cycle' 'FAIL' "last cycle $([int]($ldAgeH/24))d ago WITH $(if ($debt) { 'standing debt (promote queue non-empty)' } else { 'a catchup that ran >30m ago and did not recover' }) - consolidation is genuinely stuck"
                } else {
                    Add-Check 'LIVENESS' 'dream cycle' 'WARN' "last cycle $([int]($ldAgeH/24))d ago, no debt evidence - long sleep/travel is normal for this box; catchup will fire on the next session"
                }
            }
        }
    }
} catch { Add-Check 'LIVENESS' 'dream cycle' 'WARN' $_.Exception.Message }

# L10 (W3, AMS-05/§3): the capability manifest verdicts, computed server-side
# (capabilities.py evaluate() over /health/deep's own checks). Dead REQUIRED
# capabilities for this box's role FAIL; unknowns are WARN-class visibility
# (they are W4's revive-or-bury worklist, not silent gaps).
try {
    $capHd = if ($hd -and $hd.checks) { $hd } elseif ($hdTried) { $null } else { Invoke-RestMethod -Uri "$TmsAuthorityUrl/health/deep" -TimeoutSec 30 }
    $cap = $capHd.checks.capabilities
    if (-not $capHd) {
        Add-Check 'LIVENESS' 'capability manifest' 'WARN' 'deep health unavailable (see the mem0 /health/deep row) - capability verdicts not read'
    } elseif (-not $cap) {
        Add-Check 'LIVENESS' 'capability manifest' 'WARN' '/health/deep has no capabilities check - server predates W3 (redeploy mem0-server)'
    } else {
        $deadReq = @($cap.dead_required)
        $unk = @($cap.unknown)
        if ($deadReq.Count -gt 0) {
            Add-Check 'LIVENESS' 'capability manifest' 'FAIL' "DEAD required capability(ies): $($deadReq -join ', ') - see docs/capability-manifest.md for each probe + remedy"
        } else {
            # W4: every row now has a probe. An 'unknown' here is an honest
            # zero-signal state (idle box, no traffic yet), NOT a missing probe.
            # On a replica the manifest is the AUTHORITY's: its role and its unknowns describe the authority, not this box.
            if ($TmsIsReplica) {
                Add-Check 'LIVENESS' 'capability manifest' 'OK' "no dead required capabilities on the authority (authority role=$($cap.role), via /health/deep); $($unk.Count) unknown there (zero-signal on the authority - see docs/capability-manifest.md for each row's exerciser)"
            } else {
                Add-Check 'LIVENESS' 'capability manifest' 'OK' "no dead required capabilities (role=$($cap.role)); $($unk.Count) unknown (zero-signal on this box - see docs/capability-manifest.md for each row's exerciser)"
            }
        }
    }
} catch { Add-Check 'LIVENESS' 'capability manifest' 'WARN' $_.Exception.Message }


# ==========================================================================
# DIMENSION 2: INVARIANTS
# Security gates hold, bind constraints, tier policy enforced, search filters correct
# ==========================================================================

# I0: auto-memory store budgets. Every populated workspace index must stay under BOTH harness
# caps: 25,000 bytes (above it the file is not synced) and 200 lines (above it the tail is not
# injected, silently). Structural defects are asserted here too: an index line pointing at a
# missing file, a fact file nothing links to (invisible to every session), or the same slug
# linked twice. This is the row that would have caught the state that started this feature.
try {
    $storeLib = Join-Path $env:USERPROFILE '.claude\scripts\memory-store-lib.ps1'
    if (-not (Test-Path -LiteralPath $storeLib)) {
        Add-Check 'INVARIANTS' 'auto-memory store budgets' 'WARN' 'memory-store-lib.ps1 not deployed - re-run 2-windows-config.ps1'
    } else {
        . $storeLib
        $amStores = @(Get-AmStores) | Where-Object { -not $_.IsAlias }
        $bad = @(); $struct = @(); $unreadable = @()
        foreach ($amS in $amStores) {
            # Per-store guard: one unreadable store must not downgrade the whole row to a WARN
            # carrying an exception - this is the row meant to catch exactly that state.
            try {
                $amStats = Get-AmStoreStats -Store $amS
                # Caps come from the library that owns them, never re-typed here.
                if ($amStats.Bytes -ge $script:AmSyncLimitBytes)   { $bad += "$($amS.Workspace) $($amStats.Bytes)B" }
                if ($amStats.Lines -ge $script:AmInjectLimitLines) { $bad += "$($amS.Workspace) $($amStats.Lines) lines" }
                foreach ($fnd in @(Get-AmLintFindings -Store $amS)) {
                    if (@('orphan', 'dangling', 'dup-slug') -contains $fnd.kind) { $struct += "$($amS.Workspace)/$($fnd.file) $($fnd.kind)" }
                }
            } catch { $unreadable += "$($amS.Workspace): $($_.Exception.Message)" }
        }
        if ($unreadable.Count -gt 0) { $bad += ("unreadable: " + ($unreadable -join '; ')) }
        if ($bad.Count -gt 0) {
            Add-Check 'INVARIANTS' 'auto-memory store budgets' 'FAIL' ("over a hard cap: " + ($bad -join '; '))
        } elseif ($struct.Count -gt 0) {
            Add-Check 'INVARIANTS' 'auto-memory store budgets' 'WARN' ("$($struct.Count) structural finding(s): " + (($struct | Select-Object -First 4) -join '; '))
        } else {
            Add-Check 'INVARIANTS' 'auto-memory store budgets' 'OK' "$(@($amStores).Count) store(s) under both caps, 0 orphans/dangling/duplicates"
        }
    }
} catch { Add-Check 'INVARIANTS' 'auto-memory store budgets' 'WARN' $_.Exception.Message }

# I1: Qdrant bind — must NOT be 0.0.0.0 (v0.17 F.2.2)
# Replica: no listener is the designed state (dormant local store); a listener
# that IS up (travel mode) is still held to the loopback rule.
try {
    $listenLine = wsl.exe -d $TmsDistro -e bash -lc "ss -ltn 2>/dev/null | grep ':6333' | head -1"
    if      ($listenLine -match '127\.0\.0\.1:6333') { Add-Check 'INVARIANTS' 'Qdrant bind' 'OK'   '127.0.0.1:6333' }
    elseif  ($listenLine -match '0\.0\.0\.0:6333')   { Add-Check 'INVARIANTS' 'Qdrant bind' 'FAIL' '0.0.0.0:6333 — LAN-EXPOSED; fix qdrant.service to bind 127.0.0.1' }
    elseif  ($TmsIsReplica -and -not "$listenLine".Trim()) { Add-Check 'INVARIANTS' 'Qdrant bind' 'OK' 'replica role: no local listener (dormant read-replica store) - by design' }
    else                                              { Add-Check 'INVARIANTS' 'Qdrant bind' 'WARN' "unexpected: $listenLine" }
} catch { Add-Check 'INVARIANTS' 'Qdrant bind' 'FAIL' $_.Exception.Message }

# I16 (v1.20.5): the authority this box's health run just exercised must be the
# One-Brain-correct one: loopback on the brain (it IS the write authority), and
# NEVER loopback on a replica — a replica pointed at itself passes every
# reachability row above while its queued writes replay into a disposable local
# store and are lost. Same assertion 3-verify makes at install; this is the
# standing-health copy.
if ($TmsIsReplica) {
    if ($TmsAuthorityIsLoopback) { Add-Check 'INVARIANTS' 'memory authority (one-brain)' 'FAIL' "replica points at ITSELF ($TmsAuthorityUrl) - queued writes would replay into the disposable local store; re-run 2-windows-config.ps1 -Role replica -AuthorityUrl http://<brain-host>:18791" }
    else                         { Add-Check 'INVARIANTS' 'memory authority (one-brain)' 'OK'   "replica -> $TmsAuthorityUrl (~/.mem0/authority-url)" }
} elseif ($TmsRole -eq 'brain') {
    if ($TmsAuthorityIsLoopback) { Add-Check 'INVARIANTS' 'memory authority (one-brain)' 'OK'   "brain -> $TmsAuthorityUrl (local write authority)" }
    else                         { Add-Check 'INVARIANTS' 'memory authority (one-brain)' 'WARN' "brain role but authority is REMOTE ($TmsAuthorityUrl) - two boxes may both believe they are the brain; check ~/.mem0/authority-url and the receipt Role" }
} else {
    Add-Check 'INVARIANTS' 'memory authority (one-brain)' 'WARN' "role unknown (no Role in mem0-stack.config.psd1); authority probed: $TmsAuthorityUrl - re-run install/2-windows-config.ps1 to write the receipt"
}

# I2: llama-swap bind — must NOT be 0.0.0.0 (v0.17 F.2.2)
# 2026-07-14: llama-swap is not always a WSL service. On some workstations it runs
# WINDOWS-NATIVE (llama-swap.exe under a SYSTEM scheduled task, config C:\llama-swap\
# llama-swap.yaml), so the WSL-side `ss` probe below sees nothing and this check reported
# "no listener on :11436 (llama-swap may be down)" while llama-swap was in fact serving the
# embedder + reranker perfectly well — a permanently-wrong INVARIANT line on that host.
# Probe the Windows side FIRST and fall through to the WSL probe only if nothing is listening
# there, so the check is accurate on both deployment shapes.
try {
    $winLl = $null
    try {
        $winLl = Get-NetTCPConnection -State Listen -LocalPort 11436 -ErrorAction SilentlyContinue | Select-Object -First 1
    } catch { $winLl = $null }
    if ($winLl) {
        # Windows-native llama-swap. LocalAddress '::' / '0.0.0.0' == every interface (LAN-exposed).
        $la = [string]$winLl.LocalAddress
        if ($la -eq '127.0.0.1' -or $la -eq '::1') {
            Add-Check 'INVARIANTS' 'llama-swap bind' 'OK' "${la}:11436 (Windows-native)"
        } else {
            # Operator decision 2026-08-09 ("leave it"): the all-interfaces bind
            # is the ACCEPTED posture on a model-serving workstation — :11436 is
            # the shared inference endpoint other nodes rely on, so restricting
            # it would cut them off. A perpetual un-actionable WARN only trains
            # the reader to ignore WARNs; the exposure is stated on an OK line
            # instead. Revisit if auth lands in front or the node role changes.
            Add-Check 'INVARIANTS' 'llama-swap bind' 'OK' "${la}:11436 (Windows-native, all interfaces) — ACCEPTED RISK, operator 2026-08-09: shared inference endpoint for other nodes; no auth in front. To restrict: --listen 127.0.0.1:11436 in C:\llama-swap\start-llama-swap.cmd."
        }
    }
    else {
    $llLine = wsl.exe -d $TmsDistro -e bash -c "ss -tlpn 2>/dev/null | grep 11436 | head -1"
    if      ($llLine -match '127\.0\.0\.1:11436') { Add-Check 'INVARIANTS' 'llama-swap bind' 'OK'   '127.0.0.1:11436' }
    elseif  ($llLine -match '0\.0\.0\.0:11436' -or $llLine -match '\*:11436') {
        # On Linux, *:11436 is equivalent to 0.0.0.0:11436 (all interfaces)
        # v0.19 L9: remediation points at the systemd unit --listen flag — the actual
        # wildcard-bind source fixed in v0.18 Phase D. The yaml's llama-server cmd
        # lines already carry --host 127.0.0.1 (docs/systems/llama-swap-binding.md).
        Add-Check 'INVARIANTS' 'llama-swap bind' 'WARN' "LAN-exposed ($($llLine.Trim().Substring(0,[Math]::Min(60,$llLine.Trim().Length)))) — fix --listen in ~/.config/systemd/user/llama-swap.service to '--listen 127.0.0.1:11436', then: systemctl --user daemon-reload && systemctl --user restart llama-swap (see docs/systems/llama-swap-binding.md)"
    }
    elseif  ($llLine)                              { Add-Check 'INVARIANTS' 'llama-swap bind' 'WARN' "unexpected bind: $llLine" }
    else                                           { Add-Check 'INVARIANTS' 'llama-swap bind' 'WARN' 'no listener on :11436 (llama-swap may be down)' }
    }
} catch { Add-Check 'INVARIANTS' 'llama-swap bind' 'WARN' $_.Exception.Message }

# Replica: the four MUTATION probes below (I3+I10, I13, I4, I7) write to the shared
# store. They prove SERVER invariants, which the brain's own run proves every day;
# from a replica they would also depend on a canonical key this box does not
# serve (I3) and on the brain's loopback-only Qdrant (I13). One row each, by design.
if ($TmsIsReplica) {
    $replicaMutNote = 'replica role: mutation probe not run from a replica (server invariant, proven by the brain''s own health run)'
    Add-Check 'INVARIANTS' 'canonical immutability' 'OK' $replicaMutNote
    Add-Check 'INVARIANTS' 'admission gate'         'OK' $replicaMutNote
    Add-Check 'INVARIANTS' 'PUT payload survival'   'OK' $replicaMutNote
    Add-Check 'INVARIANTS' 'insight allowlist'      'OK' $replicaMutNote
    Add-Check 'INVARIANTS' 'PATCH /metadata'        'OK' $replicaMutNote
}

# I3: canonical immutability probe — POST evidence + assert PUT without HMAC = 403
if ($key -and -not $TmsIsReplica) {
    try {
        $probeText = "invariant-probe-$(Get-Random)"
        $addBody = @{
            messages  = $probeText
            user_id   = 'test-inv-healthcheck'
            infer     = $false
            metadata  = @{tier='evidence'; source='test-memorystack-invariant-probe'}
        } | ConvertTo-Json
        $addResp = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories" -Method Post -Body ([System.Text.Encoding]::UTF8.GetBytes($addBody)) `
            -ContentType 'application/json' -Headers @{'X-API-Key'=$key} -TimeoutSec 10
        $probeMid = $addResp.results[0].id

        if ($probeMid) {
            # Promote to canonical via HMAC (need the canonical key; skip if absent).
            # v0.19 Phase H resolution order (mirrors canonical_key_provider.py):
            #   1. runtime tmpfs key — present while mem0.service runs (injected by
            #      dpapi-fetch-key.sh ExecStartPre); visible over \\wsl.localhost 9P
            #   2. plaintext — dev/recovery only (removed at Phase H cutover)
            #   3. DPAPI blob decrypted natively (this script runs on Windows as the
            #      owning user, so ProtectedData::Unprotect works directly)
            $canonKey = $null
            $runtimeKeyPath = "$TmsDistroUnc\run\user\$TmsUid\mem0\canonical-key"
            $plainKeyPath   = "$TmsHomeUnc\.mem0\canonical-key"
            $dpapiBlobPath  = "$TmsHomeUnc\.mem0\canonical-key.dpapi"
            if (Test-Path $runtimeKeyPath) {
                $canonKey = (Get-Content $runtimeKeyPath -Raw).Trim()
            } elseif (Test-Path $plainKeyPath) {
                $canonKey = (Get-Content $plainKeyPath -Raw).Trim()
            } elseif (Test-Path $dpapiBlobPath) {
                try {
                    Add-Type -AssemblyName System.Security
                    $blobBytes = [System.IO.File]::ReadAllBytes($dpapiBlobPath)
                    $canonKey = [System.Text.Encoding]::UTF8.GetString(
                        [System.Security.Cryptography.ProtectedData]::Unprotect($blobBytes, $null, 'CurrentUser')).Trim()
                } catch { $canonKey = $null }
            }
            if ($canonKey) {
                $ts = [DateTime]::UtcNow.ToString('o') -replace '\+00:00', 'Z'
                $reason = 'healthcheck-probe'
                # Promotion signs format 2 (<ts>|<nonce>|promote|<mid>|<reason>) plus
                # X-User-Direct-Nonce, like the DELETE cleanup block below. The nonce-less
                # format 1 was removed in v0.20: the server answers 403 to it.
                $promoteNonce = [guid]::NewGuid().ToString()
                $msg = "$ts|$promoteNonce|promote|$probeMid|$reason"
                $hmacBytes = [System.Security.Cryptography.HMACSHA256]::new([System.Text.Encoding]::UTF8.GetBytes($canonKey)).ComputeHash([System.Text.Encoding]::UTF8.GetBytes($msg))
                $token = [Convert]::ToBase64String($hmacBytes)
                $tierBody = @{tier='canonical'; actor='user-direct'; reason=$reason} | ConvertTo-Json
                # Promote to canonical — if this throws, log WARN and bail
                $promoteOk = $false
                try {
                    Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/$probeMid/tier" -Method Patch `
                        -Body ([System.Text.Encoding]::UTF8.GetBytes($tierBody)) -ContentType 'application/json' `
                        -Headers @{'X-API-Key'=$key; 'X-User-Direct-Token'=$token; 'X-User-Direct-Ts'=$ts; 'X-User-Direct-Nonce'=$promoteNonce} -TimeoutSec 10 | Out-Null
                    $promoteOk = $true
                } catch {
                    Add-Check 'INVARIANTS' 'canonical immutability' 'WARN' "probe promote failed: $($_.Exception.Message.Substring(0,[Math]::Min(80,$_.Exception.Message.Length)))"
                    Add-Check 'INVARIANTS' 'admission gate' 'WARN' 'probe promote failed - admission-gate probe skipped'
                    try { Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/$probeMid" -Method Delete -Headers @{'X-API-Key'=$key} -TimeoutSec 5 | Out-Null } catch {}
                }
                if ($promoteOk) {
                    # Assert ungated PUT is blocked (canonical immutability gate)
                    $putBody = @{text='tampered'} | ConvertTo-Json
                    try {
                        $putResp = Invoke-WebRequest -Uri "$TmsAuthorityUrl/v1/memories/$probeMid" -Method Put `
                            -Body ([System.Text.Encoding]::UTF8.GetBytes($putBody)) -ContentType 'application/json' `
                            -Headers @{'X-API-Key'=$key} -TimeoutSec 5 -ErrorAction Stop
                        Add-Check 'INVARIANTS' 'canonical immutability' 'FAIL' "ungated PUT returned $($putResp.StatusCode) (expected 403)"
                    } catch {
                        $sc = $_.Exception.Response.StatusCode.value__
                        if ($sc -eq 403) { Add-Check 'INVARIANTS' 'canonical immutability' 'OK' 'ungated PUT correctly blocked (403)' }
                        else             { Add-Check 'INVARIANTS' 'canonical immutability' 'WARN' "ungated PUT returned $sc (expected 403)" }
                    }
                    # I10 (v0.19 M10): admission-gate behavioral probe — reuses the I3 record
                    # (now tier=canonical). A default-class search must NOT return it (Phase C
                    # apply_admission strips tier=canonical from durable class); the same search
                    # with query_class='canonical' MUST return it. Catches a rollback/partial
                    # redeploy of app.py that drops the apply_admission wiring, which every
                    # other INVARIANTS row missed (I6 tests the separate F.1.2 filter).
                    try {
                        $admBody = @{query=$probeText; filters=@{user_id='test-inv-healthcheck'}; limit=10; threshold=0.1; rerank=$false; hook_contract_version='17.0'} | ConvertTo-Json
                        $admDefault = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/search" -Method Post `
                            -Body ([System.Text.Encoding]::UTF8.GetBytes($admBody)) -ContentType 'application/json' -Headers @{'X-API-Key'=$key} -TimeoutSec 20
                        $defaultIds = @($admDefault.results | ForEach-Object { $_.id })
                        if ($defaultIds -contains $probeMid) {
                            Add-Check 'INVARIANTS' 'admission gate' 'FAIL' 'admission gate not filtering tier=canonical from default search'
                        } else {
                            $admCanonBody = @{query=$probeText; filters=@{user_id='test-inv-healthcheck'}; limit=10; threshold=0.1; rerank=$false; query_class='canonical'; hook_contract_version='17.0'} | ConvertTo-Json
                            $admCanon = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/search" -Method Post `
                                -Body ([System.Text.Encoding]::UTF8.GetBytes($admCanonBody)) -ContentType 'application/json' -Headers @{'X-API-Key'=$key} -TimeoutSec 20
                            $canonIds = @($admCanon.results | ForEach-Object { $_.id })
                            if ($canonIds -contains $probeMid) {
                                Add-Check 'INVARIANTS' 'admission gate' 'OK' 'canonical probe absent from default search, present via query_class=canonical'
                            } else {
                                Add-Check 'INVARIANTS' 'admission gate' 'WARN' 'canonical probe absent from BOTH searches (vector match may have missed; gate inconclusive)'
                            }
                        }
                    } catch { Add-Check 'INVARIANTS' 'admission gate' 'WARN' $_.Exception.Message }
                    # Cleanup — best-effort; errors are swallowed (don't double-log a check row)
                    # v0.18 fix-pass MED: v0.18 MED-7 added a nonce to the delete HMAC format
                    # (<ts>|<nonce>|delete|<mid>|<reason>); this block still signed the v0.17
                    # no-nonce payload, so every cleanup silently 403'd and leaked one
                    # canonical probe record per health run.
                    try {
                        $delTs = [DateTime]::UtcNow.ToString('o') -replace '\+00:00', 'Z'
                        $delNonce = [guid]::NewGuid().ToString()
                        $delReason = 'test cleanup'
                        $delMsg = "$delTs|$delNonce|delete|$probeMid|$delReason"
                        $delBytes = [System.Security.Cryptography.HMACSHA256]::new([System.Text.Encoding]::UTF8.GetBytes($canonKey)).ComputeHash([System.Text.Encoding]::UTF8.GetBytes($delMsg))
                        $delToken = [Convert]::ToBase64String($delBytes)
                        Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/$probeMid`?actor=user-direct&reason=test+cleanup" `
                            -Method Delete -Headers @{'X-API-Key'=$key; 'X-User-Direct-Token'=$delToken; 'X-User-Direct-Ts'=$delTs; 'X-User-Direct-Nonce'=$delNonce} -TimeoutSec 5 | Out-Null
                    } catch {
                        # Swallow — cleanup failure is not a health signal worth surfacing
                    }
                }
            } else {
                Add-Check 'INVARIANTS' 'canonical immutability' 'WARN' 'canonical key unavailable (no runtime tmpfs key, no plaintext, DPAPI decrypt failed) — cannot run immutability probe'
                Add-Check 'INVARIANTS' 'admission gate' 'WARN' 'canonical key unavailable - cannot run admission-gate probe'
                # Cleanup the evidence record
                try { Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/$probeMid" -Method Delete -Headers @{'X-API-Key'=$key} -TimeoutSec 5 | Out-Null } catch {}
            }
        } else {
            Add-Check 'INVARIANTS' 'canonical immutability' 'WARN' 'add returned no id — probe skipped'
        }
    } catch { Add-Check 'INVARIANTS' 'canonical immutability' 'WARN' $_.Exception.Message }
}

# I13 (W2, AMS-01 P0): PUT payload-survival canary. Every PUT used to destroy
# ALL custom payload metadata (mem0 rebuilds the payload; only tier was
# restored) — brand isolation broke on every updated record and tombstones
# became resurrectable. This probe proves THE LIVE SERVER preserves custom
# keys through a real PUT: POST rich-metadata evidence -> PUT new text ->
# read the Qdrant payload -> assert brand/source/project/tier survive AND
# data/text_lemmatized were recomputed for the NEW text (review F13) ->
# DELETE. Self-cleaning on every path, even assertion failure — the pre-fix
# live pytest suite leaked 2 damaged records; this probe must never leak.
if ($key -and -not $TmsIsReplica) {
    $psMid = $null
    try {
        # The collection the live server is bound to: its own /health/deep says so; failing that, the
        # server venv's embedder_profile does. Resolved before the probe writes anything.
        $psColl = if ($hd -and $hd.collection) { $hd.collection }
                  elseif ($hd -and $hd.embed_profile.collections.memories) { $hd.embed_profile.collections.memories }
                  else { (Get-TmsEmbedProfilePy).Collection }
        if (-not $psColl) { throw 'probe skipped: the bound collection could not be resolved (no /health/deep binding, no server venv embedder_profile)' }
        $psText1 = "put-survival-probe-$(Get-Random) alpha"
        $psText2 = "put-survival-probe-$(Get-Random) survived-zzqx"
        $psAddBody = @{
            messages  = $psText1
            user_id   = 'test-inv-healthcheck'
            infer     = $false
            metadata  = @{tier='evidence'; source='test-memorystack-put-survival'; brand='probe-brand'; project='probe-project'}
        } | ConvertTo-Json
        $psAdd = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories" -Method Post `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($psAddBody)) -ContentType 'application/json' `
            -Headers @{'X-API-Key'=$key} -TimeoutSec 10
        $psMid = $psAdd.results[0].id
        if ($psMid) {
            $psPutBody = @{text=$psText2} | ConvertTo-Json
            Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/$psMid" -Method Put `
                -Body ([System.Text.Encoding]::UTF8.GetBytes($psPutBody)) -ContentType 'application/json' `
                -Headers @{'X-API-Key'=$key} -TimeoutSec 15 | Out-Null
            # Read the raw Qdrant payload (the API's GET shape does not expose
            # every payload key; the payload IS the thing AMS-01 destroyed).
            $psQBody = @{ids=@($psMid); with_payload=$true} | ConvertTo-Json
            $psPts = Invoke-RestMethod -Uri "http://127.0.0.1:6333/collections/$psColl/points" -Method Post `
                -Body ([System.Text.Encoding]::UTF8.GetBytes($psQBody)) -ContentType 'application/json' -TimeoutSec 10
            $psPl = $psPts.result[0].payload
            $lost = @()
            if ($psPl.source -ne 'test-memorystack-put-survival') { $lost += 'source' }
            if ($psPl.brand -ne 'probe-brand')                    { $lost += 'brand' }
            if ($psPl.project -ne 'probe-project')                { $lost += 'project' }
            if ($psPl.tier -ne 'evidence')                        { $lost += 'tier' }
            $stale = @()
            if ($psPl.data -ne $psText2)                                { $stale += 'data' }
            if (-not ([string]$psPl.text_lemmatized).Contains('zzqx'))  { $stale += 'text_lemmatized' }
            if (-not $psPl.created_at)                                  { $stale += 'created_at(absent)' }
            if ($lost.Count -eq 0 -and $stale.Count -eq 0) {
                Add-Check 'INVARIANTS' 'PUT payload survival' 'OK' 'brand/source/project/tier survived a live PUT; data+text_lemmatized recomputed'
            } elseif ($lost.Count -gt 0) {
                Add-Check 'INVARIANTS' 'PUT payload survival' 'FAIL' "AMS-01 REGRESSION - PUT destroyed: $($lost -join ', ')"
            } else {
                Add-Check 'INVARIANTS' 'PUT payload survival' 'FAIL' "PUT did not recompute: $($stale -join ', ')"
            }
        } else {
            Add-Check 'INVARIANTS' 'PUT payload survival' 'WARN' 'add returned no id - probe skipped'
        }
    } catch { Add-Check 'INVARIANTS' 'PUT payload survival' 'WARN' $_.Exception.Message }
    finally {
        if ($psMid) {
            try { Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/$psMid" -Method Delete -Headers @{'X-API-Key'=$key} -TimeoutSec 5 | Out-Null } catch {}
        }
    }
}

# I12 (v0.20 Phase D M6): keyless-degraded server must FAIL INVARIANTS, not WARN.
# Post-Phase-H the keyless state is reachable in production (ExecStartPre=- swallows
# a dpapi-fetch-key.sh failure); the server then 503s every canonical/insight HMAC
# mutation. /health/deep now reports checks.canonical_key {ok, present, source,
# dpapi_blob}; key provisioned (blob on disk) but not loaded = hard FAIL (flips
# exit code 1). A dev box with no blob at all stays OK (promotions disabled by design).
try {
    # W4: 6 -> 30. The 6s budget was never raised when L2 went to 30 for the W2
    # sparse-leg canary + mojibake scroll, so on a slow/cold box this row timed out,
    # FAILed INVARIANTS and flipped the whole run's exit code to 1 while the server
    # was merely busy. 30 matches L2/L8/L10 and the endpoint's real worst case.
    $ckHd = if ($hd -and $hd.checks) { $hd } elseif ($hdTried) { $null } else { Invoke-RestMethod -Uri "$TmsAuthorityUrl/health/deep" -TimeoutSec 30 }
    $ck = $ckHd.checks.canonical_key
    if ($null -eq $ck) {
        Add-Check 'INVARIANTS' 'canonical key (server)' 'WARN' '/health/deep has no canonical_key check - pre-v0.20 server deployed? redeploy app.py + restart mem0'
    } elseif ($ck.present) {
        Add-Check 'INVARIANTS' 'canonical key (server)' 'OK' "loaded source=$($ck.source)"
    } elseif ($ck.dpapi_blob) {
        Add-Check 'INVARIANTS' 'canonical key (server)' 'FAIL' 'KEYLESS-DEGRADED: dpapi blob present but no key loaded - canonical/insight HMAC mutations 503; restart mem0 (re-runs dpapi-fetch-key ExecStartPre) or see docs/systems/dpapi-canonical-key.md Recovery'
    } else {
        Add-Check 'INVARIANTS' 'canonical key (server)' 'OK' 'no key configured (no dpapi blob) - dev box; canonical promotions disabled by design'
    }
} catch { Add-Check 'INVARIANTS' 'canonical key (server)' 'WARN' $_.Exception.Message }

# I4: insight tier exact-allowlist — POST insight without consolidator source must be 403
if ($key -and -not $TmsIsReplica) {
    try {
        $insBody = @{
            messages = "insight-probe-$(Get-Random)"
            user_id  = 'test-inv-healthcheck'
            infer    = $false
            metadata = @{tier='insight'; source='not-a-consolidator'}
        } | ConvertTo-Json
        try {
            $insResp = Invoke-WebRequest -Uri "$TmsAuthorityUrl/v1/memories" -Method Post `
                -Body ([System.Text.Encoding]::UTF8.GetBytes($insBody)) -ContentType 'application/json' -Headers @{'X-API-Key'=$key} -TimeoutSec 5 -ErrorAction Stop
            Add-Check 'INVARIANTS' 'insight allowlist' 'FAIL' "non-consolidator insight write returned $($insResp.StatusCode) (expected 403)"
        } catch {
            $sc = $_.Exception.Response.StatusCode.value__
            if ($sc -eq 403) { Add-Check 'INVARIANTS' 'insight allowlist' 'OK' 'non-consolidator insight correctly blocked (403)' }
            else             { Add-Check 'INVARIANTS' 'insight allowlist' 'WARN' "unexpected status $sc (expected 403)" }
        }
    } catch { Add-Check 'INVARIANTS' 'insight allowlist' 'WARN' $_.Exception.Message }
}

# I5: search filters retrievable=false correctly (retired records excluded)
if ($key) {
    try {
        $srBody = @{query='health probe'; filters=@{user_id=$TmsWslUser}; limit=5; threshold=0.1; rerank=$false; hook_contract_version='17.0'} | ConvertTo-Json
        $sr = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/search" -Method Post `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($srBody)) -ContentType 'application/json' -Headers @{'X-API-Key'=$key} -TimeoutSec 20
        $count = if ($sr.results) { @($sr.results).Count } else { 0 }
        $retiredInResults = @($sr.results | Where-Object { ($_.metadata.retrievable) -eq $false }).Count
        if ($retiredInResults -eq 0) { Add-Check 'INVARIANTS' 'search retrievable filter' 'OK'   "returned $count; 0 retired records leaked" }
        else                          { Add-Check 'INVARIANTS' 'search retrievable filter' 'FAIL' "$retiredInResults retired record(s) appeared in results" }
    } catch { Add-Check 'INVARIANTS' 'search retrievable filter' 'FAIL' $_.Exception.Message }
}

# I6: search excludes _canonical_intent by default
if ($key) {
    try {
        $srBody = @{query='health probe'; filters=@{user_id=$TmsWslUser}; limit=5; threshold=0.1; rerank=$false; hook_contract_version='17.0'} | ConvertTo-Json
        $sr = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/search" -Method Post `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($srBody)) -ContentType 'application/json' -Headers @{'X-API-Key'=$key} -TimeoutSec 20
        $ciLeaked = @($sr.results | Where-Object { ($_.metadata).'_canonical_intent' -eq $true }).Count
        if ($ciLeaked -eq 0) { Add-Check 'INVARIANTS' '_canonical_intent exclusion' 'OK'   '0 _canonical_intent records in default search' }
        else                  { Add-Check 'INVARIANTS' '_canonical_intent exclusion' 'FAIL' "$ciLeaked _canonical_intent record(s) leaked into default search" }
    } catch { Add-Check 'INVARIANTS' '_canonical_intent exclusion' 'WARN' $_.Exception.Message }
}

# I7: v0.13 PATCH /v1/memories/{id}/metadata round-trip
if ($key -and -not $TmsIsReplica) {
    try {
        $list = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories?user_id=$TmsWslUser&limit=1" -Headers @{'X-API-Key'=$key} -TimeoutSec 5
        if ($list.results -and $list.results.Count -gt 0) {
            $mid = $list.results[0].id
            # Only probe if it is not canonical (canonical requires HMAC for PATCH /metadata)
            $tier = $list.results[0].metadata.tier
            if ($tier -ne 'canonical') {
                $body = @{metadata=@{test_probe=$true}; actor='test-memorystack'; reason='healthcheck probe'} | ConvertTo-Json
                $r = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/$mid/metadata" -Method Patch `
                    -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json' -Headers @{'X-API-Key'=$key} -TimeoutSec 5
                if ($r.ok) { Add-Check 'INVARIANTS' 'PATCH /metadata' 'OK' "merged $($r.merged_keys -join ',')" }
                else        { Add-Check 'INVARIANTS' 'PATCH /metadata' 'WARN' 'response missing ok=true' }
                # Cleanup
                $cleanBody = @{metadata=@{test_probe=$false}; actor='test-memorystack'; reason='cleanup'} | ConvertTo-Json
                Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/$mid/metadata" -Method Patch `
                    -Body ([System.Text.Encoding]::UTF8.GetBytes($cleanBody)) -ContentType 'application/json' -Headers @{'X-API-Key'=$key} -TimeoutSec 5 | Out-Null
            } else {
                Add-Check 'INVARIANTS' 'PATCH /metadata' 'OK' 'skipped (first record is canonical; gate would need HMAC)'
            }
        } else { Add-Check 'INVARIANTS' 'PATCH /metadata' 'WARN' 'no records to probe against' }
    } catch { Add-Check 'INVARIANTS' 'PATCH /metadata' 'FAIL' $_.Exception.Message }
}

# I8: rerank=True search wiring
if ($key) {
    try {
        $body = @{query='health probe'; filters=@{user_id=$TmsWslUser}; limit=5; threshold=0.1; hook_contract_version='17.0'; rerank=$true} | ConvertTo-Json
        $r = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/search" -Method Post `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json' -Headers @{'X-API-Key'=$key} -TimeoutSec 30
        $reranked = $r.reranked
        $count    = if ($r.results) { @($r.results).Count } else { 0 }
        if ($reranked -or $count -lt 3) { Add-Check 'INVARIANTS' 'search rerank=True' 'OK'   "count=$count reranked=$reranked" }
        else                             { Add-Check 'INVARIANTS' 'search rerank=True' 'WARN' "count=$count reranked=null (should_rerank may have skipped)" }
    } catch { Add-Check 'INVARIANTS' 'search rerank=True' 'FAIL' $_.Exception.Message }
}

# I9: pip-audit (v0.17 F.2.4; v0.18 fix-pass HIGH: exit-code-first logic — the old
# OK condition "-not ($audit -match 'found vulnerability')" was structurally dead:
# pip-audit prints "Found N known vulnerabilities in M packages", which never matched,
# so vulnerable deps AND crashes both reported OK (exit code was masked by "| head").
try {
    $piPath = "/home/$TmsWslUser/apps/mem0-server/.venv/bin/pip-audit"
    $auditExists = wsl.exe -d $TmsDistro -e bash -c "test -x $piPath && echo yes || echo no"
    if ($auditExists -eq 'yes') {
        $audit = wsl.exe -d $TmsDistro -e bash -c "$piPath --progress-spinner=off 2>&1"
        $auditExit = $LASTEXITCODE
        if ($auditExit -eq 0 -and ($audit -match 'No known vulnerabilities')) {
            Add-Check 'INVARIANTS' 'pip-audit' 'OK' 'no known vulnerabilities'
        } elseif ($audit -match 'Found \d+ known vulnerabilit') {
            $summary = @($audit) | Where-Object { $_ -match 'Found \d+ known vulnerabilit' } | Select-Object -First 1
            Add-Check 'INVARIANTS' 'pip-audit' 'WARN' $summary
        } else {
            Add-Check 'INVARIANTS' 'pip-audit' 'WARN' "pip-audit did not complete (exit=$auditExit): $(@($audit) | Select-Object -First 1)"
        }
    } else {
        Add-Check 'INVARIANTS' 'pip-audit' 'WARN' 'pip-audit not installed; run: pip install pip-audit'
    }
} catch { Add-Check 'INVARIANTS' 'pip-audit' 'WARN' $_.Exception.Message }

# I11 (v0.19 M15/M10): hook-contract drift — the MED-17 unknown-version WARN was
# write-only (unmonitored journal). Grep the mem0 journal for it over the last 24h.
# Command MUST stay single-line (CRLF breaks bash — see R4 comment below).
# Test fingerprint exclusions (so test-generated WARNs never false-WARN health):
#   '-test'  — v0.19 convention: tests that deliberately send an unknown version
#              use a value containing '-test' (e.g. '99.0-test', test_episodic.py)
#   '99.9'   — legacy pre-v0.19 fixture value from the same test; journal entries
#              from runs before the rename would otherwise WARN for up to 24h
# Missing-version lines are logged INFO since v0.19 M10 and never match this grep.
if ($TmsIsReplica) {
    Add-Check 'INVARIANTS' 'hook-contract drift' 'OK' 'replica role: local mem0 journal is dormant by design; contract skew is observed on the brain'
} else {
try {
    $driftCount = wsl.exe -d $TmsDistro -e bash -c "journalctl --user -u mem0 --since '24 hours ago' --no-pager 2>/dev/null | grep 'MED-17:' | grep 'unknown hook_contract_version' | grep -vE -- '-test|99\.9' | wc -l"
    $driftN = ($driftCount -as [string]).Trim() -as [int]
    if ($null -eq $driftN) {
        Add-Check 'INVARIANTS' 'hook-contract drift' 'WARN' "journal grep returned non-numeric: $driftCount"
    } elseif ($driftN -eq 0) {
        Add-Check 'INVARIANTS' 'hook-contract drift' 'OK' '0 unknown-version WARNs in mem0 journal (24h)'
    } else {
        Add-Check 'INVARIANTS' 'hook-contract drift' 'WARN' "$driftN MED-17 unknown-version WARN(s) in mem0 journal (24h) - hook/server contract skew; check journalctl --user -u mem0"
    }
} catch { Add-Check 'INVARIANTS' 'hook-contract drift' 'WARN' $_.Exception.Message }
}

# I13 (v0.22 Phase E / R-offload, D7): the offload harness must provably never
# receive the [MEMORY CONTEXT] block. The block is produced ONLY by the
# UserPromptSubmit path (mem0-hook-client.exe + the daemon it spawns); two
# registration invariants keep mcp__local-offload__* (and every MCP call) off
# that path: (1) UserPromptSubmit binds only to the human-prompt client, never an
# mcp__ matcher/command (and UserPromptSubmit fires on human prompts only — never
# for tool/MCP calls or subagents); (2) no PreToolUse hook matcher names mcp__
# (the stack's gate is Bash|Edit|MultiEdit|Write). Parse the deployed Claude Code
# settings.json hooks and assert both. Fail-OPEN WARN if the config/helper is
# absent; FAIL only on a real violation (an mcp__ matcher/command on either path).
try {
    if (-not $script:OffloadLibLoaded) {
        Add-Check 'INVARIANTS' 'offload no-block (R-offload)' 'WARN' 'user-prompt-lib.ps1 not sourced - cannot run invariant (fail-open)'
    } else {
        $settingsPath = Join-Path $env:USERPROFILE '.claude\settings.json'
        $hooksObj = $null
        try {
            if (Test-Path $settingsPath) {
                $hooksObj = (Get-Content $settingsPath -Raw | ConvertFrom-Json).hooks
            }
        } catch { $hooksObj = $null }
        if ($null -eq $hooksObj) {
            Add-Check 'INVARIANTS' 'offload no-block (R-offload)' 'WARN' "settings.json hooks not found/parseable at $settingsPath (fail-open)"
        } else {
            $inv = Test-OffloadNoBlockInvariant -Hooks $hooksObj
            # The lib answers WARN both for "a foreign hook fires and no producer was found in the script
            # it names" (the script was read; nothing to act on) and for "a script could not be read" (the
            # check did not finish). Only the second is a WARN: it carries 'NOT VERIFIED'. The first is OK
            # with its note, so a hook the operator knowingly runs does not keep the verdict DEGRADED.
            if ($inv.Status -eq 'WARN' -and "$($inv.Detail)" -match '^a foreign PreToolUse hook fires' -and "$($inv.Detail)" -notmatch 'NOT VERIFIED') {
                Add-Check 'INVARIANTS' 'offload no-block (R-offload)' 'OK' $inv.Detail
            } else {
                Add-Check 'INVARIANTS' 'offload no-block (R-offload)' $inv.Status $inv.Detail
            }
        }
    }
} catch { Add-Check 'INVARIANTS' 'offload no-block (R-offload)' 'WARN' "fail-open: $($_.Exception.Message)" }

# I14 (v0.22 Phase E / R-budget, D8): the rendered [MEMORY CONTEXT] block must
# stay within a per-tier char-proxy budget derived from each tier's caps in
# model-tiers.json (small tightest by caps: 3/3/2 vs frontier 5/5/3). Render a
# worst-case (cap-filling, truncation-exercising) block per tier and assert each
# is <= its cap-implied ceiling. OPTIONAL precise leg: if $env:ANTHROPIC_API_KEY
# is set, call the Anthropic count_tokens API (NEVER tiktoken — it undercounts
# Claude 15-20%) and assert the small-tier block <= its token target; skip
# cleanly with no key. Non-fatal / fail-open: a render or API miss is a WARN, an
# over-budget tier is a WARN (visible drift), never a FAIL (no exit-1 flip).
try {
    if (-not $script:OffloadLibLoaded) {
        Add-Check 'INVARIANTS' 'memory-block budget (R-budget)' 'WARN' 'user-prompt-lib.ps1 not sourced - cannot render block (fail-open)'
    } else {
        $tiersCfg = $null
        foreach ($cand in @((Join-Path $PSScriptRoot 'model-tiers.json'),
                            (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'claude-config\model-tiers.json'))) {
            if ($cand -and (Test-Path $cand)) { $tiersCfg = $cand; break }
        }
        $budgetAudit = Join-Path $env:TEMP ("memstack-rbudget-" + [guid]::NewGuid().ToString('N') + '.jsonl')
        $overBudget = @()
        $tierChars = @()
        # v0.23: enumerate tiers from model-tiers.json — do NOT hardcode (the 'mid'
        # tier was removed when Sonnet folded into frontier). Fall back to the known set.
        $tierNames = @('frontier', 'small')
        if ($tiersCfg) {
            try { $tierNames = @((Get-Content $tiersCfg -Raw | ConvertFrom-Json).tiers.PSObject.Properties.Name) } catch {}
        }
        foreach ($t in $tierNames) {
            $m = Measure-MemoryContextBudget -Tier $t -ConfigPath $tiersCfg -AuditPath $budgetAudit
            $tierChars += "${t}=$($m.Chars)/$($m.Ceiling)"
            if (-not $m.WithinBudget) { $overBudget += "$t ($($m.Chars) > $($m.Ceiling))" }
        }
        try { if (Test-Path $budgetAudit) { Remove-Item $budgetAudit -Force -ErrorAction SilentlyContinue } } catch {}

        # Optional precise leg: Anthropic count_tokens on the small-tier block.
        $tokenNote = ''
        if ($env:ANTHROPIC_API_KEY) {
            try {
                $smallM = Measure-MemoryContextBudget -Tier 'small' -ConfigPath $tiersCfg -AuditPath $budgetAudit
                try { if (Test-Path $budgetAudit) { Remove-Item $budgetAudit -Force -ErrorAction SilentlyContinue } } catch {}
                if ($smallM.Block) {
                    $ctBody = @{
                        model    = 'claude-haiku-4-5'
                        messages = @(@{ role = 'user'; content = $smallM.Block })
                    } | ConvertTo-Json -Depth 6
                    $ctHeaders = @{
                        'x-api-key'         = $env:ANTHROPIC_API_KEY
                        'anthropic-version' = '2023-06-01'
                        'content-type'      = 'application/json'
                    }
                    $ct = Invoke-RestMethod -Uri 'https://api.anthropic.com/v1/messages/count_tokens' `
                        -Method Post -Headers $ctHeaders -Body ([System.Text.Encoding]::UTF8.GetBytes($ctBody)) -TimeoutSec 15
                    $smallTokenTarget = 600   # small-tier block token target (worst-case fixture)
                    $itok = [int]$ct.input_tokens
                    if ($itok -le $smallTokenTarget) { $tokenNote = "; small=${itok}tok <= ${smallTokenTarget} (count_tokens)" }
                    else { $tokenNote = "; small=${itok}tok > ${smallTokenTarget} target (count_tokens)"; $overBudget += "small-tokens ($itok > $smallTokenTarget)" }
                }
            } catch { $tokenNote = "; count_tokens leg skipped: $($_.Exception.Message.Substring(0,[Math]::Min(50,$_.Exception.Message.Length)))" }
        } else {
            $tokenNote = '; count_tokens leg skipped (no ANTHROPIC_API_KEY)'
        }

        if ($overBudget.Count -eq 0) {
            Add-Check 'INVARIANTS' 'memory-block budget (R-budget)' 'OK' ("all tiers within char-proxy budget [$($tierChars -join ' ')]" + $tokenNote)
        } else {
            Add-Check 'INVARIANTS' 'memory-block budget (R-budget)' 'WARN' ("over budget: $($overBudget -join ', ') [$($tierChars -join ' ')]" + $tokenNote)
        }
    }
} catch { Add-Check 'INVARIANTS' 'memory-block budget (R-budget)' 'WARN' "fail-open: $($_.Exception.Message)" }

# I15 (v0.30 / R-surface): canonical surfacing — the SessionStart brand block
# (storage-cap-check.sh) must fetch canonical via the SEARCH path (query_class=canonical),
# NOT the list endpoint. GET /v1/memories is a plain get_all(top_k) with no tier filter, so
# canonical facts outside the top-N window are silently dropped (the hook surfaced 1 of 7
# ai-ecosystem canonical facts - found 2026-06-19). Structural: the deployed hook uses the
# search path. Behavioral: that path returns the brand's canonical facts. Non-fatal / fail-open.
try {
    $scHook = Join-Path $env:USERPROFILE '.claude\scripts\storage-cap-check.sh'
    $surfBrand = 'ai-ecosystem'
    if (-not (Test-Path $scHook)) {
        Add-Check 'INVARIANTS' 'canonical surfacing (R-surface)' 'WARN' "deployed storage-cap-check.sh not found at $scHook"
    } elseif (-not (Select-String -Path $scHook -Pattern 'query_class.*canonical' -Quiet)) {
        Add-Check 'INVARIANTS' 'canonical surfacing (R-surface)' 'WARN' 'SessionStart hook fetches canonical via the LIST endpoint (lossy) - drops canonical facts outside the top-N window; repoint to query_class=canonical search'
    } elseif ($key) {
        $surfBody = @{ query='canonical ground-truth facts'; query_class='canonical'; threshold=0; limit=50; rerank=$false; hook_contract_version='17.0'; filters=@{ tier='canonical'; user_id=$TmsWslUser; brand=$surfBrand } } | ConvertTo-Json
        try {
            $surf = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/memories/search" -Method Post -Body ([System.Text.Encoding]::UTF8.GetBytes($surfBody)) -ContentType 'application/json' -Headers @{'X-API-Key'=$key} -TimeoutSec 15
            $surfCount = @($surf.results | Where-Object { $_.metadata.tier -eq 'canonical' }).Count
            if ($surfCount -gt 0) { Add-Check 'INVARIANTS' 'canonical surfacing (R-surface)' 'OK' "hook uses search path; $surfCount canonical fact(s) surfaceable for $surfBrand" }
            else { Add-Check 'INVARIANTS' 'canonical surfacing (R-surface)' 'WARN' "search path wired but 0 canonical returned for $surfBrand (populate canonical or check brand/user_id)" }
        } catch { Add-Check 'INVARIANTS' 'canonical surfacing (R-surface)' 'WARN' "search probe failed: $($_.Exception.Message.Substring(0,[Math]::Min(70,$_.Exception.Message.Length)))" }
    } else {
        Add-Check 'INVARIANTS' 'canonical surfacing (R-surface)' 'WARN' 'hook uses search path (structural OK); behavioral probe skipped (no API key)'
    }
} catch { Add-Check 'INVARIANTS' 'canonical surfacing (R-surface)' 'WARN' "fail-open: $($_.Exception.Message)" }


# ==========================================================================
# DIMENSION 3: RECOVERY
# Backup + schedule freshness, restore drill recency
# ==========================================================================

# R1: WSL systemd timers (decay-scan + stack-backup)
# Replica: deploy.sh (which installs the units) is brain-only; the timers mutate
# or snapshot the one shared store and belong on the brain. Absent by design.
if ($TmsIsReplica) {
    Add-Check 'RECOVERY' 'WSL systemd timers' 'OK' 'replica role: decay-scan/stack-backup run on the brain by design'
} else {
try {
    $timers  = wsl.exe -d $TmsDistro -e bash -c "systemctl --user list-timers --no-pager 2>/dev/null | grep -E 'decay-scan|stack-backup|l10-audit' || true"
    $decayOk  = $timers -match 'decay-scan'
    $backupOk = $timers -match 'stack-backup'
    if      ($decayOk -and $backupOk) { Add-Check 'RECOVERY' 'WSL systemd timers' 'OK'   'decay-scan + stack-backup enabled' }
    elseif  ($decayOk -or $backupOk)  { Add-Check 'RECOVERY' 'WSL systemd timers' 'WARN' "partial: decay=$decayOk backup=$backupOk" }
    else                               { Add-Check 'RECOVERY' 'WSL systemd timers' 'FAIL' 'neither decay-scan nor stack-backup timer found' }
} catch { Add-Check 'RECOVERY' 'WSL systemd timers' 'FAIL' $_.Exception.Message }
}

# R2: Windows Task Scheduler 3am Dream
# Role-aware like 3-verify: registered on the brain; on a replica it must be ABSENT
# (One-Brain Rule - consolidation mutates the one shared store, no cross-machine lock),
# so presence there is the FAIL and absence is the designed state.
try {
    $task = Get-ScheduledTask -TaskName 'ClaudeCode-DreamConsolidator-3am' -ErrorAction Stop
    $taskArgs = $task.Actions[0].Arguments
    if ($TmsIsReplica) {
        Add-Check 'RECOVERY' 'Task Scheduler 3am Dream' 'FAIL' "registered on a REPLICA (state=$($task.State)) - violates the One-Brain Rule; re-run 2-windows-config.ps1 -Role replica (it unregisters the nightly mutation tasks)"
    } elseif ($taskArgs -match 'dream-consolidate\.ps1') {
        Add-Check 'RECOVERY' 'Task Scheduler 3am Dream' 'OK' "state=$($task.State); script=dream-consolidate.ps1"
    } else {
        Add-Check 'RECOVERY' 'Task Scheduler 3am Dream' 'WARN' "state=$($task.State); script not dream-consolidate.ps1: $taskArgs"
    }
} catch {
    if ($TmsIsReplica) { Add-Check 'RECOVERY' 'Task Scheduler 3am Dream' 'OK'   'replica role: absent by design (one-brain rule)' }
    else               { Add-Check 'RECOVERY' 'Task Scheduler 3am Dream' 'FAIL' 'not registered' }
}

# R2b (W6 PR-A, roast F3): the 4:30am semantic-dedup task's LIVE action must
# execute the DEPLOYED copy. A destructive nightly job ran an unmanaged dev
# worktree's checkout for weeks while 3-verify's substring match stayed green
# — this probe reads the LIVE task (not installer text, the vacuity M6's
# mutation targets) and FAILS on any repo/worktree action path.
try {
    $dtask = Get-ScheduledTask -TaskName 'ClaudeCode-SemanticDedup-430am' -ErrorAction Stop
    $dArgs = $dtask.Actions[0].Arguments
    if ($TmsIsReplica) {
        Add-Check 'RECOVERY' 'dedup task launch path' 'FAIL' "registered on a REPLICA (state=$($dtask.State)) - violates the One-Brain Rule; re-run 2-windows-config.ps1 -Role replica (it unregisters the nightly mutation tasks)"
    } elseif ($dArgs -match '/mnt/[a-z]/(Dev|repos)') {
        Add-Check 'RECOVERY' 'dedup task launch path' 'FAIL' "LIVE action executes a repo/worktree path, not the deployed copy: $dArgs — re-run 2-windows-config.ps1 (repointed W6)"
    } elseif ($dArgs -match 'apps/mem0-scripts/semantic-dedup\.py') {
        Add-Check 'RECOVERY' 'dedup task launch path' 'OK' 'LIVE action executes the deployed ~/apps/mem0-scripts copy'
    } else {
        Add-Check 'RECOVERY' 'dedup task launch path' 'WARN' "unrecognized action shape: $dArgs"
    }
} catch {
    if ($TmsIsReplica) { Add-Check 'RECOVERY' 'dedup task launch path' 'OK'   'replica role: absent by design (one-brain rule)' }
    else               { Add-Check 'RECOVERY' 'dedup task launch path' 'WARN' 'task not registered on a brain - install incomplete; re-run 2-windows-config.ps1' }
}

# R2f (1.35.2): the replica's TAKEOVER. A replica takes over only through the mem0-offline-watcher task
# (3 failed probes of the authority -> restore the cached snapshot and start the local store), and it
# restores whatever set the cache holds, which only mem0-replica-cache-refresh keeps current. Nothing
# checked either before: a desktop replica ran as one with no watcher for four weeks, and both PC replicas
# held a two-day-old set with nothing to refresh it. The decisions are pure functions (tested in
# ReplicaTakeover.Tests.ps1); the row block only gathers the live task, state and record.
function Get-TmsWatcherVerdict {
    # $Task / $Info: the mem0-offline-watcher task and its Get-ScheduledTaskInfo ($null when absent).
    param([bool]$IsReplica, $Task, $Info, [bool]$RefreshTaskPresent, [datetime]$Now, [scriptblock]$PathExists = { param($p) Test-Path -LiteralPath $p })
    if (-not $IsReplica) {
        if ($Task -or $RefreshTaskPresent) { return @('FAIL', 'registered on the BRAIN: its go_online would stop the live mem0/qdrant - re-run 2-windows-config.ps1 (a brain run removes mem0-offline-watcher and mem0-replica-cache-refresh)') }
        return @('OK', 'brain role: absent by design (the watcher is for a replica)')
    }
    if (-not $Task) { return @('FAIL', 'NOT registered: this replica will not take over when the authority is down - re-run 2-windows-config.ps1 -Role replica (1.35.2 registers it) or scripts\travel\install-offline-watcher.ps1') }
    $args_ = [string]$Task.Actions[0].Arguments
    $script_ = if ($args_ -match '-File\s+"([^"]*offline-watcher\.ps1)"') { $Matches[1] } else { '' }
    if (-not $script_ -or -not (& $PathExists $script_)) { return @('FAIL', "the task runs a script that is not there: $args_ - re-run scripts\travel\install-offline-watcher.ps1 from the deployed checkout") }
    if ([string]$Task.State -eq 'Disabled') { return @('FAIL', 'the task is DISABLED: this replica will not take over') }
    if (-not $RefreshTaskPresent) { return @('WARN', 'ticking, but mem0-replica-cache-refresh is not registered, so the takeover snapshot is never refreshed - re-run scripts\travel\install-offline-watcher.ps1') }
    $last = if ($Info) { $Info.LastRunTime } else { $null }
    if (-not $last -or $last.Year -lt 2001) { return @('WARN', 'registered but has never run (it ticks every 2 min)') }
    $ageMin = ($Now - $last).TotalMinutes
    if ($ageMin -gt 15) { return @('WARN', "has not ticked for $([int]$ageMin) min (every 2 min expected; last run $last)") }
    # 267009 (SCHED_S_TASK_RUNNING) is the result a tick reports while it is still running: not a failure.
    if ([int64]$Info.LastTaskResult -eq 267009) { return @('OK', "armed: a tick is running now (started $([int][math]::Max(0, $ageMin)) min ago)") }
    if ([int64]$Info.LastTaskResult -ne 0) { return @('WARN', "last tick exited $($Info.LastTaskResult) ($([int]$ageMin) min ago)") }
    return @('OK', "armed: ticked $([int][math]::Max(0, $ageMin)) min ago, exit 0 (takes over after 3 failed probes, ~6 min)")
}

function Get-TmsReplicaCacheVerdict {
    # $Record: replica-cache-refresh.json ($null when absent); $NowEpoch/$Now: the clock, injectable.
    # A set stamp is yyyyMMdd-HHmmss in the authority's local time (stack-backup.sh).
    param($Record, [int64]$NowEpoch, [datetime]$Now, [double]$MaxRefreshAgeH = 36, [double]$MaxSetAgeH = 48)
    if (-not $Record) { return @('WARN', 'the snapshot cache has never been refreshed (1.35.2 mem0-replica-cache-refresh): a takeover restores whatever set was last copied by hand') }
    $state = [string]$Record.state
    $stamp = [string]$Record.local_stamp
    # The set's age from its manifest's file time (the authority's own clock, as copied: local_set_epoch),
    # else from the stamp, which is in the authority's local time and so only right when the zones match.
    $setAgeH = $null
    $se = 0L
    if ($null -ne $Record.local_set_epoch -and [int64]::TryParse("$($Record.local_set_epoch)", [ref]$se) -and $se -gt 0) { $setAgeH = ($NowEpoch - $se) / 3600.0 }
    else {
        $dt = [datetime]::MinValue
        if ($stamp -and [datetime]::TryParseExact($stamp, 'yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$dt)) { $setAgeH = ($Now - $dt).TotalHours }
    }
    $setTxt = if (-not $stamp) { 'nothing (the cache holds no complete set)' } elseif ($null -ne $setAgeH) { "$stamp ($([math]::Round($setAgeH, 1)) h old)" } else { "'$stamp'" }
    if ($state -eq 'running') {
        # A running record keeps the previous result (travel-mode.ps1 New-RunningRecord), so say both.
        $runH = if ($Record.started_epoch) { ($NowEpoch - [int64]$Record.started_epoch) / 3600.0 } else { 99 }
        if ($runH -le 2) { return @('OK', "a refresh is running (started $([int]($runH * 60)) min ago); until it ends a takeover restores $setTxt") }
        return @('WARN', "a refresh started $([math]::Round($runH, 1)) h ago never finished (killed or stalled; the watcher retries 6 h after it started); a takeover restores $setTxt")
    }
    $agoH = if ($Record.finished_epoch) { ($NowEpoch - [int64]$Record.finished_epoch) / 3600.0 } else { 999 }
    if (-not $stamp) { return @('WARN', "the cache holds no complete set, so a takeover has nothing to restore: $($Record.error)") }
    if ($Record.ok -ne $true) { return @('WARN', "last refresh $([math]::Round($agoH, 1)) h ago did NOT leave the cache current: $($Record.error); a takeover would restore $setTxt") }
    if ($agoH -gt $MaxRefreshAgeH) { return @('WARN', "last successful refresh was $([math]::Round($agoH, 1)) h ago (expected every 12 h while online); the cache holds $setTxt") }
    if ($null -ne $setAgeH -and $setAgeH -gt $MaxSetAgeH) { return @('WARN', "the cache holds $setTxt, pCloud's newest: is the authority's nightly backup + pCloud copy running?") }
    return @('OK', "a takeover restores $setTxt (refreshed $([math]::Round($agoH, 1)) h ago from $($Record.local_dir))")
}

try {
    $owTask = Get-ScheduledTask -TaskName 'mem0-offline-watcher' -ErrorAction SilentlyContinue
    $owInfo = if ($owTask) { $owTask | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue } else { $null }
    $rfPresent = [bool](Get-ScheduledTask -TaskName 'mem0-replica-cache-refresh' -ErrorAction SilentlyContinue)
    $v = Get-TmsWatcherVerdict -IsReplica $TmsIsReplica -Task $owTask -Info $owInfo -RefreshTaskPresent $rfPresent -Now (Get-Date)
    Add-Check 'RECOVERY' 'offline watcher (takeover)' $v[0] $v[1]
} catch { Add-Check 'RECOVERY' 'offline watcher (takeover)' 'WARN' "could not read the task: $($_.Exception.Message)" }
if ($TmsIsReplica) {
    try {
        $rfRec = $null
        $rfPath = Join-Path $env:USERPROFILE '.claude\state\replica-cache-refresh.json'
        try { if (Test-Path -LiteralPath $rfPath) { $rfRec = Get-Content -Raw -LiteralPath $rfPath | ConvertFrom-Json -ErrorAction Stop } } catch { $rfRec = $null }
        $v = Get-TmsReplicaCacheVerdict -Record $rfRec -NowEpoch ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) -Now (Get-Date)
        Add-Check 'RECOVERY' 'replica snapshot cache' $v[0] $v[1]
    } catch { Add-Check 'RECOVERY' 'replica snapshot cache' 'WARN' "could not read the refresh record: $($_.Exception.Message)" }
}

# R2c: the 5am auto-memory compactor (workspace stores are machine-local, so this row runs on
# every role). Since 1.25.0 (P4-1a) install/2-windows-config.ps1 step 1d RETIRES the task on a
# box whose store hub path is proven and keeps it only where that path is not proven. This row
# mirrors that decision with the SAME predicate (Get-AmHubPathGaps in memory-store-lib.ps1):
# absent + proven = OK, absent + not proven = FAIL, present = the action-shape checks. Before
# 1.31.3 it FAILed every absent task, so a clean install on a replica with HubHost reported FAIL.
try {
    if (-not (Get-Command Get-AmGitLockVerdict -ErrorAction SilentlyContinue)) {
        # Sibling first (the deployed self-test sits beside the deployed lib; a repo run uses the
        # repo lib), then the deployed path.
        foreach ($libCand in @((Join-Path $PSScriptRoot 'memory-store-lib.ps1'), (Join-Path $env:USERPROFILE '.claude\scripts\memory-store-lib.ps1'))) {
            if (Test-Path -LiteralPath $libCand) {
                . $libCand
                if (Get-Command Get-AmGitLockVerdict -ErrorAction SilentlyContinue) { break }
            }
        }
    }
    if (-not (Get-Command Get-AmGitLockVerdict -ErrorAction SilentlyContinue)) {
        Add-Check 'RECOVERY' 'auto-memory compactor task' 'WARN' 'memory-store-lib.ps1 predates the hub-path predicate - cannot judge; re-run 2-windows-config.ps1'
    } else {
        $ctask = Get-ScheduledTask -TaskName 'ClaudeCode-MemoryCompactor-5am' -ErrorAction SilentlyContinue
        $cHub = if ($TmsCfg -and $TmsCfg.HubHost) { ([string]$TmsCfg.HubHost).Trim() } else { '' }
        $cGaps = @(Get-AmHubPathGaps -HubHost $cHub)
        $cv = if ($ctask) {
            Get-AmCompactorTaskVerdict -Present $true -TaskArgs ([string]$ctask.Actions[0].Arguments) -TaskState ([string]$ctask.State) -HubGaps $cGaps
        } else {
            Get-AmCompactorTaskVerdict -Present $false -HubGaps $cGaps
        }
        Add-Check 'RECOVERY' 'auto-memory compactor task' $cv.Status $cv.Detail
        # 1.31.3: GUARD 0 skips silently when the store lock is held - the normal case for one
        # night, but a WEDGED holder makes every nightly skip forever with exit 0. The compactor
        # counts skipped nights in compact-lock-skips.json (cleared by a run that takes the lock).
        $skipState = $null
        try { $skipState = Read-AmJsonFile -Path (Join-Path $env:USERPROFILE '.claude\state\automemory\compact-lock-skips.json') } catch { $skipState = [pscustomobject]@{ skipped_nights = @(); skips = 0; holder = "unreadable skip file: $($_.Exception.Message)" } }
        $sv = Get-AmCompactorSkipVerdict -State $skipState -TaskPresent ([bool]$ctask)
        Add-Check 'RECOVERY' 'auto-memory compactor skipped nights' $sv.Status $sv.Detail
        # 1.31.3: a process killed mid-git (the installer's forced stop) can leave index.lock or
        # a ref lock that makes every later sync fail. The installer removes such locks when no
        # git process for the repo is alive and records it; this row reports that, and any
        # lock older than 10 minutes in a store git dir right now.
        $glSr = Join-Path $env:USERPROFILE '.claude\state\automemory'
        $glRec = $null
        try { $glRec = Read-AmJsonFile -Path (Join-Path $glSr 'git-lock-recovery.json') } catch { $glRec = $null }
        $glv = Get-AmGitLockVerdict -Record $glRec -StaleLocks @(Get-AmStaleGitLocks -StateRoot $glSr) -GitProcesses @(Get-AmCurrentUserGitProcesses)
        Add-Check 'RECOVERY' 'store history git locks' $glv.Status $glv.Detail
    }
} catch { Add-Check 'RECOVERY' 'auto-memory compactor task' 'WARN' "probe error: $($_.Exception.Message)" }

# R2e (WP-17): the correction queue. Capture appends every correction-shaped prompt to
# ~/.mem0/learn-rules.jsonl and learn-rules-drain.ps1 (spawned by memory-maintenance-spawn.ps1 on
# every role, hourly) posts them to the authority. A pending correction older than 48 h means the
# drain is not running or cannot reach the authority; the row is read-only and never drains.
try {
    if (-not (Get-Command Get-LearnRulesQueueStats -ErrorAction SilentlyContinue)) {
        Add-Check 'RECOVERY' 'corrections drain' 'WARN' 'user-prompt-lib.ps1 predates the queue-stats helper - cannot judge; re-run 2-windows-config.ps1'
    } else {
        $lrs = Get-LearnRulesQueueStats
        if ($lrs.stale -gt 0) {
            Add-Check 'RECOVERY' 'corrections drain' 'WARN' "$($lrs.stale) pending correction(s) older than 48h (oldest $([int]$lrs.oldest_hours)h, $($lrs.pending) pending) - learn-rules-drain.ps1 is not draining; see ~/.claude/logs/learn-rules-drain.log and the authority reachability rows"
        } else {
            Add-Check 'RECOVERY' 'corrections drain' 'OK' "$($lrs.pending) pending correction(s), none older than 48h"
        }
    }
} catch { Add-Check 'RECOVERY' 'corrections drain' 'WARN' "probe error: $($_.Exception.Message)" }

# R2d: WATCH THE WATCHER. A registered task proves nothing: it can be pinned to a vanished
# launcher, fail with LastTaskResult=1, or never fire because the box sleeps. If any store is
# over its compaction trigger and no run receipt has landed in 48h, the maintainer is silently
# dead - which is exactly how this stack has been bitten before.
try {
    $amState = Join-Path $env:USERPROFILE '.claude\state\automemory'
    $lintSummary = Join-Path $amState 'lint-summary.json'
    $receipts = Join-Path $amState 'compact-receipts.jsonl'
    if (-not (Test-Path -LiteralPath $lintSummary)) {
        Add-Check 'RECOVERY' 'auto-memory maintenance liveness' 'WARN' 'no lint summary yet (memory-lint.ps1 has not run since install)'
    } else {
        $ls = Get-Content -LiteralPath $lintSummary -Raw | ConvertFrom-Json
        $over = @($ls.stores | Where-Object { $_.over_trigger })
        $recAge = $null
        if (Test-Path -LiteralPath $receipts) { $recAge = [math]::Round(((Get-Date) - (Get-Item -LiteralPath $receipts).LastWriteTime).TotalHours, 1) }
        # 2026-09-03: a receipt within 48h proved nothing - the compactor stamped 'applied' while
        # leaving a store at 25,219 B, over the sync limit, for days. The verdict is the STATE: a
        # store at/over the sync limit right now, or whose latest receipt is unconverged, is a
        # FAIL regardless of how fresh the receipt is.
        # Measure LIVE, never the SessionStart lint snapshot: after a remediation the summary kept
        # saying 28.5 KB for hours while the store was already at 23 KB, and this row stayed red.
        $overLimit = @()
        if (Get-Command Get-AmStores -ErrorAction SilentlyContinue) {
            foreach ($amS2 in @(Get-AmStores) | Where-Object { -not $_.IsAlias }) {
                try { $st2 = Get-AmStoreStats -Store $amS2; if ($st2.Bytes -ge $script:AmSyncLimitBytes) { $overLimit += [pscustomobject]@{ workspace = $amS2.Workspace; bytes = $st2.Bytes } } } catch {}
            }
        } else {
            $overLimit = @($ls.stores | Where-Object { [int]$_.bytes -ge 25000 })
        }
        $unconv = @()
        if (Test-Path -LiteralPath $receipts) {
            $latest = @{}
            foreach ($rl in (Get-Content -LiteralPath $receipts)) { try { $ro = $rl | ConvertFrom-Json; if ($ro.workspace) { $latest[$ro.workspace] = $ro } } catch {} }
            $unconv = @($latest.Values | Where-Object { $_.status -eq 'applied-unconverged' -or $_.status -eq 'unconverged' } | ForEach-Object { $_.workspace })
        }
        if ($overLimit.Count -gt 0) {
            Add-Check 'RECOVERY' 'auto-memory maintenance liveness' 'FAIL' ("store(s) AT/OVER the 25,000 B sync limit now (the harness loads only part of the index): " + (($overLimit | ForEach-Object { "$($_.workspace) $($_.bytes)B" }) -join '; ') + " - run memory-compact.ps1 -Workspace <ws>; if it reports unconverged, doctrine lines must be re-homed by hand")
        } elseif ($unconv.Count -gt 0) {
            Add-Check 'RECOVERY' 'auto-memory maintenance liveness' 'FAIL' ("last compactor run UNCONVERGED for: " + ($unconv -join ', ') + " - doctrine-only overflow; re-home doctrine into topic files by hand")
        } elseif ($over.Count -eq 0) {
            Add-Check 'RECOVERY' 'auto-memory maintenance liveness' 'OK' "no store above trigger ($(@($ls.stores).Count) store(s) scanned)"
        } elseif ($null -ne $recAge -and $recAge -le 48) {
            Add-Check 'RECOVERY' 'auto-memory maintenance liveness' 'OK' "$($over.Count) store(s) above trigger; last compactor receipt ${recAge}h ago"
        } else {
            Add-Check 'RECOVERY' 'auto-memory maintenance liveness' 'FAIL' "$($over.Count) store(s) above trigger and no compactor receipt in 48h (last: $(if ($null -eq $recAge) { 'never' } else { "${recAge}h" })) - the nightly job is not running"
        }
    }
} catch { Add-Check 'RECOVERY' 'auto-memory maintenance liveness' 'WARN' $_.Exception.Message }

# R3: Latest backup manifest exists and is fresh (< 48h)
# Replica: the nightly snapshot set is produced on the brain (stack-backup runs
# there); a replica CONSUMES snapshots (restore-replica.ps1) and never writes them.
# Any manifests found here are leftovers from a pre-replica life, not a signal.
if ($TmsIsReplica) {
    Add-Check 'RECOVERY' 'backup manifest'        'OK' 'replica role: snapshots are produced on the brain by design'
    Add-Check 'RECOVERY' 'stack-backup unit state' 'OK' 'replica role: stack-backup.service is not installed here by design'
    Add-Check 'RECOVERY' 'restore drill <30d'      'OK' 'replica role: the restore drill proves the brain''s restore path; run it there'
} else {
try {
    $backupDir = "$TmsHomeUnc\.mem0\backups"
    if (Test-Path $backupDir) {
        $manifests = Get-ChildItem -Path $backupDir -Filter 'manifest-*.json' -ErrorAction SilentlyContinue |
                     Sort-Object LastWriteTime -Descending
        if ($manifests.Count -gt 0) {
            $latest = $manifests[0]
            $age = (Get-Date) - $latest.LastWriteTime
            if ($age.TotalHours -lt 48) {
                # 2026-08-24 review H1: the manifest is now TRUTHFUL (null = artifact
                # absent from that snapshot) — a fresh manifest full of nulls means the
                # backup RAN and captured nothing. Freshness alone turned a night where
                # every copy failed into a green row; read the nulls.
                $mfJson = $null
                try { $mfJson = Get-Content $latest.FullName -Raw | ConvertFrom-Json } catch {}
                $reqNull = @(); $optNull = @()
                if (-not $mfJson) {
                    Add-Check 'RECOVERY' 'backup manifest' 'WARN' "$($latest.Name) fresh but does not parse as JSON — stack-restore will refuse it"
                } elseif (-not $mfJson.files) {
                    # round-2 review: a manifest with no files block used to fall through to
                    # "all required artifacts present" for a check that never opened it.
                    Add-Check 'RECOVERY' 'backup manifest' 'FAIL' "$($latest.Name) has no files block — nothing can be verified; stack-restore will refuse it"
                } else {
                    foreach ($k in 'qdrant_snapshot','history_db','episodic_db','tier_ledger') {
                        if (-not $mfJson.files.$k) { $reqNull += $k }
                    }
                    # optionals WARN on a TRANSITION only (review R3): present in the previous
                    # manifest, null now = last night's copy failed. Never-produced artifacts
                    # (audit_baseline on a normal install) must not be a standing WARN.
                    $prevFiles = $null
                    if ($manifests.Count -gt 1) {
                        try { $prevFiles = (Get-Content $manifests[1].FullName -Raw | ConvertFrom-Json).files } catch {}
                    }
                    foreach ($k in 'memory_md','audit_baseline','claude_settings','l10_flags','l10_state','promote_review','stale_worksheet') {
                        $nowNull  = ($mfJson.files.PSObject.Properties[$k]) -and (-not $mfJson.files.$k)
                        $wasThere = $prevFiles -and $prevFiles.PSObject.Properties[$k] -and $prevFiles.$k
                        # transition (present->null) catches a copy that started failing; but
                        # the two IRREPLACEABLE optionals (operator hand-labels, queued human
                        # decisions) warn on ANY null - a source that silently vanishes never
                        # transitions and must not go silent forever (review R4).
                        $irreplaceable = $k -in 'stale_worksheet','promote_review'
                        if ($nowNull -and ($wasThere -or $irreplaceable)) { $optNull += $k }
                    }
                    if ($reqNull.Count -gt 0) {
                        Add-Check 'RECOVERY' 'backup manifest' 'FAIL' "$($latest.Name) is fresh but REQUIRED artifact(s) are null: $($reqNull -join ', ') — that night's copies failed (journalctl --user -u stack-backup)"
                    } elseif ($optNull.Count -gt 0) {
                        Add-Check 'RECOVERY' 'backup manifest' 'WARN' "$($latest.Name) fresh; optional artifact(s) null: $($optNull -join ', ')"
                    } else {
                        Add-Check 'RECOVERY' 'backup manifest' 'OK' "$($latest.Name) — $([int]$age.TotalHours)h old; all required artifacts present"
                    }
                }
            } else {
                Add-Check 'RECOVERY' 'backup manifest' 'WARN' "$($latest.Name) — $([int]$age.TotalDays)d old (stack-backup.sh may be failing)"
            }
        } else {
            Add-Check 'RECOVERY' 'backup manifest' 'WARN' "no manifest-*.json in $backupDir (run stack-backup-manifest.sh)"
        }
    } else {
        Add-Check 'RECOVERY' 'backup manifest' 'WARN' 'backups dir not found at ~/.mem0/backups'
    }
} catch { Add-Check 'RECOVERY' 'backup manifest' 'WARN' $_.Exception.Message }

# R3b (2026-08-24 review H1): the backup's exit code previously landed in an
# unmonitored grave — nothing anywhere read the unit state, so rc=1 nights were
# invisible while the fresh-manifest row stayed green.
try {
    $sbState = (wsl.exe -d $TmsDistro -e bash -c "systemctl --user is-failed stack-backup.service 2>/dev/null || true" | Select-Object -First 1)
    if ("$sbState".Trim() -eq 'failed') {
        Add-Check 'RECOVERY' 'stack-backup unit state' 'FAIL' 'stack-backup.service is in FAILED state - last night''s backup errored (journalctl --user -u stack-backup)'
    } elseif (-not "$sbState".Trim()) {
        # round-2 review: an empty probe (user bus unreachable from the non-login
        # shell, or the distro down) must not read as green. NOTE: a MISSING unit
        # prints "inactive" (non-empty) and lands in the OK branch - R1's timer
        # probe is what catches an uninstalled stack-backup.
        Add-Check 'RECOVERY' 'stack-backup unit state' 'WARN' 'unit state unreadable (systemctl --user is-failed gave no output) - replica role, or the user bus is not reachable from this shell'
    } else {
        Add-Check 'RECOVERY' 'stack-backup unit state' 'OK' "unit state: $("$sbState".Trim())"
    }
} catch { Add-Check 'RECOVERY' 'stack-backup unit state' 'WARN' $_.Exception.Message }

# R4: Restore drill check (v0.19 M9 rewrite; v0.20 Phase E M10: mode+outcome honored)
# Proof = ~/.mem0/restore-drill.jsonl, appended by stack-restore.sh at the end of
# every completed run AND on failure (fields: ts, mode=dry-run|live, snapshot, outcome).
# Reading the drill's own artifact instead of grepping git commit messages makes the
# check self-match-proof: a commit MENTIONING "restore drill" (e.g. the commit that
# fixed this very check) can never turn R4 green — only an actual stack-restore.sh
# run can.
# v0.20 M10 decision logic (an indefinite chain of dry-runs no longer satisfies):
#   1. tail entry has outcome != ok            -> WARN (latest drill FAILED — outcome != ok never satisfies)
#   2. live drill with outcome=ok, age < 90d   -> OK   (the restore path is actually proven)
#   3. any drill < 30d (dry-run-only chain)    -> WARN dry-run only, live restore unproven
#   4. last drill >= 30d / no entry            -> WARN (existing staleness/no-drill messages)
# A live drill is safe by design: stack-restore.sh targets ALTERNATE collection/db
# paths (memories-restore, episodic-restore.db) — hence the remediation drops --dry-run.
# v0.18 Phase H convention still applies: commands must stay single-line — a
# multi-line here-string sends CRLF into bash ($'\r': command not found) and the
# empty result false-WARNed R4 throughout v0.17/v0.18.
try {
    $drillLine = wsl.exe -d $TmsDistro -e bash -c "tail -1 /home/$TmsWslUser/.mem0/restore-drill.jsonl 2>/dev/null"
    $liveLine  = wsl.exe -d $TmsDistro -e bash -c "grep -E 'mode.:.live' /home/$TmsWslUser/.mem0/restore-drill.jsonl 2>/dev/null | grep -E 'outcome.:.ok' | tail -1"
    $drill = $null; $live = $null
    if ($drillLine) { try { $drill = (($drillLine -as [string]).Trim()) | ConvertFrom-Json } catch {} }
    if ($liveLine)  { try { $live  = (($liveLine  -as [string]).Trim()) | ConvertFrom-Json } catch {} }
    # grep is only a candidate-selector — re-verify the parsed fields (back-compat:
    # entries missing mode/outcome can never count as a proven live drill)
    if ($live -and -not ($live.mode -eq 'live' -and $live.outcome -eq 'ok' -and $live.ts)) { $live = $null }
    $liveOkFresh = $false
    if ($live) {
        $liveAge = (Get-Date) - [datetime]$live.ts
        if ($liveAge.TotalDays -lt 90) { $liveOkFresh = $true }
    }
    if ($drill -and $drill.ts -and $drill.outcome -and $drill.outcome -ne 'ok') {
        Add-Check 'RECOVERY' 'restore drill <30d' 'WARN' "last drill FAILED: $($drill.ts) mode=$($drill.mode) snapshot=$($drill.snapshot) outcome=$($drill.outcome) - fix the restore path, then run: bash scripts/wsl/stack-restore.sh --snapshot <TS>"
    } elseif ($liveOkFresh) {
        Add-Check 'RECOVERY' 'restore drill <30d' 'OK' "live drill $($live.ts) outcome=ok snapshot=$($live.snapshot) ($([int]$liveAge.TotalDays)d ago)"
    } elseif ($drill -and $drill.ts) {
        $drillAge = (Get-Date) - [datetime]$drill.ts
        if ($drillAge.TotalDays -lt 30) {
            $since = if ($live) { "last live ok $($live.ts)" } else { 'never' }
            Add-Check 'RECOVERY' 'restore drill <30d' 'WARN' "dry-run only - live restore unproven ($since); run: bash scripts/wsl/stack-restore.sh --snapshot <TS> (no --dry-run; alternate targets are non-destructive)"
        } else {
            Add-Check 'RECOVERY' 'restore drill <30d' 'WARN' "last drill $($drill.ts) is $([int]$drillAge.TotalDays)d old - run: bash scripts/wsl/stack-restore.sh --snapshot <TS>"
        }
    } else {
        Add-Check 'RECOVERY' 'restore drill <30d' 'WARN' 'no entry in ~/.mem0/restore-drill.jsonl - run: bash scripts/wsl/stack-restore.sh --snapshot <TS>'
    }
} catch { Add-Check 'RECOVERY' 'restore drill <30d' 'WARN' $_.Exception.Message }
}

# R5: episodic.db health (v0.15)
if ($key) {
    try {
        $countResp = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/episodes/count" -Headers @{'X-API-Key'=$key} -TimeoutSec 5
        $n        = if ($countResp.count) { [int]$countResp.count } else { 0 }
        # 1.32.4: every prompt's checkpoint moves last_ended_at, so it cannot show the Stop-hook extraction
        # stopping. A server that reports last_complete_ended_at (the newest FINISHED episode) is read through
        # it, and a null there means nothing was ever finished; only an older server falls back to last_ended_at.
        $hasFinishedClock = [bool]$countResp.PSObject.Properties['last_complete_ended_at']
        $lastIso  = if ($hasFinishedClock) { $countResp.last_complete_ended_at } else { $countResp.last_ended_at }
        $lastWord = if ($hasFinishedClock) { 'last finished' } else { 'last' }
        if ($n -ge 1 -and $lastIso) {
            $ageHours = [int]((Get-Date) - [DateTime]::Parse($lastIso)).TotalHours
            if ($ageHours -lt 168) { Add-Check 'RECOVERY' 'episodic.db :v0.15' 'OK'   "$n episodes; $lastWord ${ageHours}h ago" }
            else                   { Add-Check 'RECOVERY' 'episodic.db :v0.15' 'WARN' "$n episodes but $lastWord ${ageHours}h ago (stale — L1a Stop hook may be failing)" }
        } elseif ($n -ge 1 -and $hasFinishedClock) {
            Add-Check 'RECOVERY' 'episodic.db :v0.15' 'WARN' "$n episodes but none finished (L1a Stop hook may be failing)"
        } elseif ($n -ge 1) {
            Add-Check 'RECOVERY' 'episodic.db :v0.15' 'WARN' "$n episodes; last_ended_at unset"
        } else {
            Add-Check 'RECOVERY' 'episodic.db :v0.15' 'WARN' 'empty (no Stop events captured yet — normal post-ship)'
        }
    } catch { Add-Check 'RECOVERY' 'episodic.db :v0.15' 'FAIL' $_.Exception.Message }
}

# R6: goals health (v0.16)
# AMS-57 (2026-08-08): this used to LIST with limit=200 and report the returned
# row count as "$total". Once the table passed 200 rows it reported exactly 200
# every run and stamped it OK — the real figure was 2955 (1623 open). It read as
# a small, healthy backlog precisely because it was saturated. Counting now
# happens in SQL via /v1/goals/count; the LIST path survives only as a fallback
# and is NEVER allowed to present a page as a total (see the >= below).
if ($key) {
    try {
        $c       = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/goals/count" -Headers @{'X-API-Key'=$key} -TimeoutSec 5
        $total   = [int]$c.total
        $open    = [int]$c.by_status.open
        $blocked = [int]$c.by_status.blocked
        if ($total -ge 1) {
            Add-Check 'RECOVERY' 'goals :v0.16' 'OK' "$total total ($open open, $blocked blocked)"
        } else {
            try {
                $epc = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/episodes/count" -Headers @{'X-API-Key'=$key} -TimeoutSec 5
                $epCount = if ($epc.count) { [int]$epc.count } else { 0 }
                if ($epCount -ge 3) { Add-Check 'RECOVERY' 'goals :v0.16' 'WARN' "0 goals but $epCount episodes — Codex extraction may be failing (check l1a.log)" }
                else                { Add-Check 'RECOVERY' 'goals :v0.16' 'WARN' 'no goals yet (normal post-ship; needs sessions)' }
            } catch { Add-Check 'RECOVERY' 'goals :v0.16' 'WARN' 'no goals yet (normal post-ship; needs sessions)' }
        }
    } catch {
        # Count endpoint unreachable (server older than AMS-57, or down). Fall
        # back to the LIST page — but report it as a FLOOR, never as a total. A
        # saturated page is exactly the failure this check exists to avoid, so
        # it degrades to WARN rather than quietly printing a confident number.
        $countErr = $_.Exception.Message
        try {
            $lim   = 200
            # Two-step on purpose. `@(Invoke-RestMethod ...)` inline does NOT unroll
            # the returned JSON array — it wraps it as a SINGLE element, so .Count
            # reads 1 no matter how many rows came back. Assigning first, then @(),
            # gives the real row count. (Verified live: inline form reported 1 with
            # $arr[0] itself being Object[]; two-step reported 200.)
            $resp  = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/goals?limit=$lim" -Headers @{'X-API-Key'=$key} -TimeoutSec 5
            $arr   = @($resp)
            $open  = @($arr | Where-Object { $_.status -eq 'open' }).Count
            if ($arr.Count -ge $lim) {
                Add-Check 'RECOVERY' 'goals :v0.16' 'WARN' ">=$($arr.Count) goals (>=$open open) - /v1/goals/count unavailable, LIST page saturated so the true total is UNKNOWN: $countErr"
            } else {
                Add-Check 'RECOVERY' 'goals :v0.16' 'WARN' "$($arr.Count) total ($open open) via LIST fallback - /v1/goals/count unavailable: $countErr"
            }
        } catch { Add-Check 'RECOVERY' 'goals :v0.16' 'FAIL' $countErr }
    }
}

# Replica: the four weekly sweeps below (goals stale-sweep, contradiction sweep +
# its live-judge stamp, episodic reconcile) are systemd-user timers installed by
# the brain-only deploy; they mutate or audit the one shared store. The jsonl
# logs a replica may still carry are frozen leftovers and would WARN ">14d ago -
# timer may not be firing" forever. One row each, by design.
if ($TmsIsReplica) {
    $replicaSweepNote = 'replica role: weekly sweeps run on the brain by design (brain-only timers)'
    Add-Check 'RECOVERY' 'goals stale-sweep'          'OK' $replicaSweepNote
    Add-Check 'RECOVERY' 'contradiction sweep'        'OK' $replicaSweepNote
    Add-Check 'RECOVERY' 'codex live-judge freshness' 'OK' $replicaSweepNote
    Add-Check 'RECOVERY' 'episodic reconcile'         'OK' $replicaSweepNote
}

# R6b: goals stale-sweep freshness (v0.18 MED-13)
# goals-stale-sweep.py logs every run to ~/.mem0/goals-stale-sweep.jsonl with
# fields ts / found_count / auto_abandon. Weekly systemd-user timer Sun 04:00.
if (-not $TmsIsReplica) {
try {
    $sweepLog = "$TmsHomeUnc\.mem0\goals-stale-sweep.jsonl"
    if (Test-Path $sweepLog) {
        $last = Get-Content $sweepLog -Tail 1 | ConvertFrom-Json
        $age = (Get-Date) - [datetime]$last.ts
        if ($age.TotalDays -gt 14) { Add-Check 'RECOVERY' 'goals stale-sweep' 'WARN' "last run $($last.ts) >14d ago - timer may not be firing" }
        elseif ($last.found_count -gt 10 -and -not $last.auto_abandon) { Add-Check 'RECOVERY' 'goals stale-sweep' 'WARN' "$($last.found_count) stale goals piled up - run with --auto-abandon" }
        else { Add-Check 'RECOVERY' 'goals stale-sweep' 'OK' "last $($last.ts) found=$($last.found_count)" }
    } else { Add-Check 'RECOVERY' 'goals stale-sweep' 'WARN' 'no sweep log yet' }
} catch { Add-Check 'RECOVERY' 'goals stale-sweep' 'WARN' $_.Exception.Message }

# R6c: contradiction-sweep freshness + YES-stamp visibility + run outcome
# (v0.19 I.3 + fix-pass; v0.20 Phase C M7/M16/L6)
# contradiction-sweep.py logs every run (incl. dry-run) to
# ~/.mem0/contradiction-sweep.jsonl with fields ts / pairs_checked / yes_count /
# stamped_count / stamped_ids. v0.20 summaries add outcome ('ok' |
# 'degraded:<reason>' | 'no-op:<reason>') and canonical_total (pre---limit) vs
# canonical_count (processed): WARN on any non-ok outcome (degenerate/no-op runs
# are no longer invisible); --limit truncation shows as 'N/M canonicals
# processed' in the OK detail. Back-compat: pre-v0.20 entries lack outcome ->
# freshness-only check, never a false WARN on historical lines.
# Weekly systemd-user timer Sun 05:00 (contradiction-sweep.timer). Fix-pass:
# the last APPLY-mode run's yes_count>0 WARNs with the stamped memory ids —
# every retrieval suppression gets human review within a week (one-command
# recovery: contradiction-sweep.py --unstamp <id>; admission-gate.md runbook).
# Grace: timer enabled but no run yet -> OK with note (first weekly fire pending).
# v0.18 Phase H convention: wsl commands stay single-line (CRLF in a here-string
# breaks bash).
try {
    $csLog = "$TmsHomeUnc\.mem0\contradiction-sweep.jsonl"
    if (Test-Path $csLog) {
        $csRuns = @(Get-Content $csLog | ForEach-Object { try { $_ | ConvertFrom-Json } catch {} })
        # v0.27.3: a --rejudge-stamped run (Codex) authoritatively resolves the existing flags and
        # has its OWN schema (mode='rejudge-stamped'; kept/cleared, no yes_count). Report it directly
        # when it is the most recent apply-type action; the normal-sweep freshness/outcome logic
        # reads only NORMAL lines (mode absent) so the rejudge line can't be misparsed.
        $rejudge = @($csRuns | Where-Object { $_.PSObject.Properties['mode'] -and $_.mode -eq 'rejudge-stamped' }) | Select-Object -Last 1
        # W5 T3.5: exclude ALL mode-tagged lines from the normal-sweep parse —
        # the old rejudge-only exclusion let evidence-sweep lines leak into
        # freshness/outcome logic (pre-existing bug), and the new
        # retrieval-pairs mode would have leaked the same way.
        $normalRuns = @($csRuns | Where-Object { -not $_.PSObject.Properties['mode'] })
        # Review fix 7: on a log holding ONLY mode-tagged lines the old
        # fallback adopted a mode line as the 'normal' run — the same leak
        # class, residual. $last is now $null in that state, which the
        # existing no-normal-sweep-yet branch below reports honestly.
        $last = if ($normalRuns.Count) { $normalRuns[-1] } else { $null }
        $lastApply = @($normalRuns | Where-Object { $_.dry_run -eq $false }) | Select-Object -Last 1
        $rejudgeNewer = $rejudge -and (($null -eq $lastApply) -or ([datetime]$rejudge.ts -ge [datetime]$lastApply.ts))
        if ($rejudgeNewer) {
            $kept = [int]$rejudge.kept; $cleared = [int]$rejudge.cleared
            if ([string]$rejudge.outcome -ne 'ok') {
                Add-Check 'RECOVERY' 'contradiction sweep' 'WARN' "last rejudge-stamped $($rejudge.ts) outcome=$($rejudge.outcome) (judge=$($rejudge.judge))"
            } elseif ($kept -gt 0) {
                $kids = @($rejudge.kept_ids | ForEach-Object { $_.memory_id }) -join ', '
                $rjJudge = if ($rejudge.PSObject.Properties['judge']) { [string]$rejudge.judge } else { 'codex' }
                if ($rjJudge -eq 'codex') {
                    Add-Check 'RECOVERY' 'contradiction sweep' 'WARN' "rejudge-stamped $($rejudge.ts) (judge=codex): $kept Codex-confirmed contradiction(s) hidden by design + $cleared false-positive(s) cleared. The $kept are authoritative (not suspect): $kids - --unstamp <id> only if a record should resurface"
                } else {
                    # v0.29.4: a NON-codex re-judge cannot produce authoritative confirmations — the guard
                    # now refuses --rejudge-stamped --judge!=codex, so an entry like this is a pre-guard
                    # artifact. Flag for an authoritative codex re-resolution.
                    Add-Check 'RECOVERY' 'contradiction sweep' 'WARN' "rejudge-stamped $($rejudge.ts) (judge=$rjJudge) is NON-AUTHORITATIVE — $kept enforced stamp(s) from a weak judge ($kids). Re-resolve: contradiction-sweep.py --rejudge-stamped --judge codex --apply"
                }
            } else {
                Add-Check 'RECOVERY' 'contradiction sweep' 'OK' "rejudge-stamped $($rejudge.ts) (judge=$($rejudge.judge)): 0 confirmed contradictions remain ($cleared false-positive(s) cleared)"
            }
        }
        elseif ($null -eq $last) {
            Add-Check 'RECOVERY' 'contradiction sweep' 'OK' 'only mode-tagged runs logged (rejudge/evidence/retrieval-pairs); no NORMAL discovery sweep yet'
        }
        else {
            $age = (Get-Date) - [datetime]$last.ts
            $lastOutcome = if ($last.PSObject.Properties['outcome']) { [string]$last.outcome } else { $null }
            $procDetail = ''
            if ($last.PSObject.Properties['canonical_total'] -and [int]$last.canonical_total -gt [int]$last.canonical_count) {
                $procDetail = " $($last.canonical_count)/$($last.canonical_total) canonicals processed (--limit truncation)"
            }
            $applyJudge = if ($lastApply -and $lastApply.PSObject.Properties['judge']) { [string]$lastApply.judge } else { '' }
            if ($lastApply -and $lastApply.yes_count -gt 0 -and $applyJudge -eq 'local') {
                # v0.29.4: a LOCAL-judge sweep stamps contradicts_canonical_PENDING (advisory) —
                # the admission gate IGNORES it, so these are NOT hidden and need no --unstamp.
                # They are resolved authoritatively by --rejudge-stamped --judge codex. OK, not WARN.
                Add-Check 'RECOVERY' 'contradiction sweep' 'OK' "last APPLY run $($lastApply.ts) (judge=local) flagged yes=$($lastApply.yes_count) as ADVISORY pending (NOT hidden); resolve authoritatively with: contradiction-sweep.py --rejudge-stamped --judge codex --apply"
            }
            elseif ($lastApply -and $lastApply.yes_count -gt 0) {
                $ids = @($lastApply.stamped_ids | ForEach-Object { $_.memory_id }) -join ', '
                if (-not $ids) { $ids = '(ids not recorded - pre-fix-pass run)' }
                Add-Check 'RECOVERY' 'contradiction sweep' 'WARN' "last APPLY run $($lastApply.ts) (judge=$(if ($applyJudge) { $applyJudge } else { 'codex' })) stamped yes=$($lastApply.yes_count) ENFORCED record(s): $ids - review; clear false positives: contradiction-sweep.py --unstamp <id> (admission-gate.md sweep runbook)"
            }
            elseif ($lastOutcome -and $lastOutcome -ne 'ok') {
                # AMS-07 (W4): a SINGLE non-ok run is a skipped week (the documented,
                # accepted trade). A STREAK means the judgment leg is dead — 7 in a row
                # went unnoticed for a month because this row only ever looked at the
                # last run. The streak escalates to FAIL only now that the sweep unit
                # spawns the shim on demand, so a red row is actionable rather than
                # permanent (review F16).
                $streak = 0
                for ($i = $normalRuns.Count - 1; $i -ge 0; $i--) {
                    $o = if ($normalRuns[$i].PSObject.Properties['outcome']) { [string]$normalRuns[$i].outcome } else { 'ok' }
                    if ($o -ne 'ok') { $streak++ } else { break }
                }
                if ($streak -ge 3) {
                    Add-Check 'RECOVERY' 'contradiction sweep' 'FAIL' "$streak CONSECUTIVE non-ok runs (latest $($last.ts) outcome=$lastOutcome) - the judgment leg is DEAD, not merely skipping a week. Check the Codex shim on :18792 (ExecStartPre spawns it; ~/.claude/state/codex-shim.disabled would suppress that) then: journalctl --user -u contradiction-sweep"
                } else {
                    Add-Check 'RECOVERY' 'contradiction sweep' 'WARN' "last run $($last.ts) outcome=$lastOutcome ($streak consecutive) - sweep did no protective work; a single skipped week is the accepted trade (journalctl --user -u contradiction-sweep; admission-gate.md runbook)"
                }
            }
            elseif ($age.TotalDays -gt 14) { Add-Check 'RECOVERY' 'contradiction sweep' 'WARN' "last run $($last.ts) >14d ago - timer may not be firing" }
            else { Add-Check 'RECOVERY' 'contradiction sweep' 'OK' "last $($last.ts) outcome=$(if ($lastOutcome) { $lastOutcome } else { 'n/a (pre-v0.20 entry)' }) pairs=$($last.pairs_checked) yes=$($last.yes_count) stamped=$($last.stamped_count)$procDetail; last apply yes=$(if ($lastApply) { $lastApply.yes_count } else { 'n/a' })" }
        }
    } else {
        $csTimer = wsl.exe -d $TmsDistro -e bash -c "systemctl --user list-timers --no-pager 2>/dev/null | grep contradiction-sweep || true"
        if ($csTimer -match 'contradiction-sweep') { Add-Check 'RECOVERY' 'contradiction sweep' 'OK' 'no run yet (timer enabled - first weekly fire pending)' }
        else { Add-Check 'RECOVERY' 'contradiction sweep' 'WARN' 'no sweep log and no timer - install systemd/contradiction-sweep.{service,timer}' }
    }
} catch { Add-Check 'RECOVERY' 'contradiction sweep' 'WARN' $_.Exception.Message }

# Judge-resilience (2026-08-24): LIVE Codex judging freshness. The sweeps stamp
# ~/.mem0/last-live-judge on every real (non-cache) Codex verdict, any leg. The
# 08-16/08-23 incident: two consecutive weeks passed with ZERO live judging while
# every per-run row above showed a defensible ok/no-op — cache-only and fast-skip
# runs are individually benign, so only a cross-run freshness stamp can see the
# class. WARN past 9 days (one weekly cycle + grace); missing stamp = the same
# silent state, reported honestly, self-clears on the first live verdict.
try {
    $ljStamp = "$TmsHomeUnc\.mem0\last-live-judge"
    if (Test-Path $ljStamp) {
        $lj = Get-Content $ljStamp -Raw | ConvertFrom-Json
        if (-not $lj -or -not $lj.epoch) {
            # An empty/torn stamp must not become "[long]$null = epoch 1970 = judge
            # dead for 20,000 days" — WARN with the real cause instead.
            Add-Check 'RECOVERY' 'codex live-judge freshness' 'WARN' 'stamp present but empty/unreadable (torn write?) - re-check after the next live verdict; if it persists, ~/.mem0 may be unwritable to the sweep'
        } else {
            $ljAge = (Get-Date) - ([System.DateTimeOffset]::FromUnixTimeSeconds([long]$lj.epoch).LocalDateTime)
            if ($ljAge.TotalDays -gt 9) {
                Add-Check 'RECOVERY' 'codex live-judge freshness' 'WARN' "last LIVE Codex verdict $([int]$ljAge.TotalDays)d ago ($($lj.ts)) - the judge legs are running without judging (shim down, lock starvation, or cache-only weeks). Probe :18792/health, then run a bounded live check: contradiction-sweep.py --retrieval-pairs --judge codex (dry-run default)"
            } else {
                Add-Check 'RECOVERY' 'codex live-judge freshness' 'OK' "last LIVE Codex verdict $($lj.ts) ($([Math]::Round($ljAge.TotalDays,1))d ago)"
            }
        }
    } else {
        Add-Check 'RECOVERY' 'codex live-judge freshness' 'WARN' 'no live-judge stamp recorded yet - zero live Codex verdicts since this check shipped (expected to self-clear at the next Sunday sweep or rejudge; if it persists past a week the judge legs are dead)'
    }
} catch { Add-Check 'RECOVERY' 'codex live-judge freshness' 'WARN' $_.Exception.Message }

# R6d: episodic-ledger reconciliation freshness + drift (v0.27.4 R5)
# episodic-reconcile.py logs one JSONL line per run to ~/.mem0/episodic-reconciliation.jsonl
# (READ-ONLY drift detection: orphaned mem0 links / dangling episodes). WARN on any drift, a
# non-ok outcome, or >14d stale; OK on a fresh clean run. Weekly timer Sun 05:30.
try {
    $erLog = "$TmsHomeUnc\.mem0\episodic-reconciliation.jsonl"
    # 1.32.4: the daily episode-upkeep step appends its own lines ("mode":"upkeep") to this file. They carry
    # no orphan / drift / coverage fields and land every night, so this WEEKLY row reads the last reconcile
    # line, not the last line (a dead Sunday run would otherwise hide behind a fresh daily upkeep line).
    $erRuns = @()
    if (Test-Path $erLog) {
        $erRuns = @(Get-Content $erLog | ForEach-Object { try { $_ | ConvertFrom-Json } catch {} } |
            Where-Object { -not ($_.PSObject.Properties['mode'] -and [string]$_.mode -eq 'upkeep') })
    }
    if ($erRuns.Count -gt 0) {
        $erLast = $erRuns[-1]
        $erAge = (Get-Date) - [datetime]$erLast.ts
        $erOutcome = if ($erLast.PSObject.Properties['outcome']) { [string]$erLast.outcome } else { 'n/a' }
        $orphan = [int]$erLast.orphaned_count; $dangling = [int]$erLast.dangling_count
        # 2026-08-24: receipts now split orphans by deletion evidence. Only UNEXPLAINED
        # orphans (vanished with no DELETE trace) are drift worth a WARN; explained ones
        # (dedup/decay purges on record) are lineage debt, shown in the OK detail with
        # their count so a suspicious burst stays visible. Older receipts lack the
        # split -> fall back to the legacy total-count WARN.
        $hasSplit = $erLast.PSObject.Properties['orphaned_unexplained_count'] -and ($null -ne $erLast.orphaned_unexplained_count)
        $unexplained = if ($hasSplit) { [int]$erLast.orphaned_unexplained_count } else { $orphan }
        $explained   = if ($hasSplit) { [int]$erLast.orphaned_explained_count } else { 0 }
        # partial evidence (one source unreadable) must be visible on the ROW, not only in
        # the JSONL: a history.db failure would otherwise page "N unexplained = data loss"
        # with the real cause buried; a ledger failure would read ok with half the
        # evidence pipeline dead.
        $evErr = $erLast.PSObject.Properties['orphan_evidence_errors'] -and $erLast.orphan_evidence_errors -and ($erLast.orphan_evidence_errors.PSObject.Properties.Count -gt 0)
        # ONE chain (review R2): the EVIDENCE PARTIAL branch is the head of the existing
        # outcome chain, not a second standalone `if` (which fired a duplicate row).
        if ($evErr) {
            $evNames = ($erLast.orphan_evidence_errors.PSObject.Properties | ForEach-Object { "$($_.Name): $($_.Value)" }) -join '; '
            Add-Check 'RECOVERY' 'episodic reconcile' 'WARN' "EVIDENCE PARTIAL ($evNames) - last run $($erLast.ts) outcome=$erOutcome; the explained/unexplained split ran on incomplete evidence, fix the source before reading the counts"
        }
        elseif ($erOutcome -ne 'ok') { Add-Check 'RECOVERY' 'episodic reconcile' 'WARN' "last run $($erLast.ts) outcome=$erOutcome (journalctl --user -u episodic-reconcile)" }
        elseif (($unexplained + $dangling) -gt 0) { Add-Check 'RECOVERY' 'episodic reconcile' 'WARN' "last run $($erLast.ts): $unexplained UNEXPLAINED orphaned mem0 link(s) (no DELETE trace = possible data loss) + $dangling dangling episode link(s) of $($erLast.total_links) total; $explained explained (deletion on record)" }
        elseif ($erAge.TotalDays -gt 14) { Add-Check 'RECOVERY' 'episodic reconcile' 'WARN' "last run $($erLast.ts) >14d ago - timer may not be firing" }
        else { Add-Check 'RECOVERY' 'episodic reconcile' 'OK' "last $($erLast.ts): 0 unexplained drift over $($erLast.memory_links) mem0 links / $($erLast.episodes) episodes ($explained orphan(s) explained by deletion records - lineage debt, not loss)" }
    } else {
        $erTimer = wsl.exe -d $TmsDistro -e bash -c "systemctl --user list-timers --no-pager 2>/dev/null | grep episodic-reconcile || true"
        if ($erTimer -match 'episodic-reconcile') { Add-Check 'RECOVERY' 'episodic reconcile' 'OK' 'no run yet (timer enabled - first weekly fire pending)' }
        else { Add-Check 'RECOVERY' 'episodic reconcile' 'WARN' 'no reconcile log and no timer - install systemd/episodic-reconcile.{service,timer}' }
    }
} catch { Add-Check 'RECOVERY' 'episodic reconcile' 'WARN' $_.Exception.Message }
} # end brain-only weekly sweeps (R6b..R6d)

# Phase 5 anti-drift: consolidation retrieval-drift alarm surface.
# dream-consolidate.ps1 appends typed JSONL records to ~/.mem0/consolidation-drift.jsonl:
# kind='drift' (a canary became unretrievable / cross-run floor or HWM tripped) and
# kind='guard-dead' (W3: the guard itself stopped comparing). Records without a kind
# are legacy drift alarms (review F14). The file is ABSENT in the healthy steady state.
# Brain only (F3, as R11 below and the banner since 1.28.4): a replica runs no dream, and the
# file it still carries is residue from before the authority cutover. Its last guard-dead
# record made every replica FAIL "consolidations are running UNGUARDED" (measured 2026-09-22)
# while the brain's guard compared 7/7 each night. A replica reports the brain's own guard
# state from the authority's /health/deep instead; the capability manifest row FAILs a dead
# drift-guard there, so this row stays informational on a replica.
try {
    if ($TmsIsReplica) {
        $rdb = if ($hd -and $hd.checks) { $hd.checks.retrieval_drift } else { $null }
        if ($rdb -and $rdb.state_present) {
            Add-Check 'RECOVERY' 'consolidation drift' 'OK' "replica role: judged on the brain (authority guard: last compare $($rdb.last_compare_ts), $($rdb.before_retrievable)/$($rdb.n_total) canaries, snapshot failures $([int]$rdb.consecutive_snapshot_failures), alarm=$([bool]$rdb.alarm)); the local drift log is pre-cutover residue"
        } else {
            Add-Check 'RECOVERY' 'consolidation drift' 'OK' 'replica role: the dream and its drift guard run on the brain (see the capability manifest drift-guard verdict); the local drift log is not judged'
        }
    } else {
    $cdLog = "$TmsHomeUnc\.mem0\consolidation-drift.jsonl"
    if (Test-Path $cdLog) {
        $cdAll = @(Get-Content $cdLog | ForEach-Object { try { $_ | ConvertFrom-Json } catch {} } | Where-Object { $_ })
        $cdRuns = @($cdAll | Where-Object { -not $_.kind -or $_.kind -eq 'drift' })
        $cdDead = @($cdAll | Where-Object { $_.kind -eq 'guard-dead' })
        if ($cdDead.Count -gt 0) {
            $gdLast = $cdDead[-1]
            $gdAge  = (Get-Date) - [datetime]$gdLast.ts
            if ($gdAge.TotalDays -le 14) {
                Add-Check 'RECOVERY' 'consolidation drift' 'FAIL' "GUARD DEAD $($gdLast.ts) ($([int]$gdAge.TotalDays)d ago): $($gdLast.detail) - consolidations are running UNGUARDED; fix the drift snapshot path (EvalRootWsl receipt / moat checkout)"
            }
        }
        if ($cdRuns.Count -gt 0) {
            $cdLast = $cdRuns[-1]
            $cdAge  = (Get-Date) - [datetime]$cdLast.ts
            if ($cdAge.TotalDays -le 14) {
                Add-Check 'RECOVERY' 'consolidation drift' 'WARN' "drift alarm $($cdLast.ts) ($([int]$cdAge.TotalDays)d ago): $($cdLast.detail) - a canary fact became unretrievable; check eval/retrieval-drift + the dream log ($($cdRuns.Count) alarm(s) total)"
            } else {
                Add-Check 'RECOVERY' 'consolidation drift' 'OK' "last drift alarm $($cdLast.ts) >$([int]$cdAge.TotalDays)d ago, none since ($($cdRuns.Count) historical)"
            }
        } elseif ($cdDead.Count -eq 0) {
            Add-Check 'RECOVERY' 'consolidation drift' 'OK' 'flag file present but no parseable alarm records'
        }
    } else {
        Add-Check 'RECOVERY' 'consolidation drift' 'OK' 'no drift alarms (no flag file yet)'
    }
    } # end brain-only local drift log
} catch { Add-Check 'RECOVERY' 'consolidation drift' 'WARN' $_.Exception.Message }

# R11 (W3, AMS-08): drift GUARD liveness — the 07-21/07-23 outage proved the guard
# can die silently (fail-open skip) while consolidations proceed. Reads the state
# sidecar the guard now maintains. Role-gated (F3): a replica runs no dream.
try {
    if ($TmsRole -eq 'replica') {
        Add-Check 'RECOVERY' 'drift guard liveness' 'OK' 'replica role: dream/drift guard not scheduled here by design'
    } elseif (-not $TmsRole) {
        Add-Check 'RECOVERY' 'drift guard liveness' 'WARN' 'role unknown (no Role in mem0-stack.config.psd1) - cannot judge guard liveness'
    } elseif (-not ($TmsCfg -and $TmsCfg.EvalRootWsl)) {
        Add-Check 'RECOVERY' 'drift guard liveness' 'WARN' 'no EvalRootWsl in the receipt - drift guard not configured on this box (expected on non-maintainer installs)'
    } elseif (([string]$TmsCfg.EvalRootWsl) -notmatch '^/[^:\\]*$') {
        # 2026-09-01: a MANGLED EvalRootWsl killed the guard for 4 nights while this row
        # kept reading the (stale) state sidecar as "guard alive". Git Bash / MSYS path
        # conversion rewrites a /mnt/... argument into 'C:/Program Files/Git/mnt/...'
        # before pwsh ever sees it; the installer wrote it to the receipt, and the dream's
        # snapshot became `python C:/Program Files/...` — bash split it at the space and
        # every snapshot exited 2. The receipt's FORM is checkable every run; check it first.
        Add-Check 'RECOVERY' 'drift guard liveness' 'FAIL' "EvalRootWsl in the receipt is not an absolute WSL path: '$($TmsCfg.EvalRootWsl)' - MSYS path conversion from a Git Bash invocation; re-run 2-windows-config.ps1 with the correct -EvalRootWsl under MSYS_NO_PATHCONV=1 (or from PowerShell)"
    } else {
        $rdState = "$TmsHomeUnc\.mem0\retrieval-drift-state.json"
        if (-not (Test-Path $rdState)) {
            Add-Check 'RECOVERY' 'drift guard liveness' 'WARN' 'no state sidecar yet (deployed retrieval_drift.py predates --state, or first post-W3 night pending)'
        } else {
            $rd = Get-Content $rdState -Raw | ConvertFrom-Json
            if ($rd.compat_fallback -and -not $rd.last_compare_ts) {
                Add-Check 'RECOVERY' 'drift guard liveness' 'WARN' 'compat-fallback: deployed retrieval_drift.py predates --state - cross-run legs (floor/HWM) inactive; update the moat checkout'
            } elseif ([int]$rd.consecutive_snapshot_failures -ge 2) {
                Add-Check 'RECOVERY' 'drift guard liveness' 'FAIL' "guard DEAD: $($rd.consecutive_snapshot_failures) consecutive snapshot failures - consolidations unguarded"
            } else {
                # Fail-open signature: a consolidation COMPLETED (prune.json) after
                # the last compare. Quiet nights legitimately skip the compare, so
                # anchor on the consolidation receipt, not the dream stamp.
                $prunePath = Join-Path $env:USERPROFILE '.claude\state\dream\prune.json'
                $failOpen = $false
                if ((Test-Path $prunePath) -and $rd.last_compare_ts) {
                    try {
                        $pruneTs = [datetime]((Get-Content $prunePath -Raw | ConvertFrom-Json).timestamp)
                        if (($pruneTs - [datetime]$rd.last_compare_ts).TotalHours -gt 2) { $failOpen = $true }
                    } catch {}
                }
                if ($failOpen) {
                    Add-Check 'RECOVERY' 'drift guard liveness' 'FAIL' 'a consolidation completed AFTER the last drift compare - the guard fail-open-skipped (the 07-21 signature); check EvalRootWsl + dream.log drift lines'
                } elseif (-not $rd.last_compare_ts -or [int]$rd.consecutive_snapshot_failures -ge 1) {
                    # Diff-review fix 6: a heartbeat-only state (one failure,
                    # zero compares ever) is not "guard alive".
                    Add-Check 'RECOVERY' 'drift guard liveness' 'WARN' "guard has not completed a compare yet (snapshot failures: $([int]$rd.consecutive_snapshot_failures)) - watch the next dream night"
                } elseif ($rd.alarm) {
                    Add-Check 'RECOVERY' 'drift guard liveness' 'WARN' "guard alive; STANDING ALARM (before=$($rd.before_retrievable)/$($rd.n_total), hwm=$($rd.hwm), below-hwm streak=$($rd.consecutive_below_hwm)) - run eval/retrieval-drift validate to separate fact-gone from fact-unrankable"
                } else {
                    Add-Check 'RECOVERY' 'drift guard liveness' 'OK' "guard alive; last compare $($rd.last_compare_ts) (before=$($rd.before_retrievable)/$($rd.n_total), hwm=$($rd.hwm))"
                }
            }
        }
    }
} catch { Add-Check 'RECOVERY' 'drift guard liveness' 'WARN' $_.Exception.Message }

# R7: open_questions health (v0.17 Phase D)
# AMS-57: same saturated-page defect as R6 above — reported "200 open frontier
# questions" for as long as it has been over 200; the real figure was 2389.
if ($key) {
    try {
        $c     = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/open_questions/count" -Headers @{'X-API-Key'=$key} -TimeoutSec 5
        $open  = [int]$c.by_status.open
        $total = [int]$c.total
        Add-Check 'RECOVERY' 'open_questions :v0.17' 'OK' "$open open frontier questions ($total lifetime)"
    } catch {
        $countErr = $_.Exception.Message
        try {
            $lim  = 200
            # Two-step: see the note on the goals fallback — an inline @(IRM ...)
            # wraps the JSON array as one element and undercounts to 1.
            $resp = Invoke-RestMethod -Uri "$TmsAuthorityUrl/v1/open_questions?status=open&limit=$lim" -Headers @{'X-API-Key'=$key} -TimeoutSec 5
            $arr  = @($resp)
            if ($arr.Count -ge $lim) {
                Add-Check 'RECOVERY' 'open_questions :v0.17' 'WARN' ">=$($arr.Count) open - /v1/open_questions/count unavailable, LIST page saturated so the true total is UNKNOWN: $countErr"
            } else {
                Add-Check 'RECOVERY' 'open_questions :v0.17' 'WARN' "$($arr.Count) open via LIST fallback - /v1/open_questions/count unavailable: $countErr"
            }
        } catch { Add-Check 'RECOVERY' 'open_questions :v0.17' 'FAIL' $countErr }
    }
}

# R8: systemd-user linger enabled (v0.18 LOW-7)
# Without linger, the WSL user's systemd-user instance (and its timers: decay-scan,
# stack-backup, goals-stale-sweep, l10-audit) only runs while a login session is alive.
try {
    $linger = wsl.exe -d $TmsDistro -e bash -c "loginctl show-user $TmsWslUser --property=Linger 2>/dev/null"
    if ($linger -match 'Linger=yes') {
        Add-Check 'RECOVERY' 'systemd-user linger' 'OK' 'Linger=yes (user timers survive logout)'
    } else {
        $got = (($linger | Where-Object { $_ }) -join ' ').Trim(); if (-not $got) { $got = '(no output)' }
        Add-Check 'RECOVERY' 'systemd-user linger' 'WARN' "expected Linger=yes, got: $got - fix: wsl.exe -u root -e loginctl enable-linger $TmsWslUser"
    }
} catch { Add-Check 'RECOVERY' 'systemd-user linger' 'WARN' $_.Exception.Message }

# R9: deployed-hooks freshness (v0.19 M13)
# The production hook pipeline at ~/.claude/scripts is a multi-file deployment
# (user-prompt-extract.ps1 REQUIRES user-prompt-lib.ps1; a missing/stale lib
# silently disables Phase 0.B decision capture and 0.D memory injection, leaving
# only an unmonitored log line). SHA256-compare repo vs deployed for every script
# the stack deploys; any mismatch/missing file = WARN naming the offenders.
try {
    $repoHookDir     = Join-Path $TmsRepoWin 'scripts\windows'
    $deployedHookDir = Join-Path $env:USERPROFILE '.claude\scripts'
    $hookNames = @(
        'user-prompt-extract.ps1', 'user-prompt-lib.ps1', 'stop-extract.ps1',
        'l1a-extract.ps1', 'memory-common.ps1', 'Test-MemoryStack.ps1',
        'mem0-hook-daemon.ps1', 'mem0-hook-daemon-spawn.ps1',  # v0.20 A.5 resident daemon + SessionStart launcher
        'mem0-hook-client.cs',                                 # v0.20 A.6 compiled thin client SOURCE (exe is built FROM the deployed copy)
        'build-hook-client.ps1',                               # v0.20 Final: smoke-gated builder — deployed so a repo-less DR restore can rebuild the exe (SessionStart self-heal in mem0-hook-daemon-spawn.ps1)
        'dream-consolidate.ps1',                               # v0.20 Phase F (L4): installer deploys it + Task Scheduler runs it nightly — was the one deployed script R9 never checked
        'memory-index-write-gate.ps1',                          # 2026-09-03: PostToolUse write-time gate for MEMORY.md (normalizes at the sync limit)
        'autopromote-lib.ps1',                                 # Phase 2c: dot-sourced by dream-consolidate.ps1 for the autonomous-promotion decision logic (must deploy beside it)
        'codex-shim.ps1', 'codex-shim-spawn.ps1',              # v0.27.1 R5 keystone: Windows-resident Codex HTTP shim + its flag-gated SessionStart launcher
        # AUDIT 2026-08-07 (AMS-02/AMS-03): THE LAUNCH-PATH TRIO. The MCP registration
        # launches the WINDOWS copy of the shim from this directory; deploy.sh only ever
        # writes the WSL copy under ~/apps/mem0-scripts. Because these three were absent
        # from this list, R9 reported "deployed scripts SHA256-match repo" for 12 days
        # while the live shim sat at a pre-fix revision and TWO shipped fixes -- 503
        # write-queueing and the deep memory_health probe -- were dead in production on
        # both boxes. Deployed by install/2-windows-config.ps1's $wslScripts loop; the
        # RegressionGuards suite parses that list so this one cannot drift from it.
        'mem0-mcp-shim.py', 'l10-audit.py', 'replay-ops.py'
    )
    if (-not (Test-Path $repoHookDir)) {
        Add-Check 'RECOVERY' 'deployed hooks freshness' 'WARN' "repo dir not found: $repoHookDir"
    } else {
        # v1.0 Phase 7A: deployed hook scripts carry bounded operator sentinels
        # (WSL-user / Windows-user / distro) that install/2-windows-config.ps1
        # substitutes to the operator's real values, so a raw repo-vs-deployed SHA
        # would emit a FALSE 'drift' WARN. Normalize the repo text with the SAME
        # substitution (operator values from the receipt) before hashing, so genuine
        # drift is still caught while the legitimate substitution is not.
        # IMPORTANT (audit fix): the sentinel SEARCH tokens are ASSEMBLED FROM
        # FRAGMENTS so this verifier carries NO literal sentinel of its own — the
        # installer's deploy-loop match/Resolve-StackTokens therefore cannot see or
        # rewrite this file (it must deploy verbatim, receipt-driven). Embedding the
        # literal sentinel here previously let the installer substitute the
        # normalizer's own search-strings to the operator's real values, turning the
        # deployed normalizer into a no-op -> false drift for every sentinel-bearing
        # R9 file on a fresh box.
        $snU = '__WSL' + '_USER__'; $snW = '__WIN' + '_USER__'; $snD = '__WSL' + '_DISTRO__'
        $staleHooks = @()
        # AUDIT 2026-08-07 (AMS-03): the launch-path trio lives in scripts\wsl\, not
        # scripts\windows\, but is DEPLOYED into this same Windows scripts dir by the
        # installer's $wslScripts loop. Resolving every name against $repoHookDir alone
        # would report them 'no-repo-copy' -- loud, but the wrong diagnosis, and it would
        # never catch actual drift in the file the MCP launches. Route each name to the
        # directory that actually holds its source.
        $repoWslDir = Join-Path (Split-Path -Parent $repoHookDir) 'wsl'
        $wslSourced = @('mem0-mcp-shim.py', 'l10-audit.py', 'replay-ops.py')
        foreach ($hn in $hookNames) {
            $srcDir   = if ($wslSourced -contains $hn) { $repoWslDir } else { $repoHookDir }
            $repoFile = Join-Path $srcDir $hn
            $depFile  = Join-Path $deployedHookDir $hn
            if     (-not (Test-Path $depFile))  { $staleHooks += "$hn(MISSING)" }
            elseif (-not (Test-Path $repoFile)) { $staleHooks += "$hn(no-repo-copy)" }
            else {
                $repoText = [System.IO.File]::ReadAllText($repoFile)
                if ($TmsWslUser) { $repoText = $repoText.Replace($snU, $TmsWslUser) }
                if ($TmsWinUser) { $repoText = $repoText.Replace($snW, $TmsWinUser) }
                if ($TmsDistro)  { $repoText = $repoText.Replace($snD, $TmsDistro) }
                $repoHash = [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($repoText))).Replace('-','')
                $depHash  = (Get-FileHash $depFile -Algorithm SHA256).Hash
                if ($repoHash -ne $depHash) { $staleHooks += "$hn(drift)" }
            }
        }
        # v0.20 A.6: the REGISTERED UserPromptSubmit command is the compiled
        # client — a MISSING exe breaks the hook HARD (settings.json points at
        # one command), and an exe OLDER than the deployed .cs means a source
        # deploy happened without a rebuild. Fix either with
        # scripts\windows\build-hook-client.ps1 (compiles + smoke-gates before
        # install). Emergency rollback: settings.json UserPromptSubmit command
        # -> powershell.exe -NoProfile -ExecutionPolicy Bypass -File $env:USERPROFILE/.claude/scripts/user-prompt-extract.ps1
        $cliExe = Join-Path $deployedHookDir 'mem0-hook-client.exe'
        $cliCs  = Join-Path $deployedHookDir 'mem0-hook-client.cs'
        # v0.21 Phase B (L3): a .sha256 sidecar written at install time gives R9
        # a content anchor for the exe (no committed binary to hash against) —
        # detects accidental/out-of-band same-user replacement at the same trust
        # level as the script SHA checks. Order: MISSING > STALE-vs-.cs >
        # CONTENT-DRIFT-vs-sidecar > sidecar-absent.
        $cliSidecar = $cliExe + '.sha256'
        if     (-not (Test-Path $cliExe)) { $staleHooks += 'mem0-hook-client.exe(MISSING - UserPromptSubmit registration broken; run build-hook-client.ps1 or roll back settings.json to powershell.exe)' }
        elseif ((Test-Path $cliCs) -and ((Get-Item $cliExe).LastWriteTime -lt (Get-Item $cliCs).LastWriteTime)) { $staleHooks += 'mem0-hook-client.exe(STALE - exe older than deployed .cs; re-run build-hook-client.ps1)' }
        elseif ((Test-Path $cliSidecar) -and ((Get-FileHash $cliExe -Algorithm SHA256).Hash -ne (Get-Content $cliSidecar -Raw).Trim())) { $staleHooks += 'mem0-hook-client.exe(CONTENT-DRIFT - hash differs from build-time record; re-run build-hook-client.ps1)' }
        elseif (-not (Test-Path $cliSidecar)) { $staleHooks += 'mem0-hook-client.exe(no .sha256 sidecar - re-run build-hook-client.ps1 to record one)' }

        # v0.22 Pillar 2 (D4): the model-tier policy is a config file read at
        # runtime by the hook lib (Resolve-ModelTier / Get-SessionTier) and the
        # SessionStart spawn launcher. Its REPO source is claude-config\ (not
        # scripts\windows\, so it cannot ride the $hookNames loop above); track
        # it here with the same SHA256 repo-vs-deployed parity. A missing/stale
        # copy makes every session silently fall back to the default frontier
        # tier (today's behavior) — WARN so a drift is visible.
        $tiersRepo = Join-Path (Split-Path -Parent (Split-Path -Parent $repoHookDir)) 'claude-config\model-tiers.json'
        $tiersDep  = Join-Path $deployedHookDir 'model-tiers.json'
        if     (-not (Test-Path $tiersDep))  { $staleHooks += 'model-tiers.json(MISSING - sessions default to frontier tier; redeploy from claude-config)' }
        elseif (-not (Test-Path $tiersRepo)) { $staleHooks += 'model-tiers.json(no-repo-copy)' }
        elseif ((Get-FileHash $tiersRepo -Algorithm SHA256).Hash -ne (Get-FileHash $tiersDep -Algorithm SHA256).Hash) { $staleHooks += 'model-tiers.json(drift - re-deploy claude-config\model-tiers.json)' }

        # v0.30: storage-cap-check.sh (SessionStart brand/canonical block) repo source is
        # claude-config\ (not scripts\windows\), so it can't ride the $hookNames loop. Track it
        # here with the SAME sentinel-aware SHA parity (it carries the WSL-user sentinel).
        # An untracked drift here is how the 1-of-7 canonical-surfacing defect hid (2026-06-19).
        $scRepo = Join-Path (Split-Path -Parent (Split-Path -Parent $repoHookDir)) 'claude-config\storage-cap-check.sh'
        $scDep  = Join-Path $deployedHookDir 'storage-cap-check.sh'
        if     (-not (Test-Path $scDep))  { $staleHooks += 'storage-cap-check.sh(MISSING - SessionStart canonical/brand block absent; redeploy from claude-config)' }
        elseif (-not (Test-Path $scRepo)) { $staleHooks += 'storage-cap-check.sh(no-repo-copy)' }
        else {
            $scText = [System.IO.File]::ReadAllText($scRepo)
            if ($TmsWslUser) { $scText = $scText.Replace($snU, $TmsWslUser) }
            if ($TmsWinUser) { $scText = $scText.Replace($snW, $TmsWinUser) }
            if ($TmsDistro)  { $scText = $scText.Replace($snD, $TmsDistro) }
            $scRepoHash = [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($scText))).Replace('-','')
            if ($scRepoHash -ne (Get-FileHash $scDep -Algorithm SHA256).Hash) { $staleHooks += 'storage-cap-check.sh(drift - re-deploy claude-config\storage-cap-check.sh with WSL-user substitution)' }
        }

        # W4 (AMS-12 review FB-7): the PreCompact capture is the THIRD deployed
        # copy of the redaction rule set, and R9 never hashed it -- so a stale
        # deployed copy would keep the OLD rules (which corrupted live text via
        # the unbounded sk- match) while the repo said the fix had shipped.
        # Exactly the AMS-02 class, on a file that scrubs credentials. Its repo
        # source is claude-config\ like storage-cap-check.sh, so it needs the
        # same explicit tracking; it carries no sentinels, so a plain hash.
        foreach ($ccName in 'precompact_capture.py', 'sessionstart_bundle.py') {
            $ccRepo = Join-Path (Split-Path -Parent (Split-Path -Parent $repoHookDir)) "claude-config\$ccName"
            $ccDep  = Join-Path $deployedHookDir $ccName
            if     (-not (Test-Path $ccRepo)) { continue }
            elseif (-not (Test-Path $ccDep))  { $staleHooks += "$ccName(MISSING - redeploy from claude-config)" }
            elseif ((Get-FileHash $ccRepo -Algorithm SHA256).Hash -ne (Get-FileHash $ccDep -Algorithm SHA256).Hash) {
                $staleHooks += "$ccName(drift - re-deploy claude-config\$ccName)"
            }
        }

        # AUDIT 2026-08-07 (AMS-04): a git checkout is a production input. This check
        # hashes the deployed files against a LOCAL checkout -- and the audit found that
        # checkout 8 PRs behind origin/main, so "deployed matches repo" was true while the
        # deployed bytes were stale. A parity verdict without its baseline is not a verdict;
        # name the baseline, and downgrade a clean row to WARN when the baseline is behind.
        $baselineNote = ''
        try {
            $behind = (& git -C $TmsRepoWin rev-list --count 'HEAD..origin/main' 2>$null | Select-Object -First 1)
            # Do NOT gate on $LASTEXITCODE: after a native command with 2>$null inside a
            # pipeline it comes back EMPTY rather than 0, so an exit-code precondition
            # silently suppressed this note on its first live run (git had succeeded and
            # reported 12 commits behind). The digit test is the robust check -- a failed
            # git produces no digits, which is the same signal without the trap.
            if ("$behind" -match '^\d+$' -and [int]$behind -gt 0) {
                $baselineNote = " [BASELINE STALE: comparison checkout is $behind commit(s) behind origin/main - git fetch + checkout main before trusting this row]"
            }
        } catch { $baselineNote = ' [BASELINE UNKNOWN: git comparison unavailable]' }

        if ($staleHooks.Count -eq 0) {
            $parityStatus = if ($baselineNote) { 'WARN' } else { 'OK' }
            # LEAD with the caveat. The summary table truncates long details with an
            # ellipsis, so a warning appended to the tail is computed, stored, and never
            # read -- the same produced-but-undelivered failure this wave exists to end.
            # A parity verdict whose baseline is stale must say so in the first words.
            $parityMsg = if ($baselineNote) {
                "$baselineNote -- $($hookNames.Count)/$($hookNames.Count) deployed scripts SHA256-match that baseline"
            } else {
                "$($hookNames.Count)/$($hookNames.Count) deployed scripts SHA256-match repo + model-tiers.json + client exe present and fresh"
            }
            Add-Check 'RECOVERY' 'deployed hooks freshness' $parityStatus $parityMsg
        } else {
            Add-Check 'RECOVERY' 'deployed hooks freshness' 'WARN' (($staleHooks -join ', ') + " - redeploy: Copy-Item (Join-Path '$TmsRepoWin' 'scripts\windows\<name>') ~\.claude\scripts\")
        }
    }
} catch { Add-Check 'RECOVERY' 'deployed hooks freshness' 'WARN' $_.Exception.Message }

# R10 (W2, AMS-10): CP437 mojibake corpus tripwire. A PS 5.1 capture boundary
# stored OEM-decoded UTF-8 in memory text for two months (corpus was repaired
# in W2; the boundary is fixed). /health/deep computes the count server-side
# (informational there — it never flips ok); THIS row is where hits>0 becomes
# a WARN a human sees, with sample ids to chase.
# KNOWN-ACCEPTED nag: a memory that QUOTES a mojibake example (e.g. session
# learnings about this very repair) will WARN here permanently — eyeball the
# sample ids before assuming fresh corruption; the repair script's flag gate
# (--include-flagged) is the sanctioned way to leave quotes intact.
try {
    $mjHd = if ($hd -and $hd.checks) { $hd } elseif ($hdTried) { $null } else { Invoke-RestMethod -Uri "$TmsAuthorityUrl/health/deep" -TimeoutSec 30 }
    $mj = $mjHd.checks.mojibake
    if (-not $mj) {
        Add-Check 'RECOVERY' 'cp437 mojibake' 'WARN' '/health/deep has no mojibake check — server predates W2 (redeploy mem0-server)'
    } elseif ($mj.error) {
        Add-Check 'RECOVERY' 'cp437 mojibake' 'WARN' "scan failed: $($mj.error)"
    } elseif ($mj.hits -gt 0) {
        Add-Check 'RECOVERY' 'cp437 mojibake' 'WARN' "$($mj.hits) corrupted point(s) of $($mj.scanned) scanned — sample: $(@($mj.sample_ids) -join ', ') — run scripts/wsl/cp437-repair.py"
    } else {
        Add-Check 'RECOVERY' 'cp437 mojibake' 'OK' "0 hits across $($mj.scanned) scanned points ($($mj.elapsed_ms)ms)"
    }
} catch { Add-Check 'RECOVERY' 'cp437 mojibake' 'WARN' $_.Exception.Message }


# ==========================================================================
# RECENT ACTIVITY (informational — outside dimensions, no subtotal impact)
# ==========================================================================
function Get-LastLogLine {
    param([string]$Path, [int]$Max = 80)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $line = Get-Content -LiteralPath $Path -Tail 1 -ErrorAction SilentlyContinue
    if (-not $line) { return $null }
    $s = (($line -as [string]) -replace '\s+', ' ').Trim()
    if ($s.Length -eq 0) { return $null }
    if ($s.Length -gt $Max) { return $s.Substring(0, $Max) + '...' } else { return $s }
}

$infoRows = @()
function Add-Info { param([string]$C, [string]$S, [string]$D = '')
    $script:infoRows += [PSCustomObject]@{ Component = $C; Status = $S; Detail = $D }
}

# Hooks
try {
    $s = Get-Content "$env:USERPROFILE\.claude\settings.json" -Raw | ConvertFrom-Json
    # v1.0 Phase 7A: scan ALL entries for the stack hook. The idempotent installer
    # appends stack hooks AFTER any preserved user hooks, so [0] is not necessarily
    # ours — and Claude Code fires every registered hook regardless of order. The
    # old [0]-only check false-FAILed once unrelated SessionStart hooks were present.
    $stopCmds = @($s.hooks.Stop | ForEach-Object { $_.hooks } | ForEach-Object { $_.command })
    if (($stopCmds | Where-Object { $_ -match 'stop-extract\.ps1' })) { Add-Info 'Stop hook' 'OK' '' }
    else { Add-Info 'Stop hook' 'WARN' "no stop-extract.ps1 entry; commands: $($stopCmds -join '; ')" }
    $sessCmds = @($s.hooks.SessionStart | ForEach-Object { $_.hooks } | ForEach-Object { $_.command })
    $sessCmd = @($sessCmds | Where-Object { $_ -match 'wsl\.exe.*storage-cap-check' }) | Select-Object -First 1
    if ($sessCmd) {
        $deployedScript = "$TmsHomeUnc\.claude\scripts\storage-cap-check.sh"
        if (Test-Path $deployedScript) {
            $sc = Get-Content $deployedScript -Raw -ErrorAction SilentlyContinue
            $hasBaseline = $sc -match 'audit-flags\.baseline'
            $hasSessionSummary = $sc -match 'session_summary'
            if ($hasBaseline -and $hasSessionSummary) { Add-Info 'SessionStart hook' 'OK' 'wsl.exe wrapper + v0.13 deployed (baseline-aware)' }
            else { Add-Info 'SessionStart hook' 'WARN' "deployed script may be old v0.12 (baseline=$hasBaseline ss=$hasSessionSummary)" }
        } else { Add-Info 'SessionStart hook' 'OK' 'wsl.exe wrapper correct' }
    } else { Add-Info 'SessionStart hook' 'FAIL' 'Bash-only command will exit 127' }
} catch { Add-Info 'Claude settings.json' 'FAIL' $_.Exception.Message }

$lastL1a = Get-LastLogLine -Path "$env:USERPROFILE\.claude\logs\l1a.log"
if ($lastL1a) { Add-Info 'L1a last activity' 'OK' $lastL1a } else { Add-Info 'L1a last activity' 'WARN' 'no l1a.log yet' }

Add-Info 'memory authority' 'OK' "role=$(if ($TmsRole) { $TmsRole } else { 'unknown' }) -> $TmsAuthorityUrl"

# Replica: the dream runs on the brain, so no dream.log can exist here; the authority's own health says
# when it last ran (job_liveness.last_dream_age_h). Whether that age is acceptable is judged by the
# capability manifest row, not here.
if ($TmsIsReplica) {
    $jlD = if ($hd -and $hd.checks) { $hd.checks.job_liveness } else { $null }
    $dreamH = if ($jlD) { $jlD.last_dream_age_h } else { $null }
    if ($null -ne $dreamH) { Add-Info 'Dream last activity' 'OK' "replica role: the dream runs on the brain; last ran $([int]$dreamH)h ago (authority job_liveness.last_dream_age_h)" }
    else                   { Add-Info 'Dream last activity' 'OK' 'replica role: the dream runs on the brain; the authority did not report its last dream age (see the capability manifest row)' }
} else {
    $lastDream = Get-LastLogLine -Path "$env:USERPROFILE\.claude\logs\dream.log"
    if ($lastDream) { Add-Info 'Dream last activity' 'OK' $lastDream } else { Add-Info 'Dream last activity' 'WARN' 'no dream.log yet (fires nightly 3am)' }
}

$dlq = "$env:USERPROFILE\.claude\state\mem0-post-failures.jsonl"
if (Test-Path -LiteralPath $dlq) {
    $n = (Get-Content -LiteralPath $dlq | Measure-Object -Line).Lines
    if ($n -gt 0) { Add-Info 'mem0 DLQ' 'WARN' "$n queued failures — will drain on next L1a/C1 run" }
}

if ($TmsIsReplica) {
    # The ledger is the brain's; the local file is frozen at the cutover, so counting it reports a
    # stale number. No health field carries the count, so say where it lives.
    Add-Info 'L10 audit flags' 'OK' 'replica role: the flag ledger lives on the brain (not counted here; the local copy is frozen)'
} else {
    try {
        $flags = wsl.exe -d $TmsDistro -e bash -lc "wc -l < /home/$TmsWslUser/.mem0/audit-flags.jsonl 2>/dev/null"
        $flagN = ($flags -as [string]).Trim()
        if ($flagN -as [int] -gt 1000) { Add-Info 'L10 audit flags' 'WARN' "$flagN flags — large; review periodically" }
        else                            { Add-Info 'L10 audit flags' 'OK'   "$flagN flags" }
    } catch {}
}


# ==========================================================================
# RENDER + TOP-LINE SUMMARY
# ==========================================================================

function Get-DimensionStatus {
    param([array]$rows, [string]$name)
    $fails = @($rows | Where-Object { $_.Status -eq 'FAIL' }).Count
    $warns = @($rows | Where-Object { $_.Status -eq 'WARN' }).Count
    if    ($fails -gt 0) { return @{Color='Red';    Label='FAIL'; Text="$name FAIL ($fails fail)" } }
    elseif ($warns -gt 0){ return @{Color='Yellow'; Label='WARN'; Text="$name WARN ($warns warn)" } }
    else                  { return @{Color='Green';  Label='GREEN'; Text="$name GREEN" } }
}

if (-not $Quiet) {
    Write-Host ''
    Write-Host '  ── LIVENESS ──────────────────────────────────────' -ForegroundColor Cyan
    $livenessRows  | Format-Table -AutoSize | Out-String | ForEach-Object { $_.TrimEnd() } | Write-Host
    Write-Host '  ── INVARIANTS ────────────────────────────────────' -ForegroundColor Cyan
    $invariantRows | Format-Table -AutoSize | Out-String | ForEach-Object { $_.TrimEnd() } | Write-Host
    Write-Host '  ── RECOVERY ──────────────────────────────────────' -ForegroundColor Cyan
    $recoveryRows  | Format-Table -AutoSize | Out-String | ForEach-Object { $_.TrimEnd() } | Write-Host
    Write-Host '  ── INFO (no subtotal) ────────────────────────────' -ForegroundColor DarkGray
    $infoRows      | Format-Table -AutoSize | Out-String | ForEach-Object { $_.TrimEnd() } | Write-Host
}

$ls = Get-DimensionStatus $livenessRows  'LIVENESS'
$is = Get-DimensionStatus $invariantRows 'INVARIANTS'
$rs = Get-DimensionStatus $recoveryRows  'RECOVERY'

$allRows   = $livenessRows + $invariantRows + $recoveryRows
$totalPass = @($allRows | Where-Object { $_.Status -eq 'OK' }).Count
$totalWarn = @($allRows | Where-Object { $_.Status -eq 'WARN' }).Count
$totalFail = @($allRows | Where-Object { $_.Status -eq 'FAIL' }).Count

$greenCount = @($ls, $is, $rs | Where-Object { $_.Label -eq 'GREEN' }).Count
$warnCount  = @($ls, $is, $rs | Where-Object { $_.Label -eq 'WARN'  }).Count
$failCount  = @($ls, $is, $rs | Where-Object { $_.Label -eq 'FAIL'  }).Count

$dimSummary = "$($ls.Text); $($is.Text); $($rs.Text)"

Write-Host ''
if ($failCount -eq 0 -and $warnCount -eq 0) {
    Write-Host "  Memory stack: HEALTHY (3/3 dimensions GREEN; $totalPass checks PASS)" -ForegroundColor Green
} elseif ($failCount -eq 0) {
    # Name the WARN rows on the top line: a bare count sends the reader to scan every table for them.
    $warnNames = (@($allRows | Where-Object { $_.Status -eq 'WARN' } | ForEach-Object { $_.Component }) -join ', ')
    Write-Host "  Memory stack: DEGRADED ($dimSummary; $totalPass PASS, $totalWarn WARN: $warnNames)" -ForegroundColor Yellow
} else {
    Write-Host "  Memory stack: UNHEALTHY ($dimSummary; $totalPass PASS, $totalWarn WARN, $totalFail FAIL)" -ForegroundColor Red
}

try { if ($script:TmsStartLocation) { Set-Location -LiteralPath $script:TmsStartLocation } } catch {}
if ($totalFail -gt 0) { exit 1 } else { exit 0 }
