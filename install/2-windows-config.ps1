# 2-windows-config.ps1 - register Claude Code hooks, MCP servers, Task Scheduler.
# Idempotent: safe to re-run.
# pwsh-only (v1.16 review finding): this file has never parsed under Windows PowerShell 5.1
# (BOM-less UTF-8 + em-dashes in strings decode as ANSI and break quote tracking). NOTE:
# #Requires cannot make that loud here — 5.1 fails at PARSE time, before #Requires is
# evaluated — so the loud pre-flight guard lives in install.ps1 (which 5.1 does parse).
# This #Requires still documents + enforces the contract for direct standalone invocation
# from pwsh <7.
#Requires -Version 7

param(
    [Parameter(Mandatory)][string]$WslUser,
    # v1.0 Phase 7A: operator-agnostic. Resolved by the orchestrator; auto-detect if standalone.
    [string]$Distro = '',
    # v1.16 (2026-07-17 deploy-layer-skew remediation §6.3): one-brain role gate. 'brain' (default) =
    # this box is the memory write authority and runs the nightly dream-consolidate +
    # semantic-dedup scheduled tasks. 'replica' = read-replica box (one-brain rule,
    # docs/superpowers/specs/2026-07-15-offline-first-memory-design.md): consolidation and
    # dedup are canonical-mutation operations and must NEVER run here — the installer
    # skips registration AND removes any previously-registered tasks.
    [ValidateSet('brain','replica')][string]$Role = 'brain',
    # Optional (2026-07-18): WSL path of a checkout carrying eval/ harnesses (the
    # maintainer moat repo). The dream's retrieval-drift canary reads it from the
    # receipt; empty -> falls back to RepoRootWsl (a missing eval/ degrades to the
    # graceful skip, never a false alarm).
    [string]$EvalRootWsl = '',
    # 2026-07-20: the memory AUTHORITY address this box talks to. Written to the per-host file
    # ~/.mem0/authority-url (inside WSL), which the MCP shim and replay-ops read.
    #
    # WHY A FILE AND NOT AN ENV VAR: the mem0 MCP entry launches the shim as
    # `wsl.exe -d <distro> -e <python> <shim>`, which execs the binary directly — no login shell
    # (profile never sourced) and no WSLENV pass-through. A MEM0_URL set on the Windows side is
    # therefore invisible to the shim, so a replica silently fell back to loopback, found no local
    # server, and returned OfflineError/QUEUED_OFFLINE on every operation while writes piled up in
    # the outbox unnoticed. Reading the authority from disk removes that whole class of failure.
    #
    # A -Role replica MUST have its brain's address: -AuthorityUrl http://<brain-host>:18791
    # (installing a replica against a loopback authority is refused — it would lose queued writes).
    # Prefer a stable hostname over a DHCP LAN IP, which churns.
    #
    # Empty is the default ON PURPOSE, and is NOT the same as loopback: omitting the flag INHERITS
    # the authority already on the box (~/.mem0/authority-url, else the previous receipt) so a
    # plain re-run cannot silently revert a replica to loopback. Only a first install with no
    # prior state falls back to loopback. Passing a value explicitly always wins.
    [string]$AuthorityUrl = '',
    # v1.23 P2-8 (spec §7 Y7): the ssh alias, as WSL's ~/.ssh/config knows it, of the box that
    # holds the canonical key. Written to ~/.mem0/replica.env as BRAIN_SSH on a replica —
    # mem0-canonize.sh forwards there, replay-ops.py executes queued canonizations there.
    # Empty inherits the existing line (same rule as -AuthorityUrl: a re-run never blanks it).
    [string]$AuthoritySsh = '',
    # The MagicDNS name of the store hub - the fleet's one git remote for the per-workspace
    # auto-memory stores (the remote is a user@MagicDNS URL). Inherits the previous receipt's value
    # when omitted. Empty on a box with no hub: the store gate still runs (local commits) but no
    # sync hook and no watcher are registered, and the legacy nightly compactor task is kept.
    [string]$HubHost = '',
    # An OFFLINE DROP of the store binary. By default the installer downloads the release
    # asset of the tag named in VERSION and verifies it against the release's SHA256SUMS; on a box
    # that cannot reach GitHub pass a local ams-store.exe here, plus -BinarySums (the SHA256SUMS
    # file it shipped with) so the drop is verified the same way. A drop without sums installs
    # UNVERIFIED and says so.
    [string]$BinaryPath = '',
    [string]$BinarySums = '',
    # The GitHub repository whose releases carry the binary (the canonical public repo; a fork's).
    [string]$ReleaseRepo = 'dmmdea/agentic-memory-stack-for-claude-code'
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
# An omitted -Role keeps the role this box recorded (install/role-lib.ps1), the rule install.ps1 applies
# before it calls us. Run directly, the bare default 'brain' would overwrite a replica's receipt and
# ~/.mem0/role and register the nightly dream/dedup tasks on it. 'brain' is the FIRST-install default.
# A record that exists but yields no role throws here, before this script writes or registers anything
# (the first write is the receipt, far below): the box is left untouched.
. (Join-Path $PSScriptRoot 'role-lib.ps1')
if (-not $PSBoundParameters.ContainsKey('Role')) {
    $RoleChoice = Resolve-InstallRole -Explicit $false -ProfileDir $env:USERPROFILE
    $Role = $RoleChoice.Role
    Write-Host "    role (no -Role given): $Role, $($RoleChoice.Source)"
}
$ClaudeDir = Join-Path $env:USERPROFILE '.claude'
$ScriptsDir = Join-Path $ClaudeDir 'scripts'
$LogsDir = Join-Path $ClaudeDir 'logs'
$StateDir = Join-Path $ClaudeDir 'state'

if (-not $Distro) {
    $prevEnc = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::Unicode
        $Distro = (wsl.exe -l -q | Where-Object { $_.Trim() } | Select-Object -First 1).Trim()
    } finally { [Console]::OutputEncoding = $prevEnc }
}
if (-not $Distro) { throw "No WSL distro found. Pass -Distro <name> (see: wsl -l -q)." }

# v1.0 Phase 7A: the four operator-specific dimensions, resolved once. Deployed
# scripts that carry sentinels get them substituted (see the deploy loops below);
# R9-tracked scripts that need the operator-chosen REPO path read the receipt
# written at the end of this script.
$WinUser     = $env:USERNAME
$RepoRootWin = $RepoRoot
# wslpath needs forward slashes — backslashes are stripped by the wsl.exe arg pass.
# Fall back to manual /mnt/<drive>/... if wslpath yields nothing.
$rrFwd = $RepoRoot -replace '\\', '/'
$RepoRootWsl = (wsl.exe -d $Distro wslpath -u "$rrFwd" 2>$null)
if ($RepoRootWsl) { $RepoRootWsl = ([string]$RepoRootWsl).Trim() }
if (-not $RepoRootWsl) { $RepoRootWsl = "/mnt/" + $RepoRoot.Substring(0,1).ToLower() + "/" + ($RepoRoot.Substring(3) -replace '\\', '/') }

# Substitute the bounded sentinels (+ legacy raw handles, transitional) into a
# deployed script's text. Sentinels are the PII-free tokens shipped in the repo;
# on this box they resolve to the install values (a no-op on a box whose values
# already equal the tokens). R9 (Test-MemoryStack) normalizes the same sentinels.
function Resolve-StackTokens {
    param([string]$Text)
    # Literal .Replace (NOT -replace): the values are paths/usernames/distros that
    # may contain regex/$-replacement metacharacters; literal replacement is
    # byte-for-byte and matches the R9 normalizer's .Replace() (audit: keep symmetric).
    $Text = $Text.Replace('__WSL_USER__',   $WslUser)
    $Text = $Text.Replace('__WIN_USER__',   $WinUser)
    $Text = $Text.Replace('__WSL_DISTRO__', $Distro)
    return $Text
}

