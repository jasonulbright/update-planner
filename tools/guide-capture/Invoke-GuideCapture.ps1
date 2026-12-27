<#
.SYNOPSIS
    Regenerates every image of the user guide with one command.

.DESCRIPTION
    Copies this app to a lab device, runs the capture steps in an interactive
    session of a lab account (scheduled task, interactive logon), copies the PNG
    files back, and removes the task and the copy. Only the images that already
    exist in docs\images are replaced, and only when every step passed.

    One capture runs at a time on a lab device. The script takes the lock file
    C:\guide\capture.lock (New-Item fails when the file exists) and waits while another
    capture holds it. The script touches the lock every 5 seconds while its capture runs, so a
    live capture shows a new write time. The script never renames, removes or changes the lock of another owner, whatever its age.
    The script works in its own folder C:\guide\update-planner and its own task
    GuideShots-update-planner. It removes the lock and its own files at the end. It never
    removes the folder C:\guide.

    Two runs: steps-guide.ps1 walks every view, dialog and setting (43 images), and
    steps-console-missing.ps1 starts a copy of the app whose console lookup returns
    nothing (1 image).

    The lab device needs the Configuration Manager console, a reachable SMS
    Provider and PowerShell remoting for the account of the credential script. The
    capture reads the site and runs a dry run. It opens the deploy confirmation and
    selects No. It never creates a deployment.

    The script holds no computer name, account or site value. The caller gives them.

.PARAMETER CredentialScript
    A script that sets $LabCredential (a PSCredential). Keep it outside the repository.

.PARAMETER Target
    The name or address of the lab workstation.

.PARAMETER LogonUser
    The domain account that has the interactive session on the lab workstation (domain\account).

.PARAMETER SiteCode
    The site code of the lab site.

.PARAMETER SmsProvider
    The FQDN of the SMS Provider of the lab site.

.PARAMETER Waves
    Three device collection names of the lab site, in rollout order. The first one is also
    the collection of the duplicate wave image.

.PARAMETER Minutes
    The time limit of each run.

.PARAMETER LockWaitMinutes
    How long to wait for the capture lock of another capture before the script stops.

.PARAMETER AddNew
    Also copy images that are not in docs\images yet. Use it for the first capture of a new page.

