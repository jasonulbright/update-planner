#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.1.0' }
[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'The cut-out shell functions read these stand-in controls through scope.')]
[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The shell keeps its preferences in globals; the tests set the same names.')]
param ()
# Real flows against a live ConfigMgr site. No mock stands between the test and the site. Each flow
# comes in by the door of the user (the shipped script in its own process, or the shipped handler code
# in a background runspace), uses the real software updates and device collections of the site, and
# reads the effect back from the site with the ConfigMgr cmdlets.
#
# The tests run only when UP_LAB_PROVIDER (the SMS Provider name) and UP_LAB_SITE (the site code) name
# a site and the console module is installed. A computer without them skips the tests. Run them on
# the lab, never against a production site: the deploy flow creates a software update group and a
# deployment on the site and removes them again.
#
# Objects that the tests create carry the prefix UPAUDIT- (collections) or the plan ID of the run
# (update groups and deployments). The cleanup removes every one of them, also after a failed test.

BeforeDiscovery {
    $script:SkipSite = ([string]::IsNullOrWhiteSpace($env:UP_LAB_PROVIDER) -or [string]::IsNullOrWhiteSpace($env:UP_LAB_SITE))
}

Describe 'Real flows on a live site' -Skip:$script:SkipSite {
    BeforeAll {
        . "$PSScriptRoot\TestHelpers.ps1"
        Import-AppModule
        $script:Provider = [string]$env:UP_LAB_PROVIDER
        $script:Site = [string]$env:UP_LAB_SITE
        $script:RunId = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $script:Exe = (Get-Process -Id $PID).Path
        $script:Work = Join-Path -Path ([IO.Path]::GetTempPath()) -ChildPath ('UPAUDIT-{0}' -f $script:RunId)
        New-Item -ItemType Directory -Path $script:Work -Force | Out-Null
        $script:PlanIds = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $script:AuditCollectionIds = New-Object -TypeName 'System.Collections.Generic.List[string]'

        $check = Test-UpConsoleModule
        if (-not $check.Available) { throw ('The console module is missing: {0}' -f $check.Message) }
        Import-Module -Name $check.Path -Global -DisableNameChecking -ErrorAction Stop
        if (-not (Get-PSDrive -Name $script:Site -PSProvider 'CMSite' -ErrorAction SilentlyContinue)) {
            [void](New-PSDrive -Name $script:Site -PSProvider 'CMSite' -Root $script:Provider -Scope Global -ErrorAction Stop)
        }
        $script:StartLocation = (Get-Location).Path

        # Runs a block with the site drive as the location and puts the location back.
        function Invoke-Site {
            param([Parameter(Mandatory)][scriptblock]$Script)
            Push-Location -LiteralPath ('{0}:' -f $script:Site)
            try { & $Script } finally { Pop-Location }
        }

        # Runs the shipped command line script in a process of the same edition and returns what it wrote.
        function Invoke-PlannerScript {
            param([Parameter(Mandatory)][string[]]$Argument, [Parameter(Mandatory)][string]$Tag)
            $resultPath = Join-Path -Path $script:Work -ChildPath ('{0}-result.json' -f $Tag)
            $scriptPath = Join-Path -Path $script:AppRoot -ChildPath 'Invoke-UpdatePlanner.ps1'
            $text = '$global:LASTEXITCODE = 0; & ''{0}'' {1} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath ''{2}'' -Encoding UTF8; exit $LASTEXITCODE' -f $scriptPath, ($Argument -join ' '), $resultPath
            $output = & $script:Exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $text 2>&1 | Out-String
            $result = $null
            if (Test-Path -LiteralPath $resultPath) {
                $raw = Get-Content -LiteralPath $resultPath -Raw
                if (-not [string]::IsNullOrWhiteSpace($raw)) { $result = $raw | ConvertFrom-Json }
            }
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output; Result = @($result) }
        }

        # The site stores a local deployment time without a time zone. Windows PowerShell 5.1 returns the digits as they are
        # (Kind Unspecified). PowerShell 7 reads them as UTC and returns a local time, so the digits come back with ToUniversalTime.
        function ConvertTo-SiteWallClock {
            param([Parameter(Mandatory)][datetime]$Value)
            if ($Value.Kind -eq [DateTimeKind]::Unspecified) { $Value } else { $Value.ToUniversalTime() }
        }

        function ConvertTo-ArgumentText {
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string[]]$Value)
            '-{0} {1}' -f $Name, (($Value | ForEach-Object { "'{0}'" -f ($_ -replace "'", "''") }) -join ',')
        }

        function Get-PlanFile {
            param([Parameter(Mandatory)][string]$Path)
            $bytes = [IO.File]::ReadAllBytes($Path)
            $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
            $text = [Text.UTF8Encoding]::new($false).GetString($bytes)
            $plan = $text.TrimStart([char]0xFEFF) | ConvertFrom-Json
            $planId = ([string]$plan.Name) -replace '^UpdatePlanner-', ''
            if (-not $script:PlanIds.Contains($planId)) { $script:PlanIds.Add($planId) }
            [pscustomobject]@{ Plan = $plan; PlanId = $planId; HasBom = $hasBom }
        }

        # The update groups and the deployments that Update Planner made, counted by name.
        function Get-PlannerObject {
            Invoke-Site {
                [pscustomobject]@{
                    Groups = @(Get-CMSoftwareUpdateGroup | Where-Object { $_.LocalizedDisplayName -like 'UpdatePlanner *' })
                    Deployments = @(Get-CMSoftwareUpdateDeployment | Where-Object { $_.AssignmentName -like 'UpdatePlanner *' })
                    GroupCount = @(Get-CMSoftwareUpdateGroup).Count
                    DeploymentCount = @(Get-CMSoftwareUpdateDeployment).Count
                }
            }
        }

        function New-AuditCollection {
            param([Parameter(Mandatory)][string]$Suffix, [Parameter(Mandatory)][string]$SourceCollectionName)
            Invoke-Site {
                $members = @(Get-CMCollectionMember -CollectionName $SourceCollectionName)
                if ($members.Count -eq 0) { throw ('The collection {0} has no member.' -f $SourceCollectionName) }
                $name = 'UPAUDIT-{0}-{1}' -f $script:RunId, $Suffix
                $collection = New-CMDeviceCollection -Name $name -LimitingCollectionName 'All Systems' -RefreshType None -Comment 'Created by the Update Planner lab test. Safe to delete.' -ErrorAction Stop
                $script:AuditCollectionIds.Add([string]$collection.CollectionID)
                foreach ($member in $members) {
                    [void](Add-CMDeviceCollectionDirectMembershipRule -CollectionId $collection.CollectionID -ResourceId $member.ResourceID -ErrorAction Stop)
                }
                Invoke-CMCollectionUpdate -CollectionId $collection.CollectionID
                $deadline = (Get-Date).AddMinutes(4)
                do {
                    Start-Sleep -Seconds 2
                    $current = Get-CMDeviceCollection -Id $collection.CollectionID
                } while ([int]$current.MemberCount -lt $members.Count -and (Get-Date) -lt $deadline)
                if ([int]$current.MemberCount -lt $members.Count) { throw ('The collection {0} did not fill in time.' -f $name) }
                $current
            }
        }

        # Removes what the tests made: deployments and groups of each plan ID, deployments to an audit collection, then the collections.
        function Remove-AuditObject {
            Invoke-Site {
                foreach ($planId in @($script:PlanIds)) {
                    foreach ($deployment in @(Get-CMSoftwareUpdateDeployment | Where-Object { $_.AssignmentName -like ('UpdatePlanner {0} *' -f $planId) })) {
                        Remove-CMSoftwareUpdateDeployment -DeploymentId $deployment.AssignmentID -Force -ErrorAction SilentlyContinue
                    }
                }
                foreach ($deployment in @(Get-CMSoftwareUpdateDeployment | Where-Object { ($script:AuditCollectionIds -contains [string]$_.TargetCollectionID) -or $_.AssignmentName -like ('UpdatePlanner * UPAUDIT-{0}-*' -f $script:RunId) })) {
                    Remove-CMSoftwareUpdateDeployment -DeploymentId $deployment.AssignmentID -Force -ErrorAction SilentlyContinue
                }
                foreach ($planId in @($script:PlanIds)) {
                    foreach ($group in @(Get-CMSoftwareUpdateGroup | Where-Object { $_.LocalizedDisplayName -like ('UpdatePlanner {0} *' -f $planId) })) {
                        Remove-CMSoftwareUpdateGroup -Id $group.CI_ID -Force -ErrorAction SilentlyContinue
                    }
                }
                foreach ($group in @(Get-CMSoftwareUpdateGroup | Where-Object { $_.LocalizedDisplayName -like ('UpdatePlanner * UPAUDIT-{0}-*' -f $script:RunId) })) {
                    Remove-CMSoftwareUpdateGroup -Id $group.CI_ID -Force -ErrorAction SilentlyContinue
                }
                foreach ($collectionId in @($script:AuditCollectionIds)) {
                    Remove-CMDeviceCollection -Id $collectionId -Force -ErrorAction SilentlyContinue
                }
            }
        }

        # The shell functions that show a plan are cut out of the syntax tree of the shipped start script.
        $script:ShellAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:AppRoot 'start-updateplanner.ps1'), [ref]$null, [ref]$null)
    }

    AfterAll {
        try { Remove-AuditObject } finally {
            Set-Location -LiteralPath $script:StartLocation -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue
            Remove-PSDrive -Name $script:Site -PSProvider 'CMSite' -Scope Global -Force -ErrorAction SilentlyContinue
        }
    }

    Context 'Build a plan from the command line (F01)' {
        It 'writes a plan of three real device collections with real software updates and leaves the site unchanged' {
            $before = Get-PlannerObject
            $names = @('All Workstations', 'All Servers', 'Zone 01')
            $start = (Get-Date).Date.AddDays(3)
            $out = Join-Path -Path $script:Work -ChildPath 'f01\update-plan.json'
            $run = Invoke-PlannerScript -Tag 'f01' -Argument @(
                ('-ComputerName ''{0}''' -f $script:Provider), ('-SiteCode ''{0}''' -f $script:Site),
                (ConvertTo-ArgumentText -Name 'TargetCollection' -Value $names),
                ('-StartDate ''{0}''' -f $start.ToString('yyyy-MM-dd')), ('-OutputPath ''{0}''' -f $out))
            $run.ExitCode | Should -Be 0 -Because $run.Output
            Test-Path -LiteralPath $out | Should -BeTrue -Because 'the script writes the JSON plan file'
            Test-Path -LiteralPath ([IO.Path]::ChangeExtension($out, '.md')) | Should -BeTrue -Because 'the script writes the Markdown plan file'
            $file = Get-PlanFile -Path $out
            $file.HasBom | Should -BeFalse
            $file.Plan.Format | Should -Be 'SuiteRingPlan'
            @($file.Plan.Rings).Count | Should -Be 3
            @($file.Plan.Rings | ForEach-Object CollectionName) | Should -Be $names -Because 'the order of the waves is the order of the parameter'
            Invoke-Site {
                foreach ($ring in @($file.Plan.Rings)) {
                    $collection = Get-CMDeviceCollection -Name $ring.CollectionName
                    $ring.CollectionID | Should -Be $collection.CollectionID
                    $ring.MemberCount | Should -Be ([int]$collection.MemberCount)
                    @($ring.MaintenanceWindows).Count | Should -Be @(Get-CMMaintenanceWindow -CollectionId $collection.CollectionID).Count
                    @($ring.Updates).Count | Should -BeGreaterThan 0 -Because ('the site has needed updates for {0}' -f $ring.CollectionName)
                    foreach ($update in @($ring.Updates)) {
                        $real = Get-CMSoftwareUpdate -Id $update.CIId -Fast
                        $real | Should -Not -BeNullOrEmpty -Because ('CI {0} exists on the site' -f $update.CIId)
                        [string]$real.ArticleID | Should -Be ([string]$update.ArticleId)
                        [string]$real.LocalizedDisplayName | Should -Be ([string]$update.Title)
                        [bool]$real.IsExpired | Should -BeFalse
                        [bool]$real.IsSuperseded | Should -BeFalse
                        [int]$real.NumMissing | Should -BeGreaterThan 0
                    }
                }
            }
            $markdown = Get-Content -LiteralPath ([IO.Path]::ChangeExtension($out, '.md')) -Raw
            foreach ($name in $names) { $markdown | Should -Match ([regex]::Escape($name)) }
            $markdown | Should -Match ([regex]::Escape($file.PlanId))
            $after = Get-PlannerObject
            $after.GroupCount | Should -Be $before.GroupCount
            $after.DeploymentCount | Should -Be $before.DeploymentCount
            $after.Groups.Count | Should -Be 0
            $after.Deployments.Count | Should -Be 0
        }
    }

    Context 'Pick the waves, press Build Plan, read the plan grid (F02)' {
        It 'builds the plan with the handler of the Build Plan button and shows it in the grids' {
            $names = @('All Workstations', 'All Servers', 'Zone 01')
            $waveId = Invoke-Site { @($names | ForEach-Object { [string](Get-CMDeviceCollection -Name $_).CollectionID }) }

            # The window code of the shipped start script: the click handler of the button and the functions it calls are cut out of the
            # syntax tree. The controls are real WPF controls that are not shown. The handler hands its background work to
            # Start-BackgroundWork; the stand-in below keeps that work, which then runs in the same kind of runspace as in the window.
            Add-Type -AssemblyName PresentationFramework
            if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'This test creates WPF controls and needs an STA thread. Start the host with -STA.' }
            foreach ($n in 'Show-Plan', 'Get-ReportText', 'Update-ReportText', 'Update-ControlState', 'Update-StatusBarSummary', 'Get-SeverityName', 'Save-SettingsToPrefs') {
                $def = $script:ShellAst.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true)
                . ([scriptblock]::Create($def.Extent.Text))
            }
            $click = $script:ShellAst.Find({ param($x) $x -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $x.Member.Value -eq 'Add_Click' -and $x.Expression.Extent.Text -eq '$btnBuildPlan' }, $true)
            $click | Should -Not -BeNullOrEmpty -Because 'start-updateplanner.ps1 has the click handler of btnBuildPlan'
            $handler = $click.Arguments[0].ScriptBlock.GetScriptBlock()
            function Add-LogLine { param([string]$Text) $script:LogLines += $Text }
            function Set-StatusText { param([string]$Text) $script:StatusText = $Text }
            function Save-UpPreferences { param($Prefs) $script:SavedPrefs = $Prefs }
            function Show-ThemedMessage { param($Owner, $Title, $Message, $Icon) $script:Message = $Message }
            function Start-BackgroundWork { param($Title, $Step, $Work, $Arguments, $OnDone) $script:Captured = @{ Title = $Title; Work = $Work; Arguments = $Arguments; OnDone = $OnDone } }
            $script:LogLines = @(); $script:StatusText = ''; $script:Message = ''; $script:Captured = $null
            $global:Prefs = @{ SiteCode = $script:Site; SMSProvider = $script:Provider }
            $script:Plan = $null; $script:IsBusy = $false
            $script:WaveList = @($waveId | ForEach-Object -Begin { $i = 0 } -Process { [pscustomobject]@{ Id = $_; Name = $names[$i++] } })
            $window = $null
            $dpStartDate = New-Object System.Windows.Controls.DatePicker
            $dpStartDate.SelectedDate = (Get-Date).Date.AddDays(3)
            $txtSpacing = New-Object System.Windows.Controls.TextBox; $txtSpacing.Text = '7'
            $txtDeadline = New-Object System.Windows.Controls.TextBox; $txtDeadline.Text = '3'
            $txtMaxUpdates = New-Object System.Windows.Controls.TextBox; $txtMaxUpdates.Text = '1000'
            $cboSeverity = New-Object System.Windows.Controls.ComboBox
            $chkWsus = New-Object System.Windows.Controls.CheckBox
            $gridPlan = New-Object System.Windows.Controls.DataGrid
            $gridSkipped = New-Object System.Windows.Controls.DataGrid
            $gridPreview = New-Object System.Windows.Controls.DataGrid
            $gridResults = New-Object System.Windows.Controls.DataGrid
            $txtTabSkipped = New-Object System.Windows.Controls.TextBlock
            $txtPlanSummary = New-Object System.Windows.Controls.TextBlock
            $txtReport = New-Object System.Windows.Controls.TextBox
            $rdoHtml = [PSCustomObject]@{ IsChecked = $false }
            $toggleActions = [PSCustomObject]@{ IsOn = $false }
            foreach ($b in 'btnBuildPlan', 'btnOptions', 'btnLoadCollections', 'btnAddWave', 'btnExportJson', 'btnExportMarkdown', 'btnExportHtml', 'btnSendHandoff', 'btnOpenHtml',
                'btnCopyReport', 'btnDryRun', 'btnApply', 'btnRemoveWave', 'btnWaveUp', 'btnWaveDown') { Set-Variable -Name $b -Value ([PSCustomObject]@{ IsEnabled = $false }) }
            try {
                & $handler
                $script:Message | Should -BeNullOrEmpty -Because 'the settings of the window are valid'
                $script:Captured | Should -Not -BeNullOrEmpty -Because 'the handler starts the background work'
                $script:Captured.Title | Should -Be 'Building the Plan'

                $state = [hashtable]::Synchronized(@{ Step = ''; Done = $false; Result = $null; ErrorMsg = $null; Cancel = $false; Notes = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)) })
                $runspace = New-SuiteBgRunspace -ModulePath (Join-Path $script:AppRoot 'Module\UpdatePlannerCommon.psd1') -LogPath (Join-Path $script:Work 'bg.log')
                try {
                    $shell = [powershell]::Create()
                    $shell.Runspace = $runspace
                    [void]$shell.AddScript({
                            param($WorkText, $Arguments, $State)
                            try { $State.Result = & ([scriptblock]::Create($WorkText)) $Arguments $State }
                            catch { $State.ErrorMsg = $_.Exception.Message }
                            finally { $State.Done = $true }
                        }).AddArgument($script:Captured.Work.ToString()).AddArgument($script:Captured.Arguments).AddArgument($state)
                    [void]$shell.BeginInvoke()
                    $limit = (Get-Date).AddMinutes(4)
                    while (-not $state.Done -and (Get-Date) -lt $limit) { Start-Sleep -Milliseconds 200 }
                } finally {
                    $shell.Dispose()
                    $runspace.Dispose()
                }
                $state.Done | Should -BeTrue -Because 'the background work ends'
                $state.ErrorMsg | Should -BeNullOrEmpty
                $plan = @($state.Result)[0]
                $plan | Should -Not -BeNullOrEmpty
                [void]$script:PlanIds.Add([string]$plan.PlanId)
                $plan.LoadComplete | Should -BeTrue -Because (@($plan.LoadNotes) -join ' ')

                # The window then shows the plan.
                & $script:Captured.OnDone $plan
                $gridPlan.Items.Count | Should -Be $plan.Summary.UpdateAssignmentsPlanned
                $gridPlan.Items.Count | Should -BeGreaterThan 3
                @($gridPreview.Items | ForEach-Object Collection) | Should -Be $names -Because 'one preview row for each picked wave, in order'
                $txtPlanSummary.Text | Should -Match ([regex]::Escape($plan.PlanId))
                $txtPlanSummary.Text | Should -Match '3 waves'
                $txtReport.Text | Should -Match ([regex]::Escape($names[2]))
                $btnExportJson.IsEnabled | Should -BeTrue
                $btnSendHandoff.IsEnabled | Should -BeTrue
                $btnDryRun.IsEnabled | Should -BeFalse -Because 'Enable Actions is off'
                $start = [datetime]$dpStartDate.SelectedDate
                Invoke-Site {
                    foreach ($row in @($gridPlan.Items)) {
                        $real = Get-CMSoftwareUpdate -ArticleId ([string]$row.Article -replace '^KB', '') -Fast | Where-Object { $_.LocalizedDisplayName -eq $row.Title }
                        @($real).Count | Should -BeGreaterThan 0 -Because ('{0} is a software update of the site' -f $row.Article)
                        $expectedStart = $start.AddDays(([int]$row.Wave - 1) * 7)
                        $row.Start | Should -Be $expectedStart.ToString('yyyy-MM-dd') -Because 'the dates come from the settings of the window'
                        $row.Deadline | Should -Be $expectedStart.AddDays(3).ToString('yyyy-MM-dd')
                    }
                    foreach ($row in @($gridPreview.Items)) {
                        Get-CMDeviceCollection -Name $row.Collection | Should -Not -BeNullOrEmpty
                    }
                }
            } finally {
                Remove-Variable -Name Prefs -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }

    Context 'Dry run and deploy, with real update groups and deployments' {
        BeforeAll {
            $script:Pilot = New-AuditCollection -Suffix 'Pilot' -SourceCollectionName 'All Workstations'
            $script:Broad = New-AuditCollection -Suffix 'Broad' -SourceCollectionName 'All Servers'
            $script:Start = (Get-Date).Date.AddDays(3)
            $script:DeployArgument = @(
                ('-ComputerName ''{0}''' -f $script:Provider), ('-SiteCode ''{0}''' -f $script:Site),
                (ConvertTo-ArgumentText -Name 'TargetCollection' -Value @($script:Pilot.Name, $script:Broad.Name)),
                ('-StartDate ''{0}''' -f $script:Start.ToString('yyyy-MM-dd')), '-WaveSpacingDays 7', '-DeadlineDays 3')
        }

        It 'creates nothing on the site with Apply and WhatIf (F07)' {
            $before = Get-PlannerObject
            $out = Join-Path -Path $script:Work -ChildPath 'f07\update-plan.json'
            $run = Invoke-PlannerScript -Tag 'f07' -Argument ($script:DeployArgument + @(('-OutputPath ''{0}''' -f $out), '-Apply', '-WhatIf'))
            $run.ExitCode | Should -Be 0 -Because $run.Output
            $file = Get-PlanFile -Path $out
            @($file.Plan.Rings).Count | Should -Be 2
            $results = @($run.Result | Where-Object { $null -ne $_.Wave })
            $results.Count | Should -Be 2 -Because 'one result for each wave that holds updates'
            @($results | ForEach-Object Wave) | Should -Be @($file.Plan.Rings | ForEach-Object Name)
            foreach ($result in $results) {
                $result.Status | Should -Be 'Skipped' -Because ($result | ConvertTo-Json -Compress)
                $result.Message | Should -Be 'Not confirmed or WhatIf.'
                $result.AssignmentId | Should -BeNullOrEmpty
            }
            $after = Get-PlannerObject
            $after.GroupCount | Should -Be $before.GroupCount
            $after.DeploymentCount | Should -Be $before.DeploymentCount
            Invoke-Site {
                @(Get-CMSoftwareUpdateGroup | Where-Object { $_.LocalizedDisplayName -like ('*{0}*' -f $file.PlanId) }).Count | Should -Be 0
                @(Get-CMSoftwareUpdateDeployment | Where-Object { $_.AssignmentName -like ('*{0}*' -f $file.PlanId) }).Count | Should -Be 0
                @(Get-CMSoftwareUpdateDeployment | Where-Object { @($script:Pilot.CollectionID, $script:Broad.CollectionID) -contains [string]$_.TargetCollectionID }).Count | Should -Be 0
            }
        }

        It 'creates one update group and one deployment for each wave, as the plan says (F08)' {
            $before = Get-PlannerObject
            $out = Join-Path -Path $script:Work -ChildPath 'f08\update-plan.json'
            $run = Invoke-PlannerScript -Tag 'f08' -Argument ($script:DeployArgument + @(('-OutputPath ''{0}''' -f $out), '-Apply', '-Confirm:$false'))
            $file = Get-PlanFile -Path $out
            $run.ExitCode | Should -Be 0 -Because $run.Output
            $results = @($run.Result | Where-Object { $null -ne $_.Wave })
            $results.Count | Should -Be 2
            $after = Get-PlannerObject
            $after.GroupCount | Should -Be ($before.GroupCount + 2)
            $after.DeploymentCount | Should -Be ($before.DeploymentCount + 2)
            Invoke-Site {
                foreach ($ring in @($file.Plan.Rings)) {
                    $name = 'UpdatePlanner {0} {1}' -f $file.PlanId, $ring.Name
                    $result = $results | Where-Object { $_.Wave -eq $ring.Name }
                    $result.Status | Should -Be 'Created' -Because ([string]$result.Message + ' ' + [string]$result.Detail)
                    $group = @(Get-CMSoftwareUpdateGroup -Name $name)
                    $group.Count | Should -Be 1 -Because ('the update group {0}' -f $name)
                    $group[0].LocalizedDisplayName | Should -Be $name
                    $members = @(Get-CMSoftwareUpdate -UpdateGroupName $name -Fast | ForEach-Object { [int]$_.CI_ID } | Sort-Object)
                    $members | Should -Be @($ring.Updates | ForEach-Object { [int]$_.CIId } | Sort-Object) -Because 'the group holds the updates of the wave'
                    $deployment = @(Get-CMSoftwareUpdateDeployment | Where-Object { $_.AssignmentName -eq $name })
                    $deployment.Count | Should -Be 1 -Because ('the deployment {0}' -f $name)
                    $deployment[0].AssignmentID | Should -Be ([int]$result.AssignmentId)
                    [string]$deployment[0].TargetCollectionID | Should -Be ([string]$ring.CollectionID)
                    @($deployment[0].AssignedCIs | ForEach-Object { [int]$_ } | Sort-Object) | Should -Be $members -Because 'the deployment is for the updates of the group'
                    $deployment[0].EnforcementDeadline | Should -Not -BeNullOrEmpty -Because 'a Required deployment has a deadline'
                    [bool]$deployment[0].UseGMTTimes | Should -BeFalse -Because 'the plan uses local time'
                    (ConvertTo-SiteWallClock -Value $deployment[0].StartTime).ToString('yyyy-MM-dd HH:mm') | Should -Be ('{0} 00:00' -f $ring.StartDate)
                    (ConvertTo-SiteWallClock -Value $deployment[0].EnforcementDeadline).ToString('yyyy-MM-dd HH:mm') | Should -Be ('{0} 00:00' -f $ring.DeadlineDate)
                    [bool]$deployment[0].OverrideServiceWindows | Should -BeFalse
                    [bool]$deployment[0].RebootOutsideOfServiceWindows | Should -BeFalse
                }
            }
        }
    }
}
