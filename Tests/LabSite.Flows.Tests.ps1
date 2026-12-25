#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.1.0' }
[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'The cut-out shell functions read these stand-in controls through scope.')]
[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'The shell keeps its preferences in globals; the tests set the same names.')]
param ()
# Real flows against a live ConfigMgr site. No mock stands between the test and the site. Each flow
# comes in by the door of the user (the shipped script in its own process, or the shipped handler code
# in a background runspace), uses the real software updates and device collections of the site, and
# reads the effect back from the site with the ConfigMgr cmdlets.
#
# Run these tests on the lab, never against a production site.
#
# Switches (environment variables):
#   UP_LAB_PROVIDER      The SMS Provider name. Without it and UP_LAB_SITE, every test is skipped.
#   UP_LAB_SITE          The site code.
#   UP_LAB_ALLOW_WRITE   Set it to 1 to run the two tests that write to the site (F07 and F08). F07 runs the script with
#                        -Apply -WhatIf and must write nothing. F08 runs -Apply and is the writer: it creates two software
#                        update groups and two deployments. Without the switch only the read tests (F01 and F02) run.
#
# Preconditions of the site (a test is skipped with the reason when one is absent):
#   - The console module is installed on the computer that runs the tests.
#   - The device collections All Workstations, All Servers and Zone 01 exist and each has at least one member.
#   - The site has software updates that these collections need (the tests fail when it has none).
#
# Objects that the tests create carry the prefix UPAUDIT-<RunId>- (device collections) or the plan ID of the run
# (update groups and deployments). The cleanup removes every one of them, also after a failed test, and then asks the site
# again for them: it fails when anything is left. A run also removes UPAUDIT- collections that are older than one hour
# (leftovers of a killed run), together with the deployments and update groups that point to them.

BeforeDiscovery {
    $script:SkipReason = ''
    if ([string]::IsNullOrWhiteSpace($env:UP_LAB_PROVIDER) -or [string]::IsNullOrWhiteSpace($env:UP_LAB_SITE)) {
        $script:SkipReason = 'UP_LAB_PROVIDER and UP_LAB_SITE do not name a lab site.'
    } else {
        . "$PSScriptRoot\TestHelpers.ps1"
        Import-AppModule
        $objConsole = Test-UpConsoleModule
        if (-not $objConsole.Available) { $script:SkipReason = ('The console module is missing: {0}' -f $objConsole.Message) }
    }
    $script:SkipSite = -not [string]::IsNullOrEmpty($script:SkipReason)
    $script:SkipWrite = $script:SkipSite -or ($env:UP_LAB_ALLOW_WRITE -ne '1')
    if ($script:SkipSite) { Write-Host ('Live site flows are skipped: {0}' -f $script:SkipReason) }
}

if ($script:SkipSite) {
    Describe 'Real flows on a live site (not run)' {
        It ('is skipped: {0}' -f $script:SkipReason) -Skip { }
    }
}

