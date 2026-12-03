# memory-common.ps1 - shared helpers for L1a extractor + C1 consolidator
# Windows-native PowerShell. Talks to mem0 over loopback (WSL mirrored networking).
# Auth uses claude.cmd (Windows OAuth, works because Windows-native invocation).

# Per-machine values resolve at RUNTIME, never baked into the deployed text (2026-07-14 audit).
# WHY: the deployed copies live in ~/.claude, which is a git repo SHARED with the other machine.
# A distro substituted in at install time therefore gets committed by whichever box installed last
# and breaks the other one. Runtime resolution keeps the deployed bytes machine-independent.
#   MEM0_URL        - endpoint override when the brain lives on another node (replica -> brain).
#   MEM0_WSL_DISTRO - distro holding ~/.mem0. Falls back to the per-machine install receipt,
#                     because a User-scope env var is INVISIBLE to hook children of a host process
#                     that started before the var was set -- that is exactly why the L1a extractor
#                     silently failed on one box (it resolved 'Ubuntu' and never found the API key).
# ---------------------------------------------------------------- host kind (P4-3)
# This sits FIRST on purpose: $script:Mem0Url is resolved at LOAD time further down, and a
# helper defined after that line is not yet visible to the function that needs it - which
# silently yielded the loopback fallback instead of the real authority.
function Get-AmsHomeDir {
    # RESOLVED PER CALL, never cached at load: the tests and the install rehearsals sandbox a box
    # by setting $env:USERPROFILE (or $HOME) AFTER dot-sourcing, and a cached value would read the
    # operator's real profile instead. Windows PowerShell 5.1 has no $PSVersionTable.Platform, so
    # its absence reads as Windows. KEEP IN SYNC: this function lives in memory-common.ps1 and
    # user-prompt-lib.ps1.
    if ($PSVersionTable.Platform -eq 'Unix') { return $HOME }
    return $env:USERPROFILE
}

function Get-Mem0AuthorityUrl {
    # v1.23 (P2-3, spec §7): the per-host file ~\.mem0\authority-url is the source of truth, exactly
    # as the WSL shim reads its ~/.mem0/authority-url. $env:MEM0_URL is only the fallback for a box
    # that has no file yet; nothing in this repo writes the user-scope variable any more. The value
    # reaches command lines, so it is whitelisted, not escaped. KEEP IN SYNC: the same function lives
    # in memory-common.ps1 and user-prompt-lib.ps1 (AuthorityResolution.Tests.ps1 pins them identical).
    $pattern = '^https?://[A-Za-z0-9._~-]+(:\d{1,5})?(/[A-Za-z0-9._~/-]*)?$'
    $candidates = @()
    try {
        $f = Join-Path (Get-AmsHomeDir) (Join-Path '.mem0' 'authority-url')
        if (Test-Path -LiteralPath $f) {
            foreach ($line in @([System.IO.File]::ReadAllLines($f))) {
                $t = "$line".Trim()
                if ($t -and -not $t.StartsWith('#')) { $candidates += $t; break }
            }
        }
    } catch {}
    if ($env:MEM0_URL) { $candidates += "$($env:MEM0_URL)".Trim() }
    foreach ($c in $candidates) {
        $u = $c.TrimEnd('/')
        if ($u -match $pattern) { return $u }
    }
    return 'http://127.0.0.1:18791'
}
function Get-Mem0Role {
    # ~\.mem0\role (written by the installer beside authority-url) > receipt Role > brain.
    try {
        $f = Join-Path (Get-AmsHomeDir) (Join-Path '.mem0' 'role')
        if (Test-Path -LiteralPath $f) {
            $r = ([System.IO.File]::ReadAllText($f)).Trim().ToLowerInvariant()
            if ($r) { return $r }
        }
    } catch {}
    try {
        $rcpt = Join-Path $PSScriptRoot 'mem0-stack.config.psd1'
        if (Test-Path $rcpt) { $r = (Import-PowerShellDataFile $rcpt).Role; if ($r) { return "$r".ToLowerInvariant() } }
    } catch {}
    return 'brain'
}
$script:Mem0Url = Get-Mem0AuthorityUrl
$script:Mem0WslDistro = if ($env:MEM0_WSL_DISTRO) { $env:MEM0_WSL_DISTRO } else {
    $rcptDistro = $null
    try {
        $rcpt = Join-Path $PSScriptRoot 'mem0-stack.config.psd1'
        if (Test-Path $rcpt) { $rcptDistro = (Import-PowerShellDataFile $rcpt).Distro }
    } catch { $rcptDistro = $null }
    if ($rcptDistro) { $rcptDistro } else { 'Ubuntu' }   # last resort only; the installer always writes the receipt
}
# On Windows the key lives inside WSL and is read over the UNC share; a native Linux box has
# it as an ordinary per-host file, written by install/linux-client.sh.
if ($PSVersionTable.Platform -eq 'Unix') {
    $script:Mem0KeyPath = Join-Path (Get-AmsHomeDir) (Join-Path '.mem0' 'api-key')
} else {
    $script:Mem0KeyPath = "\\wsl.localhost\$($script:Mem0WslDistro)\home\__WSL_USER__\.mem0\api-key"
}
# ---------------------------------------------------------------- host kind (P4-3)
# Windows PowerShell 5.1 has no $PSVersionTable.Platform, so its ABSENCE means Windows: this
# test is true only under pwsh on Unix and is safe to evaluate on 5.1. It draws the same line
# the Python side already draws in codex_shim_client.judge_transport().
# Every path below is built with Join-Path per segment rather than one literal with embedded
# separators, because a backslash is an ordinary filename character on Unix, not a separator.
$script:IsUnixHost = ($PSVersionTable.Platform -eq 'Unix')

$script:LogDir = Join-Path (Get-AmsHomeDir) (Join-Path '.claude' 'logs')
$script:StateDir = Join-Path (Get-AmsHomeDir) (Join-Path '.claude' 'state')

# v0.19 L13: the dead Save-HookFixture function (zero callers) and the stale
# $script:HOOK_CONTRACT_VERSION = 'v0.17' constant were removed — their 1-in-100
# sampling and 'v0.17' version format contradicted the live convention (each hook
# script defines its own $HookContractVersion, e.g. '17.0', samples 1-in-10, and
# writes raw stdin verbatim with the version in the fixture FILENAME).

# Codex CLI (OpenAI ChatGPT subscription OAuth — separate auth from Claude Max,
# so no concurrent-session conflict with the interactive Claude Code session).
# Headless via `codex exec`. The model is PINNED PER JOB (see the routing block below);
# ~/.codex/config.toml is only the fallback for a call site that names none. Verified against
# Codex CLI 0.153.4 (2026-09-07).
# The CLI is an npm global on both platforms, but only Windows needs the .cmd shim: on Unix the
# package installs a real executable on PATH, which is what the authority already runs natively.
if ($script:IsUnixHost) {
    $script:CodexCmdSource = Get-Command 'codex' -ErrorAction SilentlyContinue
    $script:CodexCmd = if ($script:CodexCmdSource) { $script:CodexCmdSource.Source } else { 'codex' }
} else {
    $script:CodexCmd = Join-Path (Get-AmsHomeDir) (Join-Path 'AppData' (Join-Path 'Roaming' (Join-Path 'npm' 'codex.cmd')))
}
$script:CodexEffortExtractor = 'low'      # I1: structured extraction, low effort is enough

# ---------------------------------------------------------------- codex model routing (2026-09-07)
# Until now NO caller passed a model, so every judge silently inherited whatever
# ~/.codex/config.toml named. A config edit on 2026-09-07 14:42 moved the entire stack onto
# gpt-6-astra without a single receipt recording it. Model choice is a PROPERTY OF THE JOB, so it
# is pinned here per job class and passed explicitly; config.toml is now only the fallback for a
# call site that names nothing.
#
# Routing rationale (operator's measured routing goldset + this box's own usage ledger):
#   Astra is 0.92 research / 1.00 review but 0.60 extraction / 0.50 quick-edit, and the L1a
#   extractor alone is 92% of all Codex tokens logged here. Putting Astra on the high-volume
#   classification jobs would spend the shared 7-day window on its two WEAKEST measured lanes.
#   So Astra goes where synthesis and consequence live (dream consolidation, promotion), and
#   gpt-5.6-terra keeps the bounded extraction/classification jobs.
# Effort: medium for Astra by OPERATOR DIRECTIVE (2026-09-07). OpenAI's own migration note has
#   Astra@medium beating the prior flagship at max, and the doctrine is escalate only on a
#   MEASURED failure at the lower setting - so medium is the default everywhere, including the
#   promotion gate (research argued high there; the operator chose medium and that governs).
$script:AmCodexModelSynthesis  = 'gpt-6-astra'     # open-ended synthesis + consequential judgment
$script:AmCodexModelClassify   = 'gpt-5.6-terra'   # bounded extraction / classification / routing
$script:AmCodexEffortSynthesis = 'medium'          # operator directive 2026-09-07: medium, not high
$script:CodexEffortConsolidator = 'medium'  # C1: synthesis, medium for better insight quality

function Initialize-MemoryEnv {
    foreach ($d in @($script:LogDir, $script:StateDir)) {
        if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
}

function Test-Mem0CacheAclOwnerOnly {
    # v0.22 review L7: is the cache file's DACL owner-only-protected (inheritance
    # off, exactly one ACE for the current user)? Used on the fresh-read path so a
    # pre-v0.21 cache with inherited ACEs is never served verbatim. Returns $false
    # on any error (fail-closed -> the caller refreshes, re-securing the file).
    param([string]$Path)
    try {
        if ([System.IO.File].GetMethod('GetAccessControl', [type[]]@([string]))) {
            $fs = [System.IO.File]::GetAccessControl($Path)
        } else {
            $fs = [System.IO.FileSystemAclExtensions]::GetAccessControl((New-Object System.IO.FileInfo($Path)))
        }
        if (-not $fs.AreAccessRulesProtected) { return $false }
        $me    = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $rules = @($fs.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
        return ($rules.Count -eq 1) -and ($rules[0].IdentityReference.Value -eq $me.Value)
    } catch { return $false }
}

function Test-IsShipLog {
    # Pure keep/route classifier. $true => volatile ship-log (route to episodic).
    # Over-KEEP is the HARD constraint: a value-bearing durable fact must never route.
    # The distinguisher for LONG records is SHIP-SIGNAL (status verb + date/multi-clause),
    # not length alone -- long crowding ship-logs carry that signal; long value facts do not.
    # NOTE (invariant): a long record with ship-signal routes EVEN IF it carries a value
    # marker. This is safe only because the pipeline extracts short atomic value facts
    # SEPARATELY (the Codex inferability gate) before the full narrative reaches this
    # classifier -- the atomic value is emitted as its own short fact (rule 1 KEEPs it);
    # the narrative routes to the episode. Task 2 (write-path) preserves this: $evergreen
    # atomics go to mem0, $shipLog narratives fold into the episode.
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $t = $Text.Trim()
    $statusVerb   = '\b(shipped|deployed|done|committed|completed|verified|fixed|started|added|updated|migrated|landed|merged|refactored|wired|removed|renamed)\b'
    $dateAnchor   = '\b20\d{2}-\d{2}-\d{2}\b'
    $atomicMarker = '\b(reserved|token|endpoint|credential|secret|password|version|port|path|hash|key|id|anchor|url)\b|https?://|:\d{2,5}\b|\w+\s*=\s*\S|\bset to\b|[A-Za-z]:\\|\.(ps1|py|js|ts|json|md|sh|exe|dll|yaml|yml|toml|cfg|conf)\b'
    $multiClause  = (($t -split '\r?\n').Count -gt 1) -or (([regex]::Matches($t, ',')).Count -gt 3)
    $shipSignal   = ($t -imatch $statusVerb) -and (($t -match $dateAnchor) -or $multiClause)
    # 1) short value facts -> absolute KEEP (over-KEEP, the hard constraint)
    if ($t.Length -lt 150 -and ($t -imatch $atomicMarker)) { return $false }
    # 2) clear status events (status verb + date/multi-clause) -> route, any length
    if ($shipSignal) { return $true }
    # 3) long records with NO value marker -> crowders -> route
    if ($t.Length -ge 150 -and -not ($t -imatch $atomicMarker)) { return $true }
    # 4) default -> KEEP (long value statement without ship-signal; short non-marker non-event)
    return $false
}

function Split-FactsByShipLog {
    # Partition extracted facts: evergreen -> durable mem0; ship-logs -> episodic.
    param([string[]]$Facts)
    $evergreen = [System.Collections.Generic.List[string]]::new()
    $shipLogs  = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $Facts) {
        if ([string]::IsNullOrWhiteSpace($f)) { continue }
        if (Test-IsShipLog -Text $f) { $shipLogs.Add($f) } else { $evergreen.Add($f) }
    }
    return [pscustomobject]@{ Evergreen = @($evergreen); ShipLogs = @($shipLogs) }
}

function Split-OversizeFact {
    # MEM-10 (2026-07-03): write-time oversize guard for the L1a extractor.
    # The REAL fix is upstream — the extraction prompt now demands atomic
    # single-topic facts (<=30 words preferred, 60 HARD max) — but Codex still
    # occasionally emits a multi-topic dump. Anything over ~700 chars would sail
    # through the server's 4000-char cap yet trip the l10-audit OVERSIZE line
    # (1200) and retrieve poorly (one embedding for many topics). Split at
    # sentence boundaries with greedy repacking; a single monster sentence is
    # hard-wrapped so no emitted chunk can exceed MaxChars. PS 5.1-safe (the
    # Stop hook chain runs under Windows PowerShell — no ?? / ?: here).
    param(
        [string]$Fact,
        [int]$MaxChars = 700
    )
    if ([string]::IsNullOrWhiteSpace($Fact) -or $Fact.Length -le $MaxChars) {
        return @($Fact)
    }
    $chunks = [System.Collections.Generic.List[string]]::new()
    $cur = ''
    foreach ($s in [regex]::Split($Fact.Trim(), '(?<=[.!?])\s+')) {
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        if ($cur -and (($cur.Length + 1 + $s.Length) -gt $MaxChars)) {
            $chunks.Add($cur)
            $cur = $s
        } elseif ($cur) {
            $cur = "$cur $s"
        } else {
            $cur = $s
        }
        # a single sentence longer than MaxChars: hard-wrap (never emit over-cap)
        while ($cur.Length -gt $MaxChars) {
            $chunks.Add($cur.Substring(0, $MaxChars))
            $cur = $cur.Substring($MaxChars)
        }
    }
    if ($cur) { $chunks.Add($cur) }
    # Plain enumeration return (NOT the `,@()` single-object trick): callers
    # consume via foreach / @(...) collection, and the comma-wrapper would make
    # @(Split-OversizeFact ...) double-box the array into one element.
    return @($chunks)
}

function Get-Mem0Key {
    # v0.20 A.2: same local-cache mechanism as Get-Mem0ApiKeyCached in
    # user-prompt-lib.ps1 (fresh <1h cache authoritative; miss/stale -> UNC read
    # + refresh; UNC down -> stale cache fallback). Avoids the ~90ms
    # \\wsl.localhost network-filesystem read per invocation.
    # v0.21 L2: caching FAILS CLOSED — the owner-only protected ACL is applied to
    # an empty file BEFORE the secret is written; on ACL failure the file is
    # deleted and caching is SKIPPED (key still returned). The stale-cache
    # fallback is bounded to MaxStaleFallbackHours so a rotated-away key is not
    # served indefinitely.
    $MaxStaleFallbackHours = 24
    $cachePath = Join-Path (Get-AmsHomeDir) (Join-Path '.mem0' 'api-key.cache')
    $cached = $null
    try {
        if (Test-Path -LiteralPath $cachePath) {
            $item   = Get-Item -LiteralPath $cachePath
            $cached = ([System.IO.File]::ReadAllText($cachePath)).Trim()
            if ($cached -and (((Get-Date) - $item.LastWriteTime).TotalMinutes -lt 60)) {
                # v0.22 review L7: only trust a fresh cache whose ACL is owner-only-
                # protected; a pre-v0.21 file with inherited ACEs falls through to
                # refresh (which rewrites ACL-first + atomic).
                if (Test-Mem0CacheAclOwnerOnly -Path $cachePath) {
                    return $cached
                }
            }
        }
    } catch { $cached = $null }
    $key = $null
    try {
        if (Test-Path $script:Mem0KeyPath) {
            $key = (Get-Content $script:Mem0KeyPath -Raw -ErrorAction Stop).Trim()
        }
    } catch { $key = $null }
    if (-not $key) {
        if ($cached) {
            try {
                $staleAge = (Get-Date) - [System.IO.File]::GetLastWriteTime($cachePath)
                if ($staleAge.TotalHours -lt $MaxStaleFallbackHours) { return $cached }
            } catch {}
        }
        throw "mem0 API key not found at $($script:Mem0KeyPath) - is WSL running?"
    }
    # Refresh the cache, FAIL CLOSED + ATOMIC. v0.21 review fix-pass: the whole
    # empty-file -> owner-only ACL -> secret-write trio runs on a per-process temp
    # path, then atomically renames into place — a concurrent same-user spawn can
    # no longer share the create/delete window on the live cache and the secret
    # can never land on a freshly-created inode with inherited ACLs. On ANY failure
    # delete the TEMP (never the live cache) and skip caching (key still returned).
    $tmp = $null
    try {
        $dir = Split-Path -Parent $cachePath
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $tmp = $cachePath + '.' + [System.Guid]::NewGuid().ToString('N') + '.tmp'
        [System.IO.File]::WriteAllText($tmp, '')
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $me   = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')
        $acl.AddAccessRule($rule)
        # [System.IO.File]::SetAccessControl exists on .NET Framework (PS5.1)
        # but NOT on .NET Core (PS7); fall back to the Core ACL extension so the
        # owner-only ACL is applied (not skipped) on both runtimes.
        if ([System.IO.File].GetMethod('SetAccessControl', [type[]]@([string], [System.Security.AccessControl.FileSecurity]))) {
            [System.IO.File]::SetAccessControl($tmp, $acl)
        } else {
            [System.IO.FileSystemAclExtensions]::SetAccessControl((New-Object System.IO.FileInfo($tmp)), $acl)
        }
        [System.IO.File]::WriteAllText($tmp, $key)
        # Atomic publish: secret-bearing, tight-ACL temp replaces the cache.
        if ([System.IO.File]::Exists($cachePath)) {
            # Replace = single atomic NTFS swap; [NullString]::Value for the
            # no-backup arg ($null coerces to '' and throws on .NET Core).
            if ([System.IO.File].GetMethod('Replace', [type[]]@([string], [string], [string]))) {
                [System.IO.File]::Replace($tmp, $cachePath, [NullString]::Value)
            } else {
                [System.IO.File]::Delete($cachePath)
                [System.IO.File]::Move($tmp, $cachePath)
            }
        } else {
            [System.IO.File]::Move($tmp, $cachePath)
        }
        $tmp = $null
        # v0.22 review L7: File.Replace PRESERVES the destination's DACL, so a
        # pre-existing weak-ACL cache would keep its weak ACL after the swap.
        # Re-apply the owner-only protected ACL to the live cache (idempotent).
        # Build a FRESH FileSecurity — a consumed one's modified flags are cleared.
        $acl2 = New-Object System.Security.AccessControl.FileSecurity
        $acl2.SetAccessRuleProtection($true, $false)
        $acl2.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')))
        if ([System.IO.File].GetMethod('SetAccessControl', [type[]]@([string], [System.Security.AccessControl.FileSecurity]))) {
            [System.IO.File]::SetAccessControl($cachePath, $acl2)
        } else {
            [System.IO.FileSystemAclExtensions]::SetAccessControl((New-Object System.IO.FileInfo($cachePath)), $acl2)
        }
    } catch {
        if ($tmp) { try { [System.IO.File]::Delete($tmp) } catch {} }
    }
    return $key
}

function Test-Mem0Health {
    try {
        $r = Invoke-RestMethod -Uri "$($script:Mem0Url)/health" -TimeoutSec 5
        return ($r.ok -eq $true)
    } catch { return $false }
}

function Wait-Mem0Health {
    # 1.38.3: the patient probe for a DETACHED caller (the L1a worker), where nobody waits on the
    # result. One 5 s probe dropped 15 of 156 extractions on 2026-10-19..21: a blip on the path to
    # the authority, or a few busy seconds there, aborted the whole run. Probes again after each
    # delay (about 3.5 min in all by default) and returns $true as soon as one probe answers.
    param([int[]]$DelaysSec = @(5, 20, 60, 120))
    if (Test-Mem0Health) { return $true }
    foreach ($d in $DelaysSec) {
        Start-Sleep -Seconds $d
        if (Test-Mem0Health) { return $true }
    }
    return $false
}

function Get-Mem0Evidence {
    param([int]$Limit = 100)
    $key = Get-Mem0Key
    Invoke-RestMethod -Uri "$($script:Mem0Url)/v1/memories?user_id=__WSL_USER__&limit=$Limit" `
        -Headers @{'X-API-Key' = $key} `
        -TimeoutSec 30
}

function Add-Mem0OutboxOp {
    # v1.23 P2-7 (spec §7 defect 2): a failed hook post is QUEUED in the same Outbox the MCP shim
    # uses (~/.mem0/outbox.jsonl in WSL, replayed by replay-ops.py) instead of a Windows-side
    # dead-letter file nothing drained on a replica. Same record shape as the shim's _queue_op.
    # $script:OutboxPath is a test seam; production resolves the \\wsl.localhost path.
    param([Parameter(Mandatory)][string]$Op, [Parameter(Mandatory)][hashtable]$Args)
    $path = if ($script:OutboxPath) { $script:OutboxPath } elseif ($script:IsUnixHost) { Join-Path (Get-AmsMem0Dir) 'outbox.jsonl' } else { "\\wsl.localhost\$($script:Mem0WslDistro)\home\__WSL_USER__\.mem0\outbox.jsonl" }
    $key = [guid]::NewGuid().ToString()
    $rec = @{ op = $Op; args = $Args; queued_ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); key = $key } | ConvertTo-Json -Depth 6 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($rec + "`n")
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
    return $key
}