# v1.0 Phase 7A: write UTF-8 *without* BOM on BOTH PowerShell 5.1 and 7. PS 5.1
# `Set-Content -Encoding UTF8` emits a BOM, which (a) breaks bash files the WSL
# side sources (BOM before the shebang) and (b) breaks R9 repo-vs-deployed hash
# parity (repo files are no-BOM). WriteAllText preserves the string's existing
# line endings, so no CRLF/LF churn.
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
function Write-StackFile {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

# WP-8: deploy the session-side wiki index refresh driver WITHOUT silently replacing an operator's own.
# The repo copy is operator-neutral (vault from WIKI_VAULT or ~\.mem0\wiki-vault) and carries an
# `ams-managed` marker line. A deployed copy with the marker is ours and is refreshed; a deployed copy
# without it is the operator's hand-written script (the docs name it as the last step of every ingest)
# and is kept byte-for-byte, with a notice saying how to migrate. Returns 'installed' | 'kept'.
function Install-AmsWikiRefreshDriver {
    param([string]$Src, [string]$Dst, [string]$HomeDir = $env:USERPROFILE)
    if (Test-Path -LiteralPath $Dst) {
        $existing = Get-Content -LiteralPath $Dst -Raw
        $incoming = Get-Content -LiteralPath $Src -Raw
        if (($existing -notmatch '(?m)^# ams-managed: wiki-index-refresh') -and ($existing -ne $incoming)) {
            Write-Host "    NOTICE: kept your existing $Dst (it has no 'ams-managed' marker, so it is yours)." -ForegroundColor Yellow
            Write-Host "            The neutral driver is $Src; to switch, copy it over your script and put the" -ForegroundColor Yellow
            Write-Host "            vault directory in WIKI_VAULT or the first line of $HomeDir\.mem0\wiki-vault." -ForegroundColor Yellow
            Write-Host "            Until then the SessionStart catch-up runs YOUR script, which may not stamp last-wiki-refresh." -ForegroundColor Yellow
            return 'kept'
        }
    }
    Copy-Item -LiteralPath $Src -Destination $Dst -Force
    $raw = Get-Content -LiteralPath $Dst -Raw
    if ($raw -match '__WSL_USER__|__WIN_USER__|__WSL_DISTRO__') {
        Write-StackFile $Dst (Resolve-StackTokens $raw)
    }
    Write-Host "    installed: wiki-index-refresh.sh (from claude-config)"
    $vaultConf = Join-Path $HomeDir '.mem0\wiki-vault'
    if (-not $env:WIKI_VAULT -and -not (Test-Path -LiteralPath $vaultConf)) {
        Write-Host "    NOTICE: wiki-index-refresh.sh has no vault yet: set WIKI_VAULT or write the vault directory to $vaultConf; until then it exits 1 and the PC catch-up does nothing." -ForegroundColor Yellow
    }
    return 'installed'
}

function Backup-File {
    param([string]$Path, [int]$Keep = 3)
    if (Test-Path -LiteralPath $Path) {
        $ts = Get-Date -Format 'yyyyMMddHHmmss'
        $bak = "$Path.bak-$ts-pre-ams-install"
        Copy-Item -LiteralPath $Path -Destination $bak
        Write-Host "    backed up to $bak"
        try {
            $dir = Split-Path -Parent $Path
            $leaf = Split-Path -Leaf $Path
            $old = @(Get-ChildItem -LiteralPath $dir -Filter "$leaf.bak-*-pre-ams-install" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
            if ($old.Count -gt $Keep) {
                $old | Select-Object -Skip $Keep | Remove-Item -Force -ErrorAction SilentlyContinue
            }
        } catch {}
    }
}

# ----------------------------------------------------------------------
# 1. Place runtime scripts
# ----------------------------------------------------------------------
Write-Host "==> [1] Installing runtime scripts to $ScriptsDir"
foreach ($d in @($ClaudeDir, $ScriptsDir, $LogsDir, $StateDir)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# ----------------------------------------------------------------------
# 1s. Install the store binary: ams-store.exe from the release asset of the VERSION tag
# ----------------------------------------------------------------------
# P4-1a (2026-09-16, register P4-1, blueprint §12.4): the Go store client replaces the PowerShell
# write gate and the nightly compactor on every PC. The binary is never built on a PC and never
# committed: the release workflow (.github/workflows/release.yml) cross-compiles it for the tag
# named in VERSION and attaches it with a SHA256SUMS file; this block downloads that asset,
# verifies the checksum against SHA256SUMS, installs it beside the hooks and records a .sha256
# sidecar (the shape build-hook-client.ps1 records for the compiled client). -BinaryPath
# (+ -BinarySums) is the offline drop. A binary that cannot be installed aborts the run BEFORE
# the receipt is rewritten and BEFORE hook registration: settings.json must never point at a
# missing exe, and the compactor task is never removed under a missing gate.
$stackVersion  = (Get-Content -LiteralPath (Join-Path $RepoRoot 'VERSION') -Raw).Trim()
$amsStoreTag   = 'v' + $stackVersion
$amsStoreAsset = 'ams-store-windows-amd64.exe'
$amsStoreExe   = Join-Path $ScriptsDir 'ams-store.exe'

function Get-AmsFileSha256 {
    # Lowercase hex, through the .NET type: Get-FileHash depends on module auto-loading, which a
    # -NoProfile launcher has been seen to skip (memory: verify-in-the-production-launcher).
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try { return ([System.BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() }
        finally { $fs.Dispose() }
    } finally { $sha.Dispose() }
}

function Read-AmsSumsHash {
    # The digest SHA256SUMS records for ONE asset, or $null. Accepts the two sha256sum shapes
    # ("<hex>  name" text mode, "<hex> *name" binary mode) and nothing looser: a line that names
    # the asset without a 64-hex digest is not a checksum.
    param([string]$SumsText, [string]$Asset)
    foreach ($line in ($SumsText -split "`r?`n")) {
        $m = [regex]::Match($line.Trim(), '^([0-9a-fA-F]{64})\s+\*?(\S+)$')
        if ($m.Success -and $m.Groups[2].Value -eq $Asset) { return $m.Groups[1].Value.ToLowerInvariant() }
    }
    return $null
}

function Get-AmsStoreVersionToken {
    # The second token of `ams-store --version` ("ams-store v1.25.0 (7546f11, ...)"), or ''.
    param([string]$Exe)
    $ErrorActionPreference = 'Continue'; $PSNativeCommandUseErrorActionPreference = $false
    try {
        $out = (& $Exe --version 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0) { return '' }
        $m = [regex]::Match($out, '^ams-store\s+(\S+)')
        if ($m.Success) { return $m.Groups[1].Value }
    } catch {}
    return ''
}

function Get-AmsStoreProcesses {
    # Every running ams-store.exe on the box: pid, image path, command line, owner (the
    # DOMAIN\user WMI reports, compared with the current identity's name) and the start time in
    # unix seconds. The start time is what makes a pid an identity: it is re-checked right
    # before any kill, so a recycled pid is never killed.
    $ErrorActionPreference = 'Continue'
    $out = @()
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='ams-store.exe'" -ErrorAction SilentlyContinue)) {
        $owner = ''
        try { $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction Stop; if ($o.User) { $owner = "$($o.Domain)\$($o.User)" } } catch {}
        $start = [int64]0
        try { if ($p.CreationDate) { $start = [DateTimeOffset]::new(([datetime]$p.CreationDate).ToUniversalTime()).ToUnixTimeSeconds() } } catch {}
        $out += [pscustomobject]@{ ProcessId = [int]$p.ProcessId; ExecutablePath = [string]$p.ExecutablePath; CommandLine = [string]$p.CommandLine; Owner = $owner; StartUnix = $start }
    }
    return $out
}

function Get-AmsArgv0 {
    # The image path from a command line: its quoted or bare first token, or '' when absent.
    param([string]$CommandLine)
    if (-not $CommandLine) { return '' }
    $m = [regex]::Match($CommandLine.TrimStart(), '^(?:"([^"]+)"|(\S+))')
    if (-not $m.Success) { return '' }
    if ($m.Groups[1].Success) { return $m.Groups[1].Value }
    return $m.Groups[2].Value
}

function Select-AmsStoreProcessesForStore {
    # The ams-store.exe processes that serve THIS user's store: owner = $Owner, image = one of
    # $ImagePaths (the deployed exe or its .prev; argv[0] when WMI returns no image path), and
    # the state root it works on (its --state-root, else the default root) = $StateRoot.
    # Returns @{ Selected; Unidentified }: Unidentified lists the pids of this user's (or an
    # unknown owner's) ams-store.exe whose image could not be told at all - reported, never
    # stopped. Another user's, another store's or another binary's process is left alone.
    param($Processes, [string[]]$ImagePaths, [string]$StateRoot, [string]$DefaultStateRoot, [string]$Owner)
    $want = ConvertTo-AmCanonicalRoot -Path $StateRoot
    $images = @($ImagePaths | Where-Object { $_ } | ForEach-Object { [System.IO.Path]::GetFullPath($_).ToLowerInvariant() })
    $sel = @(); $unknown = @()
    # An empty process list reaches -Processes as $null, and @($null) is ONE element: skip nulls,
    # or "no ams-store.exe" is reported as one unidentifiable process with pid 0.
    foreach ($p in @($Processes | Where-Object { $null -ne $_ })) {
        if ($Owner -and $p.Owner -and ([string]$p.Owner -ne $Owner)) { continue }
        $img = [string]$p.ExecutablePath
        if (-not $img) { $img = Get-AmsArgv0 -CommandLine ([string]$p.CommandLine) }
        if (-not $img -or -not [System.IO.Path]::IsPathRooted($img)) { $unknown += [int]$p.ProcessId; continue }
        if ($images -notcontains [System.IO.Path]::GetFullPath($img).ToLowerInvariant()) { continue }
        if ($Owner -and -not $p.Owner) { $unknown += [int]$p.ProcessId; continue }   # our image, owner unreadable: do not touch
        $cl = [string]$p.CommandLine
        $m = [regex]::Match($cl, '--state-root(?:=|\s+)(?:"([^"]+)"|(\S+))')
        $root = if ($m.Success) { if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value } } else { $DefaultStateRoot }
        try { if ((ConvertTo-AmCanonicalRoot -Path $root) -ne $want) { continue } } catch { continue }
        $kind = if ($cl -match '\bsync\b' -and $cl -match '--watch\b') { 'watch' } else { 'pass' }
        $sel += [pscustomobject]@{ ProcessId = [int]$p.ProcessId; Kind = $kind; CommandLine = $cl; ExecutablePath = $img; StartUnix = [int64]$p.StartUnix }
    }
    return [pscustomobject]@{ Selected = @($sel); Unidentified = @($unknown) }
}

function Stop-AmsStoreProcessesForStore {
    # Stops the selected processes before the exe swap (1.31.3), gracefully first:
    #   - a watcher is asked to stop through <state root>\watch.stop and exits BETWEEN passes
    #     (a 1.31.3+ image; an older one ignores the file and is killed after the grace);
    #   - a pass (sync/derive/gate) is given time to finish on its own.
    # A process still alive after its grace is killed as a TREE (taskkill /T /F), so a git child
    # mid-commit on history.git is not orphaned - but only after its start time is re-checked
    # against the WMI snapshot: a pid that now names another process (or none) is never killed.
    # Returns @{ Results; Forced } - Forced says a kill happened, so the caller checks the git
    # dirs for stale locks. Every step is logged. The process calls are parameters so a test
    # drives a fake process list and nothing real is killed.
    param($Selected, [string]$StateRoot, [int]$WatcherGraceSeconds = 30, [int]$PassWaitSeconds = 20,
        [scriptblock]$HasExited = { param($id) -not (Get-Process -Id $id -ErrorAction SilentlyContinue) },
        [scriptblock]$GetStartUnix = { param($id) try { [DateTimeOffset]::new((Get-Process -Id $id -ErrorAction Stop).StartTime.ToUniversalTime()).ToUnixTimeSeconds() } catch { [int64]0 } },
        [scriptblock]$KillTree = { param($id) & (Join-Path $env:SystemRoot 'System32\taskkill.exe') /PID $id /T /F 2>&1 | Out-Null },
        [scriptblock]$RequestWatcherStop = { param($root) [System.IO.File]::WriteAllText((Join-Path $root 'watch.stop'), '') },
        [scriptblock]$ClearWatcherStop = { param($root) Remove-Item -LiteralPath (Join-Path $root 'watch.stop') -Force -ErrorAction SilentlyContinue },
        [scriptblock]$Sleep = { param($ms) Start-Sleep -Milliseconds $ms })
    $results = @(); $forced = $false
    $watchers = @($Selected | Where-Object { $_.Kind -eq 'watch' })
    if ($watchers.Count -gt 0 -and $StateRoot) {
        try { & $RequestWatcherStop $StateRoot; Write-Host "    asked the resident watcher to stop (watch.stop; it exits between passes)" } catch { Write-Host "    could not write watch.stop ($($_.Exception.Message))" -ForegroundColor Yellow }
    }
    foreach ($p in @($watchers) + @($Selected | Where-Object { $_.Kind -ne 'watch' })) {
        $grace = if ($p.Kind -eq 'watch') { $WatcherGraceSeconds } else { $PassWaitSeconds }
        $waited = 0
        while (-not (& $HasExited $p.ProcessId) -and $waited -lt ($grace * 1000)) { & $Sleep 250; $waited += 250 }
        if (& $HasExited $p.ProcessId) {
            $how = if ($p.Kind -eq 'watch') { 'stopped cooperatively' } else { 'finished on its own' }
            Write-Host "    ams-store $($p.Kind) pid $($p.ProcessId) $how before the swap"
            $results += [pscustomobject]@{ ProcessId = $p.ProcessId; Kind = $p.Kind; Action = 'exited' }
            continue
        }
        $now = [int64](& $GetStartUnix $p.ProcessId)
        if ([int64]$p.StartUnix -eq 0 -or $now -ne [int64]$p.StartUnix) {
            Write-Host "    NOT killed: pid $($p.ProcessId) no longer matches the ams-store.exe seen at the start (start time $($p.StartUnix) then, $now now) - a recycled pid or an unverifiable one" -ForegroundColor Yellow
            $results += [pscustomobject]@{ ProcessId = $p.ProcessId; Kind = $p.Kind; Action = 'not-killed-identity' }
            continue
        }
        & $KillTree $p.ProcessId
        $forced = $true
        Write-Host "    killed the ams-store $($p.Kind) pid $($p.ProcessId) and its child processes after ${grace}s ($($p.CommandLine))" -ForegroundColor Yellow
        $results += [pscustomobject]@{ ProcessId = $p.ProcessId; Kind = $p.Kind; Action = 'killed' }
    }
    if ($watchers.Count -gt 0 -and $StateRoot) { try { & $ClearWatcherStop $StateRoot } catch {} }
    return [pscustomobject]@{ Results = @($results); Forced = $forced }
}

function Confirm-AmsWatcherAlive {
    # After the respawn: is the new watcher still running a few seconds later? A watcher exits
    # 0 at once when no Claude session is live (normal when the installer runs outside one), and
    # non-zero when it refused to start (watch-refused.log says why).
    param($Process, [string]$RefusedLog, [int]$WaitSeconds = 3)
    if ($Process.WaitForExit($WaitSeconds * 1000)) {
        $code = $Process.ExitCode
        if ($code -eq 0) { return [pscustomobject]@{ Alive = $false; Message = "the new watcher exited at once with code 0 (no live session here); it starts at the next SessionStart" } }
        $why = ''
        if ($RefusedLog -and (Test-Path -LiteralPath $RefusedLog)) { $why = ' - ' + (@(Get-Content -LiteralPath $RefusedLog) | Select-Object -Last 1) }
        return [pscustomobject]@{ Alive = $false; Message = "the new watcher EXITED with code $code$why" }
    }
    return [pscustomobject]@{ Alive = $true; Message = "watcher restarted from the new image (pid $($Process.Id), alive after ${WaitSeconds}s)" }
}

function Install-AmsStoreBinary {
    # Returns @{ Sha256; Source; Version } or throws with the reason. Idempotent: a deployed exe
    # whose content hash equals the digest the release records is left alone (sidecar refreshed).
    # Source: release | release-cached (offline re-run, the installed tag re-verified against its
    # own sidecar) | drop | drop-unverified.
    param(
        [string]$Tag, [string]$Asset, [string]$Dest, [string]$ReleaseRepo,
        [string]$BinaryPath, [string]$BinarySums,
        # Runs right before the swap, only when the exe is actually replaced: the caller stops
        # every ams-store.exe serving this store there (1.31.3), so no old image keeps running.
        [scriptblock]$BeforeSwap
    )
    $ErrorActionPreference = 'Stop'
    $sidecar = $Dest + '.sha256'
    $expected = $null; $source = 'release'; $candidate = $null
    if ($BinaryPath) {
        if (-not (Test-Path -LiteralPath $BinaryPath)) { throw "-BinaryPath $BinaryPath does not exist" }
        $candidate = $BinaryPath
        if ($BinarySums) {
            if (-not (Test-Path -LiteralPath $BinarySums)) { throw "-BinarySums $BinarySums does not exist" }
            $expected = Read-AmsSumsHash (Get-Content -LiteralPath $BinarySums -Raw) $Asset
            if (-not $expected) { throw "-BinarySums $BinarySums has no entry for $Asset" }
            $source = 'drop'
        } else {
            $source = 'drop-unverified'
            Write-Host "    WARN: -BinaryPath without -BinarySums: the drop is installed UNVERIFIED (its own digest is recorded)" -ForegroundColor Yellow
        }
    } else {
        $base = "https://github.com/$ReleaseRepo/releases/download/$Tag"
        try {
            $sums = (Invoke-WebRequest -Uri "$base/SHA256SUMS" -UseBasicParsing -TimeoutSec 30).Content
            if ($sums -is [byte[]]) { $sums = [System.Text.Encoding]::UTF8.GetString($sums) }
        } catch {
            # Offline re-run: keep a deployed binary that already IS this tag and matches its own
            # sidecar; anything else is a loud failure, never a silent skip.
            $reason = $_.Exception.Message
            if ((Test-Path -LiteralPath $Dest) -and (Test-Path -LiteralPath $sidecar)) {
                $have = Get-AmsFileSha256 $Dest
                $recorded = ((Get-Content -LiteralPath $sidecar -Raw) -split '\s+')[0].ToLowerInvariant()
                $ver = Get-AmsStoreVersionToken $Dest
                if ($have -eq $recorded -and $ver -eq $Tag) {
                    Write-Host "    WARN: release $Tag unreachable ($reason); keeping the installed $ver (sidecar-verified)" -ForegroundColor Yellow
                    return @{ Sha256 = $have; Source = 'release-cached'; Version = $ver }
                }
            }
            throw "cannot fetch $base/SHA256SUMS ($reason) and no verified $Tag binary is installed; pass -BinaryPath <ams-store.exe> -BinarySums <SHA256SUMS> for an offline drop"
        }
        $expected = Read-AmsSumsHash $sums $Asset
        if (-not $expected) { throw "release ${Tag}: SHA256SUMS has no entry for $Asset (is the release workflow's asset name in step with this installer?)" }
        if ((Test-Path -LiteralPath $Dest) -and ((Get-AmsFileSha256 $Dest) -eq $expected)) {
            Set-Content -LiteralPath $sidecar -Value $expected -NoNewline -Encoding ascii
            $ver = Get-AmsStoreVersionToken $Dest
            Write-Host "    ams-store.exe already current ($ver, sha256 $($expected.Substring(0, 12))...)"
            return @{ Sha256 = $expected; Source = 'release'; Version = $ver }
        }
        $candidate = Join-Path ([System.IO.Path]::GetTempPath()) ('ams-store-' + [guid]::NewGuid().ToString('N') + '.exe')
        Invoke-WebRequest -Uri "$base/$Asset" -UseBasicParsing -TimeoutSec 300 -OutFile $candidate
    }
    $have = Get-AmsFileSha256 $candidate
    if ($expected -and $have -ne $expected) {
        if (-not $BinaryPath) { Remove-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue }
        throw "checksum mismatch for $Asset ($Tag): SHA256SUMS says $expected, the file is $have - not installed"
    }
    if ((Test-Path -LiteralPath $Dest) -and ((Get-AmsFileSha256 $Dest) -eq $have)) {
        if (-not $BinaryPath) { Remove-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue }
        Set-Content -LiteralPath $sidecar -Value $have -NoNewline -Encoding ascii
        $ver = Get-AmsStoreVersionToken $Dest
        Write-Host "    ams-store.exe already current ($ver, $source)"
        return @{ Sha256 = $have; Source = $source; Version = $ver }
    }
    # Swap in. A resident `sync --watch` may hold the old exe open: Windows refuses to overwrite a
    # running image but allows a rename, so the old file steps aside as .prev (deleted here when
    # nothing holds it, otherwise on the next run).
    # 1.31.3: first stop every ams-store.exe that serves this store. Renaming a running image
    # aside kept a pre-1.31.3 `sync --watch` alive on the bare mutex names while the next
    # SessionStart started a new watcher on the per-store name: two watchers on one store.
    if ($BeforeSwap) { & $BeforeSwap }
    $prev = $Dest + '.prev'
    if (Test-Path -LiteralPath $prev) { Remove-Item -LiteralPath $prev -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $Dest) { Move-Item -LiteralPath $Dest -Destination $prev -Force }
    if ($BinaryPath) { Copy-Item -LiteralPath $candidate -Destination $Dest -Force }
    else { Move-Item -LiteralPath $candidate -Destination $Dest -Force }
    Remove-Item -LiteralPath $prev -Force -ErrorAction SilentlyContinue
    Set-Content -LiteralPath $sidecar -Value $have -NoNewline -Encoding ascii
    $ver = Get-AmsStoreVersionToken $Dest
    if (-not $ver) { throw "$Dest does not answer --version after install" }
    if ($ver -ne $Tag) {
        if ($source -eq 'release') { throw "release $Tag asset reports version '$ver'" }
        Write-Host "    WARN: the dropped binary reports $ver while VERSION names $Tag (3-verify will report it)" -ForegroundColor Yellow
    }
    Write-Host "    installed: ams-store.exe $ver ($source, sha256 $($have.Substring(0, 12))...)"
    return @{ Sha256 = $have; Source = $source; Version = $ver }
}

# The shared predicates (the hub path, the canonical state root) live in memory-store-lib.ps1,
# so Test-MemoryStack.ps1 judges with the same answers this installer acts on. The lib only
# defines functions and constants at load.
. (Join-Path $RepoRoot 'scripts\windows\memory-store-lib.ps1')
$amsDefaultStateRoot = Join-Path $env:USERPROFILE '.claude\state\automemory'
$script:amsStoppedWatcher = $false
$amsStopForSwap = {
    $amsSr = Join-Path $StateDir 'automemory'
    $pick = Select-AmsStoreProcessesForStore -Processes (Get-AmsStoreProcesses) -ImagePaths @($amsStoreExe, ($amsStoreExe + '.prev')) `
        -StateRoot $amsSr -DefaultStateRoot $amsDefaultStateRoot -Owner ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
    if (@($pick.Unidentified).Count -gt 0) {
        Write-Host "    $(@($pick.Unidentified).Count) ams-store.exe process(es) seen but could not be identified (pid $(@($pick.Unidentified) -join ', ')) - not stopped; if one serves this store, end it and re-run" -ForegroundColor Yellow
    }
    if (@($pick.Selected).Count -eq 0) {
        if (@($pick.Unidentified).Count -eq 0) { Write-Host "    no running ams-store.exe serves this store" }
        return
    }
    $stop = Stop-AmsStoreProcessesForStore -Selected $pick.Selected -StateRoot $amsSr
    if (@($stop.Results | Where-Object { $_.Kind -eq 'watch' -and $_.Action -ne 'not-killed-identity' }).Count -gt 0) { $script:amsStoppedWatcher = $true }
    if ($stop.Forced) {
        # A killed process may have left a git lock behind; check every git dir in the store.
        $rec = Invoke-AmGitLockRecovery -StateRoot $amsSr -WaitForGrace -Trigger 'installer forced stop'
        foreach ($r in @($rec.removed)) { Write-Host "    removed stale git lock $r (no git process for that repo was alive)" -ForegroundColor Yellow }
        foreach ($k in @($rec.kept)) { Write-Host "    KEPT git lock $($k.path): $($k.reason)" -ForegroundColor Yellow }
        if (@($rec.removed).Count -eq 0 -and @($rec.kept).Count -eq 0) { Write-Host "    no git lock left behind in the store's git dirs" }
    }
}
Write-Host "==> [1s] Installing ams-store.exe ($amsStoreTag from the release assets of $ReleaseRepo)"
try {
    $amsInstall = Install-AmsStoreBinary -Tag $amsStoreTag -Asset $amsStoreAsset -Dest $amsStoreExe -ReleaseRepo $ReleaseRepo -BinaryPath $BinaryPath -BinarySums $BinarySums -BeforeSwap $amsStopForSwap
} catch {
    Write-Host "FATAL: ams-store.exe not installed: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "       aborting before the receipt and before hook registration (settings.json and the scheduled tasks are untouched)" -ForegroundColor Red
    exit 1
}

# ----------------------------------------------------------------------
# 1a. Write the operator receipt (v1.0 Phase 7A)
# ----------------------------------------------------------------------
# The single source of truth for the four operator-specific dimensions. R9-tracked
# deployed scripts (Test-MemoryStack.ps1, dream-consolidate.ps1) read this at
# runtime to resolve the operator-chosen repo location + distro + users WITHOUT
# hardcoding any developer path/handle. Written PII-free + BOM-free.
$receiptPath = Join-Path $ScriptsDir 'mem0-stack.config.psd1'
# Escape single-quotes in EVERY interpolated value (psd1 single-quoted strings),
# not just the repo path — defensive against any path/name containing a quote.
$eWslUser = $WslUser.Replace("'", "''")
$eWinUser = $WinUser.Replace("'", "''")
$eDistro  = $Distro.Replace("'", "''")
$eRole    = $Role.Replace("'", "''")
$eRepoWin = $RepoRootWin.Replace("'", "''")
$eRepoWsl = $RepoRootWsl.Replace("'", "''")
# ($eEvalWsl is escaped AFTER the inherit block below, so the receipt carries the resolved value.)
# --- EvalRootWsl: INHERIT, never silently revert (2026-07-24) -------------------------------
# Same rule as AuthorityUrl below, caught the same way: a plain re-run without -EvalRootWsl
# reset the receipt to '' — which silently turns the dream's retrieval-drift canary back into
# its graceful skip on a box that HAD it configured. Omitting the flag now inherits the prior
# receipt's value; only an explicit -EvalRootWsl (or a first install) changes it.
if (-not $EvalRootWsl -and (Test-Path $receiptPath)) {
    try {
        $prevEval = (Import-PowerShellDataFile $receiptPath).EvalRootWsl
        if ($prevEval) {
            $EvalRootWsl = $prevEval
            Write-Host "    EvalRootWsl inherited from the previous receipt: $EvalRootWsl"
        }
    } catch {}
}
# --- EvalRootWsl: FORM validation (2026-09-01) ----------------------------------------------
# This is a WSL path consumed inside `bash -c` by the dream's drift snapshot. Git Bash / MSYS
# path conversion rewrites a /mnt/... argument into 'C:/Program Files/Git/mnt/...' BEFORE pwsh
# ever sees it; this installer then wrote that to the receipt unchecked, the snapshot became
# `python C:/Program Files/...` (bash split at the space), and the drift guard died silently
# for 4 nights. Validate the RESOLVED value (explicit or inherited) so a poisoned receipt can
# neither be written nor survive a re-run.
if ($EvalRootWsl -and $EvalRootWsl -notmatch '^/[^:\\]*$') {
    throw ("-EvalRootWsl '$EvalRootWsl' is not an absolute WSL path (expected /mnt/... style, no drive colon or backslash). " +
           "If this command came from Git Bash / MSYS, its path conversion mangled the argument - " +
           "re-run with MSYS_NO_PATHCONV=1, or from PowerShell.")
}
$eEvalWsl = $EvalRootWsl.Replace("'", "''")

# --- authority resolution: INHERIT, never silently revert -----------------------------------
# A plain re-run (`2-windows-config.ps1 -WslUser x -Role replica`, no -AuthorityUrl) must not
# clobber a replica's authority back to loopback — that silently re-introduces the exact bug this
# whole mechanism exists to fix, and the operator gets no error, just writes queueing forever.
# Precedence: explicit -AuthorityUrl > the live ~/.mem0/authority-url > the previous receipt >
# loopback. Only a NEW install with no prior state lands on the loopback default.
$AuthorityUrl = $AuthorityUrl.Trim().TrimEnd('/')
if (-not $AuthorityUrl) {
    $prior = (wsl.exe -d $Distro -e bash -lc 'cat ~/.mem0/authority-url 2>/dev/null' 2>$null |
              Where-Object { "$_".Trim() -and -not "$_".Trim().StartsWith('#') } | Select-Object -First 1)
    if ("$prior".Trim()) {
        $AuthorityUrl = "$prior".Trim().TrimEnd('/')
        Write-Host "    memory authority inherited from ~/.mem0/authority-url: $AuthorityUrl"
    } elseif ((Test-Path $receiptPath) -and ($p = (Import-PowerShellDataFile $receiptPath).AuthorityUrl)) {
        $AuthorityUrl = "$p".Trim().TrimEnd('/')
        Write-Host "    memory authority inherited from the previous receipt: $AuthorityUrl"
    } else {
        $AuthorityUrl = 'http://127.0.0.1:18791'
    }
}
# Strict whitelist. This value is interpolated into a bash command below, so anything outside
# scheme://host[:port][/path] — quotes, semicolons, backticks, $ — is rejected outright rather
# than escaped-and-hoped. Reject BEFORE use, not after.
if ($AuthorityUrl -notmatch '^https?://[A-Za-z0-9._~-]+(:\d{1,5})?(/[A-Za-z0-9._~/-]*)?$') {
    throw "-AuthorityUrl '$AuthorityUrl' is not a plain http(s) URL (scheme://host[:port][/path]). Refusing: this value is passed to a shell."
}
# One-Brain guard. A replica pointed at its own loopback would, on the next outbox drain, replay
# queued writes INTO its disposable local store and ledger them as done — they are then lost on
# teardown. offline-watcher.ps1 guards its own authority choice for exactly this reason; this is
# the install-time half of the same rule. Fail loudly instead of installing a data-losing box.
if ($Role -eq 'replica' -and $AuthorityUrl -match '^https?://(127\.0\.0\.1|localhost|0\.0\.0\.0|\[::1\])(:|/|$)') {
    throw "-Role replica with a loopback authority ('$AuthorityUrl') violates the One-Brain Rule: queued writes would replay into this box's disposable store and be lost. Pass -AuthorityUrl http://<brain-host>:18791"
}
$eAuthorityUrl = $AuthorityUrl.Replace("'", "''")
# v1.23.1: an omitted -AuthoritySsh inherits the previous receipt's value (same rule as -AuthorityUrl)
if (-not $AuthoritySsh -and (Test-Path $receiptPath)) {
    try { $p = (Import-PowerShellDataFile $receiptPath).AuthoritySsh; if ($p) { $AuthoritySsh = "$p".Trim() } } catch {}
}
$eAuthoritySsh = $AuthoritySsh.Replace("'", "''")
# P4-1a: an omitted -HubHost inherits the previous receipt's value (same rule as -AuthoritySsh).
if (-not $HubHost -and (Test-Path $receiptPath)) {
    try { $p = (Import-PowerShellDataFile $receiptPath).HubHost; if ($p) { $HubHost = "$p".Trim(); Write-Host "    store hub inherited from the previous receipt: $HubHost" } } catch {}
}
# Strict form: a host name. It lands on hook command lines, in an ssh config and in a git URL,
# so anything that is not a host name is rejected outright rather than escaped-and-hoped.
if ($HubHost -and ($HubHost -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$')) { throw "-HubHost '$HubHost' is not a host name" }
$eHubHost   = $HubHost.Replace("'", "''")
$eAmsTag    = ([string]$amsInstall.Version).Replace("'", "''")
$eAmsSha    = [string]$amsInstall.Sha256
$eAmsSource = [string]$amsInstall.Source
# 1.43.0: preserve PromotionGateMode across reinstalls instead of silently reverting 'enforce' -> 'shadow'.
$promotionGateMode = 'shadow'
if (Test-Path $receiptPath) {
    try {
        $prevMode = [string](Import-PowerShellDataFile $receiptPath).PromotionGateMode
        if ($prevMode -in @('off', 'shadow', 'enforce')) { $promotionGateMode = $prevMode }
    } catch {}
}
$receipt = @"
@{
    WslUser     = '$eWslUser'
    WinUser     = '$eWinUser'
    Distro      = '$eDistro'
    # v1.16: one-brain role. 'brain' = write authority (dream/dedup tasks registered);
    # 'replica' = read-replica (nightly canonical-mutation tasks forbidden here).
    Role        = '$eRole'
    RepoRootWin = '$eRepoWin'
    RepoRootWsl = '$eRepoWsl'
    # Optional: checkout carrying eval/ (drift canaries). Empty -> RepoRootWsl fallback.
    EvalRootWsl = '$eEvalWsl'
    ApiKeyUnc   = '\\wsl.localhost\$eDistro\home\$eWslUser\.mem0\api-key'
    # 2026-07-20: memory authority this box talks to (mirrored into ~/.mem0/authority-url,
    # which is what the shim actually reads). Loopback on the brain; the brain's address
    # on a replica. Recorded here so verify/diagnostics can report it without guessing.
    AuthorityUrl = '$eAuthorityUrl'
    # v1.23.1: the brain's ssh alias for canonize forwarding (replicas; mirrors ~/.mem0/replica.env BRAIN_SSH)
    AuthoritySsh = '$eAuthoritySsh'
    # P4-1a: the store hub (MagicDNS name) the sync hooks and the resident watcher talk to; empty = no hub on this box.
    HubHost     = '$eHubHost'
    # P4-1a: the installed store binary - the version it reports (the release tag VERSION names), the sha256
    # the installer verified, and where it came from (release | release-cached | drop | drop-unverified).
    AmsStoreTag    = '$eAmsTag'
    AmsStoreSha256 = '$eAmsSha'
    AmsStoreSource = '$eAmsSource'
    # 4C autonomous-canonical-promotion gate (E/T4): off | shadow | enforce.
    # Ships 'shadow' (compute + log, never blocks). Flip to 'enforce' only after the
    # contradiction judge is calibrated (eval/promotion-gate/CALIBRATION.md). Reversible.
    PromotionGateMode = '$promotionGateMode'
}
"@
Write-StackFile $receiptPath $receipt
Write-Host "    receipt written: $receiptPath (WslUser=$WslUser WinUser=$WinUser Distro=$Distro Role=$Role)"

# --- per-host memory authority (2026-07-20) ------------------------------------------------
# The shim + replay-ops read ~/.mem0/authority-url INSIDE WSL (env MEM0_URL still wins if set).
# Written unconditionally so every box states its authority explicitly instead of relying on a
# default — on the brain that is loopback, on a replica it is the brain's address. Idempotent.
# Fail-soft: a bad write must not abort an otherwise-good install (verify reports it instead).
try {
    # $AuthorityUrl passed the strict scheme://host[:port][/path] whitelist at resolution time
    # (quotes/semicolons/backticks/$ are rejected there, not escaped here), so single-quoting
    # it for bash cannot be broken out of. Belt-and-braces: escape any quote anyway.
    $bAuthorityUrl = $AuthorityUrl.Replace("'", "'\''")
    $authCmd = "mkdir -p ~/.mem0 && printf '%s\n' '$bAuthorityUrl' > ~/.mem0/authority-url && chmod 600 ~/.mem0/authority-url"
    wsl.exe -d $Distro -e bash -lc $authCmd 2>&1 | Out-Null
    # The role is written beside it so WSL-side code can enforce the One-Brain Rule without
    # reaching back into the Windows receipt (replay-ops.py refuses to drain a replica's
    # outbox into a loopback authority — see its _refuse_local_authority guard).
    $bRole = $Role.Replace("'", "'\''")
    wsl.exe -d $Distro -e bash -lc "printf '%s\n' '$bRole' > ~/.mem0/role && chmod 600 ~/.mem0/role" 2>&1 | Out-Null
    # v1.23 P2-3 (spec §7 defect 1): the Windows hooks read the SAME per-host files from the
    # Windows side (%USERPROFILE%\.mem0\authority-url + role) — mirrors of the WSL files, written
    # together. Before this, $env:MEM0_URL was the hooks' only source and nothing ever set it.
    $winMem0 = Join-Path $env:USERPROFILE '.mem0'
    New-Item -ItemType Directory -Force -Path $winMem0 | Out-Null
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText((Join-Path $winMem0 'authority-url'), "$AuthorityUrl`n", $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $winMem0 'role'), "$Role`n", $utf8NoBom)
    Write-Host "    memory authority (Windows side): $AuthorityUrl (~\.mem0\authority-url, role $Role)"
    # v1.23.2: a user-scope MEM0_URL naming loopback is the residue of the pre-v1.23 offline
    # watcher, which rewrote that variable to the local replica. On a replica it is the second
    # fallback of every hook resolver and it names the disposable store — remove it and say so.
    # A remote value is an operator's choice and stays.
    if ($Role -eq 'replica') {
        $staleUrl = [Environment]::GetEnvironmentVariable('MEM0_URL', 'User')
        if ($staleUrl -and $staleUrl -match '^https?://(127\.0\.0\.1|localhost|0\.0\.0\.0|\[::1\])(:|/|$)') {
            [Environment]::SetEnvironmentVariable('MEM0_URL', $null, 'User')
            Write-Host "    removed stale user-scope MEM0_URL=$staleUrl (loopback on a replica; the hooks read ~\.mem0\authority-url)"
        }
    }
    if ($Role -eq 'replica' -and $AuthoritySsh) {
        if ($AuthoritySsh -notmatch '^[A-Za-z0-9._-]{1,64}$') { throw "-AuthoritySsh '$AuthoritySsh' is not a plain ssh alias" }
        # single-quoted PowerShell string: '' is a literal quote; the alias passed the whitelist above
        $sshCmd = 'touch ~/.mem0/replica.env && { grep -v ''^BRAIN_SSH='' ~/.mem0/replica.env; printf "BRAIN_SSH=''%s''\n" ''' + $AuthoritySsh + '''; } > ~/.mem0/replica.env.tmp && mv ~/.mem0/replica.env.tmp ~/.mem0/replica.env && chmod 600 ~/.mem0/replica.env'
        wsl.exe -d $Distro -e bash -lc $sshCmd 2>&1 | Out-Null
        $sshBack = (wsl.exe -d $Distro -e bash -lc 'sed -n "s/^BRAIN_SSH=''\(.*\)''$/\1/p" ~/.mem0/replica.env' 2>$null | Where-Object { "$_".Trim() } | Select-Object -First 1)
        if ("$sshBack".Trim() -eq $AuthoritySsh) { Write-Host "    canonize forwarding: BRAIN_SSH='$AuthoritySsh' (~/.mem0/replica.env)" }
        else { Write-Host "    WARN: replica.env BRAIN_SSH readback mismatch (wrote '$AuthoritySsh', read '$sshBack')" -ForegroundColor Yellow }
    }
    $authBack = (wsl.exe -d $Distro -e bash -lc 'cat ~/.mem0/authority-url 2>/dev/null' 2>$null | Where-Object { "$_".Trim() } | Select-Object -First 1)
    if ("$authBack".Trim() -eq $AuthorityUrl) {
        Write-Host "    memory authority: $AuthorityUrl (~/.mem0/authority-url)"
    } else {
        Write-Host "    WARN: authority-url readback mismatch (wrote '$AuthorityUrl', read '$authBack')" -ForegroundColor Yellow
    }
} catch {
    Write-Host "    WARN: could not write ~/.mem0/authority-url: $($_.Exception.Message)" -ForegroundColor Yellow
}

# H12: added user-prompt-extract.ps1 and pre-tool-check.ps1 for v0.17 Phase 0 hooks
# AMS-16 (2026-08-09): pre-tool-check.ps1 RETIRED by operator decision (see the
# retired-hook strip below) — removed from the list, and the deployed copy is
# deleted on re-run because this copy loop is add-only.
# v0.19 M13: added user-prompt-lib.ps1 — user-prompt-extract.ps1 dot-sources it;
# deploying the extractor without the lib silently disables Phase 0.B/0.D.
# v0.20 Final (adversarial-review HIGH, A.5/A.6 parity): added the resident
# daemon (mem0-hook-daemon.ps1), its SessionStart launcher
# (mem0-hook-daemon-spawn.ps1), the compiled-client source
# (mem0-hook-client.cs), the smoke-gated builder (build-hook-client.ps1 — also
# enables the SessionStart exe self-heal on a repo-less restore), and
# Test-MemoryStack.ps1 — every file Test-MemoryStack R9 hash-tracks must be
# deployed here or a clean install self-reports DEGRADED on day one
# (InstallerParity.Tests.ps1 pins $winScripts ⊇ R9 $hookNames).
# v0.27.1 R5: added codex-shim.ps1 (the Windows-resident Codex HTTP shim that lets
# WSL-side python — the mem0 write-gate + contradiction-sweep — reach Codex over
# loopback HTTP) and its flag-gated SessionStart launcher codex-shim-spawn.ps1. Both
# are R9 hash-tracked (Test-MemoryStack $hookNames), so they MUST be deployed here.
# Step 3: added dream-catchup.ps1 (debt-based missed-run catch-up, SessionStart-spawned) and
# memory-index-refresh.ps1 (standalone MEMORY.md index refresh decoupled from the dream) — both
# spawn detached from SessionStart. Not R9 hash-tracked (they are not hot-path clients), so this
# stays a superset of $hookNames (InstallerParity holds).
# 2026-08-26: auto-memory maintenance (System A - the harness's own per-workspace
# ~/.claude/projects/<ws>/memory/ stores, distinct from the mem0 corpus). memory-store-lib.ps1
# is the shared primitive library; memory-lint.ps1 is the read-only SessionStart child
# (spawned by memory-maintenance-spawn.ps1); memory-compact.ps1 is the nightly task registered
# in section 5c. None are R9 hash-tracked.
$winScripts = @('memory-common.ps1', 'l1a-extract.ps1', 'dream-consolidate.ps1', 'dream-catchup.ps1', 'memory-index-refresh.ps1', 'wiki-index-catchup.ps1', 'learn-rules-drain.ps1', 'memory-maintenance-spawn.ps1', 'memory-store-lib.ps1', 'memory-lint.ps1', 'memory-compact.ps1', 'codex-usage-report.ps1', 'memory-index-write-gate.ps1', 'autopromote-lib.ps1', 'stop-extract.ps1', 'sessionstart-capture.ps1', 'user-prompt-extract.ps1', 'user-prompt-lib.ps1', 'mem0-hook-daemon.ps1', 'mem0-hook-daemon-spawn.ps1', 'mem0-hook-client.cs', 'build-hook-client.ps1', 'Test-MemoryStack.ps1', 'codex-shim.ps1', 'codex-shim-spawn.ps1', 'run-hidden.vbs')
# AMS-16: the copy loop is add-only, so a retired script must be deleted
# explicitly or it lingers deployed forever (the AMS-50 orphan class).
foreach ($retired in @('pre-tool-check.ps1')) {
    $p = Join-Path $ScriptsDir $retired
    if (Test-Path -LiteralPath $p) {
        Remove-Item -LiteralPath $p -Force
        Write-Host "    removed retired script: $retired" -ForegroundColor Yellow
    }
}
foreach ($s in $winScripts) {
    $src = Join-Path $RepoRoot "scripts\windows\$s"
    $dst = Join-Path $ScriptsDir $s
    if (-not (Test-Path -LiteralPath $src)) { Write-Host "    WARN: $src not found" -ForegroundColor Yellow; continue }
    Copy-Item -LiteralPath $src -Destination $dst -Force
    # v1.0 Phase 7A: resolve operator sentinels (+ legacy raw handle). Byte-identical
    # R9 scripts carry NO token -> the conditional skips them -> bytes preserved.
    $raw = Get-Content -LiteralPath $dst -Raw
    if ($raw -match '__WSL_USER__|__WIN_USER__|__WSL_DISTRO__') {
        Write-StackFile $dst (Resolve-StackTokens $raw)
    }
    Write-Host "    installed: $s"
}

# v0.21 Phase C (review L-hygiene): storage-cap-check.sh dropped from
# $wslScripts — the scripts/wsl/ copy was RETIRED in v0.14 (divergent v0.12
# dead code; the canonical SessionStart storage-caps script is
# claude-config/storage-cap-check.sh). Listing it here deployed nothing (WARN:
# not found) yet still registered a SessionStart hook pointing at the missing
# deployed file. It is now deployed from claude-config\ in the dedicated block
# below so the SessionStart cap-check stays wired (matching the live box).
# replay-ops.py rides along (2026-07-20): the shim drains the outbox at startup by spawning its
# SIBLING replay-ops.py, so the drainer must live in the same deployed directory as the shim.
$wslScripts = @('mem0-mcp-shim.py', 'l10-audit.py', 'replay-ops.py')
foreach ($s in $wslScripts) {
    $src = Join-Path $RepoRoot "scripts\wsl\$s"
    $dst = Join-Path $ScriptsDir $s
    if (-not (Test-Path -LiteralPath $src)) { Write-Host "    WARN: $src not found" -ForegroundColor Yellow; continue }
    Copy-Item -LiteralPath $src -Destination $dst -Force
    # v1.0 Phase 7A: resolve operator sentinels (mem0 tenant + UNC paths) + legacy handle.
    $raw = Get-Content -LiteralPath $dst -Raw
    if ($raw -match '__WSL_USER__|__WIN_USER__|__WSL_DISTRO__') {
        Write-StackFile $dst (Resolve-StackTokens $raw)
    }
    Write-Host "    installed: $s"
}

# Canonical SessionStart storage-caps script (claude-config/, NOT the retired
# scripts/wsl/ copy). Deployed beside the others so $bashCapCheck below resolves.
$capCheckSrc = Join-Path $RepoRoot 'claude-config\storage-cap-check.sh'
$capCheckDst = Join-Path $ScriptsDir 'storage-cap-check.sh'
if (Test-Path -LiteralPath $capCheckSrc) {
    Copy-Item -LiteralPath $capCheckSrc -Destination $capCheckDst -Force
    # v1.0 Phase 7A: bash file — BOM-safe write is mandatory (a BOM before the shebang breaks it).
    $raw = Get-Content -LiteralPath $capCheckDst -Raw
    if ($raw -match '__WSL_USER__|__WIN_USER__|__WSL_DISTRO__') {
        Write-StackFile $capCheckDst (Resolve-StackTokens $raw)
    }
    Write-Host "    installed: storage-cap-check.sh (from claude-config)"
} else {
    Write-Host "    WARN: $capCheckSrc not found" -ForegroundColor Yellow
}

# 2026-08-26: the auto-memory INDEX write-time lint (PostToolUse Write|Edit). The harness
# itself warns when a workspace index passes its 200-line injection cap, but nothing checks
# BYTES PER LINE - and that is what fills the 25,000-byte per-file sync limit (a live store hit
# 96% of the byte cap at 64% of the line cap). This hook tells the agent in the same turn, so
# the bloat is fixed at the source instead of being compacted forever by the nightly job.
$idxLintSrc = Join-Path $RepoRoot 'claude-config\memory-index-write-lint.sh'
$idxLintDst = Join-Path $ScriptsDir 'memory-index-write-lint.sh'
if (Test-Path -LiteralPath $idxLintSrc) {
    Copy-Item -LiteralPath $idxLintSrc -Destination $idxLintDst -Force
    # bash file - BOM-safe write is mandatory (a BOM before the shebang breaks it).
    $raw = Get-Content -LiteralPath $idxLintDst -Raw
    if ($raw -match '__WSL_USER__|__WIN_USER__|__WSL_DISTRO__') {
        Write-StackFile $idxLintDst (Resolve-StackTokens $raw)
    }
    Write-Host "    installed: memory-index-write-lint.sh (from claude-config)"
} else {
    Write-Host "    WARN: $idxLintSrc not found" -ForegroundColor Yellow
}

# WP-8: the session-side wiki index refresh driver, run by wiki-index-catchup.ps1 (SessionStart,
# replica PCs) and by hand after an ingest. Operator-neutral: the vault directory comes from
# WIKI_VAULT or ~\.mem0\wiki-vault, never from this file. bash file - BOM-safe write.
$wikiRefreshSrc = Join-Path $RepoRoot 'claude-config\wiki-index-refresh.sh'
$wikiRefreshDst = Join-Path $ScriptsDir 'wiki-index-refresh.sh'
if (Test-Path -LiteralPath $wikiRefreshSrc) {
    Install-AmsWikiRefreshDriver -Src $wikiRefreshSrc -Dst $wikiRefreshDst | Out-Null
} else {
    Write-Host "    WARN: $wikiRefreshSrc not found" -ForegroundColor Yellow
}

# B1 (2026-06-28): SessionStart durable/evidence bundle enrichment helper, invoked by
# storage-cap-check.sh as $SDIR_B1/sessionstart_bundle.py. MUST be deployed BESIDE that script
# or the B1 enrichment silently no-ops. No sentinel substitution (the .py reads $HOME at runtime,
# stdlib-only) so the deployed copy stays byte-identical to the repo copy.
$ssBundleSrc = Join-Path $RepoRoot 'claude-config\sessionstart_bundle.py'
$ssBundleDst = Join-Path $ScriptsDir 'sessionstart_bundle.py'
if (Test-Path -LiteralPath $ssBundleSrc) {
    Copy-Item -LiteralPath $ssBundleSrc -Destination $ssBundleDst -Force
    Write-Host "    installed: sessionstart_bundle.py (from claude-config)"
} else {
    Write-Host "    WARN: $ssBundleSrc not found" -ForegroundColor Yellow
}

# B1 Phase 2 (2026-06-28): PreCompact conversation-query capture helper (WSL python). Tails the
# transcript at PreCompact and stashes a redacted query marker the post-compact SessionStart helper
# consumes. Deployed beside the others; stdlib-only, no sentinel substitution.
$pcCaptureSrc = Join-Path $RepoRoot 'claude-config\precompact_capture.py'
$pcCaptureDst = Join-Path $ScriptsDir 'precompact_capture.py'
if (Test-Path -LiteralPath $pcCaptureSrc) {
    Copy-Item -LiteralPath $pcCaptureSrc -Destination $pcCaptureDst -Force
    Write-Host "    installed: precompact_capture.py (from claude-config)"
} else {
    Write-Host "    WARN: $pcCaptureSrc not found" -ForegroundColor Yellow
}

# v0.22 Pillar 2 (D4): model-tier policy read at runtime by the hook lib
# (Resolve-ModelTier / Get-SessionTier) and the SessionStart spawn launcher.
# Deployed beside the lib in ScriptsDir so $PSScriptRoot\model-tiers.json
# resolves. No sentinel substitution (the JSON has no path/tenant tokens) so the
# deployed copy stays byte-identical to the repo copy — R9 SHA256-tracks it.
$modelTiersSrc = Join-Path $RepoRoot 'claude-config\model-tiers.json'
$modelTiersDst = Join-Path $ScriptsDir 'model-tiers.json'
if (Test-Path -LiteralPath $modelTiersSrc) {
    Copy-Item -LiteralPath $modelTiersSrc -Destination $modelTiersDst -Force
    Write-Host "    installed: model-tiers.json (from claude-config)"
} else {
    Write-Host "    WARN: $modelTiersSrc not found" -ForegroundColor Yellow
}

# v1.0 Phase 7B: operator brand-routing rules. DEPLOY-IF-MISSING so an operator's
# customized brand map survives re-installs (the shipped default is neutral —
# ai-ecosystem only; operators add their own projects). Read by the hook lib's
# Get-StackBrandRules + storage-cap-check.sh.
# Operator-neutral-at-rest: claude-config/brands.json is GITIGNORED (it is the
# operator's private project map). A fresh clone therefore has only the tracked
# template brands.example.json — deploy that when no local brands.json exists.
$brandsSrc = Join-Path $RepoRoot 'claude-config\brands.json'
if (-not (Test-Path -LiteralPath $brandsSrc)) {
    $brandsSrc = Join-Path $RepoRoot 'claude-config\brands.example.json'
}
$brandsDst = Join-Path $ScriptsDir 'brands.json'
if (-not (Test-Path -LiteralPath $brandsDst)) {
    if (Test-Path -LiteralPath $brandsSrc) {
        Copy-Item -LiteralPath $brandsSrc -Destination $brandsDst -Force
        Write-Host "    installed: brands.json (from $(Split-Path -Leaf $brandsSrc) — edit ~/.claude/scripts/brands.json or keep a local claude-config/brands.json to add your projects)"
    } else {
        Write-Host "    WARN: $brandsSrc not found" -ForegroundColor Yellow
    }
} else {
    Write-Host "    brands.json present — keeping your customized brand rules"
}

# ----------------------------------------------------------------------
# 1b. Build + install the compiled UserPromptSubmit client (v0.20 A.6)
# ----------------------------------------------------------------------
# v0.20 Final (adversarial-review HIGH): the production UserPromptSubmit
# registration is the compiled exe, not the PS wrapper. build-hook-client.ps1
# refreshes the deployed .cs, compiles with the always-present framework csc,
# SMOKE-GATES the candidate, and installs it. A failed build aborts the install
# BEFORE hook registration so settings.json never points at a missing exe.
Write-Host "==> [1b] Building mem0-hook-client.exe (smoke-gated)"
& (Join-Path $RepoRoot 'scripts\windows\build-hook-client.ps1')
if ($LASTEXITCODE -ne 0) {
    Write-Host "FATAL: build-hook-client.ps1 failed (exit $LASTEXITCODE) - aborting before hook registration; settings.json untouched" -ForegroundColor Red
    exit 1
}

# ----------------------------------------------------------------------
# 1c. Store hub transport (P4-1a, session-7 plan Q-E)
# ----------------------------------------------------------------------
# Everything the P3-4 seed did by hand on the first PC, done by the installer for every PC: an
# ssh Match block for the hub user (the remote policy pins the user@MagicDNS URL form, and ssh
# has no other way to bind that user to the hub's identity file), the hub's host key seeded
# into the binary's own known_hosts (the hardened GIT_SSH_COMMAND pins
# UserKnownHostsFile=<state>/known_hosts with StrictHostKeyChecking=yes, so an unseeded PC
# fails every sync), a history repo whose branch is `main` and whose one remote is `hub`.
# The sync hooks are registered ONLY when this block proves the path (identity key present,
# host key seeded): a strict-checking failure at SessionStart is silent by contract, so the
# refusal has to be loud here instead.
$amsStateRoot  = Join-Path $StateDir 'automemory'
$amsHistoryDir = Join-Path $amsStateRoot 'history.git'
$amsProjects   = Join-Path $ClaudeDir 'projects'
# The hub-path predicate (Get-AmHubPathGaps) comes from memory-store-lib.ps1, dot-sourced
# before step 1s (Test-MemoryStack.ps1 judges the retired compactor with the same answer).
$amsSshDir     = Join-Path $env:USERPROFILE '.ssh'
$amsHubUser    = $script:AmHubUser
$amsHubRepo    = 'ams-store.git'

function Set-AmsHubSshConfig {
    # Idempotent Match block between two marker lines in ~/.ssh/config; the rest of the file is
    # preserved byte for byte. Returns $true when the file changed.
    param([string]$ConfigPath, [string]$HubHost, [string]$HubUser, [string]$IdentityFile)
    $begin = '# >>> ams-store hub (managed by 2-windows-config.ps1)'
    $end   = '# <<< ams-store hub'
    $block = @($begin, "Match host $HubHost user $HubUser", "    IdentityFile $IdentityFile", '    IdentitiesOnly yes', $end) -join "`n"
    $existing = if (Test-Path -LiteralPath $ConfigPath) { Get-Content -LiteralPath $ConfigPath -Raw } else { '' }
    if ($null -eq $existing) { $existing = '' }
    $pattern = '(?ms)^' + [regex]::Escape($begin) + '.*?^' + [regex]::Escape($end) + '[ \t]*'
    $m = [regex]::Match($existing, $pattern)
    if ($m.Success) {
        $updated = $existing.Substring(0, $m.Index) + $block + $existing.Substring($m.Index + $m.Length)
    } else {
        $sep = if (-not $existing) { '' } elseif ($existing.EndsWith("`n")) { "`n" } else { "`n`n" }
        $updated = $existing + $sep + $block + "`n"
    }
    if ($updated -eq $existing) { return $false }
    $dir = Split-Path -Parent $ConfigPath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($ConfigPath, $updated, [System.Text.UTF8Encoding]::new($false))
    return $true
}

function Initialize-AmsKnownHosts {
    # Seeds <state>/known_hosts with the hub's host-key lines from the user's known_hosts
    # (`ssh-keygen -F`), overwriting the state copy so a rotated key converges. Returns the
    # number of key lines seeded; 0 = the user has never accepted the hub's host key.
    param([string]$HubHost, [string]$UserKnownHosts, [string]$StateKnownHosts)
    $lines = @(Get-AmHubHostKeyLines -HubHost $HubHost -UserKnownHosts $UserKnownHosts)
    if ($lines.Count -eq 0) { return 0 }
    $dir = Split-Path -Parent $StateKnownHosts
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($StateKnownHosts, (($lines -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))
    return $lines.Count
}

function Initialize-AmsHistoryRemote {
    # The history repo the binary keeps (git dir under the state root, work tree = the projects
    # root, blueprint §1.4): create it on `main` when absent (the same `git init -b main` the
    # binary's own Initialize runs; the binary pins the config on its first pass), rename a
    # pre-binary `master` to `main`, and make `hub` its one remote at the user@MagicDNS URL the
    # remote policy accepts (blueprint §5.4). Returns the remote URL.
    param([string]$GitDir, [string]$WorkTree, [string]$HubHost, [string]$HubUser, [string]$HubRepo)
    $ErrorActionPreference = 'Continue'; $PSNativeCommandUseErrorActionPreference = $false
    $g = @('--git-dir', $GitDir, '--work-tree', $WorkTree)
    if (-not (Test-Path -LiteralPath (Join-Path $GitDir 'HEAD'))) {
        if (-not (Test-Path -LiteralPath $WorkTree)) { New-Item -ItemType Directory -Path $WorkTree -Force | Out-Null }
        & git @g init -q -b main
        if ($LASTEXITCODE -ne 0) { throw "git init failed for $GitDir (exit $LASTEXITCODE)" }
        Write-Host "    history repo: created at $GitDir (branch main)"
    }
    $branch = (& git @g symbolic-ref --short HEAD 2>$null | Out-String).Trim()
    if ($branch -eq 'master') {
        & git @g rev-parse --verify -q HEAD 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { & git @g branch -m master main | Out-Null } else { & git @g symbolic-ref HEAD refs/heads/main | Out-Null }
        Write-Host "    history repo: branch renamed master -> main"
    }
    $want = $HubUser + '@' + $HubHost + ':' + $HubRepo
    # Exactly one remote, named hub (blueprint §5.4): any other remote makes every sync refuse
    # with exit 3 at each session boundary, where nothing is watching. Converge loudly here.
    foreach ($r in @((& git @g remote 2>$null) | Where-Object { $_ -and "$_".Trim() -and "$_".Trim() -ne 'hub' })) {
        & git @g remote remove "$r".Trim() | Out-Null
        Write-Host "    history repo: removed remote '$("$r".Trim())' (the remote policy allows only hub)" -ForegroundColor Yellow
    }
    $have = (& git @g remote get-url hub 2>$null | Out-String).Trim()
    if (-not $have) { & git @g remote add hub $want | Out-Null; Write-Host "    history repo: remote hub added ($want)" }
    elseif ($have -ne $want) { & git @g remote set-url hub $want | Out-Null; Write-Host "    history repo: remote hub $have -> $want" }
    return $want
}

$amsSyncReady = $false
$amsHubUrl = ''
if (-not $HubHost) {
    Write-Host "==> [1c] No -HubHost: the store gate runs locally only; sync hooks and the watcher are NOT registered" -ForegroundColor Yellow
} else {
    Write-Host "==> [1c] Store hub transport for $amsHubUser@$HubHost"
    if (Set-AmsHubSshConfig -ConfigPath (Join-Path $amsSshDir 'config') -HubHost $HubHost -HubUser $amsHubUser -IdentityFile '~/.ssh/id_ed25519_ams_hub') {
        Write-Host "    ssh config: Match block written"
    } else {
        Write-Host "    ssh config: Match block current"
    }
    $seeded = Initialize-AmsKnownHosts -HubHost $HubHost -UserKnownHosts (Join-Path $amsSshDir 'known_hosts') -StateKnownHosts (Join-Path $amsStateRoot 'known_hosts')
    # THE hub-path predicate, shared with Test-MemoryStack.ps1 R2c (memory-store-lib.ps1).
    $missing = @(Get-AmHubPathGaps -HubHost $HubHost -SshDir $amsSshDir)
    if ($missing.Count -gt 0) {
        Write-Host "    REFUSED: sync hooks and the watcher are NOT registered on this box:" -ForegroundColor Red
        foreach ($m in $missing) { Write-Host "      - $m" -ForegroundColor Red }
    } else {
        Write-Host "    known_hosts: $seeded line(s) seeded into $amsStateRoot\known_hosts"
        $amsHubUrl = Initialize-AmsHistoryRemote -GitDir $amsHistoryDir -WorkTree $amsProjects -HubHost $HubHost -HubUser $amsHubUser -HubRepo $amsHubRepo
        $amsSyncReady = $true
    }
}
# 1.31.3: a watcher stopped for the binary swap (step 1s) is started again from the NEW image,
# exactly as memory-maintenance-spawn.ps1 starts it at SessionStart (hidden, same arguments).
# It exits by itself when no session is live, so this costs nothing on an idle box.
if ($script:amsStoppedWatcher) {
    if ($amsSyncReady) {
        try {
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            # 1.38.1: a detached child starts in the user profile, never in the cwd it would inherit from
            # the session whose hook launched it (a resident child pinned that folder, so a worktree there
            # could not be removed).
            $psi.WorkingDirectory = [Environment]::GetFolderPath('UserProfile')
            $psi.FileName = $amsStoreExe
            $psi.Arguments = 'sync --watch --hub-host ' + $HubHost
            $psi.UseShellExecute = $true
            $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
            $wp = [System.Diagnostics.Process]::Start($psi)
            $alive = Confirm-AmsWatcherAlive -Process $wp -RefusedLog (Join-Path $amsStateRoot 'watch-refused.log')
            $fg = if ($alive.Alive) { 'Gray' } else { 'Yellow' }
            Write-Host "    $($alive.Message)" -ForegroundColor $fg
            $wp.Dispose()
        } catch { Write-Host "    watcher not restarted ($($_.Exception.Message)); it starts at the next SessionStart" -ForegroundColor Yellow }
    } else {
        Write-Host "    the stopped watcher is not restarted here (hub path not proven); it starts at the next SessionStart once the path is proven" -ForegroundColor Yellow
    }
}

# ----------------------------------------------------------------------
# 1d. Retire the nightly compactor task and the catch-up spawn (P4-1a, plan Q-A)
# ----------------------------------------------------------------------
# Ordered on purpose: the binary is installed (1s) and the hub path proven (1c) BEFORE the
# PowerShell compactor's task goes, and the task goes BEFORE the watcher spawner is registered
# (section 2), so at no point are two writers racing for the same stores and at no point is a
# store ungated - the previous PostToolUse registration stands until section 2 replaces it.
# The catch-up spawn left memory-maintenance-spawn.ps1 in the same change (the deployed copy
# was refreshed in section 1). A box WITHOUT a proven hub path keeps its legacy nightly: the
# gate's floor keeps the index under the caps either way, but the judge's SHORTEN/MIGRATE
# decisions come from the hub only, and a store with no judge at all only ever shrinks by
# truncation. `ams-store` takes the legacy mutex (Local\ams-memory-compact, decision Q9)
# beside its own, so the two never run against one store at once while both exist.
$compactTaskName = 'ClaudeCode-MemoryCompactor-5am'
if ($amsSyncReady) {
    if (Get-ScheduledTask -TaskName $compactTaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $compactTaskName -Confirm:$false
        Write-Host "==> [1d] Removed the nightly PowerShell compactor task ($compactTaskName): ams-store gate + sync + the hub judge replace it" -ForegroundColor Yellow
    } else {
        Write-Host "==> [1d] Nightly PowerShell compactor task absent (already retired)"
    }
} else {
    Write-Host "==> [1d] Hub path not proven: the legacy compactor task is KEPT ($compactTaskName)" -ForegroundColor Yellow
}

# ----------------------------------------------------------------------
# 2. Patch ~/.claude/settings.json with hooks
# ----------------------------------------------------------------------
Write-Host "==> [2] Registering hooks in settings.json"
$settingsPath = Join-Path $ClaudeDir 'settings.json'
Backup-File $settingsPath

$settings = if (Test-Path -LiteralPath $settingsPath) {
    Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
} else {
    [ordered]@{}
}

# Add hooks property if missing - using a hashtable so PS can mutate it
$hooks = if ($settings.PSObject.Properties['hooks']) { $settings.hooks } else { New-Object PSCustomObject }

# 2026-06-25: prefer PowerShell 7 (pwsh) for ALL stack invocations (hooks + the nightly dream task).
# Windows PowerShell 5.1 has quirks that silently broke the dream under Task Scheduler — empty
# $LASTEXITCODE across the wsl.exe boundary, lost codex token counts, and the autopromote phase
# dying mid-loop on a gate BLOCK (verified 2026-06-25: identical run completes end-to-end under
# pwsh). pwsh 7 runs the same 5.1-clean scripts correctly. Resolve a concrete pwsh path; fall back
# to powershell.exe ONLY if pwsh is genuinely absent. $psRunner = bare path (for -Execute);
# $psQuoted = path quoted for embedding in a hook command STRING.
#
# NEVER BAKE A VERSION-STAMPED PATH (2026-07-21). `Get-Command pwsh.exe` on a Store-installed
# PowerShell resolves to C:\Program Files\WindowsApps\Microsoft.PowerShell_<VERSION>_x64__...\pwsh.exe.
# Windows replaces that directory wholesale on every PowerShell update, so the path this installer
# recorded silently ceases to exist. It was resolved first here, which is how the 2026-07-13 install
# pinned SIX hooks to ...PowerShell_7.6.3.0..., and when 7.6.4.0 replaced it every one of them
# stopped executing with no error anywhere — a hook whose executable is missing simply never runs.
# That killed episodic capture for 8 days (Stop), plus PreToolUse and three SessionStart spawns.
# Version-independent locations are therefore tried FIRST, and a versioned WindowsApps path is
# rejected outright rather than recorded.
$psRunner = 'powershell.exe'   # System32 — always present, never moves between versions
foreach ($cand in @(
    (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'),              # MSI install: stable across updates
    (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe'),     # App Execution Alias: unversioned name
    (Get-Command pwsh.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source)
)) {
    if (-not $cand) { continue }
    # Reject the version-stamped Store path even though it exists TODAY — it is a time bomb.
    if ($cand -match 'WindowsApps\\Microsoft\.PowerShell_[0-9][0-9.]*_') { continue }
    if (Test-Path $cand) { $psRunner = $cand; break }
}
$psQuoted = if ($psRunner -match '\s') { '"' + $psRunner + '"' } else { $psRunner }
Write-Host "    PowerShell runner (dream task): $psRunner"

# HOOK COMMANDS ARE EXECUTED THROUGH GIT BASH — THEY MUST BE BASH-SAFE (2026-07-22).
# Claude Code on this platform runs hook command STRINGS through Git Bash, where an unquoted
# backslash is an escape character. A command like
#     C:\Users\<user>\...\pwsh.exe -File C:\Users\<user>\.claude\scripts\stop-extract.ps1
# is stripped to `C:Users<user>...pwsh.exe` (exit 127, command not found) — the hook dies
# instantly and silently on EVERY event. This was the second, independent killer of the
# episodic-capture outage: after the version-pinned launcher was fixed, the backslashed
# command form still failed in the bash layer. The pre-2026-07-13 form worked precisely
# because it was `powershell.exe` (bare, PATH-resolved — nothing to strip) with a
# forward-slash -File path.
#
# Rules for anything placed in a hook "command" string:
#   - launcher: bare `powershell.exe` (PATH-resolved; System32, version-independent). The
#     dispatcher scripts are 5.1-clean by contract (PS51Compat gate) and each spawns its
#     real worker under pwsh 7 itself, so 5.1 quirks never touch the work.
#   - script path: FORWARD slashes, DOUBLE-quoted (double quotes are quoting in both bash
#     and cmd, and protect usernames containing spaces).
# $psQuoted/$psRunner remain for the SCHEDULED TASK actions below — Task Scheduler does not
# go through bash, and the dream genuinely needs pwsh 7 (documented 5.1 breakage).
$hookScriptsFwd = 'C:/Users/' + $env:USERNAME + '/.claude/scripts'
function New-HookCommand {
    param([string]$ScriptName)
    return 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + $hookScriptsFwd + '/' + $ScriptName + '"'
}

function New-HookExeCommand {
    # A hook that invokes an EXE directly still goes through the Git Bash layer, so it needs
    # the same forward-slash + double-quoted treatment as New-HookCommand above. It does NOT
    # get the powershell.exe prefix — the exe is the program.
    #
    # WHY THIS EXISTS (2026-07-24): the 2026-07-22 bash-safe pass converted the five .ps1 hook
    # commands and MISSED this one, because it is the only hook whose command is a bare exe
    # path. It stayed on the raw backslash form and was destroyed by bash on every prompt:
    #   /usr/bin/bash: line 1: C:Users<user>.claudescriptsmem0-hook-client.exe: command not found
    # exit 127, silently, ~1000 times. Memory injection (Phase 0.A/0.D) reached no prompt.
    #
    # It hid so long because the SIBLING hook on the same event kept working and made the event
    # look healthy: hooks registered with an `args` array are exec'd directly by Claude Code
    # with no shell, so backslashes there are harmless. Only a hook with NO `args` is passed to
    # bash as a command string. Never register a bare Windows path as a hook command.
    param([string]$ExeName)
    return '"' + $hookScriptsFwd + '/' + $ExeName + '"'
}

$psDispatcher = New-HookCommand 'stop-extract.ps1'
# v1.16 (2026-07-17 remediation §6.1.5): emit DISTRO-AGNOSTIC hook commands (no `-d`)
# when the AMS distro IS the box's WSL default — `wsl.exe` with no `-d` reaches it, and the
# resulting settings.json stays portable across machines whose default distros differ (a
# shared/synced settings.json with a hardcoded `-d <distro>` breaks every other box).
# Only a NON-default AMS distro needs the explicit `-d` for correctness. The probe asks the
# default distro its own name — the exact semantic "what does the no-`-d` form reach?".
# Non-login bash (-c, not -lc): WSL_DISTRO_NAME is process env so no profile is needed, and a
# profile that prints to stdout can't pollute the probe. Take the LAST non-empty line for the
# same reason (v1.16 review finding 4).
$defaultDistro = ''
try { $defaultDistro = ((wsl.exe -e bash -c 'echo $WSL_DISTRO_NAME' 2>$null | Where-Object { "$_".Trim() } | Select-Object -Last 1) -as [string]).Trim() } catch {}
$wslDistroArg = if ($defaultDistro -eq $Distro) { '' } else { '-d ' + $Distro + ' ' }
if ($wslDistroArg) { Write-Host "    NOTE: $Distro is not the WSL default ($defaultDistro) - hook commands carry -d $Distro (settings.json becomes machine-specific)" -ForegroundColor Yellow }
else { Write-Host "    hook commands emitted distro-agnostic (no -d; $Distro is the WSL default)" }
# Use wsl.exe to invoke the bash script - Git Bash on Windows can't find /mnt/c paths
# from this command form, so calling `bash C:/...` exits 127. The wsl.exe form works.
# (Audit finding 2026-06-08: SessionStart hook silently failed before this fix.)
$bashCapCheck = 'wsl.exe ' + $wslDistroArg + '-e bash -lc "bash /mnt/c/Users/' + $env:USERNAME + '/.claude/scripts/storage-cap-check.sh"'
# B1 Phase 2 (2026-06-28): PreCompact conversation-query capture — a WSL python hook that tails the
# transcript and stashes a redacted query marker the post-compact SessionStart helper consumes.
# v1.16 FAIL-OPEN (2026-07-17 remediation §6.2.1 — the root-cause fix for the compaction
# deadlock class): Claude Code treats a PreCompact hook exit code 2 as a HARD BLOCK on compaction,
# and python3 exits 2 when the capture script is missing (deploy-layer skew wiped it on the
# brain box 2026-07-17 → every long session deadlocked at "Prompt is too long"). Capture is best-effort by
# contract (same as h13-postcompact.js: "never blocks, always exit 0") — `|| true` makes bash
# exit 0 no matter what python3 does, so a missing/erroring capture script can never again block
# compaction. A failure of wsl.exe itself returns non-2 codes, which PreCompact treats as
# non-blocking.
$bashPreCompactCapture = 'wsl.exe ' + $wslDistroArg + '-e bash -lc "python3 /mnt/c/Users/' + $env:USERNAME + '/.claude/scripts/precompact_capture.py || true"'
# P4-1a (2026-09-16): the store binary's hooks. `gate` is the PostToolUse hook (exit 0 always,
# advisory + local commit + dirty marker, never network) and REPLACES the PowerShell gate in
# place: the two legacy markers stay in the PostToolUse entry so the bash lint and the PS gate
# registrations are replaced, never duplicated. `sync --once` runs at SessionStart (async - the
# network is never on a hook's critical path) and at SessionEnd (the one place a pass may block,
# briefly, so a closing session's local commits reach the hub); both only when section 1c proved
# the hub path. The resident watcher is spawned by memory-maintenance-spawn.ps1 (hidden,
# detached, singleton), which reads the hub from the receipt.
$amsGateCmd = (New-HookExeCommand 'ams-store.exe') + ' gate'
$amsSyncCmd = (New-HookExeCommand 'ams-store.exe') + ' sync --once --hub-host ' + $HubHost
# The SessionStart maintenance spawner (dream catch-up, mem0 index refresh, store lint, and now
# the watcher). It was deployed but never registered by this installer before P4-1a - the live
# boxes carried a hand-written entry - so a fresh install never launched its children.
$psMaintSpawn = New-HookCommand 'memory-maintenance-spawn.ps1'

# H12: v0.17 Phase 0 hooks — UserPromptSubmit (checkpoint + decision-capture + proactive-search)
# and PreToolUse (audit gate). Previously only registered in the operator's local settings.json;
# now registered idempotently by the installer so fresh installs also get Phase 0.
# v0.20 Final (adversarial-review HIGH): UserPromptSubmit now registers the
# COMPILED client built in section 1b (A.6 production shape — the PS wrapper is
# the rollback, not the registration), and SessionStart additionally registers
# the daemon-spawn launcher (A.5) so the resident daemon is warm before the
# first prompt. The UserPromptSubmit dedupe markers match BOTH the legacy
# wrapper shape (user-prompt-extract.ps1) and the exe shape (mem0-hook-client)
# so a re-run over a live exe-registered box replaces rather than appends —
# the global `allowed`-style single-marker logic previously APPENDED a second
# UserPromptSubmit hook on re-run.
$psUserPrompt   = New-HookExeCommand 'mem0-hook-client.exe'
$psDaemonSpawn  = New-HookCommand 'mem0-hook-daemon-spawn.ps1'
# v0.27.1 R5: the Codex HTTP shim's SessionStart launcher. Flag-gated (no-op unless
# ~/.claude/state/codex-shim.enabled exists), so registering it costs nothing until
# the NLI write-gate is turned on.
$psShimSpawn    = New-HookCommand 'codex-shim-spawn.ps1'
# 2026-06-24: SessionStart capture of the PRIOR session's transcript. A session that ends without a
# Stop (a killed window, a crash) is never extracted; this lifecycle hook, plus PreCompact for long
# sessions, is the backstop. (Written when the per-turn Stop/UserPromptSubmit hooks were seen silent
# in the Claude Code VSCode-extension / Agent-SDK runtime; that was the hook command form, fixed in
# 1.18.0, and they fire today.) Async + detached.
$psSessionCapture = New-HookCommand 'sessionstart-capture.ps1'

# Each event maps to an ARRAY of stack-owned entries (SessionStart has two).
# Every entry carries its own dedupe markers; an existing hook matching ANY
# marker of ANY entry for that event is treated as ours and replaced.
# [ordered] (P4-1a, 2026-09-16): a plain hashtable enumerates in a process-dependent order, so
# two identical runs wrote settings.json with the event blocks shuffled and the "second run
# changes nothing" readback could never be byte-for-byte. The order below is the stable one.
$hookEntries = [ordered]@{
    # 1.38.0: on Stop the dispatcher only spawns the detached L1a extractor and prints nothing, yet its
    # cold PowerShell start held every turn's end for ~0.5 s (measured 535 ms). Async: nothing waits on it.
    # PreCompact stays synchronous: there it also resets the per-prompt injection state (C10), which
    # must land before the compaction, and it fires a few times a day inside a much longer compaction.
    'Stop'               = @(@{ markers = @('stop-extract.ps1');           command = $psDispatcher; async = $true; timeout = 15 })
    'PreCompact'         = @(
        @{ markers = @('stop-extract.ps1');                                command = $psDispatcher },
        # Also synchronous (~0.3 s): the post-compact SessionStart banner reads the marker it writes.
        # B1 Phase 2: capture-only conversation query for the post-compact SessionStart top-up.
        @{ markers = @('precompact_capture.py');                           command = $bashPreCompactCapture }
    )
    'SessionStart'       = @(
        # 2026-09-02 (context audit): the banner is session-OPEN orientation (recent sessions,
        # heartbeat digest, storage-cap alarms). Without a matcher it re-fired on every resume
        # too - 308 resume fires vs 225 startups across 76 transcripts, ~1.3 KB each - the
        # single largest routine SessionStart repetition. compact stays: the context was just
        # rebuilt and the orientation is worth re-reading. resume already has it.
        @{ markers = @('storage-cap-check.sh');                            command = $bashCapCheck; matcher = 'startup|clear|compact' },
        # v0.20 A.5: async daemon pre-warm (mirrors the live-box registration shape)
        @{ markers = @('mem0-hook-daemon-spawn.ps1');                      command = $psDaemonSpawn; async = $true; timeout = 10 },
        # v0.27.1 R5: async Codex-shim pre-warm (flag-gated; no-op until the write-gate is enabled)
        @{ markers = @('codex-shim-spawn.ps1');                            command = $psShimSpawn; async = $true; timeout = 10 },
        # 2026-06-24: prior-session capture (the backstop for a session that ended without a Stop)
        @{ markers = @('sessionstart-capture.ps1');                        command = $psSessionCapture; async = $true; timeout = 15 },
        # P4-1a: the maintenance spawner (detached children; launches the store watcher)
        @{ markers = @('memory-maintenance-spawn.ps1');                    command = $psMaintSpawn; async = $true; timeout = 10 }
    )
    # H12: Phase 0 hooks (v0.20 Final: exe registration + both-shape dedupe)
    'UserPromptSubmit'   = @(@{ markers = @('user-prompt-extract.ps1', 'mem0-hook-client'); command = $psUserPrompt; timeout = 10 })   # 1.42.0: 5 -> 10 s; the bundle call may now wait up to 5.5 s for a cold embedder
    # 2026-08-26: auto-memory index write-time byte lint. Matcher-scoped to Write|Edit; the
    # script itself exits immediately for any path that is not a workspace MEMORY.md, and
    # ALWAYS exits 0 (advisory only - a hook must never be able to block a memory write).
    # 2026-09-03: the bash advisory was ignored live (126 over-cap lines, index 27.4 KB, the
    # harness loading only part of it). The gate is now the Windows-native memory-index-write-
    # gate.ps1: same advisory text, and when the index is AT/OVER the sync limit it normalizes the
    # longest non-doctrine lines in place (receipted) so no session ever leaves an unloadable
    # index behind for the others. The old marker stays so the previous registration is replaced.
    # P4-1a (2026-09-16): the gate is the store binary (`ams-store gate`, blueprint §6); both
    # legacy markers stay so the bash lint and the PowerShell gate registrations are replaced.
    'PostToolUse'        = @(@{ markers = @('memory-index-write-lint.sh', 'memory-index-write-gate.ps1', 'ams-store'); command = $amsGateCmd; matcher = 'Write|Edit'; timeout = 10 })
}

# AMS-16 (2026-08-09, operator decision): the 0.F PreToolUse contradiction check
# is RETIRED — its whole-history warn corpus was ~45 warnings, near-100% false
# positive. Retired markers are actively REMOVED from deployed settings on
# re-run: merely dropping the entry from $hookEntries would leave the stale hook
# alive on every existing box, since the merge loop only touches events it owns.
$retiredHookMarkers = @{
    'PreToolUse' = @('pre-tool-check.ps1')
}
# P4-1a: the sync hooks exist only behind a proven hub path (section 1c). When the path is not
# proven they are STRIPPED, not merely skipped: a box whose key was revoked, or whose hub was
# unset, must not keep firing a sync that can only fail.
if ($amsSyncReady) {
    $hookEntries['SessionStart'] += @{ markers = @('ams-store'); command = $amsSyncCmd; async = $true; timeout = 90 }
    $hookEntries['SessionEnd']    = @(@{ markers = @('ams-store'); command = $amsSyncCmd; timeout = 60 })
} else {
    $retiredHookMarkers['SessionStart'] = @('ams-store')
    $retiredHookMarkers['SessionEnd']   = @('ams-store')
}
foreach ($evt in $retiredHookMarkers.Keys) {
    if (-not $hooks.PSObject.Properties[$evt]) { continue }
    $marks    = @($retiredHookMarkers[$evt])
    $existing = @($hooks.$evt)
    $kept = @()
    foreach ($e in $existing) {
        $isRetired = $false
        foreach ($h in @($e.hooks)) {
            foreach ($mk in $marks) {
                if ($h.command -like "*$mk*") { $isRetired = $true; break }
            }
            if ($isRetired) { break }
        }
        if (-not $isRetired) { $kept += $e }
    }
    if ($kept.Count -lt $existing.Count) {
        $hooks.PSObject.Properties.Remove($evt)
        if ($kept.Count -gt 0) {
            $hooks | Add-Member -NotePropertyName $evt -NotePropertyValue @($kept) -Force
        }
        Write-Host "    hook: $evt  (removed $($existing.Count - $kept.Count) retired entry/entries)"
    }
}

# Merge our entries into existing event arrays (don't stomp other hooks).
# Audit finding 2026-06-08: previous installer replaced entire event arrays,
# silently deleting unrelated user hooks. Fix: identify our entries by command-
# substring marker, remove only those, append fresh.
foreach ($evt in $hookEntries.Keys) {
    $entries = @($hookEntries[$evt])
    $allMarkers = @($entries | ForEach-Object { $_.markers })

    # Build hook command blocks; include optional timeout/async/matcher fields (H12)
    $newBlocks = @()
    foreach ($entry in $entries) {
        $hookCmd = [ordered]@{ command = $entry.command; type = 'command' }
        if ($entry.timeout) { $hookCmd['timeout'] = $entry.timeout }
        if ($entry.async)   { $hookCmd['async']   = $true }
        # [ordered] (P4-1a): same reason as $hookEntries above - a plain hashtable put `matcher`
        # before or after `hooks` at random, so consecutive runs differed byte for byte.
        $newHookBlock = [ordered]@{ hooks = @($hookCmd) }
        if ($entry.matcher) { $newHookBlock['matcher'] = $entry.matcher }
        $newBlocks += $newHookBlock
    }

    if ($hooks.PSObject.Properties[$evt]) {
        # Filter existing entries: keep only those WITHOUT any of our markers
        $existing = @($hooks.$evt)
        $preserved = @()
        foreach ($e in $existing) {
            $isOurs = $false
            foreach ($h in @($e.hooks)) {
                foreach ($mk in $allMarkers) {
                    if ($h.command -like "*$mk*") { $isOurs = $true; break }
                }
                if ($isOurs) { break }
            }
            if (-not $isOurs) { $preserved += $e }
        }
        $merged = @($preserved + $newBlocks)
        # 1.43.0: update property value in place instead of Remove+Add-Member so key order is preserved.
        $hooks.$evt = $merged
        if ($preserved.Count -gt 0) {
            Write-Host "    hook: $evt  (merged with $($preserved.Count) preserved entry/entries)"
        } else {
            Write-Host "    hook: $evt"
        }
    } else {
        $hooks | Add-Member -NotePropertyName $evt -NotePropertyValue @($newBlocks) -Force
        Write-Host "    hook: $evt  (new)"
    }
}

if (-not $settings.PSObject.Properties['hooks']) {
    $settings | Add-Member -NotePropertyName 'hooks' -NotePropertyValue $hooks -Force
} else {
    $settings.hooks = $hooks
}

# Ensure ENABLE_TOOL_SEARCH=true in env (native MCP tool search)
if (-not $settings.PSObject.Properties['env']) {
    $settings | Add-Member -NotePropertyName 'env' -NotePropertyValue (@{ ENABLE_TOOL_SEARCH = 'true' }) -Force
} else {
    $settings.env | Add-Member -NotePropertyName 'ENABLE_TOOL_SEARCH' -NotePropertyValue 'true' -Force
}

# 1.43.0: write UTF-8 (no BOM) with LF line endings and skip rewriting when unchanged.
$settingsOut = (($settings | ConvertTo-Json -Depth 10) -replace "`r`n", "`n").TrimEnd("`n") + "`n"
$settingsPrev = if (Test-Path -LiteralPath $settingsPath) { [System.IO.File]::ReadAllText($settingsPath) } else { '' }
if ($settingsOut -ne $settingsPrev) {
    [System.IO.File]::WriteAllText($settingsPath, $settingsOut, [System.Text.UTF8Encoding]::new($false))
    Write-Host "    settings.json updated"
} else {
    Write-Host "    settings.json unchanged"
}

# ----------------------------------------------------------------------
# 3. Patch ~/.claude.json with MCP server registrations
# ----------------------------------------------------------------------
Write-Host "==> [3] Registering MCP servers (mem0)"
$mcpConfigPath = Join-Path $env:USERPROFILE '.claude.json'
Backup-File $mcpConfigPath

# v1.0 Phase 7A: robust + fail-soft. A real-world ~/.claude.json can contain keys
# that differ only in casing (e.g. project paths 'd:/...' vs 'D:/...' — a Claude
# Code quirk). PowerShell's default (case-insensitive) ConvertFrom-Json THROWS on
# those. On PS7 parse with -AsHashtable (case-sensitive, preserves all keys); on
# 5.1 (no -AsHashtable) use the object path. Either way, never abort the whole
# install on an MCP-registration hiccup — warn and continue.
# 2026-07-20 ROOT CAUSE of the "shattered mem0 args" bug (repaired by hand twice before, and
# silently re-broken by every install run): PowerShell's `,` binds TIGHTER than `+`, so an
# unparenthesized concat inside an array literal is parsed as array concatenation, not string
# concatenation — @('-e', $py, '/mnt/c/Users/' + $env:USERNAME + '/...shim.py') yielded FIVE
# elements with the shim path split across three of them. wsl.exe then ran python against
# '/mnt/c/Users/' and the MCP server never started. Use one interpolated string (same idiom as
# the python path beside it) so there is no `+` to mis-bind.
$mem0Args = @('-d', $Distro, '-e', "/home/$WslUser/apps/mem0-server/.venv/bin/python", "/mnt/c/Users/$env:USERNAME/.claude/scripts/mem0-mcp-shim.py")
$useHashtable = $PSVersionTable.PSVersion.Major -ge 6
try {
    if ($useHashtable) {
        $mcpConfig = if (Test-Path -LiteralPath $mcpConfigPath) {
            Get-Content -LiteralPath $mcpConfigPath -Raw | ConvertFrom-Json -AsHashtable
        } else { @{} }
        if (-not $mcpConfig.ContainsKey('mcpServers') -or $null -eq $mcpConfig['mcpServers']) { $mcpConfig['mcpServers'] = @{} }
        $mcpConfig['mcpServers']['mem0'] = @{ type = 'stdio'; command = 'wsl.exe'; args = $mem0Args }
    } else {
        $mcpConfig = if (Test-Path -LiteralPath $mcpConfigPath) {
            Get-Content -LiteralPath $mcpConfigPath -Raw | ConvertFrom-Json
        } else { [PSCustomObject]@{} }
        if (-not $mcpConfig.PSObject.Properties['mcpServers']) {
            $mcpConfig | Add-Member -NotePropertyName 'mcpServers' -NotePropertyValue ([PSCustomObject]@{}) -Force
        }
        $mem0Entry = [PSCustomObject]@{ type = 'stdio'; command = 'wsl.exe'; args = $mem0Args }
        if ($mcpConfig.mcpServers.PSObject.Properties['mem0']) { $mcpConfig.mcpServers.PSObject.Properties.Remove('mem0') }
        $mcpConfig.mcpServers | Add-Member -NotePropertyName 'mem0' -NotePropertyValue $mem0Entry -Force
    }
    $mcpConfig | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $mcpConfigPath -Encoding UTF8
    Write-Host "    mem0 registered (will load on next Claude Code restart)"
} catch {
    Write-Host "    WARN: could not auto-update ~/.claude.json (mem0 MCP): $($_.Exception.Message)" -ForegroundColor Yellow
    Write-Host "          Your config is unchanged (backup made). If the mem0 MCP tools are missing after restart," -ForegroundColor Yellow
    Write-Host "          add this server manually under mcpServers.mem0: command=wsl.exe args=$($mem0Args -join ' ')" -ForegroundColor Yellow
}

# ----------------------------------------------------------------------
# 4. Append CLAUDE.md memory tier protocol snippet (if not already present)
# ----------------------------------------------------------------------
Write-Host "==> [4] CLAUDE.md memory tier protocol section"
$claudeMd = Join-Path $ClaudeDir 'CLAUDE.md'
$snippetPath = Join-Path $RepoRoot 'claude-config\claude-md-memory-protocol.md'
$marker = '## Memory tier protocol (agentic-memory-stack)'

if (Test-Path -LiteralPath $claudeMd) {
    if (Select-String -LiteralPath $claudeMd -Pattern ([regex]::Escape($marker)) -Quiet) {
        Write-Host "    already present (skipping)"
    } else {
        Backup-File $claudeMd
        if (Test-Path -LiteralPath $snippetPath) {
            Add-Content -LiteralPath $claudeMd -Value "`n`n$(Get-Content -LiteralPath $snippetPath -Raw)"
            Write-Host "    appended snippet to CLAUDE.md"
        } else {
            Write-Host "    WARN: snippet not found at $snippetPath - skipped" -ForegroundColor Yellow
        }
    }
} else {
    if (Test-Path -LiteralPath $snippetPath) {
        Copy-Item -LiteralPath $snippetPath -Destination $claudeMd
        Write-Host "    CLAUDE.md created with memory protocol"
    }
}

# ----------------------------------------------------------------------
# 5. Register the 3am Task Scheduler entry for C1 consolidator
# ----------------------------------------------------------------------
# v1.16 one-brain role gate (2026-07-17 remediation §6.3): dream-consolidate and
# semantic-dedup are canonical-mutation / write-authority operations. Registering them
# unconditionally on every box let a read-replica run a destructive nightly dedup against
# the one shared brain (no cross-machine lock exists — dedup.lock is per-machine). On a
# 'replica' box: skip registration AND remove any tasks a pre-v1.16 install left behind.
$taskName = 'ClaudeCode-DreamConsolidator-3am'
$dedupTaskName = 'ClaudeCode-SemanticDedup-430am'
# Every task principal is the CURRENT IDENTITY's resolvable name, never $env:USERDOMAIN\$env:USERNAME.
# On a workgroup box USERDOMAIN is the literal WORKGROUP, so "WORKGROUP\user" has no SID and
# Register-ScheduledTask fails with "No mapping between account names and security IDs"
# (observed 2026-08-28 deploying to a replica; the brain-only tasks carried the same latent
# bug, masked because the one brain box happens to have a matching USERDOMAIN). The identity
# name resolves on domain, workgroup and Microsoft-account boxes alike.
#
# Defined HERE, before the brain-role gate, on purpose: v1.20.3 defined it inside the brain
# branch, so on a replica the compactor (registered for every role, after the gate) received a
# null UserId - the fix for the replica failed on the replica while passing on the brain.
$taskUserId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
if ($Role -ne 'brain') {
    Write-Host "==> [5/5b] Role=replica: dream/dedup scheduled tasks NOT registered (one-brain rule)"
    foreach ($t in @($taskName, $dedupTaskName)) {
        if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $t -Confirm:$false
            Write-Host "    removed stale task from replica: $t" -ForegroundColor Yellow
        }
    }
    # 1.35.2: a replica takes over only through the offline watcher, and before this nothing registered it:
    # it was a separate manual step (scripts/travel/install-offline-watcher.ps1), so a desktop made a
    # replica after its install ran for four weeks with no watcher at all. Registering it here arms
    # every replica the installer touches, together with the snapshot-cache refresh task it starts. It
    # runs from this checkout ($RepoRootWin), like the other travel scripts; its own guard refuses a brain.
    Write-Host "==> [5c] Role=replica: registering the offline watcher + snapshot-cache refresh"
    try {
        & (Join-Path $RepoRootWin 'scripts\travel\install-offline-watcher.ps1')
    } catch {
        Write-Host "    FAILED to register the offline watcher: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "    this replica will NOT take over when the authority is down; fix the cause and run scripts\travel\install-offline-watcher.ps1" -ForegroundColor Red
        $script:watcherRegistrationFailed = $true
    }
} else {
    # A brain must never run the watcher: its go_online stops mem0/qdrant, which are the live brain here.
    # A box promoted from replica to brain keeps the tasks it had, so remove them.
    foreach ($t in @('mem0-offline-watcher', 'mem0-replica-cache-refresh')) {
        if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) {
            try {
                Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction Stop
            } catch {
                # Registered from an elevated session, it is read-only to this user (access denied).
                throw "could not remove the replica-only task '$t' from this brain ($($_.Exception.Message)). Run once in an elevated PowerShell: Unregister-ScheduledTask -TaskName '$t' -Confirm:`$false; then re-run the installer."
            }
            Write-Host "    removed replica-only task from the brain: $t" -ForegroundColor Yellow
        }
    }
Write-Host "==> [5] Registering Task Scheduler entry: ClaudeCode-DreamConsolidator-3am"
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null

# Launched through run-hidden.vbs so the 3am firing never draws a console on the desktop
# (see that file for why -WindowStyle Hidden and S4U are both the wrong tool here).
$hiddenVbs = "C:\Users\$env:USERNAME\.claude\scripts\run-hidden.vbs"
$action = New-ScheduledTaskAction `
    -Execute 'wscript.exe' `
    -Argument "//nologo `"$hiddenVbs`" $psQuoted -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"C:\Users\$env:USERNAME\.claude\scripts\dream-consolidate.ps1`""
$trigger = New-ScheduledTaskTrigger -Daily -At 3:00am
# ExecutionTimeLimit 40 min (2026-09-07, was 15): the outer scheduler ceiling must EXCEED the sum
# of the inner per-call budgets, and the night's worst case is gather 180 + consolidate 240 +
# promote 240 + gate (3 nominees x 2 attempts x 180) = 1,740s = 29 min. At 15 min Task Scheduler
# kills the job object, bypassing the finally block that releases the codex lock.
# NOTE: this comment lives ABOVE the statement on purpose. A comment placed BETWEEN a backtick
# line-continuation and the next parameter parses cleanly but silently ends the argument list -
# it broke task registration on 2026-09-07 and is now pinned by an installer lint test.
$settingsTask = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -WakeToRun `
    -Hidden `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 40)
$principal = New-ScheduledTaskPrincipal -UserId $taskUserId -LogonType Interactive -RunLevel Limited

Register-ScheduledTask `
    -TaskName $taskName `
    -Action $action `
    -Trigger $trigger `
    -Settings $settingsTask `
    -Principal $principal `
    -Description 'Daily 3am dream-consolidate 4-phase consolidator (orient->gather->consolidate->prune). Uses Codex CLI via ChatGPT subscription.' `
    | Out-Null
Write-Host "    Task Scheduler entry registered (next fire: 3:00 AM tomorrow, WakeToRun enabled)"

# ----------------------------------------------------------------------
# 5b. Register the nightly semantic-dedup task (4:30am, OFFSET from the 3am dream)
# ----------------------------------------------------------------------
# semantic-dedup is a WSL python script (tier-sensitive cosine over the LIVE memories collection of
# the active embedding profile, mem0-server/embedder_profile.py: the script resolves both the
# collection and the per-tier cosines from it at run time, so this task names neither). It runs offset from the dream so the dedup.lock mutual-exclusion never blocks the
# dream's consolidation. Every delete is preserved in the tier-ledger for restore. (Before 2026-06
# it had NO scheduled trigger AND queried the dead pre-egemma 'memories' collection -> 404 abort;
# both fixed: the collection is now env-driven and this task runs it nightly.)
Write-Host "==> [5b] Registering Task Scheduler entry: ClaudeCode-SemanticDedup-430am"
Unregister-ScheduledTask -TaskName $dedupTaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
# W6 PR-A (audit silent-jobs finding + W6 roast F3): the action MUST execute
# the DEPLOYED copy, never $RepoRootWsl — building it from the repo root made
# a DESTRUCTIVE nightly job run whatever a dev worktree happened to have
# checked out (checkout-as-deployment, the program's class-4 disease; the
# live task was verified pointing at an unmanaged worktree). deploy.sh owns
# refreshing ~/apps/mem0-scripts; this task now rides that single path.
# W6 PR-D: the destructive nightly dedup runs through the durable queue —
# claim → execute → keyed-receipt observation (dedup-summary.jsonl, written
# on EVERY exit path) → done/failed. stale_after 1500s vs the task's own
# 20-min ExecutionTimeLimit, so a killed run is reapable at the next fire
# but a live one is never requeued (jobs.py also checks pid-alive same-host).
$dedupCmd = "/home/$WslUser/apps/mem0-server/.venv/bin/python /home/$WslUser/apps/mem0-scripts/jobs.py run semantic-dedup --receipt /home/$WslUser/.mem0/dedup-summary.jsonl --stale-after 1500 -- /home/$WslUser/apps/mem0-server/.venv/bin/python /home/$WslUser/apps/mem0-scripts/semantic-dedup.py >> /home/$WslUser/.mem0/dedup-cron.log 2>&1"
# Windowless via run-hidden.vbs: a bare wsl.exe action opens a console on the desktop.
$dedupAction = New-ScheduledTaskAction -Execute 'wscript.exe' `
    -Argument ("//nologo `"$hiddenVbs`" `"$env:SystemRoot\System32\wsl.exe`" -d " + $Distro + ' -e bash -lc "' + $dedupCmd + '"')
$dedupTrigger = New-ScheduledTaskTrigger -Daily -At 4:30am
$dedupSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Hidden -ExecutionTimeLimit (New-TimeSpan -Minutes 20)
$dedupPrincipal = New-ScheduledTaskPrincipal -UserId $taskUserId -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName $dedupTaskName -Action $dedupAction -Trigger $dedupTrigger -Settings $dedupSettings -Principal $dedupPrincipal -Description 'Nightly semantic-dedup (tier-sensitive cosine, per the active embedding profile) over the live memories collection; 4:30am, offset from the 3am dream.' | Out-Null
Write-Host "    Semantic-dedup task registered (next fire: 4:30 AM)"
} # end brain-role gate (v1.16 §6.3)

# ----------------------------------------------------------------------
# 5c. Auto-memory compactor (5:00am) - RETIRED (P4-1a, 2026-09-16)
# ----------------------------------------------------------------------
# The PowerShell nightly (registered here on every role from 2026-08-26 to 1.24.0) is replaced
# by the store binary: `ams-store gate` keeps every index under the caps at write time, `sync`
# carries the local commits to the hub, and the hub's nightly judge makes the SHORTEN/MIGRATE
# decisions once for the fleet. Section 1d removes the task on every box whose hub path is
# proven; nothing registers it any more. memory-compact.ps1 stays deployed until the Phase 5
# gate deletes the PowerShell originals.

if ($script:watcherRegistrationFailed) {
    # Fail loud at the end (every other step has run): a replica that cannot take over is not installed.
    throw "the offline watcher was not registered (see [5c] above): this replica would NOT take over when the authority is down"
}

Write-Host ""
Write-Host "==> Windows config complete." -ForegroundColor Green
exit 0
