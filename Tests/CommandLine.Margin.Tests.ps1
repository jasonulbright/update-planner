#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.1.0' }
[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingComputerNameHardcoded', '', Justification = 'Test inputs are fake computer names.')]
param ()
# The command line script and the DeadlineMarginMinutes setting. Each command line test runs a copy of the shipped
# script in a process of its own, with a preferences file beside the copy. Global aliases put stand-ins before the
# console check, the site read and the site connection, because an alias wins over a module function of the same
# name. No test needs a site, and no test can change one: a run that passes the deadline check stops at the
# stand-in of the site connection.

BeforeAll {
    . "$PSScriptRoot\TestHelpers.ps1"
    Import-AppModule
    $script:Exe = (Get-Process -Id $PID).Path

    # A copy of the script, the module and SuiteCommon. The preferences file of a test goes beside this copy,
    # never beside the script of the repository.
    $script:CopyRoot = Join-Path -Path $TestDrive -ChildPath 'app'
    $null = New-Item -ItemType Directory -Path (Join-Path -Path $script:CopyRoot -ChildPath 'Lib') -Force
    Copy-Item -LiteralPath (Join-Path -Path $script:AppRoot -ChildPath 'Invoke-UpdatePlanner.ps1') -Destination $script:CopyRoot
    Copy-Item -LiteralPath (Join-Path -Path $script:AppRoot -ChildPath 'Module') -Destination $script:CopyRoot -Recurse
    Copy-Item -LiteralPath (Join-Path -Path $script:AppRoot -ChildPath 'Lib\SuiteCommon') -Destination (Join-Path -Path $script:CopyRoot -ChildPath 'Lib') -Recurse
    $script:PreferencePath = Join-Path -Path $script:CopyRoot -ChildPath 'UpdatePlanner.prefs.json'
    $script:OutputPath = Join-Path -Path $TestDrive -ChildPath 'update-plan.json'

    $script:RunnerPath = Join-Path -Path $TestDrive -ChildPath 'Invoke-Runner.ps1'
    $strRunner = @'
param ([string]$ScriptPath, [string]$StartDate, [int]$DeadlineDays, [string]$OutputPath, [string]$ResultPath)
function global:Get-StandInConsole { [pscustomobject]@{ Available = $true; Path = ''; Message = '' } }
function global:Get-StandInState {
    param ($ComputerName, $SiteCode, $TargetCollection, [switch]$IncludeWsus, $Credential)
    [pscustomobject]@{
        ComputerName = 'sms01.example.com'
        SiteCode = 'ABC'
        Sync = $null
        Wsus = $null
        Updates = @(
            [pscustomobject]@{
                CIId = 1; ArticleId = '5001'; Title = 'Update 1'; Severity = 10; IsExpired = $false; IsSuperseded = $false
                IsDeployed = $false; NumMissing = 1; NumPresent = 0; NumTotal = 2; DateRevised = [datetime]'2026-09-01'
            }
        )
        Collections = @(
            [pscustomobject]@{
                CollectionId = 'ABC00001'; Name = 'Pilot'; MemberCount = 2; MaintenanceWindowCount = 0
                MaintenanceWindows = @(); NeededByUpdate = @{ '1' = 1 }
            }
        )
        Deployments = @()
        Summary = [pscustomobject]@{
            TotalUpdates = 1; NeededUpdates = 1; InstalledUpdates = 0; SupersededUpdates = 0; ExpiredUpdates = 0; ExistingDeployments = 0
        }
    }
}
function global:Connect-StandInSite { throw 'STAND-IN: the site connection was requested.' }
Set-Alias -Name 'Test-UpConsoleModule' -Value 'Get-StandInConsole' -Scope Global
Set-Alias -Name 'Get-UpdatePlannerState' -Value 'Get-StandInState' -Scope Global
Set-Alias -Name 'Connect-UpSite' -Value 'Connect-StandInSite' -Scope Global
$datetimeStart = [datetime]::ParseExact($StartDate, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
$strResult = 'RESULT: the script ended with no error.'
try {
    $null = & $ScriptPath -ComputerName 'sms01.example.com' -SiteCode 'ABC' -TargetCollection 'ABC00001' -StartDate $datetimeStart -DeadlineDays $DeadlineDays -OutputPath $OutputPath -Apply -Confirm:$false
} catch {
    $strResult = 'RESULT: {0}' -f $_.Exception.Message
}
[System.IO.File]::WriteAllText($ResultPath, $strResult)
'@
    [System.IO.File]::WriteAllText($script:RunnerPath, $strRunner)

    # Runs the copy of the command line script with -Apply -Confirm:$false and returns the result line of the runner.
    # With no result file, the text that the process wrote is returned, so that a failed test shows the cause.
    # $Preference is the text of the preferences file. $null means that there is no preferences file.
    function Invoke-MarginRun {
        param ([AllowNull()][string]$Preference, [Parameter(Mandatory)][datetime]$StartDate, [Parameter(Mandatory)][int]$DeadlineDays)
        # Windows PowerShell 5.1 turns a line on the standard error stream of the child into a terminating error when the
        # preference is Stop. The preference is local to this function.
        $ErrorActionPreference = 'Continue'
        if (Test-Path -LiteralPath $script:PreferencePath) { Remove-Item -LiteralPath $script:PreferencePath -Force }
        if (-not [string]::IsNullOrEmpty($Preference)) { [System.IO.File]::WriteAllText($script:PreferencePath, $Preference) }
        $strScriptPath = Join-Path -Path $script:CopyRoot -ChildPath 'Invoke-UpdatePlanner.ps1'
        $strStart = $StartDate.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
        $strResultPath = Join-Path -Path $TestDrive -ChildPath 'result.txt'
        if (Test-Path -LiteralPath $strResultPath) { Remove-Item -LiteralPath $strResultPath -Force }
        $strOutput = (& $script:Exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script:RunnerPath -ScriptPath $strScriptPath -StartDate $strStart -DeadlineDays $DeadlineDays -OutputPath $script:OutputPath -ResultPath $strResultPath 2>&1 | Out-String)
        if (Test-Path -LiteralPath $strResultPath) { return [System.IO.File]::ReadAllText($strResultPath) }
        return ('NO RESULT FILE. {0}' -f $strOutput)
    }
}

Describe 'Resolve-UpDeadlineMargin' {
    It 'returns <Expected> for the setting <Value>' -TestCases @(
        @{ Value = '0'; Expected = 0 }
        @{ Value = '45'; Expected = 45 }
        @{ Value = 45; Expected = 45 }
        @{ Value = '10080'; Expected = 10080 }
        @{ Value = '10081'; Expected = 60 }
        @{ Value = '-1'; Expected = 60 }
        @{ Value = '1.5'; Expected = 60 }
        @{ Value = 'abc'; Expected = 60 }
        @{ Value = ''; Expected = 60 }
        @{ Value = $null; Expected = 60 }
    ) {
        Resolve-UpDeadlineMargin -Preference @{ DeadlineMarginMinutes = $Value } | Should -Be $Expected
    }

    It 'returns the default when the key is missing or there are no preferences' {
        Resolve-UpDeadlineMargin -Preference @{} | Should -Be 60
        Resolve-UpDeadlineMargin -Preference $null | Should -Be 60
    }

    It 'returns the default for the preferences that the module supplies' {
        Resolve-UpDeadlineMargin -Preference (Get-UpPreferenceDefault) | Should -Be 60
    }
}

Describe 'Invoke-UpdatePlanner.ps1 uses the DeadlineMarginMinutes setting' {
    It 'refuses a deadline that is inside the margin of the setting and requests no site connection' {
        # The deadline is midnight, four days after today: more than 60 minutes and less than 10080 minutes from now.
        $strOutput = Invoke-MarginRun -Preference '{"DeadlineMarginMinutes":"10080"}' -StartDate (Get-Date).Date.AddDays(1) -DeadlineDays 3
        $strOutput | Should -Match 'RESULT: The deployments were not created\. .*the deadline .* is earlier than now \(.*\) plus 10080 minutes\.'
        $strOutput | Should -Not -Match 'STAND-IN'
    }

    It 'passes the deadline check for the same dates when there is no preferences file' {
        $strOutput = Invoke-MarginRun -Preference $null -StartDate (Get-Date).Date.AddDays(1) -DeadlineDays 3
        $strOutput | Should -Match 'RESULT: STAND-IN: the site connection was requested\.'
        $strOutput | Should -Not -Match 'The deployments were not created'
    }

    It 'passes the deadline check for the same dates when the setting is 0' {
        $strOutput = Invoke-MarginRun -Preference '{"DeadlineMarginMinutes":"0"}' -StartDate (Get-Date).Date.AddDays(1) -DeadlineDays 3
        $strOutput | Should -Match 'RESULT: STAND-IN: the site connection was requested\.'
    }

    # The deadline of these runs is midnight of yesterday. Every margin refuses it, and the message names the margin in use.
    It 'uses the margin <Expected> for the preferences file <Preference>' -TestCases @(
        @{ Preference = '{"DeadlineMarginMinutes":"0"}'; Expected = 0 }
        @{ Preference = '{"DeadlineMarginMinutes":"45"}'; Expected = 45 }
        @{ Preference = '{"DeadlineMarginMinutes":45}'; Expected = 45 }
        @{ Preference = '{"DeadlineMarginMinutes":"10080"}'; Expected = 10080 }
        @{ Preference = '{"DeadlineMarginMinutes":"10081"}'; Expected = 60 }
        @{ Preference = '{"DeadlineMarginMinutes":"-1"}'; Expected = 60 }
        @{ Preference = '{"DeadlineMarginMinutes":"abc"}'; Expected = 60 }
        @{ Preference = '{"DarkMode":true}'; Expected = 60 }
        @{ Preference = 'this is not JSON'; Expected = 60 }
    ) {
        $strOutput = Invoke-MarginRun -Preference $Preference -StartDate (Get-Date).Date.AddDays(-1) -DeadlineDays 0
        $strOutput | Should -Match ('RESULT: The deployments were not created\. .* plus {0} minutes\.' -f $Expected)
        $strOutput | Should -Not -Match 'STAND-IN'
    }

    It 'uses the margin 60 when there is no preferences file' {
        $strOutput = Invoke-MarginRun -Preference $null -StartDate (Get-Date).Date.AddDays(-1) -DeadlineDays 0
        $strOutput | Should -Match 'RESULT: The deployments were not created\. .* plus 60 minutes\.'
        $strOutput | Should -Not -Match 'STAND-IN'
    }

    It 'leaves the preferences file as it is' {
        $strText = '{"DeadlineMarginMinutes":"45"}'
        $null = Invoke-MarginRun -Preference $strText -StartDate (Get-Date).Date.AddDays(-1) -DeadlineDays 0
        [System.IO.File]::ReadAllText($script:PreferencePath) | Should -BeExactly $strText
    }
}
