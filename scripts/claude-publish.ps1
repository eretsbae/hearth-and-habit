# claude-publish.ps1 - scheduled post writer on the owner's Claude plan (PowerShell 5.1, ASCII only).
#
# Why (2026-10-11): the Anthropic API credit balance ran out, so generate_post.py
# in GitHub Actions can no longer write posts. The owner asked for the scheduled
# post to run on Claude Code session tokens instead. This script starts a
# headless `claude -p` that follows generator/CLAUDE_RUN.md: research, write,
# verify, then `claude_post.py finalize` commits the post and pushes to main.
# generate-and-publish.yml (13:17 UTC = 22:17 KST, Mon/Wed/Fri) publishes it.
#
# The session runs in its own detached worktree (.claude/worktrees/publish, git-
# ignored), reset to origin/main each run, so it never touches files another
# session is editing in the main checkout.
#
# Task: hearth_publish_mwf (Mon/Wed/Fri 20:43 local), registered by
# scripts/register-claude-publish.ps1. Logs: logs/claude-publish/ (git-ignored).
#
# Login wait (2026-12-17): before taking run.lock, wait up to 30 min for the claude
# CLI login (company\tools\claude-auth-wait\wait_claude_auth.ps1); still logged out
# -> exit 1 without starting claude. No retry of the claude run (finalize pushes).
# Approval: C:\workspace\company\decisions\2026-12-17-drive-expert-link.md (R4).
#
# Usage (manual run, any PowerShell):
#   powershell -NoProfile -ExecutionPolicy Bypass -File C:\workspace\hearth-and-habit\scripts\claude-publish.ps1
#   ... -DryRun     prepare the worktree and print the command, do not start claude
#
# ASCII ONLY - PowerShell 5.1 reads BOM-less .ps1 as CP949.

param(
    [switch]$DryRun,
    [string]$Model = 'opus',
    [int]$MaxTurns = 200
)

$repo    = Split-Path -Parent $PSScriptRoot
$wt      = Join-Path $repo '.claude\worktrees\publish'
$logDir  = Join-Path $repo 'logs\claude-publish'
$stamp   = Get-Date -Format 'yyyy-MM-dd_HHmm'
$log     = Join-Path $logDir "$stamp.log"
$utf8    = New-Object System.Text.UTF8Encoding($false)

if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
function Log([string]$m) { [IO.File]::AppendAllText($log, ((Get-Date -Format 's') + ' ' + $m + "`r`n"), $utf8); Write-Output $m }

# Scheduled tasks start with a thin PATH; make python and claude resolvable.
$extra = @("$env:USERPROFILE\.local\bin", "$env:LOCALAPPDATA\Programs\Python\Python312", "$env:LOCALAPPDATA\Programs\Python\Python312\Scripts")
$env:PATH = (($extra | Where-Object { Test-Path $_ }) -join ';') + ';' + $env:PATH
$env:PYTHONIOENCODING = 'utf-8'

# Login wait (see the header note). One call, before run.lock, never on -DryRun.
# Wait script missing -> run as before. It only reads `claude auth status`.
$authWait  = 'C:\workspace\company\tools\claude-auth-wait\wait_claude_auth.ps1'
$psExe     = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$claudeAbs = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
if (-not $DryRun -and (Test-Path -LiteralPath $authWait) -and (Test-Path -LiteralPath $claudeAbs)) {
    $aw = & $psExe -NoProfile -ExecutionPolicy Bypass -File $authWait -MaxMinutes 30 -IntervalSec 300 -ClaudeCmd $claudeAbs 2>&1
    $awRc = $LASTEXITCODE
    foreach ($l in @($aw)) { Log "[authwait] $l" }
    if ($awRc -ne 0) { Log "[exit] rc=1 authwait: still logged out after 30 min, claude not started"; exit 1 }
}