function Get-Mem0ServiceKey {
    # 1.32.5: the authority-only service key, beside the api-key in the WSL ~/.mem0 of a Windows-
    # hosted brain (install/1-wsl-services.sh writes it there; replicas and PCs never have one).
    # It proves a server-side job label (the dream's 'dream-consolidator'); without it the server
    # refuses that label. Returns '' when absent. Not cached: only the nightly dream asks.
    try {
        $p = Join-Path (Split-Path -Parent $script:Mem0KeyPath) 'service-key'
        if (Test-Path -LiteralPath $p) { return (Get-Content -LiteralPath $p -Raw -ErrorAction Stop).Trim() }
    } catch {}
    return ''
}

function Add-Mem0Memory {
    param(
        [string]$Text,
        [string]$Source,
        [hashtable]$Metadata = @{}
    )
    $key = Get-Mem0Key
    $Metadata['source'] = $Source
    if (-not $Metadata.ContainsKey('tier')) { $Metadata['tier'] = 'evidence' }
    # 1.32.5: what happened to this write, for Drain-Mem0DeadLetter ('ok' | 'duplicate' | 'poisoned' |
    # 'queued' | 'dead-lettered' | 'retry'; 'duplicate' is 1.42.0). Inside a drain ($script:Mem0InDeadLetterDrain) this function never
    # appends to the dead-letter file itself: the drain owns the re-queue, and a poisoned record leaves.
    $script:Mem0LastPostOutcome = $null
    $script:Mem0LastPostStatusCode = 0
    $headers = @{'X-API-Key' = $key; 'Content-Type' = 'application/json'}
    # 1.32.5: an insight add claims the consolidator's source label, which the server accepts only
    # with the service key. Read it for that case alone so an ordinary add never touches the file.
    if ($Metadata['tier'] -eq 'insight') {
        $svc = Get-Mem0ServiceKey
        if ($svc) { $headers['X-AMS-Service-Key'] = $svc }
    }
    $body = @{
        messages = $Text
        user_id = '__WSL_USER__'
        infer = $false
        metadata = $Metadata
    } | ConvertTo-Json -Depth 5 -Compress
    try {
        # v1.12 F1 (719 silent failures 06-10..07-03): PS 5.1 Invoke-RestMethod encodes a
        # STRING -Body as Latin-1, so any non-ASCII byte in a fact (Spanish text, em-dashes)
        # reached FastAPI as invalid UTF-8 -> 400 -> the fact dead-lettered forever (the DLQ
        # drain re-posts through THIS helper, so retries 400'd identically). Send BYTES.
        # This is the centralized POST for L1a facts, C1 insights and the DLQ drain - one
        # fix covers every caller. (ASCII hyphen on purpose: no-BOM + PS 5.1 reads this
        # file as ANSI, and an em-dash's 0x94 byte is a smart quote to the tokenizer.)
        $r = Invoke-RestMethod -Uri "$($script:Mem0Url)/v1/memories" `
            -Method Post `
            -Headers $headers `
            -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
            -TimeoutSec 15
        # Return the new memory id (or $true if mem0 didn't return one) so callers can
        # record source-IDs (audit finding 2026-06-08: C1 insights had no lineage).
        $newId = $null
        if ($r -and $r.results -and $r.results.Count -gt 0) { $newId = $r.results[0].id }
        # 1.42.0: the server answers a hash-identical fact with 200, event NOOP_DUPLICATE and
        # deduplicated: true. That is stored already, not new, so it reads 'duplicate' (a success all the
        # same: the return value below does not change). A caller that counts new writes reads this.
        $isDup = $false
        try {
            if ($r -and $r.deduplicated -eq $true) { $isDup = $true }
            elseif ($r -and $r.results -and $r.results.Count -gt 0 -and [string]$r.results[0].event -eq 'NOOP_DUPLICATE') { $isDup = $true }
        } catch { $isDup = $false }
        $script:Mem0LastPostOutcome = if ($isDup) { 'duplicate' } else { 'ok' }
        if ($newId) { return $newId } else { return $true }
    } catch {
        # v1.23 P2-7 (spec §7 defect 2): a failed write is never dropped and never dead-lettered.
        # Deterministic 4xx (will never succeed on retry) -> the poison file for a human;
        # everything else (connection refused, timeout, 429/5xx) -> the WSL Outbox, which
        # replay-ops.py delivers to the authority when the link returns.
        $errMsg = $_.Exception.Message
        $statusCode = 0
        try {
            if ($_.Exception.Response) { $statusCode = [int]$_.Exception.Response.StatusCode }
        } catch {}
        $script:Mem0LastPostStatusCode = $statusCode
        # (PowerShell variable names are case-insensitive: never pair $POISON with $poison.)
        $poisonCodes = @(400, 401, 413, 422)
        # 1.32.5: an insight add carries the service key, which the Outbox never stores and
        # replay-ops.py never sends (it drains for every session, so sending it would vouch for a
        # forged queued insight). A 403 on it (service-credential-required) is therefore final and
        # goes to the poison file for a human, and a transient failure goes to the dead-letter file,
        # whose drain re-posts through THIS function, which reads the key again.
        $isInsight = ($Metadata['tier'] -eq 'insight')
        if ($isInsight) { $poisonCodes += 403 }
        $poisonPath = Join-Path $script:StateDir 'mem0-post-poison.jsonl'
        if ($poisonCodes -contains $statusCode) {
            $rec = @{ text = $Text; source = $Source; metadata = $Metadata; status_code = $statusCode
                      error = $errMsg; timestamp = (Get-Date).ToString('o') } | ConvertTo-Json -Depth 5 -Compress
            try { Add-Content -LiteralPath $poisonPath -Value $rec -Encoding UTF8 } catch {}
            $script:Mem0LastPostOutcome = 'poisoned'
            return $false
        }
        if ($isInsight) {
            if ($script:Mem0InDeadLetterDrain) { $script:Mem0LastPostOutcome = 'retry'; return $false }
            $dlq = Join-Path $script:StateDir 'mem0-post-failures.jsonl'
            $rec = @{ text = $Text; source = $Source; metadata = $Metadata; attempts = 1; status_code = $statusCode
                      error = "insight add (kept out of the Outbox): $errMsg"; timestamp = (Get-Date).ToString('o') } | ConvertTo-Json -Depth 5 -Compress
            try { Add-Content -LiteralPath $dlq -Value $rec -Encoding UTF8 } catch {}
            $script:Mem0LastPostOutcome = 'dead-lettered'
            return $false
        }
        try {
            Add-Mem0OutboxOp -Op 'add' -Args @{ text = $Text; user_id = '__WSL_USER__'; infer = $false; metadata = $Metadata } | Out-Null
            $script:Mem0LastPostOutcome = 'queued'
        } catch {
            if ($script:Mem0InDeadLetterDrain) { $script:Mem0LastPostOutcome = 'retry'; return $false }
            # The Outbox itself is unreachable (WSL asleep, \\wsl.localhost not mounted): a TRANSIENT
            # condition, so the fact goes to the legacy dead-letter file, which Drain-Mem0DeadLetter
            # re-posts through this function on the next run (and then queues it to the Outbox once
            # that is back). Never the poison file — that one is for payloads that can never succeed.
            $dlq = Join-Path $script:StateDir 'mem0-post-failures.jsonl'
            $rec = @{ text = $Text; source = $Source; metadata = $Metadata; attempts = 1; status_code = 0
                      error = "outbox-unwritable: $($_.Exception.Message); original: $errMsg"; timestamp = (Get-Date).ToString('o') } | ConvertTo-Json -Depth 5 -Compress
            try { Add-Content -LiteralPath $dlq -Value $rec -Encoding UTF8 } catch {}
            $script:Mem0LastPostOutcome = 'dead-lettered'
        }
        return $false
    }
}

function Drain-Mem0DeadLetter {
    # Attempt to re-POST anything in the DLQ. Called at the start of each L1a / C1 run
    # so transient mem0/Qdrant/Ollama failures self-heal without manual intervention.
    #
    # v0.14 C hardening:
    #   - Restores original metadata on retry (was re-POSTing with empty @{})
    #   - Increments attempts on each retry attempt
    #   - Quarantines on deterministic failure codes: 413 (too large), 401 (auth), 422 (validation)
    #   - Quarantines after attempts >= 5 (max-attempts guard; prevents infinite retry loops)
    #   - Logs quarantine events to l1a.log at WARN severity

    $MAX_ATTEMPTS = 5
    # Status codes that will never succeed on retry — quarantine immediately
    $POISON_CODES = @(400, 401, 413, 422)

    $dlq       = Join-Path $script:StateDir 'mem0-post-failures.jsonl'
    $quarantine = Join-Path $script:StateDir 'mem0-post-poison.jsonl'
    if (-not (Test-Path -LiteralPath $dlq)) { return @{ drained = 0; remaining = 0 } }
    $lines = @(Get-Content -LiteralPath $dlq -ErrorAction SilentlyContinue)
    if ($lines.Count -eq 0) { return @{ drained = 0; remaining = 0 } }

    $still    = @()
    $drained  = 0
    $poisoned = 0
    $dropped  = 0

    # 1.32.5: while this drain re-posts, Add-Mem0Memory must not append to this file (the drain
    # re-queues), and a record its re-post POISONED is already in the poison file, so it leaves the
    # queue instead of looping (and writing a poison line) on every drain.
    $script:Mem0InDeadLetterDrain = $true
    try {
    foreach ($line in $lines) {
        try {
            $rec = $line | ConvertFrom-Json
        } catch {
            # Malformed JSON — quarantine with parse-error reason
            $qrec = @{ raw_line = $line; quarantine_reason = 'parse-error'; timestamp = (Get-Date).ToString('o') } | ConvertTo-Json -Compress
            try { Add-Content -LiteralPath $quarantine -Value $qrec -Encoding UTF8 } catch {}
            Write-MemoryLog -Component 'l1a' -Message "WARN: DLQ record quarantined (parse-error): $($line.Substring(0, [Math]::Min(120, $line.Length)))"
            $poisoned++
            continue
        }

        # Determine attempt count (may be missing on records written before v0.14 C)
        $attempts = if ($rec.PSObject.Properties.Name -contains 'attempts') { [int]$rec.attempts } else { 1 }
        $statusCode = if ($rec.PSObject.Properties.Name -contains 'status_code') { [int]$rec.status_code } else { 0 }

        # Quarantine deterministic failures immediately
        $isPoisonCode = $POISON_CODES -contains $statusCode
        # 2026-07-15 offline-first: a connection-level failure (status_code 0 = brain unreachable)
        # must NOT count toward the quarantine cap, or a multi-day offline stretch of Stop hooks
        # would quarantine perfectly good writes. Only server-response failures accrue attempts.
        $isMaxAttempts = ($statusCode -ne 0) -and ($attempts -ge $MAX_ATTEMPTS)

        if ($isPoisonCode -or $isMaxAttempts) {
            $reason = if ($isPoisonCode) {
                switch ($statusCode) {
                    413 { '413-deterministic' }
                    401 { '401-auth' }
                    422 { '422-validation' }
                    default { "$statusCode-deterministic" }
                }
            } else { 'max-attempts' }
            # Build quarantine record from the current DLQ record structure
            $qrec = @{
                text            = if ($rec.PSObject.Properties.Name -contains 'text') { $rec.text } else { $rec.payload.text }
                source          = if ($rec.PSObject.Properties.Name -contains 'source') { $rec.source } else { $rec.payload.source }
                metadata        = if ($rec.PSObject.Properties.Name -contains 'metadata') { $rec.metadata } else { $rec.payload.metadata }
                attempts        = $attempts
                error           = $rec.error
                status_code     = $statusCode
                timestamp       = $rec.timestamp
                quarantine_reason = $reason
            } | ConvertTo-Json -Depth 5 -Compress
            try { Add-Content -LiteralPath $quarantine -Value $qrec -Encoding UTF8 } catch {}
            Write-MemoryLog -Component 'l1a' -Message "WARN: DLQ record quarantined ($reason) after $attempts attempt(s): $($rec.error)"
            $poisoned++
            continue
        }

        # Reconstruct metadata hashtable from the record (PSCustomObject -> hashtable)
        $metaHt = @{}
        $metaSrc = if ($rec.PSObject.Properties.Name -contains 'metadata') { $rec.metadata } `
                   elseif ($rec.PSObject.Properties.Name -contains 'payload') { $rec.payload.metadata } `
                   else { $null }
        if ($metaSrc) {
            $metaSrc.PSObject.Properties | ForEach-Object { $metaHt[$_.Name] = $_.Value }
        }
        $textVal   = if ($rec.PSObject.Properties.Name -contains 'text') { $rec.text } else { $rec.payload.text }
        $sourceVal = if ($rec.PSObject.Properties.Name -contains 'source') { $rec.source } else { $rec.payload.source }

        # Phase-3 policy: ship-log entries must NEVER be replayed into durable mem0,
        # even via the DLQ fallback. Drop silently (not quarantine — this is by policy,
        # not because the record is malformed or undeliverable).
        if (Test-IsShipLog -Text $textVal) {
            Write-MemoryLog -Component 'l1a' -Message "DLQ: dropped ship-log entry per Phase-3 policy: $($textVal.Substring(0, [Math]::Min(80, $textVal.Length)))"
            $dropped++
            continue
        }

        $r = $false
        $script:Mem0LastPostOutcome = $null
    $script:Mem0LastPostStatusCode = 0
        try {
            $r = Add-Mem0Memory -Text $textVal -Source $sourceVal -Metadata $metaHt
        } catch {}

        if ($r) {
            $drained++
        } elseif ($script:Mem0LastPostOutcome -eq 'queued') {
            # 1.43.0: Add-Mem0Memory handed this record off to the WSL Outbox (outbox.jsonl).
            # Drop it from the Windows DLQ so the next drain does not append infinite duplicates.
            $drained++
        } elseif ($script:Mem0LastPostOutcome -eq 'poisoned') {
            Write-MemoryLog -Component 'l1a' -Message "WARN: DLQ record poisoned on re-post (now in mem0-post-poison.jsonl, dropped from the queue)"
            $poisoned++
        } else {
            # Re-queue with incremented attempts; preserve all fields.
            # Use the live retry status code when available; connection-level failures (0) do not accrue attempts.
            $effStatus = if ($script:Mem0LastPostStatusCode -gt 0) { $script:Mem0LastPostStatusCode } else { $statusCode }
            $updatedAttempts = if ($effStatus -eq 0) { $attempts } else { $attempts + 1 }
            $retryRec = @{
                text        = $textVal
                source      = $sourceVal
                metadata    = $metaHt
                attempts    = $updatedAttempts
                error       = $rec.error
                status_code = $effStatus
                timestamp   = $rec.timestamp
            } | ConvertTo-Json -Depth 5 -Compress
            $still += $retryRec
        }
    }
    } finally {
        $script:Mem0InDeadLetterDrain = $false
    }

    # 1.32.5: another process may have APPENDED to the file while this drain ran (a dream's failed
    # insight add, an outbox-unwritable fallback); the rewrite below must not erase those lines.
    try {
        $now = @(Get-Content -LiteralPath $dlq -ErrorAction Stop)
        if ($now.Count -gt $lines.Count) { $still += $now[$lines.Count..($now.Count - 1)] }
    } catch {}

    if ($still.Count -eq 0) {
        Remove-Item -LiteralPath $dlq -ErrorAction SilentlyContinue
    } else {
        $still | Set-Content -LiteralPath $dlq -Encoding UTF8
    }
    return @{ drained = $drained; remaining = $still.Count; quarantined = $poisoned; dropped = $dropped }
}

function Get-OutputTail {
    # The last $Lines non-empty lines of $Text, trimmed and joined with ' | ' - one log line.
    param([string]$Text, [int]$Lines = 3)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $kept = @($Text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($kept.Count -eq 0) { return '' }
    if ($kept.Count -gt $Lines) { $kept = @($kept[($kept.Count - $Lines)..($kept.Count - 1)]) }
    return ($kept -join ' | ')
}

function Get-CodexAuthMode {
    # auth_mode from the codex auth.json ($env:CODEX_HOME, else ~/.codex): 'chatgpt' or 'apikey'.
    # 'unknown' when the file is absent or unreadable. Reads ONE field; no token is ever returned.
    $dir = $env:CODEX_HOME
    if ([string]::IsNullOrWhiteSpace($dir)) { $dir = Join-Path (Get-AmsHomeDir) '.codex' }
    try {
        $f = Join-Path $dir 'auth.json'
        if (Test-Path -LiteralPath $f) {
            $m = ((Get-Content -LiteralPath $f -Raw -ErrorAction Stop) | ConvertFrom-Json).auth_mode
            if ($m -and ([string]$m -match '^[A-Za-z0-9_-]{1,32}$')) { return [string]$m }
        }
    } catch { }
    return 'unknown'
}

# ---------------------------------------------------------------- judge provider (Claude API)
# Who does this box's LLM work: the Codex CLI (the default) or the Claude API. The setting, the
# models, the monthly spend cap, the key file and the spend ledger are the ones
# mem0-server/anthropic_judge.py uses (docs/systems/judge-provider.md), so a box has one provider
# setting, one key and one ledger whichever language makes the call. This side speaks raw HTTP:
# there is no official SDK for PowerShell.
# USD per million tokens (input, output), most specific prefix first. KEEP IN SYNC with _PRICES in
# mem0-server/anthropic_judge.py. A model no row matches is priced at the highest rate here, so it
# can trip the cap early, never late.
$script:AmJudgePrices = @(
    @('claude-haiku-5-5', 0.10, 0.50),
    @('claude-sonnet-5', 2.00, 10.00),
    @('claude-opus-5-5', 4.00, 20.00),
    @('claude-opus-', 5.00, 25.00),
    @('claude-fable-', 10.00, 50.00),
    @('claude-haiku-', 1.00, 5.00),
    @('claude-sonnet-', 3.00, 15.00)
)
$script:AmJudgeUnknownPrice = @(10.00, 50.00)
$script:AmJudgeDefaultModelSynthesis = 'claude-opus-5-5'
$script:AmJudgeDefaultModelClassify = 'claude-haiku-5-5'
$script:AmJudgeDefaultBudgetUsd = 20.0
# Thinking counts toward max_tokens, so a cap sized for a short answer can be used up before the
# answer starts. This is a ceiling, not a spend.
$script:AmJudgeMaxTokens = 16000
# A declined request is re-served by the model the provider recommends, inside the same call. Only
# these families accept the parameter; on the others a refusal is final.
$script:AmJudgeFallbackBeta = 'server-side-fallback-2026-07-01'
$script:AmJudgeFallbackFamilies = @('claude-opus-5', 'claude-sonnet-5-5', 'claude-fable-5')
$script:AmJudgeApiUrl = 'https://api.anthropic.com/v1/messages'
$script:AmJudgeApiVersion = '2026-10-21'

function Get-AmsMem0Dir {
    # The directory that holds this box's mem0 API key also holds stack.env, the Claude API key and
    # the spend ledger: ~/.mem0 on Unix, the same directory inside WSL (over the UNC share) on Windows.
    return (Split-Path -Parent $script:Mem0KeyPath)
}

function Get-AmsJudgeSettings {
    # Provider, models, workspace id and monthly cap, read per call: the environment first, then
    # stack.env, the same keys in the same order as anthropic_judge._setting. A stack.env that cannot
    # be read gives the defaults, which means the Codex provider. A box with no stack.env is the
    # ordinary case of that. A stack.env that should be there and cannot be reached (on a PC it is
    # read over the WSL share) is not, so that one is logged.
    $stack = @{}
    $stackError = ''
    try {
        $f = Join-Path (Get-AmsMem0Dir) 'stack.env'
        foreach ($line in @([System.IO.File]::ReadAllLines($f))) {
            $t = "$line".Trim()
            if (-not $t -or $t.StartsWith('#')) { continue }
            $i = $t.IndexOf('=')
            if ($i -lt 1) { continue }
            $stack[$t.Substring(0, $i).Trim()] = $t.Substring($i + 1).Trim()
        }
    } catch [System.IO.FileNotFoundException] {
    } catch { $stackError = [string]$_.Exception.Message }
    if ($stackError -and [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable('MEM0_JUDGE_PROVIDER'))) {
        try {
            Write-MemoryLog -Component 'codex' -Message ('judge: stack.env could not be read (' + $stackError + '), so the provider reads as its default, codex')
        } catch { }
    }
    $read = {
        param([string]$Key, [string]$Default = '')
        $v = [Environment]::GetEnvironmentVariable($Key)
        if (-not [string]::IsNullOrWhiteSpace($v)) { return "$v".Trim() }
        if ($stack.ContainsKey($Key) -and -not [string]::IsNullOrWhiteSpace([string]$stack[$Key])) { return [string]$stack[$Key] }
        return $Default
    }
    # 0 turns the cap off. A value that does not parse keeps the default: a typo never removes the cap.
    $budget = [double]$script:AmJudgeDefaultBudgetUsd
    $rawBudget = [string](& $read 'MEM0_JUDGE_MONTHLY_BUDGET_USD')
    if ($rawBudget) {
        $b = [double]0
        if ([double]::TryParse($rawBudget, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$b) -and $b -ge 0) { $budget = $b }
    }
    $provider = if (([string](& $read 'MEM0_JUDGE_PROVIDER')).ToLowerInvariant() -eq 'anthropic') { 'anthropic' } else { 'codex' }
    return [pscustomobject]@{
        Provider       = $provider
        ModelSynthesis = [string](& $read 'MEM0_JUDGE_MODEL_SYNTHESIS' $script:AmJudgeDefaultModelSynthesis)
        ModelClassify  = [string](& $read 'MEM0_JUDGE_MODEL_CLASSIFY' $script:AmJudgeDefaultModelClassify)
        WorkspaceId    = [string](& $read 'MEM0_ANTHROPIC_WORKSPACE_ID')
        BudgetUsd      = $budget
    }
}

function Get-AmsAnthropicKeyPath {
    # The first non-empty key file, or '': the credential a systemd unit loaded, the file the operator
    # named, then <mem0 dir>/anthropic-key (owner-only). The same order as anthropic_judge.key_path.
    $cands = @()
    if (-not [string]::IsNullOrWhiteSpace($env:CREDENTIALS_DIRECTORY)) { $cands += (Join-Path "$($env:CREDENTIALS_DIRECTORY)".Trim() 'ams-anthropic-key') }
    if (-not [string]::IsNullOrWhiteSpace($env:MEM0_ANTHROPIC_KEY_FILE)) { $cands += "$($env:MEM0_ANTHROPIC_KEY_FILE)".Trim() }
    $cands += (Join-Path (Get-AmsMem0Dir) 'anthropic-key')
    foreach ($c in $cands) {
        try {
            if ([System.IO.File]::Exists($c) -and ((New-Object System.IO.FileInfo($c)).Length -gt 0)) { return $c }
        } catch { }
    }
    return ''
}

function Get-AmsJudgeSpendPath {
    # One ledger per month (UTC), shared with the Python transport: <mem0 dir>/maintenance/llm-spend-YYYY-MM.jsonl
    param([datetime]$NowUtc = [datetime]::UtcNow)
    $month = $NowUtc.ToString('yyyy-MM', [Globalization.CultureInfo]::InvariantCulture)
    return (Join-Path (Join-Path (Get-AmsMem0Dir) 'maintenance') ('llm-spend-' + $month + '.jsonl'))
}

function Get-AmsJudgeCostUsd {
    # Estimated cost of one call. The provider's console is the bill; this feeds the cap and the ledger.
    param([string]$Model, [long]$InputTokens = 0, [long]$OutputTokens = 0)
    $rateIn = [double]$script:AmJudgeUnknownPrice[0]; $rateOut = [double]$script:AmJudgeUnknownPrice[1]
    foreach ($row in $script:AmJudgePrices) {
        if ("$Model".StartsWith([string]$row[0], [StringComparison]::Ordinal)) { $rateIn = [double]$row[1]; $rateOut = [double]$row[2]; break }
    }
    # Above 100K prompt tokens the small model bills at five times its short-prompt rate.
    if ("$Model".StartsWith('claude-haiku-5-5', [StringComparison]::Ordinal) -and $InputTokens -gt 100000) { $rateIn *= 5.0; $rateOut *= 5.0 }
    return (($InputTokens * $rateIn + $OutputTokens * $rateOut) / 1000000.0)
}

function Get-AmsJudgeMonthSpend {
    # This month's estimated spend on this box, summed from the ledger. No ledger yet reads as 0. A
    # ledger that exists and cannot be read also reads as 0, and the log says so, because the cap is
    # then not enforced. The rows come from two writers (this file and anthropic_judge.py), so the
    # figure is read by pattern: a number may carry an exponent (1e-05).
    $f = ''
    try { $f = Get-AmsJudgeSpendPath } catch { return [double]0 }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    for ($attemptNo = 1; $attemptNo -le 3; $attemptNo++) {
        try {
            if (-not [System.IO.File]::Exists($f)) { return [double]0 }
            # Opened shared for writing: another worker may be appending its own row right now.
            $text = ''
            $fs = New-Object System.IO.FileStream($f, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
                $text = $sr.ReadToEnd()
            } finally { $fs.Dispose() }
            $total = [double]0
            foreach ($m in [regex]::Matches($text, '"cost_usd"\s*:\s*(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)')) {
                $c = [double]0
                if ([double]::TryParse($m.Groups[1].Value, [Globalization.NumberStyles]::Float, $inv, [ref]$c)) { $total += $c }
            }
            return $total
        } catch {
            if ($attemptNo -lt 3) { Start-Sleep -Milliseconds 50; continue }
            try {
                Write-MemoryLog -Component 'codex' -Message ('judge: spend ledger unreadable, so the monthly cap is not enforced for this call: ' + $_.Exception.Message)
            } catch { }
        }
    }
    return [double]0
}

function Add-AmsJudgeSpend {
    # One row per API call in the month's ledger; returns the estimated cost. A ledger that cannot be
    # written never fails the call that was already paid for: the row goes to the log instead, so the
    # spend is still on record. Numbers are written culture-invariant: a decimal comma would make the
    # row unreadable to both readers.
    # -Estimated marks a row whose token counts did not come from the provider (a call that timed
    # out on this side): "est": true.
    param([string]$Model, [long]$InputTokens = 0, [long]$OutputTokens = 0, [switch]$Estimated)
    $cost = Get-AmsJudgeCostUsd -Model $Model -InputTokens $InputTokens -OutputTokens $OutputTokens
    $row = ''
    try {
        $now = [datetime]::UtcNow
        $inv = [Globalization.CultureInfo]::InvariantCulture
        $f = Get-AmsJudgeSpendPath -NowUtc $now
        $dir = Split-Path -Parent $f
        $row = '{"ts": "' + $now.ToString('yyyy-MM-ddTHH:mm:ss.ffffff', $inv) + '+00:00", "provider": "anthropic", "model": "' +
            ("$Model" -replace '[^A-Za-z0-9._:@/-]', '') + '", "input_tokens": ' + $InputTokens.ToString($inv) +
            ', "output_tokens": ' + $OutputTokens.ToString($inv) + ', "cost_usd": ' + [Math]::Round($cost, 6).ToString('0.######', $inv) + $(if ($Estimated) { ', "est": true' } else { '' }) + '}'
        # Several hook workers can finish a call in the same instant. On the WSL share an append is a
        # seek to the end followed by a write at that offset, and nothing there stops two writers
        # taking the same offset: measured, 8 writers lost 74 of 320 rows with no error. So the
        # writers on this box take a named mutex for the append. A mutex that cannot be had (5 s, or
        # no right to create one) does not stop the write: the row is appended anyway.
        $mutex = $null; $held = $false
        try {
            try {
                $mutex = New-Object System.Threading.Mutex($false, 'Global\AmsJudgeSpendLedger')
                try { $held = $mutex.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $held = $true }
            } catch { $mutex = $null }
            for ($attemptNo = 1; $attemptNo -le 3; $attemptNo++) {
                try {
                    if (-not [System.IO.Directory]::Exists($dir)) { [void][System.IO.Directory]::CreateDirectory($dir) }
                    [System.IO.File]::AppendAllText($f, $row + "`n", (New-Object System.Text.UTF8Encoding($false)))
                    break
                } catch {
                    if ($attemptNo -lt 3) { Start-Sleep -Milliseconds 50; continue }
                    throw
                }
            }
        } finally {
            if ($held) { try { $mutex.ReleaseMutex() } catch { } }
            if ($null -ne $mutex) { try { $mutex.Dispose() } catch { } }
        }
    } catch {
        try {
            Write-MemoryLog -Component 'codex' -Message ('judge: spend ledger row not written (' + $_.Exception.Message + '): ' + $row)
        } catch { }
    }
    return $cost
}