Describe 'Real flows on a live site' -Skip:$script:SkipSite {
    BeforeAll {
        $script:SetupDone = $false
        . "$PSScriptRoot\TestHelpers.ps1"
        Import-AppModule
        $script:Provider = [string]$env:UP_LAB_PROVIDER
        $script:Site = [string]$env:UP_LAB_SITE
        $script:RunId = [guid]::NewGuid().ToString('N').Substring(0, 8)
        $script:Exe = (Get-Process -Id $PID).Path
        $script:Work = Join-Path -Path ([IO.Path]::GetTempPath()) -ChildPath ('UPAUDIT-{0}' -f $script:RunId)
        New-Item -ItemType Directory -Path $script:Work -Force | Out-Null
        $script:PlanIds = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $script:RequiredCollection = @('All Workstations', 'All Servers', 'Zone 01')
        $script:Precondition = ''

        $objCheck = Test-UpConsoleModule
        if (-not $objCheck.Available) { throw ('The console module is missing: {0}' -f $objCheck.Message) }
        Import-Module -Name $objCheck.Path -Global -DisableNameChecking -ErrorAction Stop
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
            # Windows PowerShell 5.1 turns a line on the standard error stream of the child into a terminating error when the
            # preference is Stop. The preference is local to this function, so the output and the exit code survive.
            $ErrorActionPreference = 'Continue'
            $strResultPath = Join-Path -Path $script:Work -ChildPath ('{0}-result.json' -f $Tag)
            $strScriptPath = Join-Path -Path $script:AppRoot -ChildPath 'Invoke-UpdatePlanner.ps1'
            $strCommand = '$global:LASTEXITCODE = 0; & ''{0}'' {1} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath ''{2}'' -Encoding UTF8; exit $LASTEXITCODE' -f $strScriptPath, ($Argument -join ' '), $strResultPath
            $strOutput = & $script:Exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $strCommand 2>&1 | Out-String
            $intExit = $LASTEXITCODE
            $objResult = $null
            if (Test-Path -LiteralPath $strResultPath) {
                $strRaw = Get-Content -LiteralPath $strResultPath -Raw
                if (-not [string]::IsNullOrWhiteSpace($strRaw)) { $objResult = $strRaw | ConvertFrom-Json }
            }
            [pscustomobject]@{ ExitCode = $intExit; Output = $strOutput; Result = @($objResult) }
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
            $arrByte = [IO.File]::ReadAllBytes($Path)
            $boolHasBom = ($arrByte.Length -ge 3 -and $arrByte[0] -eq 0xEF -and $arrByte[1] -eq 0xBB -and $arrByte[2] -eq 0xBF)
            $strText = [Text.UTF8Encoding]::new($false).GetString($arrByte)
            $objPlan = $strText.TrimStart([char]0xFEFF) | ConvertFrom-Json
            $strPlanId = ([string]$objPlan.Name) -replace '^UpdatePlanner-', ''
            if (-not $script:PlanIds.Contains($strPlanId)) { $script:PlanIds.Add($strPlanId) }
            [pscustomobject]@{ Plan = $objPlan; PlanId = $strPlanId; HasBom = $boolHasBom }
        }

        # The site-wide counts are a secondary check only: other sessions use the lab at the same time.
        function Get-SiteCount {
            Invoke-Site {
                [pscustomobject]@{
                    GroupCount = @(Get-CMSoftwareUpdateGroup).Count
                    DeploymentCount = @(Get-CMSoftwareUpdateDeployment).Count
                }
            }
        }

        # The update groups and the deployments that carry the plan ID of this run in their names.
        function Get-PlanObject {
            param([Parameter(Mandatory)][string]$PlanId)
            Invoke-Site {
                [pscustomobject]@{
                    Groups = @(Get-CMSoftwareUpdateGroup | Where-Object { $_.LocalizedDisplayName -like ('UpdatePlanner {0} *' -f $PlanId) })
                    Deployments = @(Get-CMSoftwareUpdateDeployment | Where-Object { $_.AssignmentName -like ('UpdatePlanner {0} *' -f $PlanId) })
                }
            }
        }

        function Test-AnyLike {
            param([string]$Text, [string[]]$Pattern)
            foreach ($strPattern in @($Pattern)) { if ($Text -like $strPattern) { return $true } }
            $false
        }

        # Finds what the tests made: the audit collections that match the filter (and are older than the age, when one is given),
        # the deployments that point to them or carry a plan ID, and the update groups named for a plan ID or a wave of them.
        function Get-AuditObject {
            param([string[]]$PlanId = @(), [Parameter(Mandatory)][string]$CollectionFilter, [int]$OlderThanHours = 0)
            Invoke-Site {
                $dtCutoff = (Get-Date).AddHours(-$OlderThanHours)
                $arrCollection = @(Get-CMDeviceCollection | Where-Object {
                        $_.Name -like $CollectionFilter -and ($OlderThanHours -eq 0 -or $null -eq $_.LastChangeTime -or [datetime]$_.LastChangeTime -lt $dtCutoff)
                    })
                $arrCollectionId = @($arrCollection | ForEach-Object { [string]$_.CollectionID })
                $arrPattern = @(@($PlanId) | Where-Object { $_ } | ForEach-Object { 'UpdatePlanner {0} *' -f $_ }) + @($arrCollection | ForEach-Object { 'UpdatePlanner * {0}' -f $_.Name })
                [pscustomobject]@{
                    Collections = $arrCollection
                    Deployments = @(Get-CMSoftwareUpdateDeployment | Where-Object { ($arrCollectionId -contains [string]$_.TargetCollectionID) -or (Test-AnyLike -Text $_.AssignmentName -Pattern $arrPattern) })
                    Groups = @(Get-CMSoftwareUpdateGroup | Where-Object { Test-AnyLike -Text $_.LocalizedDisplayName -Pattern $arrPattern })
                }
            }
        }

        # Removes what Get-AuditObject finds, asks the site again with the same filters and throws when anything is left.
        function Remove-AuditObject {
            param([string[]]$PlanId = @(), [Parameter(Mandatory)][string]$CollectionFilter, [int]$OlderThanHours = 0)
            $objFound = Get-AuditObject -PlanId $PlanId -CollectionFilter $CollectionFilter -OlderThanHours $OlderThanHours
            Invoke-Site {
                foreach ($objDeployment in @($objFound.Deployments)) { Remove-CMSoftwareUpdateDeployment -DeploymentId $objDeployment.AssignmentID -Force -ErrorAction SilentlyContinue }
                foreach ($objGroup in @($objFound.Groups)) { Remove-CMSoftwareUpdateGroup -Id $objGroup.CI_ID -Force -ErrorAction SilentlyContinue }
                foreach ($objCollection in @($objFound.Collections)) { Remove-CMDeviceCollection -Id $objCollection.CollectionID -Force -ErrorAction SilentlyContinue }
            }
            $objLeft = Get-AuditObject -PlanId $PlanId -CollectionFilter $CollectionFilter -OlderThanHours $OlderThanHours
            $arrLeft = @(@($objLeft.Deployments) | ForEach-Object { 'deployment {0}' -f $_.AssignmentName }) +
                @(@($objLeft.Groups) | ForEach-Object { 'update group {0}' -f $_.LocalizedDisplayName }) +
                @(@($objLeft.Collections) | ForEach-Object { 'collection {0}' -f $_.Name })
            if ($arrLeft.Count -gt 0) { throw ('The cleanup left {0} object(s) on the site: {1}' -f $arrLeft.Count, ($arrLeft -join '; ')) }
        }

        function New-AuditCollection {
            param([Parameter(Mandatory)][string]$Suffix, [Parameter(Mandatory)][string]$SourceCollectionName)
            Invoke-Site {
                $arrMember = @(Get-CMCollectionMember -CollectionName $SourceCollectionName)
                if ($arrMember.Count -eq 0) { throw ('The collection {0} has no member.' -f $SourceCollectionName) }
                $strName = 'UPAUDIT-{0}-{1}' -f $script:RunId, $Suffix
                $objCollection = New-CMDeviceCollection -Name $strName -LimitingCollectionName 'All Systems' -RefreshType None -Comment 'Created by the Update Planner lab test. Safe to delete.' -ErrorAction Stop
                foreach ($objMember in $arrMember) {
                    [void](Add-CMDeviceCollectionDirectMembershipRule -CollectionId $objCollection.CollectionID -ResourceId $objMember.ResourceID -ErrorAction Stop)
                }
                Invoke-CMCollectionUpdate -CollectionId $objCollection.CollectionID
                $dtDeadline = (Get-Date).AddMinutes(4)
                do {
                    Start-Sleep -Seconds 2
                    $objCurrent = Get-CMDeviceCollection -Id $objCollection.CollectionID
                } while ([int]$objCurrent.MemberCount -lt $arrMember.Count -and (Get-Date) -lt $dtDeadline)
                if ([int]$objCurrent.MemberCount -lt $arrMember.Count) { throw ('The collection {0} did not fill in time.' -f $strName) }
                $objCurrent
            }
        }

        # The shell functions that show a plan are cut out of the syntax tree of the shipped start script.
        $script:ShellAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:AppRoot 'start-updateplanner.ps1'), [ref]$null, [ref]$null)
        $script:SetupDone = $true

        # Leftovers of a killed run: audit collections older than one hour, with what points to them.
        Remove-AuditObject -CollectionFilter 'UPAUDIT-*' -OlderThanHours 1

        # The preconditions of the site. A test that needs them is skipped with the reason.
        $arrProblem = foreach ($strCollectionName in $script:RequiredCollection) {
            $objFound = Invoke-Site { Get-CMDeviceCollection -Name $strCollectionName }
            if ($null -eq $objFound) { 'the collection {0} does not exist' -f $strCollectionName }
            elseif ([int]$objFound.MemberCount -lt 1) { 'the collection {0} has no member' -f $strCollectionName }
        }
        if (@($arrProblem).Count -gt 0) { $script:Precondition = 'The site does not meet the preconditions: {0}.' -f (@($arrProblem) -join '; ') }
    }

    AfterAll {
        try {
            if ($script:SetupDone) { Remove-AuditObject -PlanId @($script:PlanIds) -CollectionFilter ('UPAUDIT-{0}-*' -f $script:RunId) }
        } finally {
            if ($script:StartLocation) { Set-Location -LiteralPath $script:StartLocation -ErrorAction SilentlyContinue }
            if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
            if ($script:SetupDone) { Remove-PSDrive -Name $script:Site -PSProvider 'CMSite' -Scope Global -Force -ErrorAction SilentlyContinue }
        }
    }

    Context 'Build a plan from the command line (F01)' {
        It 'writes a plan of three real device collections with real software updates and leaves the site unchanged' {
            if ($script:Precondition) { Set-ItResult -Skipped -Because $script:Precondition; return }
            $objBefore = Get-SiteCount
            $arrName = $script:RequiredCollection
            $dtStart = (Get-Date).Date.AddDays(3)
            $strOut = Join-Path -Path $script:Work -ChildPath 'f01\update-plan.json'
            $objRun = Invoke-PlannerScript -Tag 'f01' -Argument @(
                ('-ComputerName ''{0}''' -f $script:Provider), ('-SiteCode ''{0}''' -f $script:Site),
                (ConvertTo-ArgumentText -Name 'TargetCollection' -Value $arrName),
                ('-StartDate ''{0}''' -f $dtStart.ToString('yyyy-MM-dd')), ('-OutputPath ''{0}''' -f $strOut))
            $objRun.ExitCode | Should -Be 0 -Because $objRun.Output
            Test-Path -LiteralPath $strOut | Should -BeTrue -Because 'the script writes the JSON plan file'
            Test-Path -LiteralPath ([IO.Path]::ChangeExtension($strOut, '.md')) | Should -BeTrue -Because 'the script writes the Markdown plan file'
            $objFile = Get-PlanFile -Path $strOut
            $objFile.HasBom | Should -BeFalse
            $objFile.Plan.Format | Should -Be 'SuiteRingPlan'
            @($objFile.Plan.Rings).Count | Should -Be 3
            @($objFile.Plan.Rings | ForEach-Object CollectionName) | Should -Be $arrName -Because 'the order of the waves is the order of the parameter'
            Invoke-Site {
                foreach ($objRing in @($objFile.Plan.Rings)) {
                    $objCollection = Get-CMDeviceCollection -Name $objRing.CollectionName
                    $objRing.CollectionID | Should -Be $objCollection.CollectionID
                    $objRing.MemberCount | Should -Be ([int]$objCollection.MemberCount)
                    @($objRing.MaintenanceWindows).Count | Should -Be @(Get-CMMaintenanceWindow -CollectionId $objCollection.CollectionID).Count
                    @($objRing.Updates).Count | Should -BeGreaterThan 0 -Because ('the site has needed updates for {0}' -f $objRing.CollectionName)
                    foreach ($objUpdate in @($objRing.Updates)) {
                        $objReal = Get-CMSoftwareUpdate -Id $objUpdate.CIId -Fast
                        $objReal | Should -Not -BeNullOrEmpty -Because ('CI {0} exists on the site' -f $objUpdate.CIId)
                        [string]$objReal.ArticleID | Should -Be ([string]$objUpdate.ArticleId)
                        [string]$objReal.LocalizedDisplayName | Should -Be ([string]$objUpdate.Title)
                        [bool]$objReal.IsExpired | Should -BeFalse
                        [bool]$objReal.IsSuperseded | Should -BeFalse
                        [int]$objReal.NumMissing | Should -BeGreaterThan 0
                    }
                }
            }
            $strMarkdown = Get-Content -LiteralPath ([IO.Path]::ChangeExtension($strOut, '.md')) -Raw
            foreach ($strName in $arrName) { $strMarkdown | Should -Match ([regex]::Escape($strName)) }
            $strMarkdown | Should -Match ([regex]::Escape($objFile.PlanId))
            # The objects of this plan are the first check: a plan without -Apply creates none. The counts are the second check.
            $objPlanObject = Get-PlanObject -PlanId $objFile.PlanId
            $objPlanObject.Groups.Count | Should -Be 0 -Because 'no update group carries the plan ID'
            $objPlanObject.Deployments.Count | Should -Be 0 -Because 'no deployment carries the plan ID'
            $objAfter = Get-SiteCount
            $objAfter.GroupCount | Should -Be $objBefore.GroupCount
            $objAfter.DeploymentCount | Should -Be $objBefore.DeploymentCount
        }
    }

    Context 'Pick the waves, press Build Plan, read the plan grid (F02)' {
        It 'builds the plan with the handler of the Build Plan button and shows it in the grids' {
            if ($script:Precondition) { Set-ItResult -Skipped -Because $script:Precondition; return }
            $arrName = $script:RequiredCollection
            $arrWaveId = Invoke-Site { @($arrName | ForEach-Object { [string](Get-CMDeviceCollection -Name $_).CollectionID }) }

            # The window code of the shipped start script: the click handler of the button and the functions it calls are cut out of the
            # syntax tree. The controls are real WPF controls that are not shown. The handler hands its background work to
            # Start-BackgroundWork; the stand-in below keeps that work, which then runs in the same kind of runspace as in the window.
            Add-Type -AssemblyName PresentationFramework
            if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'This test creates WPF controls and needs an STA thread. Start the host with -STA.' }
            foreach ($strFunction in 'Show-Plan', 'Get-ReportText', 'Update-ReportText', 'Update-ControlState', 'Update-StatusBarSummary', 'Get-SeverityName', 'Save-SettingsToPrefs') {
                $objDefinition = $script:ShellAst.Find({ param($objNode) $objNode -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $objNode.Name -eq $strFunction }, $true)
                . ([scriptblock]::Create($objDefinition.Extent.Text))
            }
            $objClick = $script:ShellAst.Find({ param($objNode) $objNode -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $objNode.Member.Value -eq 'Add_Click' -and $objNode.Expression.Extent.Text -eq '$btnBuildPlan' }, $true)
            $objClick | Should -Not -BeNullOrEmpty -Because 'start-updateplanner.ps1 has the click handler of btnBuildPlan'
            $sbHandler = $objClick.Arguments[0].ScriptBlock.GetScriptBlock()
            function Add-LogLine { param([string]$Text) $script:LogLines += $Text }
            function Set-StatusText { param([string]$Text) $script:StatusText = $Text }
            function Save-UpPreferences { param($Prefs) $script:SavedPrefs = $Prefs }
            function Show-ThemedMessage { param($Owner, $Title, $Message, $Icon) $script:Message = $Message }
            function Start-BackgroundWork { param($Title, $Step, $Work, $Arguments, $OnDone) $script:Captured = @{ Title = $Title; Work = $Work; Arguments = $Arguments; OnDone = $OnDone } }
            $script:LogLines = @(); $script:StatusText = ''; $script:Message = ''; $script:Captured = $null
            $global:Prefs = @{ SiteCode = $script:Site; SMSProvider = $script:Provider }
            $script:Plan = $null; $script:IsBusy = $false
            $script:WaveList = @($arrWaveId | ForEach-Object -Begin { $intIndex = 0 } -Process { [pscustomobject]@{ Id = $_; Name = $arrName[$intIndex++] } })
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
            foreach ($strButton in 'btnBuildPlan', 'btnOptions', 'btnLoadCollections', 'btnAddWave', 'btnExportJson', 'btnExportMarkdown', 'btnExportHtml', 'btnSendHandoff', 'btnOpenHtml',
                'btnCopyReport', 'btnDryRun', 'btnApply', 'btnRemoveWave', 'btnWaveUp', 'btnWaveDown') { Set-Variable -Name $strButton -Value ([PSCustomObject]@{ IsEnabled = $false }) }
            try {
                & $sbHandler
                $script:Message | Should -BeNullOrEmpty -Because 'the settings of the window are valid'
                $script:Captured | Should -Not -BeNullOrEmpty -Because 'the handler starts the background work'
                $script:Captured.Title | Should -Be 'Building the Plan'

                $hashState = [hashtable]::Synchronized(@{ Step = ''; Done = $false; Result = $null; ErrorMsg = $null; Cancel = $false; Notes = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)) })
                $objRunspace = New-SuiteBgRunspace -ModulePath (Join-Path $script:AppRoot 'Module\UpdatePlannerCommon.psd1') -LogPath (Join-Path $script:Work 'bg.log')
                try {
                    $objShell = [powershell]::Create()
                    $objShell.Runspace = $objRunspace
                    [void]$objShell.AddScript({
                            param($WorkText, $Arguments, $State)
                            try { $State.Result = & ([scriptblock]::Create($WorkText)) $Arguments $State }
                            catch { $State.ErrorMsg = $_.Exception.Message }
                            finally { $State.Done = $true }
                        }).AddArgument($script:Captured.Work.ToString()).AddArgument($script:Captured.Arguments).AddArgument($hashState)
                    [void]$objShell.BeginInvoke()
                    $dtLimit = (Get-Date).AddMinutes(4)
                    while (-not $hashState.Done -and (Get-Date) -lt $dtLimit) { Start-Sleep -Milliseconds 200 }
                } finally {
                    $objShell.Dispose()
                    $objRunspace.Dispose()
                }
                $hashState.Done | Should -BeTrue -Because 'the background work ends'
                $hashState.ErrorMsg | Should -BeNullOrEmpty
                $objPlan = @($hashState.Result)[0]
                $objPlan | Should -Not -BeNullOrEmpty
                [void]$script:PlanIds.Add([string]$objPlan.PlanId)
                $objPlan.LoadComplete | Should -BeTrue -Because (@($objPlan.LoadNotes) -join ' ')

                # The window then shows the plan.
                & $script:Captured.OnDone $objPlan
                $gridPlan.Items.Count | Should -Be $objPlan.Summary.UpdateAssignmentsPlanned
                $gridPlan.Items.Count | Should -BeGreaterThan 3
                @($gridPreview.Items | ForEach-Object Collection) | Should -Be $arrName -Because 'one preview row for each picked wave, in order'
                $txtPlanSummary.Text | Should -Match ([regex]::Escape($objPlan.PlanId))
                $txtPlanSummary.Text | Should -Match '3 waves'
                $txtReport.Text | Should -Match ([regex]::Escape($arrName[2]))
                $btnExportJson.IsEnabled | Should -BeTrue
                $btnSendHandoff.IsEnabled | Should -BeTrue
                $btnDryRun.IsEnabled | Should -BeFalse -Because 'Enable Actions is off'
                $dtStart = [datetime]$dpStartDate.SelectedDate
                Invoke-Site {
                    foreach ($objRow in @($gridPlan.Items)) {
                        $objReal = Get-CMSoftwareUpdate -ArticleId ([string]$objRow.Article -replace '^KB', '') -Fast | Where-Object { $_.LocalizedDisplayName -eq $objRow.Title }
                        @($objReal).Count | Should -BeGreaterThan 0 -Because ('{0} is a software update of the site' -f $objRow.Article)
                        $dtExpectedStart = $dtStart.AddDays(([int]$objRow.Wave - 1) * 7)
                        $objRow.Start | Should -Be $dtExpectedStart.ToString('yyyy-MM-dd') -Because 'the dates come from the settings of the window'
                        $objRow.Deadline | Should -Be $dtExpectedStart.AddDays(3).ToString('yyyy-MM-dd')
                    }
                    foreach ($objRow in @($gridPreview.Items)) {
                        Get-CMDeviceCollection -Name $objRow.Collection | Should -Not -BeNullOrEmpty
                    }
                }
                # The plan was built and nothing was applied: no update group or deployment carries its plan ID.
                $objPlanObject = Get-PlanObject -PlanId ([string]$objPlan.PlanId)
                $objPlanObject.Groups.Count | Should -Be 0
                $objPlanObject.Deployments.Count | Should -Be 0
            } finally {
                Remove-Variable -Name Prefs -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }

    # The two tests below write to the site. They run only with UP_LAB_ALLOW_WRITE=1 and a lab site that meets the preconditions.
    if ($script:SkipWrite -and -not $script:SkipSite) {
        Context 'Dry run and deploy, with real update groups and deployments (not run)' {
            It 'is skipped: UP_LAB_ALLOW_WRITE is not 1. The tests create update groups and deployments on the site.' -Skip { }
        }
    }

    Context 'Dry run and deploy, with real update groups and deployments' -Skip:$script:SkipWrite {
        BeforeAll {
            if (-not $script:Precondition) {
                $script:Pilot = New-AuditCollection -Suffix 'Pilot' -SourceCollectionName 'All Workstations'
                $script:Broad = New-AuditCollection -Suffix 'Broad' -SourceCollectionName 'All Servers'
                $script:StartDate = (Get-Date).Date.AddDays(3)
                $script:DeployArgument = @(
                    ('-ComputerName ''{0}''' -f $script:Provider), ('-SiteCode ''{0}''' -f $script:Site),
                    (ConvertTo-ArgumentText -Name 'TargetCollection' -Value @($script:Pilot.Name, $script:Broad.Name)),
                    ('-StartDate ''{0}''' -f $script:StartDate.ToString('yyyy-MM-dd')), '-WaveSpacingDays 7', '-DeadlineDays 3')

                # The cleanup finds the update groups and the deployments of the run by the collection name. The wave name is
                # 'Wave <n> <collection name>' and the group and the deployment are named 'UpdatePlanner <PlanId> <wave name>', so
                # every one of them contains the name 'UPAUDIT-<RunId>-...' of an audit collection. A plan without -Apply writes
                # nothing to the site. The check below runs one before the writing test and stops that test when a name is wrong.
                $script:WaveNameProblem = ''
                $strCheckPath = Join-Path -Path $script:Work -ChildPath 'wave-check\update-plan.json'
                $objCheckRun = Invoke-PlannerScript -Tag 'wavecheck' -Argument ($script:DeployArgument + @(('-OutputPath ''{0}''' -f $strCheckPath)))
                if ($objCheckRun.ExitCode -ne 0) { $script:WaveNameProblem = 'The plan run for the wave name check failed: {0}' -f $objCheckRun.Output }
                else {
                    $objCheckFile = Get-PlanFile -Path $strCheckPath
                    foreach ($objRing in @($objCheckFile.Plan.Rings)) {
                        if ([string]$objRing.Name -notlike ('*UPAUDIT-{0}-*' -f $script:RunId)) { $script:WaveNameProblem = 'The wave name {0} does not hold the name of an audit collection.' -f $objRing.Name }
                    }
                }
            }
        }

        It 'creates nothing on the site with Apply and WhatIf (F07)' {
            if ($script:Precondition) { Set-ItResult -Skipped -Because $script:Precondition; return }
            $objBefore = Get-SiteCount
            $strOut = Join-Path -Path $script:Work -ChildPath 'f07\update-plan.json'
            $objRun = Invoke-PlannerScript -Tag 'f07' -Argument ($script:DeployArgument + @(('-OutputPath ''{0}''' -f $strOut), '-Apply', '-WhatIf'))
            $objRun.ExitCode | Should -Be 0 -Because $objRun.Output
            $objFile = Get-PlanFile -Path $strOut
            @($objFile.Plan.Rings).Count | Should -Be 2
            $arrResult = @($objRun.Result | Where-Object { $null -ne $_.Wave })
            $arrResult.Count | Should -Be 2 -Because 'one result for each wave that holds updates'
            @($arrResult | ForEach-Object Wave) | Should -Be @($objFile.Plan.Rings | ForEach-Object Name)
            foreach ($objResult in $arrResult) {
                $objResult.Status | Should -Be 'Skipped' -Because ($objResult | ConvertTo-Json -Compress)
                $objResult.Message | Should -Be 'Not confirmed or WhatIf.'
                $objResult.AssignmentId | Should -BeNullOrEmpty
            }
            # The objects of this run are the first check: no update group, no deployment of the plan ID, no deployment to an audit collection.
            $objPlanObject = Get-PlanObject -PlanId $objFile.PlanId
            $objPlanObject.Groups.Count | Should -Be 0
            $objPlanObject.Deployments.Count | Should -Be 0
            $objAudit = Get-AuditObject -PlanId @($objFile.PlanId) -CollectionFilter ('UPAUDIT-{0}-*' -f $script:RunId)
            $objAudit.Deployments.Count | Should -Be 0 -Because 'no deployment points to an audit collection'
            $objAudit.Groups.Count | Should -Be 0
            # The site-wide counts are the second check.
            $objAfter = Get-SiteCount
            $objAfter.GroupCount | Should -Be $objBefore.GroupCount
            $objAfter.DeploymentCount | Should -Be $objBefore.DeploymentCount
        }

        It 'creates one update group and one deployment for each wave, as the plan says (F08)' {
            if ($script:Precondition) { Set-ItResult -Skipped -Because $script:Precondition; return }
            $script:WaveNameProblem | Should -BeNullOrEmpty -Because 'the cleanup finds the objects of the run by the collection name in the wave name'
            $objBefore = Get-SiteCount
            $strOut = Join-Path -Path $script:Work -ChildPath 'f08\update-plan.json'
            $objRun = Invoke-PlannerScript -Tag 'f08' -Argument ($script:DeployArgument + @(('-OutputPath ''{0}''' -f $strOut), '-Apply', '-Confirm:$false'))
            $objFile = Get-PlanFile -Path $strOut
            $objRun.ExitCode | Should -Be 0 -Because $objRun.Output
            $arrResult = @($objRun.Result | Where-Object { $null -ne $_.Wave })
            $arrResult.Count | Should -Be 2
            # The objects of this plan ID are the first check: exactly two groups and two deployments, one for each wave.
            $objPlanObject = Get-PlanObject -PlanId $objFile.PlanId
            $objPlanObject.Groups.Count | Should -Be 2
            $objPlanObject.Deployments.Count | Should -Be 2
            Invoke-Site {
                foreach ($objRing in @($objFile.Plan.Rings)) {
                    $strName = 'UpdatePlanner {0} {1}' -f $objFile.PlanId, $objRing.Name
                    $objResult = $arrResult | Where-Object { $_.Wave -eq $objRing.Name }
                    $objResult.Status | Should -Be 'Created' -Because ([string]$objResult.Message + ' ' + [string]$objResult.Detail)
                    $arrGroup = @(Get-CMSoftwareUpdateGroup -Name $strName)
                    $arrGroup.Count | Should -Be 1 -Because ('the update group {0}' -f $strName)
                    $arrGroup[0].LocalizedDisplayName | Should -Be $strName
                    $arrMember = @(Get-CMSoftwareUpdate -UpdateGroupName $strName -Fast | ForEach-Object { [int]$_.CI_ID } | Sort-Object)
                    $arrMember | Should -Be @($objRing.Updates | ForEach-Object { [int]$_.CIId } | Sort-Object) -Because 'the group holds the updates of the wave'
                    $arrDeployment = @(Get-CMSoftwareUpdateDeployment | Where-Object { $_.AssignmentName -eq $strName })
                    $arrDeployment.Count | Should -Be 1 -Because ('the deployment {0}' -f $strName)
                    $arrDeployment[0].AssignmentID | Should -Be ([int]$objResult.AssignmentId)
                    [string]$arrDeployment[0].TargetCollectionID | Should -Be ([string]$objRing.CollectionID)
                    @($arrDeployment[0].AssignedCIs | ForEach-Object { [int]$_ } | Sort-Object) | Should -Be $arrMember -Because 'the deployment is for the updates of the group'
                    $arrDeployment[0].EnforcementDeadline | Should -Not -BeNullOrEmpty -Because 'a Required deployment has a deadline'
                    [bool]$arrDeployment[0].UseGMTTimes | Should -BeFalse -Because 'the plan uses local time'
                    (ConvertTo-SiteWallClock -Value $arrDeployment[0].StartTime).ToString('yyyy-MM-dd HH:mm') | Should -Be ('{0} 00:00' -f $objRing.StartDate)
                    (ConvertTo-SiteWallClock -Value $arrDeployment[0].EnforcementDeadline).ToString('yyyy-MM-dd HH:mm') | Should -Be ('{0} 00:00' -f $objRing.DeadlineDate)
                    [bool]$arrDeployment[0].OverrideServiceWindows | Should -BeFalse
                    [bool]$arrDeployment[0].RebootOutsideOfServiceWindows | Should -BeFalse
                }
            }
            # The site-wide counts are the second check.
            $objAfter = Get-SiteCount
            $objAfter.GroupCount | Should -Be ($objBefore.GroupCount + 2)
            $objAfter.DeploymentCount | Should -Be ($objBefore.DeploymentCount + 2)
        }
    }
}
