# codex-shim-spawn.ps1 — v0.27.1 R5: best-effort SessionStart launcher for the Codex HTTP shim.
#
# Registered as an async SessionStart hook so the shim is warm during a session.
#
# AMS-07 (W4, audit P1): this spawn used to require
# ~/.claude/state/codex-shim.enabled — a flag whose ONLY documented creator was
# the manual "turn the NLI write-gate on" step, which was never performed.
# NOTHING in either repo creates it. So the shim never spawned, and BOTH of its
# consumers died silently with it:
#   * the session-time contradiction RE-JUDGE (storage-cap-check.sh probes
#     :18792 and skips when it is down), and
#   * the weekly DISCOVERY sweep (7/7 receipts read no-op:codex-shim-unreachable).
# Coupling a general judgment service to an unrelated feature flag is what made
# a P1 capability dead-on-arrival for its whole life.
#
# The gate is now OPT-OUT. Both consumers are always registered, so the shim is
# always wanted; the flag file below exists for anyone who deliberately wants
# the old zero-listener posture:
#
#   ~/.claude/state/codex-shim.disabled   (present -> never spawn)
#
# 1.40.0: a replica never spawns it. Both consumers run on the brain only, so on a
# replica the listener had no caller (the role check below).
#
# POSTURE NOTE (deliberate, recorded in the program ledger): the shim now
# listens on loopback :18792 for up to its idle life (~4h) after each session
# start, where before it never listened at all. It is loopback-only, its /judge
# verb requires the mem0 API key under a constant-time compare, /health returns
# nothing sensitive, and a named singleton mutex means parallel sessions cannot
# accumulate processes. The exposure it adds is that a local process able to
# read ~/.mem0/api-key can spend the Codex subscription — unchanged in kind
# from every other stack component that holds that key.
#
# Self-contained on purpose (no lib dot-source for the launch path): a broken lib
# deploy must not break SessionStart, and the shim's named mutex makes a duplicate
# spawn a silent no-op. Failure here is invisible by design.

$ErrorActionPreference = 'SilentlyContinue'

# Consume the SessionStart stdin payload so the hook never blocks Claude Code's read.
try { [void][Console]::In.ReadToEnd() } catch {}

$dir = [System.IO.Path]::GetDirectoryName($MyInvocation.MyCommand.Path)
$optOut = [System.IO.Path]::Combine($env:USERPROFILE, '.claude', 'state', 'codex-shim.disabled')
if ([System.IO.File]::Exists($optOut)) { exit 0 }

# 1.40.0: both consumers of the shim (the session-time re-judge and the weekly sweep) are brain jobs,
# so a replica started a listener that nothing ever called. The role is read as the shared lib reads
# it (~\.mem0\role, then the install receipt beside this script). A role that cannot be read keeps
# the old behaviour and spawns.
$role = ''
try {
    $roleFile = [System.IO.Path]::Combine($env:USERPROFILE, '.mem0', 'role')
    if ([System.IO.File]::Exists($roleFile)) { $role = ([System.IO.File]::ReadAllText($roleFile)).Trim().ToLowerInvariant() }
    if (-not $role) {
        $receipt = [System.IO.Path]::Combine($dir, 'mem0-stack.config.psd1')
        if ([System.IO.File]::Exists($receipt)) { $role = ([string](Import-PowerShellDataFile $receipt).Role).Trim().ToLowerInvariant() }
    }
} catch { $role = '' }
if ($role -and $role -ne 'brain') { exit 0 }

# 1.43.0: on the Claude API judge provider nothing calls the Codex HTTP shim (:18792).
$judgeProvider = if ($env:MEM0_JUDGE_PROVIDER) { $env:MEM0_JUDGE_PROVIDER.Trim().ToLowerInvariant() } else { '' }
if (-not $judgeProvider) {
    try {
        $senv = [System.IO.Path]::Combine($env:USERPROFILE, '.mem0', 'stack.env')
        if ([System.IO.File]::Exists($senv)) {
            foreach ($ln in [System.IO.File]::ReadAllLines($senv)) {
                if ($ln -match '^\s*MEM0_JUDGE_PROVIDER\s*=\s*(.+?)\s*$') {
                    $judgeProvider = $Matches[1].Trim('"', "'").Trim().ToLowerInvariant()
                    break
                }
            }
        }
    } catch {}
}
if ($judgeProvider -eq 'anthropic') { exit 0 }

# Resolve the port (env override, else the reserved default 18792).
$port = 18792
if ($env:MEM0_CODEX_SHIM_PORT) {
    $p = 0
    if ([int]::TryParse($env:MEM0_CODEX_SHIM_PORT, [ref]$p) -and $p -gt 0 -and $p -lt 65536) { $port = $p }
}

# Already listening? (fast loopback TCP probe — avoids spawning a mutex-no-op process.)
$listening = $false
try {
    $tcp = [System.Net.Sockets.TcpClient]::new()
    $iar = $tcp.BeginConnect('127.0.0.1', $port, $null, $null)
    if ($iar.AsyncWaitHandle.WaitOne(300)) {
        try { $tcp.EndConnect($iar); $listening = $true } catch { $listening = $false }
    }
    $tcp.Close()
} catch { $listening = $false }

if (-not $listening) {
    $shim = [System.IO.Path]::Combine($dir, 'codex-shim.ps1')
    if ([System.IO.File]::Exists($shim)) {
        try {
            # UseShellExecute=$true: no inherited std handles, so the detached shim
            # cannot hold this hook's stdout open and stall SessionStart.
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            # 1.38.1: a detached child starts in the user profile, never in the cwd it would inherit from
            # the session whose hook launched it (a resident child pinned that folder, so a worktree there
            # could not be removed).
            $psi.WorkingDirectory = [Environment]::GetFolderPath('UserProfile')
            $psi.FileName = $env:SystemRoot + '\System32\WindowsPowerShell\v1.0\powershell.exe'
            $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $shim + '"'
            $psi.UseShellExecute = $true
            $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
            $proc = [System.Diagnostics.Process]::Start($psi)
            if ($proc) { $proc.Dispose() }
        } catch {}
    }
}
exit 0