function Invoke-AnthropicJudge {
    # One Messages API call, returned in the shape of a Codex CLI transcript, so the parsers below
    # (Parse-CodexHeader, Parse-CodexTokenUsage, Get-CodexResponseText) and every caller of
    # Invoke-CodexSubagent work unchanged. It throws on failure, like the Codex path; a timeout
    # message contains 'timed out', which is what the callers test for.
    # The key is read from its file here and travels only in the request header. It is never put in
    # an environment variable (a coding agent that inherits ANTHROPIC_API_KEY stops using its own
    # login), a log line or an error message.
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [string]$ReasoningEffort = 'low',
        [int]$TimeoutSeconds = 120,
        [string]$Model = '',
        [string]$LastMessagePath = '',
        $Settings = $null
    )
    if ($null -eq $Settings) { $Settings = Get-AmsJudgeSettings }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $keyPath = Get-AmsAnthropicKeyPath
    if (-not $keyPath) {
        throw ("the judge provider is the Claude API but no key file was found (expected " + (Join-Path (Get-AmsMem0Dir) 'anthropic-key') + "; docs/systems/judge-provider.md)")
    }
    $spent = Get-AmsJudgeMonthSpend
    if ($Settings.BudgetUsd -gt 0 -and $spent -ge $Settings.BudgetUsd) {
        throw ([string]::Format($inv, 'Claude API monthly spend cap reached: estimated {0:0.00} USD of {1:0.00} USD this month (MEM0_JUDGE_MONTHLY_BUDGET_USD in stack.env)', $spent, $Settings.BudgetUsd))
    }
    # The callers name a Codex model per job class. A claude-* id is used as given; the synthesis pin
    # maps to the synthesis model; everything else is bounded work and gets the classify model.
    $apiModel = [string]$Settings.ModelClassify
    if ("$Model".StartsWith('claude-', [StringComparison]::Ordinal)) { $apiModel = $Model }
    elseif ($Model -and ($Model -eq $script:AmCodexModelSynthesis)) { $apiModel = [string]$Settings.ModelSynthesis }
    $effort = if (@('low', 'medium', 'high', 'xhigh', 'max') -contains $ReasoningEffort) { $ReasoningEffort } else { 'medium' }

    $useFallback = $false
    foreach ($fam in $script:AmJudgeFallbackFamilies) {
        if ($apiModel.StartsWith([string]$fam, [StringComparison]::Ordinal)) { $useFallback = $true; break }
    }
    $body = [ordered]@{
        model         = $apiModel
        max_tokens    = $script:AmJudgeMaxTokens
        output_config = @{ effort = $effort }
        messages      = @(@{ role = 'user'; content = $Prompt })
    }
    if ($useFallback) { $body['fallbacks'] = 'default' }
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Depth 6 -Compress))

    $key = ([System.IO.File]::ReadAllText($keyPath)).Trim()
    if (-not $key) { throw "the Claude API key file is empty ($keyPath)" }
    try { Add-Type -AssemblyName System.Net.Http -ErrorAction Stop } catch { }
    # Only a process pinned to a protocol list without TLS 1.2 is touched (old .NET Framework
    # defaults); the system default (0) already negotiates it.
    try {
        $sp = [Net.ServicePointManager]::SecurityProtocol
        if ([int]$sp -ne 0 -and (([int]$sp -band 3072) -eq 0)) { [Net.ServicePointManager]::SecurityProtocol = $sp -bor [Net.SecurityProtocolType]::Tls12 }
    } catch { }

    # One retry, on a rate limit, a server error or a connection failure only, and only inside the
    # caller's time bound. A timeout is never retried: the bound is the caller's, not a suggestion.
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    $attempt = 0
    $respText = ''
    while ($true) {
        $attempt++
        $remaining = ($deadline - [datetime]::UtcNow).TotalSeconds
        if ($remaining -lt 1) { throw "Invoke-CodexSubagent timed out after ${TimeoutSeconds}s (Claude API)" }
        $status = 0; $netError = ''; $timedOut = $false; $respText = ''
        $client = [System.Net.Http.HttpClient]::new()
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $script:AmJudgeApiUrl)
        try {
            $client.Timeout = [TimeSpan]::FromSeconds($remaining)
            [void]$req.Headers.TryAddWithoutValidation('x-api-key', $key)
            [void]$req.Headers.TryAddWithoutValidation('anthropic-version', $script:AmJudgeApiVersion)
            if ($Settings.WorkspaceId) { [void]$req.Headers.TryAddWithoutValidation('anthropic-workspace-id', [string]$Settings.WorkspaceId) }
            if ($useFallback) { [void]$req.Headers.TryAddWithoutValidation('anthropic-beta', $script:AmJudgeFallbackBeta) }
            $req.Content = [System.Net.Http.ByteArrayContent]::new($bodyBytes)
            $req.Content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/json')
            $resp = $client.SendAsync($req).GetAwaiter().GetResult()
            $status = [int]$resp.StatusCode
            # Decoded as UTF-8 here, by hand: a JSON body names no charset, and the stock cmdlets
            # then decode it as Latin-1 on Windows PowerShell 5.1.
            $respText = [System.Text.Encoding]::UTF8.GetString($resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult())
        } catch {
            $ex = $_.Exception
            while ($null -ne $ex) {
                if ($ex -is [System.OperationCanceledException]) { $timedOut = $true }
                $netError = [string]$ex.Message
                $ex = $ex.InnerException
            }
        } finally {
            try { $req.Dispose() } catch { }
            try { $client.Dispose() } catch { }
        }
        if ($timedOut) {
            # The provider may still finish and bill a call this side gave up on, and no usage came
            # back. The prompt is counted at one token per three characters (a high estimate) and the
            # answer at nothing, so a run of timeouts cannot spend past the cap unseen.
            [void](Add-AmsJudgeSpend -Model $apiModel -InputTokens ([long]([Math]::Floor($Prompt.Length / 3) + 1)) -OutputTokens 0 -Estimated)
            throw "Invoke-CodexSubagent timed out after ${TimeoutSeconds}s (Claude API)"
        }
        if ($status -ge 200 -and $status -lt 300) { break }
        $retryable = ($status -eq 0) -or ($status -eq 429) -or ($status -ge 500)
        if ($retryable -and $attempt -lt 2 -and (($deadline - [datetime]::UtcNow).TotalSeconds -gt 10)) {
            Start-Sleep -Seconds 2
            continue
        }
        if ($status -eq 0) { throw ('Claude API unreachable: ' + (Redact-Secrets -Text $netError)) }
        $errType = ''; $errMsg = ''
        try { $ej = $respText | ConvertFrom-Json; $errType = [string]$ej.error.type; $errMsg = [string]$ej.error.message } catch { }
        if (-not $errMsg) { $errMsg = $respText }
        if ($errMsg.Length -gt 300) { $errMsg = $errMsg.Substring(0, 300) }
        throw ("Claude API returned HTTP $status" + $(if ($errType) { " ($errType)" } else { '' }) + ': ' + (Redact-Secrets -Text $errMsg))
    }
    $key = $null

    $obj = $null
    try { $obj = $respText | ConvertFrom-Json } catch { $obj = $null }
    if ($null -eq $obj) { throw 'Claude API returned a body that is not JSON' }
    $tokIn = [long]0; $tokOut = [long]0; $served = $apiModel; $stop = ''
    try { $tokIn = [long]$obj.usage.input_tokens } catch { }
    try { $tokOut = [long]$obj.usage.output_tokens } catch { }
    try { if ($obj.model) { $served = [string]$obj.model } } catch { }
    try { $stop = [string]$obj.stop_reason } catch { }
    # Recorded before the answer is judged: a refusal and an empty answer are billed too.
    [void](Add-AmsJudgeSpend -Model $served -InputTokens $tokIn -OutputTokens $tokOut)
    try {
        Write-MemoryLog -Component 'codex' -Message ("judge: provider=anthropic model=$served effort=$effort tokens_in=$tokIn tokens_out=$tokOut stop=$stop")
    } catch { }   # a log failure never costs the call
    if ($stop -eq 'refusal') {
        $category = ''
        try { $category = [string]$obj.stop_details.category } catch { }
        throw ('the Claude API declined the request (category: ' + $(if ($category) { $category } else { 'unspecified' }) + ')')
    }
    # Blocks are read by type: a response can open with thinking blocks.
    $sb = New-Object System.Text.StringBuilder
    foreach ($block in @($obj.content)) {
        try { if (([string]$block.type -eq 'text') -and $block.text) { [void]$sb.Append([string]$block.text) } } catch { }
    }
    $text = $sb.ToString().Trim()
    if (-not $text) { throw "the Claude API returned no text (stop_reason: $stop)" }
    if (-not [string]::IsNullOrWhiteSpace($LastMessagePath)) {
        try { [System.IO.File]::WriteAllText($LastMessagePath, $text, (New-Object System.Text.UTF8Encoding($false))) } catch { }
    }
    $nl = "`n"
    return ('Claude API' + $nl + '--------' + $nl + 'model: ' + $served + $nl + 'provider: anthropic' + $nl +
        'reasoning effort: ' + $effort + $nl + '--------' + $nl + 'user' + $nl + '[prompt not echoed]' + $nl + $nl +
        'codex' + $nl + $text + $nl + 'tokens used' + $nl + ($tokIn + $tokOut).ToString($inv))
}