$lock = Join-Path $logDir 'run.lock'
if (Test-Path $lock) {
    $old = (Get-Content -LiteralPath $lock -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($old -and (Get-Process -Id $old -ErrorAction SilentlyContinue)) { Log "[LOCKED] pid $old still running"; exit 0 }
}
Set-Content -LiteralPath $lock -Value "$PID" -Encoding ASCII

$rc = 1
try {
    # Fresh detached worktree at origin/main.
    & git -C $repo fetch --quiet origin main 2>&1 | Out-Null
    if (-not (Test-Path (Join-Path $wt '.git'))) {
        & git -C $repo worktree prune 2>&1 | Out-Null
        $out = & git -C $repo worktree add --detach $wt origin/main 2>&1
        Log "[worktree] add: $out"
    }
    & git -C $wt checkout --quiet --force --detach origin/main 2>&1 | Out-Null
    & git -C $wt clean -fdq 2>&1 | Out-Null
    $head = (& git -C $wt rev-parse --short HEAD)
    Log "[start] worktree=$wt head=$head model=$Model"

    $claude = Get-Command claude -ErrorAction SilentlyContinue
    if (-not $claude) { Log '[exit] claude not on PATH'; exit 1 }

    $prompt = 'Follow generator/CLAUDE_RUN.md in this directory exactly. Today is ' + (Get-Date -Format 'yyyy-MM-dd') + '. This run is unattended: never ask questions, make the reasonable choice and note it in the report. No later session will continue this one: never checkpoint, hand off, or stop for context size. Run every step through finalize in this session and end with the RESULT line.'
    $promptFile = Join-Path $logDir "$stamp.prompt.txt"
    $stdoutFile = Join-Path $logDir "$stamp.stdout.jsonl"
    $stderrFile = Join-Path $logDir "$stamp.stderr.txt"
    Set-Content -LiteralPath $promptFile -Value $prompt -Encoding ASCII
    $tools = 'Read,Edit,Write,Glob,Grep,WebFetch,WebSearch,Agent,Bash(python:*),Bash(git pull:*),Bash(git status:*),Bash(git log:*),Bash(git diff:*)'
    # Turn off the owner's global Stop hook (~/.claude/hooks/auto_handoff.py) for this
    # run. Above 150K context it blocks the stop and tells the session to write a
    # handoff for "the next session". An unattended run has none: on 2026-11-30 the
    # session wrote the handoff at 166K and exited before finalize (#55).
    $env:AUTO_HANDOFF = '0'
    $argList = @('-p', '--model', $Model, '--allowedTools', ('"' + $tools + '"'),
                 '--permission-mode', 'acceptEdits', '--max-turns', "$MaxTurns",
                 '--output-format', 'stream-json', '--verbose')
    if ($DryRun) { Log ("[dry-run] " + $claude.Source + ' ' + ($argList -join ' ')); $rc = 0; exit 0 }

    $proc = Start-Process -FilePath $claude.Source -ArgumentList $argList -WorkingDirectory $wt `
              -RedirectStandardInput $promptFile -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile `
              -NoNewWindow -PassThru
    $null = $proc.Handle   # PS 5.1: keep the handle so ExitCode is not $null later
    Log "[pid] $($proc.Id)"
    $proc.WaitForExit()
    $rc = $proc.ExitCode

    # The verdict is a line of its own in the session's own text (CLAUDE_RUN.md): the
    # whole line must be the RESULT. Do not grep the raw transcript: tool calls and
    # file contents quote the RESULT format mid-sentence, which logged a run that
    # never committed as COMMITTED (#55). The report is not always the last result
    # event (a late subagent report or a Stop hook starts another turn), so scan the
    # assistant text blocks and the result events, and keep the last match.
    $result = $null
    $events = Select-String -LiteralPath $stdoutFile -Pattern 'RESULT: ' -SimpleMatch -Encoding UTF8 -ErrorAction SilentlyContinue
    foreach ($ev in $events) {
        try {
            $j = $ev.Line | ConvertFrom-Json
            $texts = @()
            if ($j.type -eq 'result') { $texts += [string]$j.result }
            elseif ($j.type -eq 'assistant') { $texts += @($j.message.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { [string]$_.text }) }
            foreach ($line in (($texts -join "`n") -split "`r?`n")) {
                if ($line.Trim() -match '^RESULT: (COMMITTED [a-z0-9-]+|NONE .+)$') { $result = $Matches[0] }
            }
        } catch { Log "[warn] could not parse a transcript line: $($_.Exception.Message)" }
    }
    $cost = Select-String -LiteralPath $stdoutFile -Pattern '"total_cost_usd":\s*([0-9.]+)' -ErrorAction SilentlyContinue | Select-Object -Last 1
    # No verdict means the session stopped early: fail the task instead of reporting 0.
    if (-not $result -and $rc -eq 0) { $rc = 3 }
    Log ("[exit] rc=$rc " + $(if ($result) { $result } else { 'RESULT: (none found)' }) + $(if ($cost) { ' cost_usd_equiv=' + $cost.Matches[0].Groups[1].Value } else { '' }))
} catch {
    Log "[exception] $($_.Exception.Message)"
    $rc = 999
} finally {
    Remove-Item -LiteralPath $lock -ErrorAction SilentlyContinue
}
exit $rc