.EXAMPLE
    .\tools\guide-capture\Invoke-GuideCapture.ps1 -CredentialScript <credential script> -Target <workstation> -LogonUser <domain\account> -SiteCode <site code> -SmsProvider <provider FQDN> -Waves '<collection 1>', '<collection 2>', '<collection 3>'
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'CredentialScript', Justification = 'The parameter is the path of a script, not a password.')]
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CredentialScript,
    [Parameter(Mandatory)][string]$Target,
    [Parameter(Mandatory)][string]$LogonUser,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9]{3}$')][string]$SiteCode,
    [Parameter(Mandatory)][string]$SmsProvider,
    [Parameter(Mandatory)][ValidateCount(3, 3)][string[]]$Waves,
    [int]$Minutes = 30,
    [int]$LockWaitMinutes = 90,
    [switch]$AddNew
)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
# Stops the processes that earlier runs of this tool recorded in the ledger on the lab VM (process id and start time), and nothing else.
# No process is stopped by a command-line pattern: another session may own a process that matches (vault: testing-policy, 'Process rules on a lab VM').
$stopRecorded = @'
param($ledger)
if (Test-Path -LiteralPath $ledger) {
    foreach ($line in @(Get-Content -LiteralPath $ledger)) {
        $id, $ticks = $line -split '\|', 2
        $p = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
        if ($p -and $p.Id -ne $PID -and $p.StartTime.Ticks -eq [long]$ticks) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
    }
    Remove-Item -LiteralPath $ledger -Force -ErrorAction SilentlyContinue
}
'@
$repo = (Resolve-Path (Join-Path $here '..\..')).Path
$app = 'update-planner'
$images = Join-Path $repo 'docs\images'
$LabCredential = $null
. $CredentialScript
if (-not ($LabCredential -is [System.Management.Automation.PSCredential])) { throw 'The credential script must set $LabCredential to a PSCredential.' }
# Own folder and own task name, so that two captures in the lab never meet. The C:\guide folder itself stays.
$root = "C:\guide\$app"
$taskName = "GuideShots-$app"
$lockPath = 'C:\guide\capture.lock'
$lockToken = '{0}|{1}|{2}' -f $app, $PID, (Get-Date).ToString('o')
$haveLock = $false
# After a lost lock the run stops only what it started itself: the processes whose ids it collected while it held the lock, and its
# task. It deletes nothing. When the new holder is a capture of this app, the task and the ledger of the folder are its own.
$stopOwnRun = {
    param($ids, $ledger, $task, $lockPath, $app)
    $sameApp = ([string](Get-Content -LiteralPath $lockPath -Raw -ErrorAction SilentlyContinue)).Trim() -like "$app|*"
    $own = @($ids)
    if (-not $sameApp -and (Test-Path -LiteralPath $ledger)) { $own += @(Get-Content -LiteralPath $ledger) }
    foreach ($line in $own) {
        if (-not $line) { continue }
        $id, $ticks = $line -split '\|', 2
        $p = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
        # The open handle keeps the id on this process from the check to the stop.
        if ($p -and $p.Id -ne $PID -and $p.Handle -and $p.StartTime.Ticks -eq [long]$ticks) { try { $p.Kill() } catch { $null = $_ } }
    }
    if (-not $sameApp) { Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue }
}
$ownIds = New-Object 'System.Collections.Generic.HashSet[string]'
$lockLost = $false
$captureJson = @{ SiteCode = $SiteCode; SmsProvider = $SmsProvider; Waves = @($Waves) } | ConvertTo-Json
$failed = New-Object System.Collections.Generic.List[string]
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('guide-capture-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $tmp | Out-Null
$session = New-PSSession -ComputerName $Target -Credential $LabCredential
try {
    # The lock (D-16): C:\guide\capture.lock, text owner|pid|start. New-Item fails with an IOException when the file exists: busy.
    # The script never renames, removes or changes the lock of another owner, whatever its age. After the wait it stops; a person
    # removes a lock that was left behind. The holder refreshes its own lock in its poll loop.
    $lockEnd = (Get-Date).AddMinutes($LockWaitMinutes)
    $heldReported = $false
    while (-not $haveLock) {
        $got = Invoke-Command $session {
            param($path, $text)
            New-Item -ItemType Directory -Path (Split-Path -Path $path -Parent) -Force | Out-Null
            try { $null = New-Item -ItemType File -Path $path -Value $text -ErrorAction Stop; 'taken' }
            catch [System.IO.IOException] {
                $item = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
                if (-not $item) { 'gone' }
                else {
                    $held = ([string](Get-Content -LiteralPath $path -Raw -ErrorAction SilentlyContinue)).Trim()
                    'held: {0}|{1}' -f [int]((Get-Date) - $item.LastWriteTime).TotalMinutes, $held
                }
            }
        } -ArgumentList $lockPath, $lockToken
        if ($got -eq 'taken') { $haveLock = $true; continue }
        if ($got -eq 'gone') { continue }
        if ($got -like 'held:*' -and -not $heldReported) {
            $age, $heldText = $got.Substring(6) -split '\|', 2
            Write-Warning "The lab lock $lockPath is held by ""$heldText"" (last write $age minutes ago). Waiting; the lock is not changed."
            $heldReported = $true
        }
        if ((Get-Date) -gt $lockEnd) { throw "Another capture holds $lockPath. The wait of $LockWaitMinutes minutes is over." }
        Start-Sleep -Seconds 15
    }
    foreach ($steps in 'steps-guide.ps1', 'steps-console-missing.ps1') {
        $dest = $root
        # A fresh copy for each run. Stop only the processes that an earlier capture recorded in its ledger, by process id.
        Invoke-Command $session {
            param($d, $lock, $token)
            if (-not (Test-Path -LiteralPath $lock) -or ([string](Get-Content -LiteralPath $lock -Raw -ErrorAction Stop)).Trim() -ne $token) { throw 'The capture lock is lost.' }
            & ([scriptblock]::Create($using:stopRecorded)) (Join-Path $d 'ui\run.pids')
            Start-Sleep -Seconds 2
            if (Test-Path $d) { Remove-Item $d -Recurse -Force }
            New-Item -ItemType Directory $d, (Join-Path $d 'ui') -Force | Out-Null
        } -ArgumentList $dest, $lockPath, $lockToken
        # The lock is checked again before the files are copied.
        Invoke-Command $session { param($lock, $token) if (-not (Test-Path -LiteralPath $lock) -or ([string](Get-Content -LiteralPath $lock -Raw -ErrorAction Stop)).Trim() -ne $token) { throw 'The capture lock is lost.' } } -ArgumentList $lockPath, $lockToken
        # The app files only: no saved settings, logs, reports, tests or documentation.
        foreach ($item in Get-ChildItem -LiteralPath $repo -Force | Where-Object { $_.Name -notin '.git', '.claude', '.github', 'Logs', 'Reports', 'docs', 'Tests', 'tools' -and $_.Name -notlike '*.prefs.json' -and $_.Name -notlike '*.windowstate.json' -and $_.Name -notlike '*.local.*' -and $_.Name -notlike '*.png' }) {
            Copy-Item -LiteralPath $item.FullName -Destination "$dest\$($item.Name)" -ToSession $session -Recurse -Force
        }
        Copy-Item (Join-Path $here 'guilib.ps1') (Join-Path $root 'ui\guilib.ps1') -ToSession $session -Force
        Copy-Item (Join-Path $here 'main.ps1') (Join-Path $root 'ui\main.ps1') -ToSession $session -Force
        Copy-Item (Join-Path $here 'ProcessJob.ps1') (Join-Path $root 'ui\ProcessJob.ps1') -ToSession $session -Force
        Copy-Item (Join-Path $here $steps) (Join-Path $root 'ui\steps.ps1') -ToSession $session -Force
        Invoke-Command $session {
            param($r, $user, $json, $task, $lockFile, $token)
            if (-not (Test-Path -LiteralPath $lockFile) -or ([string](Get-Content -LiteralPath $lockFile -Raw -ErrorAction Stop)).Trim() -ne $token) { throw 'The capture lock is lost.' }
            Set-Content (Join-Path $r 'ui\capture.json') $json -Encoding UTF8
            Remove-Item (Join-Path $r 'ui\out') -Recurse -Force -ErrorAction SilentlyContinue
            $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$r\ui\main.ps1`" -GuideRoot `"$r`""
            $pr = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
            if (-not (Test-Path -LiteralPath $lockFile) -or ([string](Get-Content -LiteralPath $lockFile -Raw -ErrorAction Stop)).Trim() -ne $token) { throw 'The capture lock is lost.' }
            Register-ScheduledTask -TaskName $task -Action $act -Principal $pr -Force | Out-Null
            Start-ScheduledTask $task
        } -ArgumentList $root, $LogonUser, $captureJson, $taskName, $lockPath, $lockToken
        $end = (Get-Date).AddMinutes($Minutes)
        do {
            Start-Sleep 5
            # The poll also touches the lock, so that a long capture never looks stale. Only its own lock.
            try {
                $state = Invoke-Command $session {
                    param($r, $path, $task, $token)
                    # The capture stops when its lock is gone or belongs to another capture.
                    # A failed read is not a lost lock: the next poll reads again. Only its own lock is touched.
                    try { $held = ([string](Get-Content -LiteralPath $path -Raw -ErrorAction Stop)).Trim() } catch { $held = $null }
                    if (-not (Test-Path -LiteralPath $path) -or ($null -ne $held -and $held -ne $token)) { throw 'The capture lock is lost.' }
                    if ($held -eq $token) { (Get-Item -LiteralPath $path).LastWriteTime = Get-Date }
                    [pscustomobject]@{ Done = (Test-Path (Join-Path $r 'ui\out\finished.flag')); Ids = @(Get-Content -LiteralPath (Join-Path $r 'ui\run.pids') -ErrorAction SilentlyContinue) }
                } -ArgumentList $root, $lockPath, $taskName, $lockToken
            }
            catch {
                # A lost lock is not ours: the clean-up must not touch the task, the processes and the folder of another capture.
                if ($_.Exception.Message -match 'The capture lock is lost') { $haveLock = $false; $lockLost = $true }
                throw
            }
            # The run keeps the ids itself: another run of this app can replace the ledger file.
            foreach ($line in @($state.Ids)) { [void]$ownIds.Add([string]$line) }
            $done = $state.Done
        } while (-not $done -and (Get-Date) -lt $end)
        if (-not $done) { throw "The capture did not finish: $steps" }
        $out = Join-Path $tmp ([IO.Path]::GetFileNameWithoutExtension($steps))
        New-Item -ItemType Directory $out | Out-Null
        Copy-Item (Join-Path $root 'ui\out\*') $out -FromSession $session -Recurse -Force
        $flag = (Get-Content -LiteralPath (Join-Path $out 'finished.flag') -Raw).Trim()
        if ($flag -ne 'finished') { Write-Warning ('{0}: {1}' -f $steps, $flag); $failed.Add(('{0}: {1}' -f $steps, $flag)) }
        $log = Join-Path $out 'run.log'
        if (Test-Path $log) { Get-Content $log | Where-Object { $_ -match 'ERROR' } | ForEach-Object { Write-Warning $_; $failed.Add($_) } }
        Get-Content $log | Where-Object { $_ -match 'TOOLTIP still shown' } | ForEach-Object { Write-Warning $_ }
    }
    # A failed step stops the capture before any guide image is replaced.
    if ($failed.Count) { throw ("The capture failed. No image was replaced.`n" + ($failed -join "`n")) }
    $captured = @(Get-ChildItem $tmp -Recurse -Filter *.png | Where-Object { $_.Name -notlike 'fail-*' })
    $missing = @(Get-ChildItem $images -Filter *.png | Where-Object { $captured.Name -notcontains $_.Name } | ForEach-Object { $_.Name })
    if ($missing.Count) { throw ("The capture did not produce these guide images. No image was replaced.`n" + ($missing -join "`n")) }
    foreach ($png in $captured) {
        if ($AddNew -or (Test-Path (Join-Path $images $png.Name))) { Copy-Item $png.FullName (Join-Path $images $png.Name) -Force }
    }
    Write-Output ('Replaced {0} images in {1}.' -f @($captured | Where-Object { Test-Path (Join-Path $images $_.Name) }).Count, $images)
    # One pass is the check run and the capture run (D-21): the steps sample the contrast and the states of the windows they
    # shoot, and the guide image test reads the manifest of the images that this run produced.
    $sampleCount = 0; $warnCount = 0
    foreach ($runLog in @(Get-ChildItem $tmp -Recurse -Filter run.log)) {
        $lines = @(Get-Content $runLog.FullName)
        $sampleCount += @($lines | Where-Object { $_ -match '\sSAMPLE\s' }).Count
        $warnCount += @($lines | Where-Object { $_ -match '\sWARN\s' }).Count
    }
    $names = @($captured | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $manifest = [ordered]@{ Count = $names.Count; Images = $names } | ConvertTo-Json
    [IO.File]::WriteAllText((Join-Path $here 'produced-images.json'), ($manifest -replace "`r?`n", "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    Write-Output ('Capture verdict: PASS. Images produced {0}, probe samples {1}, warnings {2}, errors 0.' -f $names.Count, $sampleCount, $warnCount)
}
finally {
    # Each cleanup runs on its own, so that a failed cleanup cannot replace the original error.
    # A lock can be lost outside the poll loop too. Without its own lock the run cleans nothing up.
    if ($haveLock -and $session) {
        try {
            $held = Invoke-Command $session { param($path) if (-not (Test-Path -LiteralPath $path)) { return '' }; try { ([string](Get-Content -LiteralPath $path -Raw -ErrorAction Stop)).Trim() } catch { $null = $_ } } -ArgumentList $lockPath
            if ($null -ne $held -and $held -ne $lockToken) { $haveLock = $false; $lockLost = $true }
        } catch { Write-Warning "Reading the capture lock failed: $($_.Exception.Message)" }
    }
    if ($lockLost -and $session) {
        try { Invoke-Command $session $stopOwnRun -ArgumentList @($ownIds), (Join-Path $root 'ui\run.pids'), $taskName, $lockPath, $app }
        catch { Write-Warning "Stopping the processes of this run failed: $($_.Exception.Message)" }
    }
    # Stop a capture that still runs (a timeout leaves it running), then remove the task. Stop the task first, then the
    # processes that this run recorded in its ledger (by process id), then unregister, so that nothing keeps writing into the folder or the lock.
    # Only a capture that holds the lock cleans up: without the lock the task, the folder and the processes belong to another capture.
    if ($haveLock) {
        try {
            Invoke-Command $session {
                param($t, $r)
                Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
                & ([scriptblock]::Create($using:stopRecorded)) (Join-Path $r 'ui\run.pids')
                Start-Sleep -Seconds 2
                Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue
            } -ArgumentList $taskName, $root
        } catch { Write-Warning "Cleanup of the scheduled task failed: $($_.Exception.Message)" }
        try { Invoke-Command $session { param($r) Remove-Item $r -Recurse -Force -ErrorAction SilentlyContinue } -ArgumentList $root } catch { Write-Warning "Cleanup of $root failed: $($_.Exception.Message)" }
    }
    # Release the lock last. It runs whatever $haveLock says (a lost reply can leave the run's own lock behind) and removes only the own text.
    try {
        if ($session) {
            Invoke-Command $session {
                param($path, $token)
                for ($attempt = 1; $attempt -le 3; $attempt++) {
                    if (-not (Test-Path -LiteralPath $path)) { return }
                    try {
                        if (([string](Get-Content -LiteralPath $path -Raw -ErrorAction Stop)).Trim() -eq $token) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
                        return
                    }
                    catch { if ($attempt -eq 3) { throw }; Start-Sleep -Seconds 1 }
                }
            } -ArgumentList $lockPath, $lockToken
        }
    } catch { Write-Warning "Removing the capture lock failed: $($_.Exception.Message)" }
    try { Remove-PSSession $session } catch { Write-Warning "Closing the session failed: $($_.Exception.Message)" }
    try { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch { Write-Warning "Cleanup of $tmp failed: $($_.Exception.Message)" }
}