function Invoke-CodexSubagent {
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [string]$ReasoningEffort = 'low',  # low | medium | high
        [int]$TimeoutSeconds = 120,
        # 2026-09-07: an EMPTY model means "inherit ~/.codex/config.toml" - the pre-existing
        # behaviour, kept so an un-migrated call site behaves exactly as before. Every job in
        # this stack now names its model; see $script:AmCodexModel* above.
        [string]$Model = '',
        # 2026-09-07: when set, `codex exec -o <file>` writes the agent's LAST MESSAGE to
        # this file. Scraping it out of stdout depends on a `codex` marker line that is
        # absent when the run produces no assistant message, and callers then parsed the
        # metadata header as if it were the answer (5 of 330 live L1a calls). The file is
        # the authoritative copy; stdout scraping stays as the fallback.
        [string]$LastMessagePath = ''
    )
    # The judge provider. On the Claude API this function keeps its name, its parameters and the
    # shape of what it returns, so every caller and parser is unchanged and needs no Codex CLI.
    # A missing key is an error, not a reason to use the other provider: the operator chose this one.
    $judge = Get-AmsJudgeSettings
    if ($judge.Provider -eq 'anthropic') {
        return (Invoke-AnthropicJudge -Prompt $Prompt -ReasoningEffort $ReasoningEffort -TimeoutSeconds $TimeoutSeconds `
            -Model $Model -LastMessagePath $LastMessagePath -Settings $judge)
    }
    if ($script:IsUnixHost) {
        if (-not (Get-Command $script:CodexCmd -ErrorAction SilentlyContinue)) {
            throw "codex not found on PATH (looked for '$($script:CodexCmd)')"
        }
    } elseif (-not (Test-Path $script:CodexCmd)) {
        throw "codex.cmd not found at $($script:CodexCmd)"
    }
    # Codex CLI authenticates against OpenAI via ChatGPT subscription OAuth
    # (auth_mode=chatgpt at ~/.codex/auth.json) - unlike Claude Max, this works
    # headlessly from subprocess contexts without concurrent-session conflict with
    # the interactive Claude Code. --skip-git-repo-check: don't require a git repo.
    # -c model_reasoning_effort: lower the reasoning budget (default xhigh is pricey).
    $effortArg = 'model_reasoning_effort=' + '"' + $ReasoningEffort + '"'

    # v0.27 R5: ENFORCE -TimeoutSeconds. The prior version declared the parameter but
    # NEVER applied it — a hung codex.cmd/node blocked the caller forever (the L1a
    # Stop-hook extractor and the dream consolidator call this DIRECTLY, with no outer
    # guard; only the eval path had a Python-side timeout). We run the SAME
    # `$prompt | & $CodexCmd exec ...` invocation inside a child powershell.exe we own:
    # codex path + effort go via ENV VARS (zero arg-quoting risk vs cmd.exe), the
    # prompt via stdin (exactly as before). We bound it with Process.WaitForExit(ms)
    # (PS 5.1-safe — Start-Process -Timeout is PS7-only) and on timeout kill the WHOLE
    # tree (powershell -> codex.cmd -> node) with `taskkill /T /F` so nothing orphans
    # (mirrors the Python harness's process-tree kill).
    # AMS-10 (2026-08-07): force UTF-8 across the whole child boundary. PS 5.1 decodes
    # native stdout with the OEM console codepage (CP437) while codex emits UTF-8, so
    # '–'/'→'/'é' became 'ΓÇô'/'ΓåÆ'/'├⌐' in stored memories; the input leg (OEM
    # StandardInput writer + PS 5.1's ASCII $OutputEncoding) turned non-ASCII prompt
    # chars into '?'. Child setters: OutputEncoding = how PS decodes codex's stdout,
    # $OutputEncoding = how PS encodes the piped prompt into codex's stdin,
    # InputEncoding = how the child decodes the parent's UTF-8 prompt bytes. Each
    # setter is try/catch-wrapped (F16: [Console] setters throw terminating .NET
    # exceptions under exotic host states) so a failure degrades to the status quo
    # instead of killing the invocation. Parent side: StandardOutput/ErrorEncoding
    # decode the child's UTF-8, and the prompt is written as raw UTF-8 bytes via
    # BaseStream (ProcessStartInfo.StandardInputEncoding does not exist on .NET
    # Framework / PS 5.1).
    $childScript = @'
$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
try { $OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
try { [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
$inp = [Console]::In.ReadToEnd()
# An ARRAY, not an interpolated string: an empty MEM0_CODEX_MODEL must contribute NO argument
# (a bare `-m ""` makes codex exit non-zero), and array splatting to a native command is
# PS 5.1-safe and quote-free - the same reason the effort override travels by env var.
$cargs = @('exec', '--skip-git-repo-check', '-c', $env:MEM0_CODEX_EFFORT_ARG)
if (-not [string]::IsNullOrWhiteSpace($env:MEM0_CODEX_MODEL)) { $cargs += @('-m', $env:MEM0_CODEX_MODEL) }
if (-not [string]::IsNullOrWhiteSpace($env:MEM0_CODEX_LASTMSG)) { $cargs += @('-o', $env:MEM0_CODEX_LASTMSG) }
$cargs += '-'
$o = $inp | & $env:MEM0_CODEX_CMD @cargs 2>&1
[Console]::Out.Write([string]::Join([char]10, @($o | ForEach-Object { [string]$_ })))
exit $LASTEXITCODE
'@
    $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($childScript))

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = if ($script:IsUnixHost) { 'pwsh' } else { 'powershell.exe' }
    $psi.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' + $enc
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.EnvironmentVariables['MEM0_CODEX_CMD'] = $script:CodexCmd
    $psi.EnvironmentVariables['MEM0_CODEX_EFFORT_ARG'] = $effortArg
    $psi.EnvironmentVariables['MEM0_CODEX_MODEL'] = $Model
    $psi.EnvironmentVariables['MEM0_CODEX_LASTMSG'] = $LastMessagePath

    # An API-key credential in the launching environment PREEMPTS the ChatGPT login this stack
    # authenticates with: 83 "POST /judge -> 401 Incorrect API key provided: <service-account key>"
    # since July, and 9 dropped L1a extractions on 2026-09-25. The CHILD must never see one, so the
    # login in auth.json is what is used. Only the child is scrubbed; the caller's environment is
    # untouched. The log names the auth mode and which keys were cleared, never a credential.
    $clearedKeys = @()
    foreach ($k in @('OPENAI_API_KEY', 'CODEX_API_KEY')) {
        if ($psi.EnvironmentVariables.ContainsKey($k)) { $psi.EnvironmentVariables.Remove($k); $clearedKeys += $k }
    }
    try {
        $authLine = 'codex auth: mode=' + (Get-CodexAuthMode)
        if ($clearedKeys.Count -gt 0) { $authLine += '; cleared ' + ($clearedKeys -join ', ') + ' from the child environment' }
        Write-MemoryLog -Component 'codex' -Message $authLine
    } catch { }   # a log failure never costs the call

    $p = [System.Diagnostics.Process]::Start($psi)
    try {
        $promptBytes = [System.Text.Encoding]::UTF8.GetBytes($Prompt)
        $p.StandardInput.BaseStream.Write($promptBytes, 0, $promptBytes.Length)
        $p.StandardInput.BaseStream.Flush()
        $p.StandardInput.Close()
        # Read async BEFORE WaitForExit so a large reply can't deadlock the pipe.
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutSeconds * 1000)) {
            # The whole TREE must die (pwsh -> codex -> node), or a hung child outlives us.
            # taskkill is Windows-only; on Unix .NET's Kill($true) does the same job.
            if ($script:IsUnixHost) {
                try { $p.Kill($true) } catch {}
            } else {
                try { & taskkill.exe /T /F /PID $p.Id 2>&1 | Out-Null } catch {}
            }
            try { $p.Kill() } catch {}
            # Drain the async readers post-kill (the killed process closed its pipes)
            # so they don't dangle as unobserved tasks; bounded so cleanup can't hang.
            try { [void]$outTask.Wait(500); [void]$errTask.Wait(500) } catch {}
            throw "Invoke-CodexSubagent timed out after ${TimeoutSeconds}s"
        }
        $output = $outTask.Result
        $errText = $errTask.Result
        if ($p.ExitCode -ne 0) {
            $detail = if ($output) { $output } else { $errText }
            # The error is at the END of codex's output, after a metadata header: the first line is
            # only the version banner (nine 09-25 failures were logged as just "OpenAI Codex v0.155.1").
            throw "codex exited $($p.ExitCode); last output lines: $(Get-OutputTail -Text $detail -Lines 3)"
        }
        return $output
    } finally {
        try { $p.Dispose() } catch {}
    }
}

function New-CodexLastMessagePath {
    # A per-call temp path for `codex exec -o`. Windows UnixNano-style collisions are real
    # (two back-to-back calls can land on the same tick), so the name carries the PID and a
    # GUID rather than a timestamp alone.
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) 'ams-codex'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    # Opportunistic sweep, once per process (review 2026-09-07). Every call site now clears its
    # own file on every exit path, but a caller that is KILLED - and these run under scheduled
    # tasks with hard time limits - cannot run any cleanup at all, so caller discipline alone
    # cannot bound this directory. The extractor fires ~1,900 times a week, so an unswept leak
    # grows without limit. 24h is well past the longest call (240s) plus any retry.
    if (-not $script:AmCodexTempSwept) {
        $script:AmCodexTempSwept = $true
        try {
            $stale = (Get-Date).AddHours(-24)
            foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'lastmsg-*.txt' -File -ErrorAction SilentlyContinue)) {
                if ($f.LastWriteTime -lt $stale) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
            }
        } catch { }   # a sweep failure must never block the call it is housekeeping for
    }
    return (Join-Path $dir ('lastmsg-' + $PID + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt'))
}

function Remove-CodexLastMessagePath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    try { Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue } catch { }
}

function Get-CodexPlanWindow {
    # The 7-day plan window from the UNOFFICIAL chatgpt /wham/usage response, or an explicit
    # unknown. Split out of codex-usage-report.ps1 so the shape check is directly testable
    # (review 2026-09-07): because the endpoint is unofficial, a renamed or dropped field lets
    # the CALL succeed, so no try/catch fires; [int]$null is 0 in PowerShell, and the report
    # would then state "0% used" - maximum headroom - from a response that said nothing. The one
    # downstream guard is a $null test, which a genuine 0 passes. An unknown must READ as unknown.
    param([AllowNull()]$Response)
    $out = [pscustomobject]@{ used_percent = $null; resets_in_days = $null; note = '' }
    $pw = $null
    try { $pw = $Response.rate_limit.primary_window } catch { $pw = $null }
    if ($null -eq $pw -or $null -eq $pw.used_percent -or $null -eq $pw.reset_after_seconds) {
        $out.note = 'unexpected response shape (rate_limit.primary_window.used_percent / reset_after_seconds missing)'
        return $out
    }
    # Parsed as double, then rounded: used_percent has been observed as an integer, but a float
    # is just as plausible from this endpoint and rejecting it as "not numeric" would throw away
    # a figure we can read perfectly well. InvariantCulture because JSON decimals are always '.'.
    $u = [double]0; $r = [double]0
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $fl = [Globalization.NumberStyles]::Float
    if (-not [double]::TryParse([string]$pw.used_percent, $fl, $inv, [ref]$u)) {
        $out.note = 'used_percent is present but not numeric'; return $out
    }
    if (-not [double]::TryParse([string]$pw.reset_after_seconds, $fl, $inv, [ref]$r)) {
        $out.note = 'reset_after_seconds is present but not numeric'; return $out
    }
    $out.used_percent = [int][Math]::Round($u)
    $out.resets_in_days = [Math]::Round($r / 86400.0, 1)
    return $out
}

function Parse-CodexHeader {
    # The RESOLVED model and effort, read from Codex's own stdout header - the block it prints
    # before the second `--------` separator:
    #     OpenAI Codex v0.153.4 / -------- / workdir: ... / model: gpt-5.6-terra
    #     provider: openai / approval: never / sandbox: ... / reasoning effort: low
    # Verified live against codex-cli 0.153.4 on 2026-09-07.
    #
    # WHY RESOLVED AND NOT JUST REQUESTED: model_reasoning_effort is not validated at config
    # load, so a typo passes silently and the run proceeds at the default. Recording what we
    # ASKED FOR next to what codex actually RAN turns that class of silent drift into a visible
    # mismatch. Returns @{ Model; Effort } with 'unparsed' (never empty) when the header cannot
    # be read, so "we could not tell" never looks like "it matched".
    param([AllowEmptyString()][AllowNull()][string]$RawOutput)
    $out = @{ Model = 'unparsed'; Effort = 'unparsed' }
    if ([string]::IsNullOrWhiteSpace($RawOutput)) { return $out }
    foreach ($line in (($RawOutput -split "`r?`n") | Select-Object -First 40)) {
        $t = "$line".Trim()
        if ($t -match '^model:\s*(\S+)') { $out.Model = $Matches[1] }
        elseif ($t -match '^reasoning effort:\s*(\S+)') { $out.Effort = $Matches[1] }
        elseif ($t -eq 'user') { break }
    }
    return $out
}

function Parse-CodexTokenUsage {
    # Codex CLI outputs "tokens used\nN" near the end. Parse it for cost accounting.
    # Returns int or $null.
    param([Parameter(Mandatory)][string]$RawOutput)
    $lines = $RawOutput -split "`r?`n"
    for ($i = $lines.Length - 1; $i -ge 0; $i--) {
        if ($lines[$i].Trim() -eq 'tokens used' -and $i + 1 -lt $lines.Length) {
            $n = $lines[$i + 1].Trim() -replace ',', ''
            if ($n -match '^\d+$') { return [int]$n }
        }
    }
    return $null
}

function Write-CodexUsageLog {
    # Persist per-call usage to ~/.claude/logs/codex-usage.jsonl for budget visibility
    # (audit finding 2026-06-08: no token/call accounting was persisted).
    param(
        [Parameter(Mandatory)][string]$Component,  # 'l1a' | 'c1' | 'dream-*' | 'compact' | 'dream-gate'
        [int]$TokensUsed = 0,
        [int]$DurationMs = 0,
        [string]$Status = 'ok',
        [int]$FactsPosted = 0,
        # 2026-09-07 provenance. Requested = what the job asked for; Resolved = what codex's own
        # header said it ran (Parse-CodexHeader). A mismatch is the detectable form of silent
        # model drift. Outcome is a closed enum so the ledger can be counted, not grepped.
        [string]$ModelRequested = '',
        [string]$EffortRequested = '',
        [string]$ModelResolved = '',
        [string]$EffortResolved = '',
        [ValidateSet('ok', 'empty', 'timeout', 'exit_nonzero', 'parse_fail', 'lock_unavailable', 'skipped_no_candidates', '')]
        [string]$Outcome = ''
    )
    $usageLog = Join-Path $script:LogDir 'codex-usage.jsonl'
    $rec = @{
        ts = (Get-Date).ToString('o')
        component = $Component
        tokens_used = $TokensUsed
        duration_ms = $DurationMs
        status = $Status
        items_posted = $FactsPosted
        model_requested = $ModelRequested
        effort_requested = $EffortRequested
        model_resolved = $ModelResolved
        effort_resolved = $EffortResolved
        outcome = $Outcome
    } | ConvertTo-Json -Compress
    try { Add-Content -LiteralPath $usageLog -Value $rec -Encoding UTF8 } catch {}
}

function Invoke-LogRotation {
    # Rotate any log file in ~/.claude/logs/ exceeding $MaxBytes. Keeps last $KeepN archives.
    # (Audit finding 2026-06-08: l1a.log/c1.log/audit-flags.jsonl had no rotation.)
    param([int]$MaxBytes = 1MB, [int]$KeepN = 5)
    if (-not (Test-Path -LiteralPath $script:LogDir)) { return }
    # Only a live log rotates (a name ending in .log or .jsonl). An archive (<name>.<yyyyMMdd-HHmmss>)
    # is itself over MaxBytes, and taking it for a live log renamed it again on every pass: the
    # archives grew chained names (l1a.log.20260930-130831.20260930-132156...) instead of KeepN copies.
    $live = @(Get-ChildItem -LiteralPath $script:LogDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '\.(log|jsonl)$' })
    foreach ($f in $live) {
        if ($f.Length -gt $MaxBytes) {
            $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
            $archived = "$($f.FullName).$ts"
            try {
                Move-Item -LiteralPath $f.FullName -Destination $archived -Force -ErrorAction Stop
            } catch { continue }
            # Trim old archives
            $base = $f.BaseName
            $existing = Get-ChildItem -LiteralPath $script:LogDir -File -Filter "$($f.Name).*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
            if ($existing.Count -gt $KeepN) {
                $existing | Select-Object -Skip $KeepN | ForEach-Object {
                    try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop } catch {}
                }
            }
        }
    }
}

function Get-CodexResponseText {
    # Codex CLI output format (v0.137+):
    #   <metadata header lines>
    #   --------
    #   user
    #   <our prompt echoed>
    #
    #   codex
    #   <model response>
    #   tokens used
    #   <token count>
    # Extract just the model response (between the last 'codex' marker and 'tokens used').
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$RawOutput,
        # When Invoke-CodexSubagent was given -LastMessagePath, pass the SAME path here:
        # the file is codex's own copy of the final assistant message and does not depend
        # on locating a marker line in a stream that also carries the metadata header,
        # the echoed prompt and any reasoning summary.
        [string]$LastMessagePath = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($LastMessagePath)) {
        try {
            if (Test-Path -LiteralPath $LastMessagePath) {
                # Read as UTF-8 by name: both providers write the file as UTF-8 without a BOM, and
                # Get-Content on Windows PowerShell 5.1 decodes such a file with the ANSI code page.
                $fromFile = [System.IO.File]::ReadAllText($LastMessagePath, [System.Text.Encoding]::UTF8)
                if (-not [string]::IsNullOrWhiteSpace($fromFile)) { return $fromFile.Trim() }
            }
        } catch {
            # Fall through to the stdout scrape, never throw - but SAY SO (review 2026-09-07).
            # Swallowed silently, a systematically unreadable -o file (an AV lock, an ACL change)
            # would regress every call to the pre-fix stdout scrape with no signal at all that
            # the mitigation had stopped working.
            try { Write-MemoryLog -Component 'codex' -Message ("  -o file unreadable, falling back to stdout scrape: " + $_.Exception.Message) } catch { }
        }
    }
    $lines = $RawOutput -split "`r?`n"
    $startIdx = -1
    $endIdx = $lines.Length
    for ($i = $lines.Length - 1; $i -ge 0; $i--) {
        if ($lines[$i].Trim() -eq 'tokens used') { $endIdx = $i }
        if ($lines[$i].Trim() -eq 'codex') { $startIdx = $i + 1; break }
    }
    # 2026-09-07: returning $RawOutput when the `codex` marker is ABSENT handed callers the
    # metadata header as if it were the model's answer; Extract-JsonFromText then failed on it
    # and the caller logged "json parse failed" with a header preview (5 of 330 live L1a calls).
    # $null says "there is no answer here" so the caller can record outcome='parse_fail'.
    if ($startIdx -lt 0) { return $null }
    return (($lines[$startIdx..($endIdx - 1)] -join "`n").Trim())
}

function Extract-JsonFromText {
    param([string]$Text, [string]$ExpectedKey)
    # Find first balanced {...} block containing the expected key
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    # Strip markdown code fences if present
    $cleaned = $Text -replace '(?s)```(?:json)?\s*', '' -replace '```\s*', ''
    # Try to parse the whole thing first
    # 2026-09-07: a BARE TOP-LEVEL ARRAY is a legitimate answer this function used to discard.
    # The nightly promote-nomination phase asks for a list and the model replies `[]` or
    # `[{...}]`; dream.log recorded "autopromote: bad Codex JSON (promoting nothing): []" on
    # 09-03 and again on 09-07 - that phase has been silently nominating nothing.
    # Detected BY SHAPE, before the object parse, because `'[]' | ConvertFrom-Json` yields
    # NOTHING in PowerShell (an empty pipeline, so $obj is $null) - the empty list, which is the
    # exact payload observed in the log, is invisible to any `-is [System.Array]` test. @()
    # around the parse turns both [] and [x] into a real array. Wrapped under the caller's key
    # so every existing caller keeps its shape.
    $trimmed = $cleaned.Trim()
    if ($trimmed.StartsWith('[')) {
        try {
            $arr = @($trimmed | ConvertFrom-Json)
            $wrapped = New-Object psobject
            $wrapped | Add-Member -NotePropertyName $ExpectedKey -NotePropertyValue $arr -Force
            return $wrapped
        } catch { }
    }
    try {
        $obj = $cleaned | ConvertFrom-Json
        if ($null -ne $obj -and $obj.PSObject.Properties.Name -contains $ExpectedKey) { return $obj }
    } catch { }
    # Fallback: regex for the JSON object containing the expected key
    $pattern = '\{[^{}]*"' + [regex]::Escape($ExpectedKey) + '"\s*:\s*\[[^\]]*\][^{}]*\}'
    $m = [regex]::Match($cleaned, $pattern, [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if ($m.Success) {
        try { return ($m.Value | ConvertFrom-Json) } catch { return $null }
    }
    return $null
}

function Write-MemoryLog {
    param(
        [Parameter(Mandatory)][string]$Component,  # 'l1a' or 'c1'
        [Parameter(Mandatory)][string]$Message
    )
    $logFile = Join-Path $script:LogDir "$Component.log"
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Add-Content -Path $logFile -Value "[$ts] $Message" -Encoding UTF8
}

function Get-UnixEpoch {
    # Shell-version-independent Unix epoch seconds. USE THIS, never `Get-Date -UFormat %s`.
    #
    # WHY (2026-07-24): on Windows PowerShell 5.1, `Get-Date -UFormat %s` returns a value
    # offset by the machine's UTC offset — measured on a UTC-5 box, 18000s BEHIND the true
    # epoch — while pwsh 7 returns it correctly. This stack writes and reads the same
    # ~/.claude/state/last-* stamps from BOTH shells: scheduled tasks run under pwsh 7, and
    # Claude Code hooks run under 5.1. A stamp written by one and read by the other therefore
    # yielded an elapsed time wrong by exactly the UTC offset, in whichever direction:
    #   - 5.1 writes, pwsh 7 reads  -> elapsed OVERSTATED  -> a throttle opens ~5h early
    #   - pwsh 7 writes, 5.1 reads  -> elapsed UNDERSTATED -> catch-up fires ~5h late
    # Observed: dream-catchup logged "last dream 36.4h ago" when the true gap was 41.4h.
    # [DateTimeOffset]::UtcNow is identical on both editions and is timezone-independent.
    return [int][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

function Test-Throttle {
    # Check whether enough time has elapsed since last successful run.
    # Pure check - does NOT write the state file: a combined check-and-mark would write
    # BEFORE doing any work, so a transient failure would burn the throttle window.
    # Caller must explicitly Mark-Throttle on success.
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][int]$MinIntervalSeconds
    )
    $stateFile = Join-Path $script:StateDir "last-$Name"
    $now = Get-UnixEpoch
    if (Test-Path $stateFile) {
        try {
            $last = [int](Get-Content $stateFile -Raw).Trim()
            if ($now - $last -lt $MinIntervalSeconds) { return $false }
        } catch { }
    }
    return $true
}

function Mark-Throttle {
    # Stamp the success time so the throttle window opens for the next call.
    param([Parameter(Mandatory)][string]$Name)
    $stateFile = Join-Path $script:StateDir "last-$Name"
    $now = Get-UnixEpoch
    Set-Content -Path $stateFile -Value $now -Encoding UTF8 -NoNewline
}

function Acquire-CodexLock {
    # Atomic create-new with PID liveness check (v0.13.1 hardening).
    # Returns $true if lock acquired (caller MUST call Release-CodexLock after), $false
    # if another LIVE process holds it. A lock is reclaimed as stale when the holder PID is
    # GONE, or when no PID could be read from the file AND its mtime exceeds MaxAgeMinutes.
    # 2026-09-07: age alone no longer reclaims a lock whose holder is ALIVE - a long legitimate
    # hold (the dream's worst case is ~29 min) was previously stealable mid-call.
    param(
        [Parameter(Mandatory)][string]$Owner,    # 'l1a' | 'c1' | 'dream'
        [int]$MaxAgeMinutes = 30,
        # The shared Codex mutex by default. The L1a extractor names a per-session lock file here on the
        # Claude API provider, whose reason for the shared one (one subscription's quota) does not apply.
        [string]$LockName = 'codex.lock'
    )
    $lockFile = Join-Path (Get-AmsHomeDir) (Join-Path '.claude' (Join-Path 'state' $LockName))
    $lockDir = Split-Path -Parent $lockFile
    if (-not (Test-Path $lockDir)) { New-Item -ItemType Directory -Path $lockDir -Force | Out-Null }
    $contents = "$Owner $((Get-Date).ToString('o')) pid=$PID"
    try {
        # Atomic CreateNew - fails if file exists. No TOCTOU window.
        $fs = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($contents)
            $fs.Write($bytes, 0, $bytes.Length)
        } finally {
            $fs.Close()
        }
        return $true
    } catch [System.IO.IOException] {
        # Lock exists - validate the holder is still alive
        $existing = $null
        try { $existing = Get-Content -LiteralPath $lockFile -Raw -ErrorAction Stop } catch { return $false }
        $holderPid = $null
        if ($existing -match 'pid=(\d+)') { $holderPid = [int]$Matches[1] }
        $stale = $false
        if ($holderPid) {
            $proc = Get-Process -Id $holderPid -ErrorAction SilentlyContinue
            if (-not $proc) { $stale = $true }  # PID gone
        }
        # 2026-09-07: age alone used to reclaim the lock EVEN WITH THE HOLDER ALIVE, so a long
        # legitimate hold (the dream's worst case is ~29 min against a 30 min default) could be
        # stolen mid-call by a concurrent L1a run - two codex processes, one corrupted result.
        # A live holder is never robbed: age only reclaims when the PID is unknown/unreadable.
        # A genuinely wedged live holder now blocks and is reported (fail loud over recovery).
        if (-not $stale -and -not $holderPid) {
            try {
                $age = (Get-Date) - (Get-Item -LiteralPath $lockFile).LastWriteTime
                if ($age.TotalMinutes -ge $MaxAgeMinutes) { $stale = $true }
            } catch { return $false }
        }
        if (-not $stale) { return $false }
        # Stale - reclaim and retry once (single recursion bound)
        try { Remove-Item -LiteralPath $lockFile -Force -ErrorAction Stop } catch { return $false }
        # Retry once; if it fails again we return false (don't loop)
        try {
            $fs = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try {
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($contents)
                $fs.Write($bytes, 0, $bytes.Length)
            } finally {
                $fs.Close()
            }
            return $true
        } catch { return $false }
    } catch {
        return $false
    }
}

function Acquire-CodexLockWithWait {
    # Acquire-CodexLock, but a held lock is WAITED on (polling every $PollSeconds, up to
    # $WaitSeconds) before giving up. The shared mutex serializes L1a, C1 and the dream; a loser
    # used to skip at once, so a session whose last Stop lost the race was never extracted (24% of
    # L1a runs in one week). Returns @{ acquired = <bool>; waited = <seconds slept> }. -Sleep is
    # injectable so a test does not really wait.
    param(
        [Parameter(Mandatory)][string]$Owner,
        [int]$WaitSeconds = 20,
        [int]$PollSeconds = 2,
        [scriptblock]$Sleep = { param($s) Start-Sleep -Seconds $s },
        [string]$LockName = 'codex.lock'
    )
    if (Acquire-CodexLock -Owner $Owner -LockName $LockName) { return @{ acquired = $true; waited = 0 } }
    $waited = 0
    while ($waited -lt $WaitSeconds) {
        $step = [Math]::Min($PollSeconds, $WaitSeconds - $waited)
        & $Sleep $step
        $waited += $step
        if (Acquire-CodexLock -Owner $Owner -LockName $LockName) { return @{ acquired = $true; waited = $waited } }
    }
    return @{ acquired = $false; waited = $waited }
}

function Release-CodexLock {
    param([string]$LockName = 'codex.lock')
    $lockFile = Join-Path (Get-AmsHomeDir) (Join-Path '.claude' (Join-Path 'state' $LockName))
    if (-not (Test-Path -LiteralPath $lockFile)) { return }
    try {
        $contents = Get-Content -LiteralPath $lockFile -Raw -ErrorAction Stop
        if ($contents -match 'pid=(\d+)') {
            if ([int]$Matches[1] -ne $PID) {
                # Lock is held by a different process (we were already reclaimed). Don't delete.
                return
            }
        }
        Remove-Item -LiteralPath $lockFile -ErrorAction SilentlyContinue
    } catch { return }
}

# ---------------------------------------------------------------- C3 brand map resolver
# ONE resolver, two pinned copies: this block lives byte-identical (comment-stripped) in
# memory-common.ps1 and user-prompt-lib.ps1, which do not dot-source each other
# (BrandRouting.Tests.ps1 pins them). The Python resolver (scripts/wsl/brand_routing.py) and the Go
# judge run the same corpus, tests/fixtures/brand-routing-cases.jsonl. The contract and the map
# shape are in docs/systems/brands.md. PS 5.1-safe: no ?? / ?. / ternary.
function ConvertTo-BrandPath {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return '' }
    return [regex]::Replace($Path, '[\\/ ]', '-')
}

function ConvertTo-BrandPattern {
    param([string]$Pattern)
    return [regex]::Replace($Pattern, '\\\\|\\/|\\ |[/ ]', '-')
}

function Test-BrandPattern {
    param($Pattern, [string]$Text, [switch]$IsPath)
    if (($Pattern -isnot [string]) -or [string]::IsNullOrEmpty($Pattern)) { return $false }
    try {
        $p = $Pattern
        if ($IsPath) { $p = ConvertTo-BrandPattern $Pattern }
        return [regex]::IsMatch($Text, $p, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    } catch { return $false }
}

function Get-BrandMapList {
    param($Map, [string]$Key)
    if ($null -eq $Map) { return @() }
    $v = $null
    if ($Map -is [System.Collections.IDictionary]) {
        if ($Map.Contains($Key)) { $v = $Map[$Key] }
    } elseif ($Map.PSObject.Properties[$Key]) {
        $v = $Map.PSObject.Properties[$Key].Value
    }
    if ($null -eq $v) { return @() }
    return @($v)
}

function Resolve-BrandFromMap {
    param($Map, [string]$Path, [string]$Text = '')
    $hay = ConvertTo-BrandPath $Path
    if (-not $hay) { return $null }
    foreach ($r in @(Get-BrandMapList $Map 'rules')) {
        if ($r -and $r.brand -and (Test-BrandPattern $r.pattern $hay -IsPath)) { return [string]$r.brand }
    }
    $contentWorkspace = $false
    foreach ($p in @(Get-BrandMapList $Map 'content_rule_workspaces')) {
        if (Test-BrandPattern $p $hay -IsPath) { $contentWorkspace = $true; break }
    }
    if (-not $contentWorkspace) { return $null }
    $found = @(Get-NamedContentBrands -Map $Map -Text $Text)
    if ($found.Count -eq 1) { return [string]$found[0] }
    return $null
}

function Get-NamedContentBrands {
    # The distinct brands whose content rules match the text. One is a brand; none and several are
    # both no brand, but a caller that keeps a brand across prompts must tell them apart.
    param($Map, [string]$Text = '')
    $found = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($r in @(Get-BrandMapList $Map 'content_rules')) {
        if ($r -and $r.brand -and (Test-BrandPattern $r.pattern $Text)) { [void]$found.Add([string]$r.brand) }
    }
    return @($found)
}

function Get-BrandMap {
    param([string]$Path)
    if (-not $Path) { $Path = Join-Path $PSScriptRoot 'brands.json' }
    $map = $null
    try { if (Test-Path -LiteralPath $Path) { $map = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } } catch { $map = $null }
    if ($map -isnot [System.Management.Automation.PSCustomObject]) { $map = $null }
    $rules = @(Get-BrandMapList $map 'rules' | Where-Object { $_ })
    if ($rules.Count -gt 0) { return $map }
    return [pscustomobject]@{
        rules                   = @([pscustomobject]@{ pattern = 'ai-ecosystem|agentic-memory|mem0'; brand = 'ai-ecosystem' })
        shared_brands           = @(Get-BrandMapList $map 'shared_brands')
        content_rule_workspaces = @(Get-BrandMapList $map 'content_rule_workspaces')
        content_rules           = @(Get-BrandMapList $map 'content_rules')
    }
}

function Get-SharedBrands {
    param($Map)
    $out = New-Object 'System.Collections.Generic.HashSet[string]'
    $names = @(Get-BrandMapList $Map 'shared_brands') + @(([string]$env:MEM0_SHARED_BRANDS) -split ',')
    foreach ($b in $names) {
        $t = ([string]$b).Trim().ToLowerInvariant()
        if ($t) { [void]$out.Add($t) }
    }
    return @($out)
}

function Get-BrandFromTranscriptPath {
    param([string]$Path, [string]$Text = '', $Map = $null)
    if ([string]::IsNullOrWhiteSpace($Path)) { return @{ brand = $null; workspace = $null; project = $null } }
    if ($null -eq $Map) { $Map = Get-BrandMap }
    $slug = $null
    foreach ($seg in ($Path -split '[\\/]')) {
        if ($seg -match '^[a-zA-Z]--') { $slug = $seg; break }
    }
    $workspace = $slug
    if (-not $workspace) {
        try { $workspace = [string](Split-Path -Leaf (Split-Path -Parent $Path)) } catch { $workspace = $null }
    }
    return @{
        brand     = (Resolve-BrandFromMap -Map $Map -Path $Path -Text $Text)
        workspace = $workspace
        project   = $slug
    }
}

function Redact-Secrets {
    # Strip credential-shaped substrings from session text BEFORE it is sent to the extraction
    # LLM (Codex, external) or POSTed to mem0 (a local queryable store) — pasted keys/tokens must
    # not flow into either. Safe prose is untouched.
    #
    # ONE canonical pattern set, FOUR copies: this one, mem0-server/redact.py,
    # claude-config/precompact_capture.py, and the SkillOpt reader on the offline replica host.
    # The pattern STRINGS below are byte-identical to the Python copies (only the backreference
    # syntax differs — $1 here, \1 there). The three in-repo copies are pinned to each other by
    # tests/fixtures/redaction-cases.jsonl, which all three suites iterate; the full rationale for
    # each shape lives in mem0-server/redact.py's docstring. Highlights that are load-bearing here:
    #
    #   * `(?<![A-Za-z0-9])`, NOT `\b`, is the left boundary. Unanchored `sk-…` corrupted 12 live
    #     stored points ('task-notification' -> 'ta[REDACTED_OPENAI_KEY]'); `\b` also refuses to
    #     fire on a genuine `MY_sk-…` and — the bigger defect — cannot match `API_KEY` inside
    #     `MEM0_API_KEY=` at all, because `_` is a word character. The lookbehind admits a keyword
    #     that follows `_`/`-`, which covers `MEM0_API_KEY=` / `CRON_SECRET=` / `GITHUB_TOKEN=`;
    #     the `[A-Za-z0-9]*[_-]?` prefix tolerance covers the separator-less form the lookbehind
    #     still rejects (`apiToken=`, `vercelSecret:`). The fixture pins the two separately.
    #   * `[ \t]*[:=][ \t]*`, NEVER `\s*[:=]\s*`. (The comment that used to sit here claimed the
    #     `\n\n` turn-break hazard had been avoided — it had not: `\s*` DID span it, so
    #     'API token:\n\n[assistant] Sure' redacted the next role tag.)
    #   * The value class never spans a newline, is bounded, and consumes escapes, so an unbalanced
    #     quote cannot swallow the rest of the transcript window and `"abc\"def12345"` cannot leak
    #     its tail. An unquoted value must be >= 16 chars or contain a digit, so
    #     'password: never store passwords in mem0' survives.
    #   * NO bare-hex and NO bare-`Bearer` rule — they eat live git SHAs, Cloudflare zone ids, and
    #     a stored fact about Bearer tokens.
    #   * Every pattern carries an explicit case flag. `-replace` is case-insensitive by default and
    #     Python's `re` is not; that difference was the ONLY observed drift between the copies
    #     (`SK-UPPER` redacted here, kept there). Spelling `(?i)` / `(?-i:…)` into the pattern makes
    #     the strings identical across runtimes AND the behaviour identical. Do not remove them.
    #
    # Replacement strings are SINGLE-quoted so $1 reaches the .NET regex engine as a backreference,
    # not a PowerShell variable. Patterns are kept one-per-line and never concatenated: inside
    # `@(...)`, `,` binds tighter than `+`, so an unparenthesized concat shatters the pair.
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $rules = @(
        @('(?i)(?<![A-Za-z0-9])sk-[A-Za-z0-9_-]{10,}', '[REDACTED_OPENAI_KEY]'),
        @('(?i)(Authorization[ \t]*:[ \t]*Bearer[ \t]+)[^\s"'']+', '$1[REDACTED]'),
        @('(?i)(Authorization[ \t]*:[ \t]*Basic[ \t]+)[^\s"'']+', '$1[REDACTED]'),
        @('(?i)((?<![A-Za-z0-9])[A-Za-z0-9]*[_-]?(?:api[_-]?key|token|password|passwd|secret)[ \t]*[:=][ \t]*)(?:"(?:\\.|[^"\\\r\n]){4,200}"|''(?:\\.|[^''\\\r\n]){4,200}''|["''](?:\\.|[^"''\\\r\n]){4,200}|(?=[^\s"''\r\n]{4})(?:[^\s"''\r\n]{16,200}|[^\s"''\r\n]{0,200}[0-9][^\s"''\r\n]{0,200}))', '$1[REDACTED]'),
        @('(?i)(["''][A-Za-z0-9_-]{0,64}(?:api[_-]?key|token|password|passwd|secret)["''][ \t]*:[ \t]*["''])([^"''\r\n]{0,200}[0-9][^"''\r\n]{0,200})(["''])', '$1[REDACTED]$3'),
        @('(?im)^([ \t]*(?:[-*+][ \t]+)?(?:value|key|api[_-]?key|token|password|passwd|secret)[ \t]*[:=][ \t]*)["''\x60]?(?:[A-Za-z0-9]{32,}[A-Za-z0-9+/=_-]*|[0-9a-f][0-9a-f-]{31,})', '$1[REDACTED]'),
        @('(?-i:(?<![A-Za-z0-9])gh[pousr]_[A-Za-z0-9]{36,})', '[REDACTED_GITHUB_TOKEN]'),
        @('(?-i:(?<![A-Za-z0-9])github_pat_[A-Za-z0-9_]{60,})', '[REDACTED_GITHUB_TOKEN]'),
        @('(?-i:(?<![A-Za-z0-9])xox[baprs]-[A-Za-z0-9-]{10,})', '[REDACTED_SLACK_TOKEN]'),
        @('(?-i:(?<![A-Za-z0-9])nvapi-[A-Za-z0-9_-]{60,})', '[REDACTED_NVIDIA_KEY]'),
        @('(?-i:(?<![A-Za-z0-9])(?:AKIA|ASIA)[0-9A-Z]{16})', '[REDACTED_AWS_KEY]'),
        @('(?-i:(?<![A-Za-z0-9])eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}(?:\.[A-Za-z0-9_-]+)?)', '[REDACTED_JWT]'),
        @('(?i)(?<![A-Za-z0-9+.-])([a-z][a-z0-9+.-]{0,31}://[^\s:@/]{1,64}):[^\s:@/]{1,256}@', '$1:[REDACTED]@'),
        @('(?is)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----', '[REDACTED_PRIVATE_KEY]'),
        # Session-12 additions (vcp_/sbp_/cfut_/sk_live_/re_/tskey-/whsec_/AIza/Telegram, 'API key <tok>', '<label> is <tok>',
        # 'login <user> / <password>'), APPENDED so the generic rules keep their index; rationale in mem0-server/redact.py.
        @('(?-i:(?<![A-Za-z0-9])vcp_[A-Za-z0-9]{20,})', '[REDACTED_VERCEL_TOKEN]'),
        @('(?-i:(?<![A-Za-z0-9])sbp_[A-Za-z0-9]{20,})', '[REDACTED_SUPABASE_TOKEN]'),
        @('(?-i:(?<![A-Za-z0-9])cfut_[A-Za-z0-9]{20,})', '[REDACTED_CLOUDFLARE_TOKEN]'),
        @('(?-i:(?<![A-Za-z0-9])sk_live_[A-Za-z0-9]{16,})', '[REDACTED_STRIPE_KEY]'),
        @('(?-i:(?<![A-Za-z0-9_])re_(?=[A-Za-z0-9_]*[0-9])(?=[A-Za-z0-9_]*[A-Z])[A-Za-z0-9_]{24,})', '[REDACTED_RESEND_KEY]'),
        @('(?-i:(?<![A-Za-z0-9])tskey-[A-Za-z0-9-]{20,})', '[REDACTED_TAILSCALE_KEY]'),
        @('(?-i:(?<![A-Za-z0-9])whsec_[A-Za-z0-9]{16,})', '[REDACTED_STRIPE_WEBHOOK_SECRET]'),
        @('(?-i:(?<![A-Za-z0-9])AIza[A-Za-z0-9_-]{30,})', '[REDACTED_GOOGLE_API_KEY]'),
        @('(?-i:(?<![A-Za-z0-9])[0-9]{8,10}:AA[A-Za-z0-9_-]{30,})', '[REDACTED_TELEGRAM_TOKEN]'),
        @('(?i)((?<![A-Za-z0-9])(?:api|access|auth|secret|private)[ \t]+(?:key|token)[ \t]*[:=]?[ \t]*[\x22\x27\x60]?)(?=[A-Za-z0-9]{0,200}[0-9])[A-Za-z0-9]{20,200}', '$1[REDACTED]'),
        @('(?i)((?<![A-Za-z0-9])[A-Za-z0-9]*[_-]?(?:api[_ \t-]?key|token|password|passwd|secret)(?:[ \t]*\([^)\r\n]{0,40}\))?[ \t]+(?:value[ \t]+)?is[ \t]+[\x22\x27\x60]?)(?=[A-Za-z0-9]{0,200}[0-9])[A-Za-z0-9]{20,200}', '$1[REDACTED]'),
        @('(?i)((?<![A-Za-z0-9])login[ \t]+(?:[^\s/@]{1,64}@[^\s/]{1,64}[ \t]*/[ \t]*|[^\s/@]{1,64}[ \t]*/[ \t]*(?=\S*[0-9!@#$%^&*])))[^\s\x22\x27\x60]{4,128}', '$1[REDACTED]')
    )
    foreach ($r in $rules) { $Text = $Text -replace $r[0], $r[1] }
    return $Text
}

function Test-TranscriptTurnRecord {
    # True when a parsed transcript record is a conversation turn. Claude Code also writes records that
    # carry a message with a role and text but are not turns: request payloads kept for debugging (type
    # api-request-blob: the system prompt and copies of earlier turns) and text the harness injects
    # (isMeta: skill bodies, command caveats). Read as turns they were most of what the extractor saw
    # (2026-11-12: 65 to 80 percent of the text in 45 of 46 recent transcripts), and each one cost a model
    # call that could only return facts about the prompt itself. A record with no top-level type is a
    # turn (older transcripts).
    param($Record)
    if ($null -eq $Record) { return $false }
    $t = [string]$Record.type
    if ($t -and $t -ne 'user' -and $t -ne 'assistant') { return $false }
    if ($Record.isMeta -eq $true) { return $false }
    $role = [string]$Record.message.role
    return ($role -eq 'user' -or $role -eq 'assistant')
}

function Test-TranscriptWideRecordHead {
    # 1.42.0: True when the first bytes of a transcript line (a few KB, as a string) show a conversation
    # record: a top-level "type" of user or assistant, after nothing but plain scalar fields. The readers use
    # it to decide whether an over-size line is worth parsing: a user record that carries a pasted image is
    # that large because of the image, and the text typed beside it is the part worth keeping. A logged
    # request payload (type api-request-*), a record with no top-level type, and every other record type fail
    # it, so they stay skipped. (A record that writes its message before its type shows no type in its head
    # and stays skipped too.)
    param([string]$Head)
    if ([string]::IsNullOrEmpty($Head)) { return $false }
    $pair = '"[A-Za-z0-9_-]{1,40}"\s*:\s*(?:"(?:[^"\\]|\\.){0,300}"|null|true|false|-?[0-9]{1,15}(?:\.[0-9]+)?|\[\s*\]|\{\s*\})\s*,\s*'
    return [regex]::IsMatch($Head, ('^\{\s*(?:' + $pair + '){0,16}"type"\s*:\s*"(?:user|assistant)"'))
}

function Get-OversizeTranscriptRecordText {
    # 1.42.0: one over-size JSONL line (more than 262,144 characters) -> '[role] text', or $null. Only a line
    # whose head shows a conversation record (Test-TranscriptWideRecordHead) is read; its image and document
    # payloads (a "data" value of base64) are blanked first, since they are most of its size and never text,
    # and then it goes through Get-TranscriptRecordText like any record, so the same blocks count (text only)
    # and Test-TranscriptTurnRecord still applies.
    param([string]$Line)
    if ([string]::IsNullOrEmpty($Line)) { return $null }
    $head = if ($Line.Length -gt 4096) { $Line.Substring(0, 4096) } else { $Line }
    if (-not (Test-TranscriptWideRecordHead -Head $head)) { return $null }
    $slim = [regex]::Replace($Line, '("data"\s*:\s*")[A-Za-z0-9+/=\\]{1024,}(")', '$1$2')
    # The carve-out is for inline image data only. A record that is still over the ceiling once that is
    # gone (a huge tool result, a huge paste) stays skipped: Windows PowerShell's ConvertFrom-Json is
    # quadratic on large input, which is why the ceiling exists.
    if ($slim.Length -gt 262144) { return $null }
    return (Get-TranscriptRecordText -Line $slim)
}

function Get-TranscriptRecordTimestamp {
    # 1.42.0: the time a transcript record was written, as a UTC [datetime], or $null. Records carry a
    # top-level ISO "timestamp" (written just after the record's uuid). It is read from the line with a
    # pattern, not by parsing the line: this runs on every record a reader consumes, and a large line is
    # costly to parse. A "timestamp" key inside a tool input or result can also match when the top-level one
    # is absent; the caller treats the value as a bounded hint (never later than now), so that is harmless.
    param([string]$Line)
    if ([string]::IsNullOrEmpty($Line)) { return $null }
    $m = [regex]::Match($Line, '"uuid"\s*:\s*"[^"\\]{1,64}"\s*,\s*"timestamp"\s*:\s*"([0-9]{4}-[0-9]{2}-[0-9]{2}T[^"\\]{1,32})"')
    if (-not $m.Success) { $m = [regex]::Match($Line, '"timestamp"\s*:\s*"([0-9]{4}-[0-9]{2}-[0-9]{2}T[^"\\]{1,32})"') }
    if (-not $m.Success) { return $null }
    $dt = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
    if ([datetime]::TryParse($m.Groups[1].Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dt)) { return $dt }
    return $null
}

function Resolve-L1aEpisodeEnd {
    # 1.42.0: the ended_at of one window's episode, a UTC [datetime]. It is when the window's last record was
    # written, not when the extractor ran: the extractor runs hours or days after a session in a catch-up, and
    # one run posts up to three windows. Falls back to the transcript's last write time, then to now, when the
    # record carried no usable time. Inside one run each later window ends at least 11 s after the previous
    # one ($PreviousEnd): the server treats a complete episode of the same session within 10 s of the last
    # one as a repeated Stop and overwrites it. Never later than now (that wins when both cannot hold).
    param($LastRecordAt, [string]$FilePath = '', $PreviousEnd = $null)
    $now = [DateTime]::UtcNow
    $end = $null
    if ($LastRecordAt -is [datetime]) { $end = $LastRecordAt.ToUniversalTime() }
    if ($null -eq $end -and $FilePath) {
        try { if (Test-Path -LiteralPath $FilePath) { $end = (Get-Item -LiteralPath $FilePath).LastWriteTimeUtc } } catch { $end = $null }
    }
    if ($null -eq $end) { $end = $now }
    if ($PreviousEnd -is [datetime]) {
        $floor = $PreviousEnd.ToUniversalTime().AddSeconds(11)
        if ($end -lt $floor) { $end = $floor }
    }
    if ($end -gt $now) { $end = $now }
    return $end
}

function Remove-L1aPrecompactSnapshot {
    # 1.42.0: deletes the PreCompact snapshot a worker was given, once it is done, and nothing else. The
    # spawner copies the whole transcript to <temp>\precompact-snap-<PID>.jsonl (up to hundreds of MB) and
    # nothing used to delete it. Three things must all hold: the spawner named the real transcript
    # ($OriginPath: only a PreCompact run does), the file is named precompact-snap-*.jsonl, and it sits
    # directly in the temp directory the hook uses (the spawner's own rule: %TEMP% on Windows, /tmp on
    # Unix). A real transcript fails the name and the directory test, and it is never the origin. Returns
    # $true when a file was deleted; never throws.
    param([string]$Path, [string]$OriginPath, [string]$TempDir = '')
    try {
        if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($OriginPath)) { return $false }
        if (-not $TempDir) { $TempDir = if ($PSVersionTable.Platform -eq 'Unix') { '/tmp' } else { [string]$env:TEMP } }
        if ([string]::IsNullOrWhiteSpace($TempDir)) { return $false }
        $full = [System.IO.Path]::GetFullPath($Path)
        $originFull = [System.IO.Path]::GetFullPath($OriginPath)
        if ($full -eq $originFull) { return $false }
        if ([System.IO.Path]::GetFileName($full) -notlike 'precompact-snap-*.jsonl') { return $false }
        $cmp = if ($PSVersionTable.Platform -eq 'Unix') { [System.StringComparison]::Ordinal } else { [System.StringComparison]::OrdinalIgnoreCase }
        $parent = [System.IO.Path]::GetDirectoryName($full).TrimEnd('\', '/')
        $tempFull = [System.IO.Path]::GetFullPath($TempDir).TrimEnd('\', '/')
        if (-not [string]::Equals($parent, $tempFull, $cmp)) { return $false }
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $false }
        Remove-Item -LiteralPath $full -Force -ErrorAction Stop
        return $true
    } catch { return $false }
}

function Get-RecentTranscriptTurns {
    # $LastRecordAt (optional, a [ref]): receives the time of the last record in the tail it read (1.42.0).
    param(
        [Parameter(Mandatory)][string]$TranscriptPath,
        [int]$MaxTurns = 24,
        [int]$MaxChars = 12000,
        $LastRecordAt = $null
    )
    if (-not (Test-Path $TranscriptPath)) { return $null }
    # Pathological-transcript guard (v0.23). A corrupted/huge single-line transcript
    # (observed in the wild — a 24.6 MB single line) pegged a CPU core for ~11 HOURS in
    # the L1a Stop-hook extractor, contributing to system-wide slowdowns. TWO O(n^2)
    # traps compound on a giant line: (1) Get-Content -Tail scans BACKWARD for line
    # endings, quadratic on long lines; (2) PowerShell 5.1's ConvertFrom-Json is
    # quadratic on large input. So we (a) read only the last $tailBytes via a bounded
    # stream — O(tailBytes), never the whole file — and (b) skip any record past a sane
    # size ceiling before ConvertFrom-Json ever sees it.
    $tailBytes      = 524288    # 512 KB — comfortably holds $MaxTurns real records
    $maxRecordChars = 262144    # 256 KB per record
    $raw = $null
    $seeked = $false
    try {
        $fs = [System.IO.File]::Open($TranscriptPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            if ($fs.Length -gt $tailBytes) { [void]$fs.Seek(-$tailBytes, [System.IO.SeekOrigin]::End); $seeked = $true }
            $count = [int][Math]::Min([long]$tailBytes, $fs.Length)
            $buf = New-Object byte[] $count
            $read = $fs.Read($buf, 0, $count)
            $raw = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
        } finally { $fs.Dispose() }
    } catch { return $null }
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    $records = $raw -split "`n"
    # When we seeked, the first fragment is a partial (mid-line) record — drop it.
    if ($seeked -and $records.Count -gt 1) { $records = $records[1..($records.Count - 1)] }
    $turns = @()
    foreach ($line in ($records | Select-Object -Last $MaxTurns)) {
        $line = $line.TrimEnd("`r")
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.Length -gt $maxRecordChars) {
            # Oversized: skipped unparsed, unless its head shows a conversation record (a user turn with a
            # pasted image is this large because of the image): then only its text blocks are kept (1.42.0).
            $bigText = Get-OversizeTranscriptRecordText -Line $line
            if ($bigText) { $turns += $bigText }
            continue
        }
        try {
            $obj = $line | ConvertFrom-Json
            if (-not (Test-TranscriptTurnRecord $obj)) { continue }
            $role = $obj.message.role
            $content = $obj.message.content
            if (-not $role -or -not $content) { continue }
            $text = if ($content -is [string]) {
                $content
            } else {
                ($content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join "`n"
            }
            if ($text) { $turns += "[$role] $text" }
        } catch { }
    }
    # 1.42.0: when the tail ends, for the caller's episode time: the newest record that carries one.
    if ($null -ne $LastRecordAt) {
        $looked = 0
        for ($k = $records.Count - 1; $k -ge 0 -and $looked -lt 40; $k--) {
            if ([string]::IsNullOrWhiteSpace($records[$k])) { continue }
            $looked++
            $ts = Get-TranscriptRecordTimestamp -Line $records[$k]
            if ($null -ne $ts) { $LastRecordAt.Value = $ts; break }
        }
    }
    if ($turns.Count -eq 0) { return $null }
    # Redact secrets on the FULL joined text (before truncation) so credentials never reach the
    # extractor LLM or mem0 — this is the single chokepoint every L1a/episodic consumer reads from.
    $joined = Redact-Secrets ($turns -join "`n`n")
    if ($joined.Length -gt $MaxChars) { $joined = $joined.Substring($joined.Length - $MaxChars) }
    return $joined
}

# ---------------------------------------------------------------------------
# L1a transcript cursor (2026-07-14): the extractor ran Get-RecentTranscriptTurns
# (last 24 turns) on EVERY Stop, so consecutive extractions of a growing transcript
# re-processed the OVERLAPPING window and re-emitted the same facts. The server-side
# hash-idempotency guard now no-ops the resulting duplicate WRITES, so this is purely a
# token-saving optimisation on the extractor side: only feed the turns appended SINCE the
# last SUCCESSFUL extraction. The cursor is a byte offset into the append-only JSONL
# transcript, stored per-transcript (keyed by the session-UUID filename) under state/.
# It advances ONLY when an extraction completes (Mark-Throttle points), so a failed codex
# call / POST re-processes the same window next time. ANY uncertainty (no cursor, shrink/
# rotation, empty since-window, or an error) falls back to Get-RecentTranscriptTurns — the
# unchanged behaviour — so this can never LOSE an extraction, only skip redundant ones.
# The cursor moves FORWARD: a window (Get-TranscriptWindowSince) takes the next 12,000 characters of text
# past the cursor and the cursor becomes the window's ConsumedTo, so a gap longer than one window is walked
# in order across windows and runs. A PreCompact run reads a snapshot (a byte-for-byte copy of the
# transcript taken by stop-extract.ps1) but keys the cursor on the REAL transcript's file name.
function Get-L1aCursorPath {
    param([Parameter(Mandatory)][string]$TranscriptPath)
    $name = [System.IO.Path]::GetFileNameWithoutExtension($TranscriptPath)
    if ([string]::IsNullOrWhiteSpace($name)) { $name = 'unknown' }
    # sanitize to a safe filename component
    $safe = ($name -replace '[^0-9A-Za-z_\-]', '_')
    if ($safe.Length -gt 80) { $safe = $safe.Substring(0, 80) }
    return (Join-Path $script:StateDir ("l1a-cursor-$safe.txt"))
}

function Get-L1aCursor {
    param([Parameter(Mandatory)][string]$TranscriptPath)
    try {
        $p = Get-L1aCursorPath -TranscriptPath $TranscriptPath
        if (Test-Path $p) {
            $v = (Get-Content -LiteralPath $p -Raw -ErrorAction Stop).Trim()
            $n = 0L
            if ([long]::TryParse($v, [ref]$n) -and $n -ge 0) { return $n }
        }
    } catch { }
    return 0L
}

function Set-L1aCursor {
    param(
        [Parameter(Mandatory)][string]$TranscriptPath,
        [Parameter(Mandatory)][long]$Bytes
    )
    try {
        if (-not (Test-Path $script:StateDir)) { New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null }
        $p = Get-L1aCursorPath -TranscriptPath $TranscriptPath
        Set-Content -LiteralPath $p -Value ([string]$Bytes) -NoNewline -Encoding ASCII
    } catch { }   # best-effort: a cursor-write failure just means the next run re-extracts (safe)
}

function Get-TranscriptRecordText {
    # One JSONL record -> '[role] text', or $null when it is not a conversation turn
    # (Test-TranscriptTurnRecord) or carries no text. The same role/text extraction
    # Get-RecentTranscriptTurns uses. A record that cannot hold text is dropped before
    # ConvertFrom-Json, which is quadratic on a large line under Windows PowerShell 5.1: a tool result
    # (a string content inside a block array) is most of a transcript's bytes and never text.
    param([string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line)) { return $null }
    # A logged request payload is not a turn (Test-TranscriptTurnRecord); it starts with its type, so it
    # is dropped before the parse, which is the costly part on a large line.
    if ($Line.StartsWith('{"type":"api-request', [System.StringComparison]::Ordinal)) { return $null }
    if ($Line -notmatch '"type"\s*:\s*"text"' -and -not ($Line -match '"role"\s*:\s*"(?:user|assistant)"' -and $Line -match '"content"\s*:\s*"')) { return $null }
    try {
        $obj = $Line | ConvertFrom-Json
        if (-not (Test-TranscriptTurnRecord $obj)) { return $null }
        $role = $obj.message.role
        $content = $obj.message.content
        if (-not $role -or -not $content) { return $null }
        $text = if ($content -is [string]) {
            $content
        } else {
            ($content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join "`n"
        }
        if ($role -eq 'user' -and $text -and $text.TrimStart().StartsWith('<task-notification>', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
        if ($text) { return "[$role] $text" }
    } catch { }
    return $null
}

function Get-TranscriptWindowSince {
    # The forward window: read record by record from $SinceBytes, collect text turns until the next one
    # would push the joined text past $MaxChars, and report how far the scan got. The caller sets its
    # cursor to ConsumedTo, so the next window starts exactly where this one stopped and a long gap is
    # walked in order, window after window, instead of being sampled from its tail.
    #   - ConsumedTo is always a record boundary (just past a newline) and never beyond the length seen
    #     at open; a trailing partial line (a write in flight, or a snapshot cut mid-line) is never consumed.
    #   - A record with no text costs nothing against the budget. A window that scans $MaxScanBytes
    #     without finding text still returns its ConsumedTo, so a tool-only stretch is passed.
    #   - A turn larger than the budget is included alone, truncated (its tail is kept, as the tail read
    #     always did) and consumed, so a window can never stall on it. A record over 256 KB of text is
    #     skipped unparsed (the pathological-giant-line guard); it is consumed too. 1.42.0: unless its head
    #     (the first few KB) shows a conversation record (type user or assistant): a typed prompt with a
    #     pasted image is that large because of the base64 image, and the text beside it is kept (only the
    #     text blocks, as for any record; Get-OversizeTranscriptRecordText), for a record up to the scan
    #     bound. The cursor arithmetic is the same either way: the record is consumed whole.
    #   - LastRecordAt (1.42.0): the time of the last record the window consumed (UTC [datetime]), $null when
    #     none carried one. A window's episode is stamped with it, not with the time the extractor ran.
    # Returns @{ Text; ConsumedTo; Length; Turns; LastRecordAt }; Text is $null when the window holds no
    # text. Returns $null on a read error so the caller falls back to the tail read.
    param(
        [Parameter(Mandatory)][string]$TranscriptPath,
        [Parameter(Mandatory)][long]$SinceBytes,
        [int]$MaxChars = 12000,
        [long]$MaxScanBytes = 16777216
    )
    $maxRecordChars = 262144
    $maxRecordBytes = 1048576    # no record of <= 262144 chars is longer than this in UTF-8 (4 bytes a char at most)
    $wideRecordBytes = [Math]::Max([long]$maxRecordBytes, $MaxScanBytes)   # an over-size conversation record is buffered up to the scan bound
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($TranscriptPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    } catch { return $null }
    try {
        $len = [long]$fs.Length
        if ($SinceBytes -lt 0) { $SinceBytes = 0 }
        if ($SinceBytes -ge $len) {
            return [pscustomobject]@{ Text = $null; ConsumedTo = [long][Math]::Min($SinceBytes, $len); Length = $len; Turns = 0; LastRecordAt = $null }
        }
        [void]$fs.Seek($SinceBytes, [System.IO.SeekOrigin]::Begin)
        $limit = $SinceBytes + $MaxScanBytes
        $utf8 = [System.Text.Encoding]::UTF8
        $latin1 = [System.Text.Encoding]::GetEncoding(28591)   # one char per byte: a newline's index in the string is its index in the buffer
        $buf = New-Object byte[] 1048576
        $carry = New-Object System.IO.MemoryStream
        $skipping = $false
        $turns = New-Object System.Collections.Generic.List[string]
        $joinedLen = 0
        $consumed = [long]$SinceBytes
        $filePos = [long]$SinceBytes
        $done = $false
        $lastTs = $null
        $recLimit = [long]$maxRecordBytes    # the byte limit of the record being read: wide once its head shows a conversation record
        # The first few KB of the record being read, as text: concatenate buffered $carry
        # with the leading bytes of the current chunk when $carry is shorter than 4096 bytes
        # so an oversize pasted-image line spanning a 1 MB chunk boundary is never misclassified.
        $headOf = {
            param([int]$At, [int]$Count)
            if ($carry.Length -ge 4096) { return $latin1.GetString($carry.GetBuffer(), 0, 4096) }
            if ($carry.Length -gt 0) {
                $prefix = $latin1.GetString($carry.GetBuffer(), 0, [int]$carry.Length)
                $need = [int][Math]::Min(4096 - $carry.Length, $Count - $At)
                if ($need -gt 0) { return $prefix + $latin1.GetString($buf, $At, $need) }
                return $prefix
            }
            return $latin1.GetString($buf, $At, [int][Math]::Min(4096, $Count - $At))
        }
        while (-not $done -and $filePos -lt $len) {
            $want = [int][Math]::Min([long]$buf.Length, $len - $filePos)
            $n = $fs.Read($buf, 0, $want)
            if ($n -le 0) { break }
            $chunkAbs = $filePos
            $filePos += $n
            $s = $latin1.GetString($buf, 0, $n)
            $i = 0
            while ($i -lt $n) {
                $j = $s.IndexOf([char]10, $i)
                if ($j -lt 0) {
                    # No newline in the rest of this chunk: the record goes on, or it is a partial tail.
                    if (-not $skipping) {
                        if (($carry.Length + ($n - $i)) -gt $recLimit -and $recLimit -lt $wideRecordBytes) {
                            if (Test-TranscriptWideRecordHead -Head (& $headOf $i $n)) { $recLimit = $wideRecordBytes }
                        }
                        if (($carry.Length + ($n - $i)) -gt $recLimit) { $skipping = $true; $carry.SetLength(0) }
                        else { $carry.Write($buf, $i, $n - $i) }
                    }
                    break
                }
                $recEnd = $chunkAbs + $j + 1
                $rec = $null
                $recTs = $null
                if (-not $skipping) {
                    $lineLen = $j - $i
                    if (($carry.Length + $lineLen) -gt $recLimit -and $recLimit -lt $wideRecordBytes) {
                        if (Test-TranscriptWideRecordHead -Head (& $headOf $i $n)) { $recLimit = $wideRecordBytes }
                    }
                    if (($carry.Length + $lineLen) -le $recLimit) {
                        $line = $null
                        if ($carry.Length -gt 0) {
                            $carry.Write($buf, $i, $lineLen)
                            $line = $utf8.GetString($carry.GetBuffer(), 0, [int]$carry.Length)
                        } else {
                            $line = $utf8.GetString($buf, $i, $lineLen)
                        }
                        $line = $line.TrimEnd("`r")
                        if ($line.Length -le $maxRecordChars) { $rec = Get-TranscriptRecordText -Line $line }
                        else { $rec = Get-OversizeTranscriptRecordText -Line $line }
                        $recTs = Get-TranscriptRecordTimestamp -Line $line
                    }
                }
                $carry.SetLength(0)
                $skipping = $false
                $recLimit = [long]$maxRecordBytes
                if ($null -ne $rec) {
                    $cost = $rec.Length
                    if ($turns.Count -gt 0) { $cost += 2 }   # the "`n`n" between turns
                    if ($turns.Count -gt 0 -and ($joinedLen + $cost) -gt $MaxChars) { $done = $true; break }   # this record opens the next window
                    [void]$turns.Add($rec)
                    $joinedLen += $cost
                }
                $consumed = $recEnd
                if ($null -ne $recTs) { $lastTs = $recTs }
                $i = $j + 1
                if ($recEnd -ge $limit) { $done = $true; break }
            }
        }
        $text = $null
        if ($turns.Count -gt 0) {
            # Redact on the FULL joined text before truncating, as the tail read does.
            $joined = Redact-Secrets ($turns -join "`n`n")
            if ($joined.Length -gt $MaxChars) { $joined = $joined.Substring($joined.Length - $MaxChars) }
            $text = $joined
        }
        return [pscustomobject]@{ Text = $text; ConsumedTo = [long]$consumed; Length = $len; Turns = $turns.Count; LastRecordAt = $lastTs }
    } catch { return $null } finally { $fs.Dispose() }
}

function Resolve-L1aSessionId {
    # The session id an L1a episode is keyed on. The hook's own session id (the spawner passes it as
    # -SessionId) wins. PreCompact hands the worker a temp snapshot named precompact-snap-<PID>.jsonl,
    # so deriving the id from the file name posted every compaction under a phantom session; without
    # a session id the transcript file name is still right for a Stop (<session-uuid>.jsonl). Only a
    # plain token is accepted; a fresh GUID is the last resort.
    param([string]$SessionId, [string]$TranscriptPath)
    if ($SessionId -and $SessionId -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') { return $SessionId }
    if ($TranscriptPath) {
        $fname = [System.IO.Path]::GetFileNameWithoutExtension($TranscriptPath)
        if ($fname) { return $fname }
    }
    return [System.Guid]::NewGuid().ToString()
}

# ---------------------------------------------------------------------------
# L1a capture scope. Who gates and serializes an extraction depends on who does the LLM work.
# On the Codex provider one ChatGPT subscription's quota is shared by every job on the box, so the
# gate is box-wide (one successful extraction per 10 min) and the lock is the shared Codex mutex.
# On the Claude API there is no shared quota (about 0.0006 USD a call), so the gate is per session
# (a stamp named for the session, 90 s) and the lock is per session: two sessions never wait on each
# other, two events of one session never extract the same window twice. The box-wide last-l1a stamp is
# still written on every success (the health rows read it) but no longer gates the Claude API provider.
# AMS_L1A_THROTTLE_SCOPE=box forces the box-wide gate on any provider.
function Get-L1aProvider {
    # 'anthropic' or 'codex', the box's judge setting. Any trouble reading it reads as the default, codex.
    try { return ([string](Get-AmsJudgeSettings).Provider) } catch { return 'codex' }
}

function Get-L1aThrottleScope {
    param([string]$Provider)
    if (([string]$env:AMS_L1A_THROTTLE_SCOPE).Trim().ToLowerInvariant() -eq 'box') { return 'box' }
    if ($Provider -eq 'anthropic') { return 'session' }
    return 'box'
}

function Get-L1aThrottleSeconds {
    # Box scope is always the 10 minutes of the Codex quota. The per-session interval is 90 s;
    # AMS_L1A_THROTTLE_SECONDS (10..3600) overrides it, and a value outside that range is ignored.
    param([string]$Scope)
    if ($Scope -ne 'session') { return 600 }
    $n = 0
    if ([int]::TryParse(([string]$env:AMS_L1A_THROTTLE_SECONDS).Trim(), [ref]$n) -and $n -ge 10 -and $n -le 3600) { return $n }
    return 90
}

function Get-L1aReadMode {
    # Where one extraction pass reads from, given the cursor, the transcript length seen and the windows
    # the run may take.
    #   'none'    - a cursor at the length seen: nothing new.
    #   'forward' - the forward window from the cursor. A transcript with NO cursor yet is read forward
    #               from its start when the run may take more than one window: the old first run took the
    #               last 24 records and moved the cursor to the end, so a session whose first extraction
    #               came late (a long first turn, a first compaction) lost everything before that tail
    #               (2026-11-12: 187 of some 84,000 characters of a 7.6 MB transcript).
    #   'tail'    - the last-24-turns read: a shrunk file (the cursor is past the end), an empty length,
    #               and a first run limited to ONE window (the Codex provider, AMS_L1A_MAX_WINDOWS=1),
    #               where a walk from zero at one window per throttle period could not catch up with a
    #               live session.
    param([long]$Cursor, [long]$Length, [int]$MaxWindows = 1)
    if ($Length -le 0) { return 'tail' }
    if ($Cursor -gt 0) {
        if ($Length -eq $Cursor) { return 'none' }
        if ($Length -gt $Cursor) { return 'forward' }
        return 'tail'
    }
    if ($MaxWindows -gt 1) { return 'forward' }
    return 'tail'
}

function Get-L1aMaxWindows {
    # Windows one run may process: 3 on the Claude API, 1 on Codex (each window is a Codex call against the
    # shared quota). AMS_L1A_MAX_WINDOWS (1..5) overrides either.
    param([string]$Provider)
    $n = 0
    if ([int]::TryParse(([string]$env:AMS_L1A_MAX_WINDOWS).Trim(), [ref]$n) -and $n -ge 1 -and $n -le 5) { return $n }
    if ($Provider -eq 'anthropic') { return 3 }
    return 1
}

function Get-L1aSessionKey {
    # A session id as a safe file-name component (the same rule the cursor file name uses).
    param([string]$SessionId)
    $safe = ([string]$SessionId -replace '[^0-9A-Za-z_\-]', '_')
    if ([string]::IsNullOrWhiteSpace($safe)) { $safe = 'unknown' }
    if ($safe.Length -gt 80) { $safe = $safe.Substring(0, 80) }
    return $safe
}

function Test-L1aThrottle {
    # $true when an extraction may run. Box scope reads the box-wide last-l1a stamp, session scope the
    # session's own (last-l1a-session-<key>). Pure check, like Test-Throttle.
    param([string]$Scope, [string]$SessionKey, [int]$Seconds)
    if ($Scope -eq 'session') { return (Test-Throttle -Name ('l1a-session-' + $SessionKey) -MinIntervalSeconds $Seconds) }
    return (Test-Throttle -Name 'l1a' -MinIntervalSeconds $Seconds)
}

function Mark-L1aThrottle {
    # Stamp a successful extraction. The box-wide stamp is written whatever the scope (the health and
    # verifier rows read it); a session scope also stamps the session.
    param([string]$Scope, [string]$SessionKey)
    Mark-Throttle -Name 'l1a'
    if ($Scope -eq 'session') { Mark-Throttle -Name ('l1a-session-' + $SessionKey) }
}

function Remove-L1aOldState {
    # One cheap pass per run: per-session stamps and lock files, and the cursor files an older release
    # keyed on a PreCompact snapshot's file name (precompact-snap-<PID>, never read again), once they are
    # older than $MaxAgeDays. Best-effort.
    param([int]$MaxAgeDays = 7)
    try {
        if (-not (Test-Path -LiteralPath $script:StateDir)) { return }
        $cut = (Get-Date).AddDays(-$MaxAgeDays)
        foreach ($pat in @('last-l1a-session-*', 'l1a-session-*.lock', 'l1a-cursor-precompact-snap-*')) {
            Get-ChildItem -LiteralPath $script:StateDir -Filter $pat -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt $cut } |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}

function Get-L1aCatchupCandidates {
    # Up to $Max transcripts under $ProjectsRoot (two levels, no -Recurse) that the extractor has seen
    # (they have a cursor), that have bytes past it, and that were last written between $MinAgeMinutes and
    # $MaxAgeDays ago, most recent first. A session written to within $MinAgeMinutes may still be live.
    # $ExcludeNames are transcript base names (the session ids) to leave out; a transcript listed twice
    # through a directory alias counts once.
    param(
        [Parameter(Mandatory)][string]$ProjectsRoot,
        [string[]]$ExcludeNames = @(),
        [int]$Max = 2,
        [int]$MinAgeMinutes = 15,
        [int]$MaxAgeDays = 7
    )
    $found = @()
    try {
        if (-not (Test-Path -LiteralPath $ProjectsRoot)) { return @() }
        $newest = (Get-Date).AddMinutes(-$MinAgeMinutes)
        $oldest = (Get-Date).AddDays(-$MaxAgeDays)
        $seen = @{}
        foreach ($n in $ExcludeNames) { if ($n) { $seen[[string]$n] = $true } }
        $files = @(Get-ChildItem -Path (Join-Path $ProjectsRoot (Join-Path '*' '*.jsonl')) -File -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -le $newest -and $_.LastWriteTime -ge $oldest } |
            Sort-Object -Property @{ Expression = { $_.LastWriteTimeUtc.Ticks }; Descending = $true }, @{ Expression = { $_.FullName } })
        foreach ($f in $files) {
            if ($seen.ContainsKey($f.BaseName)) { continue }
            $c = Get-L1aCursor -TranscriptPath $f.FullName
            if ($c -gt 0 -and $f.Length -gt $c) {
                $seen[$f.BaseName] = $true
                $found += $f
                if ($found.Count -ge $Max) { break }
            }
        }
    } catch { }
    return @($found)
}
