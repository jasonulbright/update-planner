#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.1.0' }
[System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingComputerNameHardcoded', '', Justification = 'Test inputs are fake computer names.')]
param ()

BeforeAll {
    $strTestsFolder = Split-Path -Path $PSCommandPath -Parent
    $script:strRepositoryRoot = Split-Path -Path $strTestsFolder -Parent
    $script:strSourceFolder = Join-Path -Path $script:strRepositoryRoot -ChildPath 'Module'
    . (Join-Path -Path $strTestsFolder -ChildPath 'CMStubs.ps1')
    $strManifestPath = Join-Path -Path $script:strSourceFolder -ChildPath 'UpdatePlannerCommon.psd1'
    Import-Module -Name $strManifestPath -Force

    function New-TestUpdate {
        param (
            [int]$CIId,
            [string]$ArticleId = '1000',
            [int]$Severity = 8,
            [bool]$IsExpired = $false,
            [bool]$IsSuperseded = $false,
            [int]$NumMissing = 1
        )
        [pscustomobject]@{
            CIId = $CIId
            ArticleId = $ArticleId
            Title = 'Update {0}' -f $CIId
            Severity = $Severity
            IsExpired = $IsExpired
            IsSuperseded = $IsSuperseded
            IsDeployed = $false
            NumMissing = $NumMissing
            NumPresent = 0
            NumTotal = 4
            DateRevised = [datetime]'2026-09-01'
        }
    }

    function New-TestState {
        $arrUpdate = @(
            (New-TestUpdate -CIId 1 -ArticleId '5001' -Severity 10 -NumMissing 3)
            (New-TestUpdate -CIId 2 -ArticleId '5002' -Severity 8 -NumMissing 5)
            (New-TestUpdate -CIId 3 -ArticleId '5003' -Severity 8 -NumMissing 2)
            (New-TestUpdate -CIId 4 -ArticleId '5004' -Severity 2 -NumMissing 1)
            (New-TestUpdate -CIId 5 -ArticleId '5005' -IsExpired $true -IsSuperseded $true -NumMissing 0)
            (New-TestUpdate -CIId 6 -ArticleId '5006' -IsSuperseded $true -NumMissing 2)
            (New-TestUpdate -CIId 7 -ArticleId '5007' -NumMissing 0)
        )
        [pscustomobject]@{
            ComputerName = 'SMS01'
            SiteCode = 'ABC'
            Sync = $null
            Wsus = $null
            Updates = $arrUpdate
            Collections = @(
                [pscustomobject]@{
                    CollectionId = 'ABC00001'
                    Name = 'Pilot'
                    MemberCount = 2
                    MaintenanceWindowCount = 0
                    MaintenanceWindows = @()
                    NeededByUpdate = @{ '1' = 1; '2' = 2; '4' = 1 }
                }
                [pscustomobject]@{
                    CollectionId = 'ABC00002'
                    Name = 'Broad'
                    MemberCount = 10
                    MaintenanceWindowCount = 1
                    MaintenanceWindows = @([pscustomobject]@{ Description = 'Occurs every 1 weeks on Saturday'; WindowType = 4 })
                    NeededByUpdate = @{ '1' = 3; '2' = 5; '3' = 2; '4' = 1 }
                }
            )
            Deployments = @(
                [pscustomobject]@{
                    AssignmentId = 77
                    Name = 'Existing'
                    CollectionId = 'ABC00002'
                    AssignedCIds = @(4)
                    EnforcementDeadline = $null
                }
            )
            Summary = [pscustomobject]@{
                TotalUpdates = 7
                NeededUpdates = 5
                InstalledUpdates = 0
                SupersededUpdates = 2
                ExpiredUpdates = 1
                ExistingDeployments = 1
            }
        }
    }
}

AfterAll {
    Remove-CMTestStub
}

Describe 'New-UpdatePlan' {
    BeforeAll {
        $script:objState = New-TestState
        $script:objPlan = New-UpdatePlan -State $script:objState -StartDate ([datetime]'2026-12-01') -WaveSpacingDays 7 -DeadlineDays 3
    }

    It 'creates one wave for each target collection, in order' {
        $arrWave = @($script:objPlan.Waves)
        $arrWave.Count | Should -Be 2
        $arrWave[0].CollectionId | Should -Be 'ABC00001'
        $arrWave[1].CollectionId | Should -Be 'ABC00002'
    }

    It 'sets start and deadline dates from the parameters' {
        $arrWave = @($script:objPlan.Waves)
        $arrWave.Count | Should -Be 2
        $arrWave[0].StartDate | Should -Be '2026-12-01'
        $arrWave[0].DeadlineDate | Should -Be '2026-12-04'
        $arrWave[1].StartDate | Should -Be '2026-12-08'
        $arrWave[1].DeadlineDate | Should -Be '2026-12-11'
    }

    It 'orders updates by severity, then by devices that need them' {
        $arrUpdate = @($script:objPlan.Waves[0].Updates)
        $arrUpdate.Count | Should -Be 3
        $arrUpdate[0].CIId | Should -Be 1
        $arrUpdate[1].CIId | Should -Be 2
        $arrUpdate[2].CIId | Should -Be 4
        $arrUpdate[0].Sequence | Should -Be 1
        $arrUpdate[2].Sequence | Should -Be 3
        $arrUpdate[0].SeverityName | Should -Be 'Critical'
    }

    It 'puts an update in a wave only when a device in the collection needs it' {
        $arrFirst = @($script:objPlan.Waves[0].Updates | ForEach-Object { $_.CIId })
        $arrFirst | Should -Not -Contain 3
        $arrSecond = @($script:objPlan.Waves[1].Updates | ForEach-Object { $_.CIId })
        $arrSecond | Should -Contain 3
    }

    It 'never plans expired, superseded or unneeded updates' {
        foreach ($objWave in $script:objPlan.Waves) {
            $arrIds = @($objWave.Updates | ForEach-Object { $_.CIId })
            $arrIds | Should -Not -Contain 5
            $arrIds | Should -Not -Contain 6
            $arrIds | Should -Not -Contain 7
        }
    }

    It 'lists a needed but superseded update as skipped' {
        $arrSkip = @($script:objPlan.Skipped | Where-Object { $_.CIId -eq 6 })
        $arrSkip.Count | Should -Be 1
        $arrSkip[0].Reason | Should -Be 'Superseded'
    }

    It 'skips an update that an existing deployment already targets at the collection' {
        $arrSecond = @($script:objPlan.Waves[1].Updates | ForEach-Object { $_.CIId })
        $arrSecond | Should -Not -Contain 4
        $arrSkip = @($script:objPlan.Skipped | Where-Object { $_.CIId -eq 4 -and $_.Reason -eq 'AlreadyDeployed' })
        $arrSkip.Count | Should -Be 1
        $arrSkip[0].Wave | Should -Be 'Wave 2 Broad'
    }

    It 'applies MinimumSeverity' {
        $objFiltered = New-UpdatePlan -State $script:objState -StartDate ([datetime]'2026-12-01') -MinimumSeverity 8
        $arrIds = @($objFiltered.Waves[0].Updates | ForEach-Object { $_.CIId })
        $arrIds | Should -Not -Contain 4
        $arrReason = @($objFiltered.Skipped | Where-Object { $_.CIId -eq 4 })
        $arrReason.Count | Should -Be 1
        $arrReason[0].Reason | Should -Be 'BelowMinimumSeverity'
    }

    It 'applies MaxUpdatesPerWave' {
        $objLimited = New-UpdatePlan -State $script:objState -StartDate ([datetime]'2026-12-01') -MaxUpdatesPerWave 1
        @($objLimited.Waves[0].Updates).Count | Should -Be 1
        $arrLimit = @($objLimited.Skipped | Where-Object { $_.Reason -eq 'WaveLimit' })
        $arrLimit.Count | Should -BeGreaterThan 0
    }

    It 'fills the summary counts' {
        $script:objPlan.Summary.WavesPlanned | Should -Be 2
        $script:objPlan.Summary.UpdateAssignmentsPlanned | Should -Be 6
        $script:objPlan.Summary.TotalUpdates | Should -Be 7
    }

    It 'returns waves with empty update lists when nothing is needed' {
        $objEmptyState = New-TestState
        foreach ($objCollection in $objEmptyState.Collections) {
            $objCollection.NeededByUpdate = @{}
        }
        $objEmpty = New-UpdatePlan -State $objEmptyState -StartDate ([datetime]'2026-12-01')
        $objEmpty.Summary.UpdateAssignmentsPlanned | Should -Be 0
        @($objEmpty.Waves).Count | Should -Be 2
    }

    It 'rejects a severity value that is not valid' {
        { New-UpdatePlan -State $script:objState -MinimumSeverity 5 } | Should -Throw
    }
}

Describe 'Export-UpdatePlan' {
    BeforeAll {
        $script:strOutputFolder = Join-Path -Path $TestDrive -ChildPath 'out'
        $script:objPlan = New-UpdatePlan -State (New-TestState) -StartDate ([datetime]'2026-12-01')
    }

    It 'writes a JSON file and a Markdown file without a byte order mark' {
        $strJson = Join-Path -Path $script:strOutputFolder -ChildPath 'plan.json'
        $objFile = Export-UpdatePlan -Plan $script:objPlan -Path $strJson
        Test-Path -LiteralPath $objFile.JsonPath | Should -BeTrue
        Test-Path -LiteralPath $objFile.MarkdownPath | Should -BeTrue
        $arrByte = [System.IO.File]::ReadAllBytes($objFile.JsonPath)
        $arrByte[0] | Should -Not -Be 0xEF
        $objRead = [System.IO.File]::ReadAllText($objFile.JsonPath) | ConvertFrom-Json
        $objRead.Format | Should -Be 'SuiteRingPlan'
        $objRead.UpdatePlanner.PlanId | Should -Be $script:objPlan.PlanId
        @($objRead.Rings).Count | Should -Be 2
        (ConvertFrom-UpdatePlanJson -Json ([System.IO.File]::ReadAllText($objFile.JsonPath))).PlanId | Should -Be $script:objPlan.PlanId
    }

    It 'writes Markdown that states plan only mode and lists the waves' {
        $strJson = Join-Path -Path $script:strOutputFolder -ChildPath 'plan2.json'
        $objFile = Export-UpdatePlan -Plan $script:objPlan -Path $strJson
        $strMarkdown = [System.IO.File]::ReadAllText($objFile.MarkdownPath)
        $strMarkdown | Should -Match 'plan only'
        $strMarkdown | Should -Match '## Wave 1: Wave 1 Pilot'
        $strMarkdown | Should -Match 'KB5001'
        $strMarkdown | Should -Match 'Occurs every 1 weeks on Saturday'
    }

    It 'shows none for an update without an article ID' {
        $objState = New-TestState
        $objState.Updates[0].ArticleId = ''
        $objPlan = New-UpdatePlan -State $objState -StartDate ([datetime]'2026-12-01')
        $strJson = Join-Path -Path $script:strOutputFolder -ChildPath 'plan3.json'
        $objFile = Export-UpdatePlan -Plan $objPlan -Path $strJson
        $strMarkdown = [System.IO.File]::ReadAllText($objFile.MarkdownPath)
        $strMarkdown | Should -Match '\| 1 \| none \| Critical'
    }

    It 'writes nothing under -WhatIf' {
        $strJson = Join-Path -Path $script:strOutputFolder -ChildPath 'never.json'
        $objFile = Export-UpdatePlan -Plan $script:objPlan -Path $strJson -WhatIf
        $objFile | Should -BeNullOrEmpty
        Test-Path -LiteralPath $strJson | Should -BeFalse
    }
}

Describe 'WSUS synchronization error code in the reports' {
    BeforeAll {
        function New-TestSyncPlan {
            param ([long]$Code)
            $objPlan = New-UpdatePlan -State (New-TestState) -StartDate ([datetime]'2026-11-07')
            $objPlan.Sync = [pscustomobject]@{ WsusServerName = 'wsus'; Source = 'Microsoft Update'; LastSuccessfulSyncTime = '2026-11-05 02:02'; LastSyncErrorCode = $Code; LastSyncErrorText = 'Sample text.' }
            $objPlan
        }
    }

    It 'keeps a code of 0 as it is' {
        Mock -ModuleName UpdatePlannerCommon Get-SuiteErrorText { 'Sample text.' }
        $objPlan = New-TestSyncPlan -Code 0
        ConvertTo-UpdatePlanMarkdown -Plan $objPlan | Should -BeLike '*(error code 0, source Microsoft Update)*'
        ConvertTo-UpdatePlanHtml -Plan $objPlan | Should -BeLike '*(error code 0)</td>*'
        Should -Invoke -ModuleName UpdatePlannerCommon Get-SuiteErrorText -Times 0 -Exactly
    }

    It 'writes a nonzero code as hexadecimal with its text' {
        Mock -ModuleName UpdatePlannerCommon Get-SuiteErrorText { 'Sample text.' }
        $objPlan = New-TestSyncPlan -Code -2016410844
        ConvertTo-UpdatePlanMarkdown -Plan $objPlan | Should -BeLike '*(error code 0x87D00324 (Sample text.), source Microsoft Update)*'
        ConvertTo-UpdatePlanHtml -Plan $objPlan | Should -BeLike '*(error code 0x87D00324 (Sample text.))</td>*'
    }

    It 'writes the hexadecimal code only when the code has no text' {
        Mock -ModuleName UpdatePlannerCommon Get-SuiteErrorText { '' }
        $objPlan = New-TestSyncPlan -Code 2147500037
        ConvertTo-UpdatePlanMarkdown -Plan $objPlan | Should -BeLike '*(error code 0x80004005, source Microsoft Update)*'
    }

    It 'keeps the number and the text in the JSON export' {
        $objPlan = New-TestSyncPlan -Code -2016410844
        $objSync = (ConvertTo-UpdatePlanJson -Plan $objPlan | ConvertFrom-Json).UpdatePlanner.Sync
        $objSync.LastSyncErrorCode | Should -Be -2016410844
        $objSync.LastSyncErrorText | Should -Be 'Sample text.'
    }
}

Describe 'Get-UpdatePlannerState' {
    BeforeAll {
        $script:strProvider = 'provider.test'
        Mock -ModuleName UpdatePlannerCommon Connect-UpSite { [pscustomobject]@{ SiteCode = 'ABC'; ComputerName = 'provider.test'; PreviousLocation = 'C:\'; CreatedDrive = $true } }
        Mock -ModuleName UpdatePlannerCommon Disconnect-UpSite { }
        Mock -ModuleName UpdatePlannerCommon Get-SuiteErrorText { '' }
        Mock -ModuleName UpdatePlannerCommon Get-CMSoftwareUpdateSyncStatus {
            [pscustomobject]@{ WSUSServerName = 'SMS01'; WSUSSourceServer = 'Microsoft Update'; LastSuccessfulSyncTime = [datetime]'2026-11-05'; LastSyncErrorCode = 0 }
        }
        Mock -ModuleName UpdatePlannerCommon Get-CMSoftwareUpdate {
            [pscustomobject]@{ CI_ID = 1; ArticleID = '5001'; LocalizedDisplayName = 'A'; Severity = 10; IsExpired = $false; IsSuperseded = $false; IsDeployed = $false; NumMissing = 2; NumPresent = 1; NumTotal = 3; DateRevised = [datetime]'2026-09-01' }
            [pscustomobject]@{ CI_ID = 2; ArticleID = '5002'; LocalizedDisplayName = 'B'; Severity = 8; IsExpired = $true; IsSuperseded = $true; IsDeployed = $false; NumMissing = 0; NumPresent = 0; NumTotal = 3; DateRevised = [datetime]'2026-09-01' }
        }
        Mock -ModuleName UpdatePlannerCommon Invoke-UpSiteQuery -ParameterFilter { $Query -like '*SMS_UpdateComplianceStatus*' } {
            [pscustomobject]@{ MachineID = 100; CI_ID = 1 }
            [pscustomobject]@{ MachineID = 101; CI_ID = 1 }
        }
        Mock -ModuleName UpdatePlannerCommon Get-CMCollection {
            [pscustomobject]@{ CollectionID = 'ABC00001'; Name = 'Pilot'; CollectionType = 2; MemberCount = 2 }
        }
        Mock -ModuleName UpdatePlannerCommon Get-CMCollectionMember {
            [pscustomobject]@{ ResourceID = 100 }
            [pscustomobject]@{ ResourceID = 101 }
        }
        Mock -ModuleName UpdatePlannerCommon Get-UpCollectionWindow { [pscustomobject]@{ Description = 'Occurs every 1 weeks on Saturday'; WindowType = 4 } }
        Mock -ModuleName UpdatePlannerCommon Get-CMSoftwareUpdateDeployment {
            [pscustomobject]@{ AssignmentID = 5; AssignmentName = 'X'; TargetCollectionID = 'ABC00001'; AssignedCIs = @(1); EnforcementDeadline = $null }
        }
    }

    It 'reads updates, counts and per-collection need' {
        $objState = Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot'
        $objState.SiteCode | Should -Be 'ABC'
        $objState.Summary.TotalUpdates | Should -Be 2
        $objState.Summary.NeededUpdates | Should -Be 1
        $objState.Summary.ExpiredUpdates | Should -Be 1
        $objState.Summary.SupersededUpdates | Should -Be 1
        @($objState.Collections).Count | Should -Be 1
        $objState.Collections[0].NeededByUpdate['1'] | Should -Be 2
        $objState.Collections[0].MemberCount | Should -Be 2
        $objState.Collections[0].MaintenanceWindowCount | Should -Be 1
        $objState.Collections[0].MaintenanceWindows[0].Description | Should -Be 'Occurs every 1 weeks on Saturday'
        @($objState.Deployments).Count | Should -Be 1
        $objState.Deployments[0].AssignedCIds | Should -Contain 1
        $objState.Sync.WsusServerName | Should -Be 'SMS01'
        $objState.Sync.LastSyncErrorCode | Should -Be 0
        $objState.Sync.LastSyncErrorText | Should -Be ''
    }

    It 'opens the site drive with the site code and the provider, and closes it' {
        [void](Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot')
        Should -Invoke -ModuleName UpdatePlannerCommon Connect-UpSite -Times 1 -Exactly -Scope It -ParameterFilter { $SiteCode -eq 'ABC' -and $ComputerName -eq 'provider.test' }
        Should -Invoke -ModuleName UpdatePlannerCommon Disconnect-UpSite -Times 1 -Exactly -Scope It
    }

    It 'closes the site drive when a read fails' {
        Mock -ModuleName UpdatePlannerCommon Get-CMCollection { throw 'provider error' }
        { Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot' } | Should -Throw '*provider error*'
        Should -Invoke -ModuleName UpdatePlannerCommon Disconnect-UpSite -Times 1 -Exactly -Scope It
    }

    It 'passes the credential to the site drive' {
        $secure = New-Object -TypeName 'System.Security.SecureString'
        $objCredential = New-Object -TypeName 'System.Management.Automation.PSCredential' -ArgumentList 'test\user', $secure
        [void](Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -Credential $objCredential -TargetCollection 'Pilot')
        Should -Invoke -ModuleName UpdatePlannerCommon Connect-UpSite -Times 1 -Exactly -Scope It -ParameterFilter { $null -ne $Credential }
    }

    It 'finds a collection by its ID first' {
        [void](Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'ABC00001')
        Should -Invoke -ModuleName UpdatePlannerCommon Get-CMCollection -Times 1 -Exactly -Scope It -ParameterFilter { $Id -eq 'ABC00001' }
    }

    It 'fails when a target collection is not found' {
        Mock -ModuleName UpdatePlannerCommon Get-CMCollection { }
        { Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Missing' } | Should -Throw '*matched 0 collections*'
    }

    It 'fails when a target collection is a user collection' {
        Mock -ModuleName UpdatePlannerCommon Get-CMCollection {
            [pscustomobject]@{ CollectionID = 'ABC00009'; Name = 'Users'; CollectionType = 1; MemberCount = 1 }
        }
        { Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Users' } | Should -Throw '*not a device collection*'
    }

    It 'warns and continues when WSUS is not reachable' {
        Mock -ModuleName UpdatePlannerCommon Invoke-Command { throw 'no remoting' }
        $objState = Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot' -IncludeWsus -WarningVariable arrWarning -WarningAction SilentlyContinue
        $objState.Wsus | Should -BeNullOrEmpty
        @($arrWarning).Count | Should -Be 1
    }

    It 'never writes to the site' {
        Mock -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateGroup { }
        Mock -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment { }
        [void](Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot')
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateGroup -Times 0 -Scope It
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 0 -Scope It
    }

    It 'limits the update status query to the members of the target collection and reads no member' {
        Mock -ModuleName UpdatePlannerCommon Get-CMCollectionMember { throw 'members must not be read' }
        $objState = Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot'
        $objState.Collections[0].MemberCount | Should -Be 2
        Should -Invoke -ModuleName UpdatePlannerCommon Invoke-UpSiteQuery -Times 1 -Exactly -Scope It -ParameterFilter { $Query -like '*INNER JOIN SMS_CM_RES_COLL_ABC00001 AS c ON c.ResourceID = ucs.MachineID WHERE ucs.Status = 2' }
        Should -Invoke -ModuleName UpdatePlannerCommon Get-CMCollectionMember -Times 0 -Scope It
    }

    It 'is complete and has no note when every slice reads' {
        $objState = Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot'
        $objState.IsComplete | Should -BeTrue
        @($objState.Notes).Count | Should -Be 0
    }

    It 'gives a note for a slice that fails for good and still returns the rest' {
        Mock -ModuleName UpdatePlannerCommon Get-CMSoftwareUpdateDeployment { throw 'Invalid query' }
        $objState = Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot'
        $objState.IsComplete | Should -BeFalse
        @($objState.Notes).Count | Should -Be 1
        $objState.Notes[0] | Should -Match 'Software update deployments failed after 1 attempt'
        $objState.Summary.TotalUpdates | Should -Be 2
        @($objState.Collections).Count | Should -Be 1
        @($objState.Deployments).Count | Should -Be 0
    }

    It 'gives a note for the update status of a collection and keeps the collection' {
        Mock -ModuleName UpdatePlannerCommon Invoke-UpSiteQuery -ParameterFilter { $Query -like '*SMS_UpdateComplianceStatus*' } { throw 'Invalid query' }
        $objState = Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot'
        $objState.IsComplete | Should -BeFalse
        $objState.Notes[0] | Should -Match 'Update status of collection ABC00001 failed'
        @($objState.Collections).Count | Should -Be 1
        $objState.Collections[0].NeededByUpdate.Count | Should -Be 0
    }

    It 'retries a transient fault of one slice and gives no note' {
        $env:UP_TEST_HIT = '0'
        Mock -ModuleName UpdatePlannerCommon Get-CMSoftwareUpdateDeployment { $env:UP_TEST_HIT = [string]([int]$env:UP_TEST_HIT + 1); if ($env:UP_TEST_HIT -eq '1') { throw 'The operation has timed out.' }; [pscustomobject]@{ AssignmentID = 5; AssignmentName = 'X'; TargetCollectionID = 'ABC00001'; AssignedCIs = @(1); EnforcementDeadline = $null } }
        $objState = Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot'
        $objState.IsComplete | Should -BeTrue
        @($objState.Deployments).Count | Should -Be 1
        $env:UP_TEST_HIT | Should -Be '2'
        Remove-Item -Path Env:UP_TEST_HIT -ErrorAction SilentlyContinue
    }

    It 'shows the step in the state of the work and stops when the cancel flag is set' {
        $hashState = [hashtable]::Synchronized(@{ Notes = (New-Object -TypeName 'System.Collections.ArrayList'); Step = ''; Cancel = $true })
        { Get-UpdatePlannerState -ComputerName $script:strProvider -SiteCode 'ABC' -TargetCollection 'Pilot' -State $hashState } | Should -Throw '*cancelled*'
        Should -Invoke -ModuleName UpdatePlannerCommon Disconnect-UpSite -Times 1 -Exactly -Scope It
        $hashState['Step'] | Should -Be 'Reading the synchronization status...'
    }

    It 'uses no CIM command' {
        $strModuleText = Get-Content -LiteralPath (Join-Path -Path $script:strSourceFolder -ChildPath 'UpdatePlannerCommon.psm1') -Raw
        $strModuleText | Should -Not -Match '(Get|New|Remove)-Cim(Instance|Session)'
    }
}

Describe 'Get-UpCollectionWindow' {
    BeforeAll {
        Mock -ModuleName UpdatePlannerCommon Get-CMMaintenanceWindow {
            [pscustomobject]@{ Description = 'general'; ServiceWindowType = 1 }
            [pscustomobject]@{ Description = 'updates'; ServiceWindowType = 4 }
            [pscustomobject]@{ Description = 'osd'; ServiceWindowType = 5 }
        }
    }

    It 'returns only windows of type 1 and 4' {
        InModuleScope UpdatePlannerCommon {
            $arrWindow = @(Get-UpCollectionWindow -CollectionId 'ABC00001')
            $arrWindow.Count | Should -Be 2
            $arrWindow[1].Description | Should -Be 'updates'
            $arrWindow[1].WindowType | Should -Be 4
        }
    }

    It 'returns nothing when the collection has no windows' {
        Mock -ModuleName UpdatePlannerCommon Get-CMMaintenanceWindow { }
        InModuleScope UpdatePlannerCommon {
            $arrWindow = @(Get-UpCollectionWindow -CollectionId 'ABC00001')
            $arrWindow.Count | Should -Be 0
        }
    }
}

Describe 'Test-UpConsoleModule' {
    It 'reports a missing console with a plain message' {
        Mock -ModuleName UpdatePlannerCommon Resolve-ConfigurationManagerModulePath { $null }
        $objCheck = Test-UpConsoleModule
        $objCheck.Available | Should -BeFalse
        $objCheck.Message | Should -BeLike 'The Configuration Manager console is not installed on this computer.*'
        $objCheck.Message | Should -Not -Match 'Exception|Cannot|Import-Module'
    }

    It 'reports the module path when the console is installed' {
        Mock -ModuleName UpdatePlannerCommon Resolve-ConfigurationManagerModulePath { 'C:\Console\bin\ConfigurationManager.psd1' }
        $objCheck = Test-UpConsoleModule
        $objCheck.Available | Should -BeTrue
        $objCheck.Path | Should -Be 'C:\Console\bin\ConfigurationManager.psd1'
        $objCheck.Message | Should -Be ''
    }
}

Describe 'Connect-UpSite' -Tag 'Full' {
    It 'stops with the plain console message when the module is missing' {
        Mock -ModuleName UpdatePlannerCommon Resolve-ConfigurationManagerModulePath { $null }
        Mock -ModuleName UpdatePlannerCommon New-PSDrive { }
        { InModuleScope UpdatePlannerCommon { Connect-UpSite -ComputerName 'sms01' -SiteCode 'ABC' } } | Should -Throw 'The Configuration Manager console is not installed on this computer.*'
        Should -Invoke -ModuleName UpdatePlannerCommon New-PSDrive -Times 0 -Scope It
    }

    It 'creates the site drive, enters it and verifies the site' {
        Mock -ModuleName UpdatePlannerCommon Resolve-ConfigurationManagerModulePath { 'C:\Console\bin\ConfigurationManager.psd1' }
        Mock -ModuleName UpdatePlannerCommon Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } }
        Mock -ModuleName UpdatePlannerCommon Get-PSDrive { }
        Mock -ModuleName UpdatePlannerCommon New-PSDrive { }
        Mock -ModuleName UpdatePlannerCommon Set-Location { }
        Mock -ModuleName UpdatePlannerCommon Get-CMSite { [pscustomobject]@{ SiteCode = 'ABC' } }
        $objConnection = InModuleScope UpdatePlannerCommon { Connect-UpSite -ComputerName 'sms01' -SiteCode 'ABC' }
        $objConnection.CreatedDrive | Should -BeTrue
        Should -Invoke -ModuleName UpdatePlannerCommon New-PSDrive -Times 1 -Exactly -Scope It -ParameterFilter { $Name -eq 'ABC' -and $PSProvider -eq 'CMSite' -and $Root -eq 'sms01' }
        Should -Invoke -ModuleName UpdatePlannerCommon Set-Location -Times 1 -Exactly -Scope It -ParameterFilter { $LiteralPath -eq 'ABC:' }
        Should -Invoke -ModuleName UpdatePlannerCommon Get-CMSite -Times 1 -Exactly -Scope It
    }

    It 'reports a plain message when the site cannot be opened' {
        Mock -ModuleName UpdatePlannerCommon Resolve-ConfigurationManagerModulePath { 'C:\Console\bin\ConfigurationManager.psd1' }
        Mock -ModuleName UpdatePlannerCommon Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } }
        Mock -ModuleName UpdatePlannerCommon Get-PSDrive { }
        Mock -ModuleName UpdatePlannerCommon New-PSDrive { throw 'RPC server is unavailable' }
        Mock -ModuleName UpdatePlannerCommon Set-Location { }
        { InModuleScope UpdatePlannerCommon { Connect-UpSite -ComputerName 'sms01' -SiteCode 'ABC' } } | Should -Throw 'Cannot open site ABC on sms01.*RPC server is unavailable*'
    }

    Context 'with a credential' {
        BeforeEach {
            Mock -ModuleName UpdatePlannerCommon Resolve-ConfigurationManagerModulePath { 'C:\Console\bin\ConfigurationManager.psd1' }
            Mock -ModuleName UpdatePlannerCommon Get-Module { [pscustomobject]@{ Name = 'ConfigurationManager' } }
            Mock -ModuleName UpdatePlannerCommon Get-PSDrive { }
            Mock -ModuleName UpdatePlannerCommon New-PSDrive { }
            Mock -ModuleName UpdatePlannerCommon Set-Location { }
            Mock -ModuleName UpdatePlannerCommon Get-CMSite { [pscustomobject]@{ SiteCode = 'ABC' } }
            Mock -ModuleName UpdatePlannerCommon Get-UpLocalComputerIdentity {
                [pscustomobject]@{ Name = @('SMS01', 'sms01.example.com'); Address = @('192.0.2.10') }
            }
            $secure = New-Object -TypeName 'System.Security.SecureString'
            $script:objTestCredential = New-Object -TypeName 'System.Management.Automation.PSCredential' -ArgumentList 'test\user', $secure
        }

        It 'does not give the credential to the site drive when the SMS Provider is this computer' {
            $objConnection = InModuleScope UpdatePlannerCommon -Parameters @{ TestCredential = $script:objTestCredential } {
                param ([System.Management.Automation.PSCredential]$TestCredential)
                Connect-UpSite -ComputerName 'sms01.example.com' -SiteCode 'ABC' -Credential $TestCredential
            }
            $objConnection.CreatedDrive | Should -BeTrue
            Should -Invoke -ModuleName UpdatePlannerCommon New-PSDrive -Times 1 -Exactly -Scope It -ParameterFilter { $Root -eq 'sms01.example.com' -and $null -eq $Credential }
        }

        It 'gives the credential to the site drive when the SMS Provider is another computer' {
            [void](InModuleScope UpdatePlannerCommon -Parameters @{ TestCredential = $script:objTestCredential } {
                    param ([System.Management.Automation.PSCredential]$TestCredential)
                    Connect-UpSite -ComputerName 'sms02.example.com' -SiteCode 'ABC' -Credential $TestCredential
                })
            Should -Invoke -ModuleName UpdatePlannerCommon New-PSDrive -Times 1 -Exactly -Scope It -ParameterFilter { $Root -eq 'sms02.example.com' -and $null -ne $Credential -and $Credential.UserName -eq 'test\user' }
        }

        It 'tells why and what to do when Windows refuses the credential for a local connection' {
            Mock -ModuleName UpdatePlannerCommon New-PSDrive { throw 'User credentials cannot be used for local connections' }
            { InModuleScope UpdatePlannerCommon -Parameters @{ TestCredential = $script:objTestCredential } {
                    param ([System.Management.Automation.PSCredential]$TestCredential)
                    Connect-UpSite -ComputerName 'sms02.example.com' -SiteCode 'ABC' -Credential $TestCredential
                } } | Should -Throw '*Windows does not allow credentials for a local connection*without -Credential*'
        }
    }
}

Describe 'Connect-UpSite and the import of the console module' -Tag 'Full' {
    # A stand-in in the module scope answers as the import of the console module does for a second saved connection of one
    # site: an error of the import command, which ends the import only under -ErrorAction Stop.
    BeforeEach {
        Mock -ModuleName UpdatePlannerCommon Resolve-ConfigurationManagerModulePath { 'C:\Console\bin\ConfigurationManager.psd1' }
        Mock -ModuleName UpdatePlannerCommon Get-Module { } -ParameterFilter { $Name -eq 'ConfigurationManager' }
        Mock -ModuleName UpdatePlannerCommon Get-PSDrive { }
        Mock -ModuleName UpdatePlannerCommon New-PSDrive { }
        Mock -ModuleName UpdatePlannerCommon Set-Location { }
        Mock -ModuleName UpdatePlannerCommon Get-CMSite { [pscustomobject]@{ SiteCode = 'XYZ' } }
        InModuleScope UpdatePlannerCommon {
            function script:Import-Module {
                [CmdletBinding()]
                param([Parameter()]$Name, [switch]$DisableNameChecking)
                $null = $Name, $DisableNameChecking
                $fault = New-Object -TypeName 'System.InvalidOperationException' -ArgumentList "A drive with the name 'XYZ' already exists."
                $PSCmdlet.WriteError((New-Object -TypeName 'System.Management.Automation.ErrorRecord' -ArgumentList $fault, 'DriveAlreadyExists', 'ResourceExists', $null))
            }
        }
    }
    AfterEach {
        InModuleScope UpdatePlannerCommon { Remove-Item -LiteralPath 'function:\Import-Module' -ErrorAction SilentlyContinue }
    }

    It 'opens the site when the import reports a drive that exists already' {
        Mock -ModuleName UpdatePlannerCommon Get-Command { 'loaded' } -ParameterFilter { $Name -eq 'Get-CMSite' }
        $objConnection = InModuleScope UpdatePlannerCommon {
            $ErrorActionPreference = 'Stop'
            Connect-UpSite -ComputerName 'sms01' -SiteCode 'XYZ'
        }
        $objConnection.CreatedDrive | Should -BeTrue
        Should -Invoke -ModuleName UpdatePlannerCommon New-PSDrive -Times 1 -Exactly -Scope It
    }

    It 'fails and keeps the import error when the import gives no cmdlets' {
        Mock -ModuleName UpdatePlannerCommon Get-Command { } -ParameterFilter { $Name -eq 'Get-CMSite' }
        $strReason = InModuleScope UpdatePlannerCommon {
            try {
                $null = Connect-UpSite -ComputerName 'sms01' -SiteCode 'XYZ'
            } catch {
                $_.Exception.Message
            }
        }
        $strReason | Should -BeLike '*did not load from C:\Console\bin\ConfigurationManager.psd1*already exists*'
        Should -Invoke -ModuleName UpdatePlannerCommon New-PSDrive -Times 0 -Exactly -Scope It
    }
}

Describe 'Test-UpLocalComputerName' {
    BeforeEach {
        Mock -ModuleName UpdatePlannerCommon Get-UpLocalComputerIdentity {
            [pscustomobject]@{ Name = @('SMS01', 'sms01.example.com'); Address = @('192.0.2.10', 'fe80::1234') }
        }
    }

    It 'returns <Expected> for "<Name>"' -TestCases @(
        @{ Name = 'SMS01'; Expected = $true }
        @{ Name = 'sms01'; Expected = $true }
        @{ Name = 'sms01.example.com'; Expected = $true }
        @{ Name = 'SMS01.EXAMPLE.COM'; Expected = $true }
        @{ Name = 'localhost'; Expected = $true }
        @{ Name = 'LocalHost'; Expected = $true }
        @{ Name = '.'; Expected = $true }
        @{ Name = '127.0.0.1'; Expected = $true }
        @{ Name = '::1'; Expected = $true }
        @{ Name = '192.0.2.10'; Expected = $true }
        @{ Name = 'FE80::1234'; Expected = $true }
        @{ Name = ' sms01 '; Expected = $true }
        @{ Name = 'sms02'; Expected = $false }
        @{ Name = 'sms02.example.com'; Expected = $false }
        @{ Name = 'sms01.example.org'; Expected = $false }
        @{ Name = '192.0.2.11'; Expected = $false }
        @{ Name = ''; Expected = $false }
        @{ Name = '   '; Expected = $false }
    ) {
        InModuleScope UpdatePlannerCommon -Parameters @{ Name = $Name } {
            param ($Name)
            Test-UpLocalComputerName -ComputerName $Name
        } | Should -Be $Expected
    }

    It 'returns false for a null name' {
        InModuleScope UpdatePlannerCommon { Test-UpLocalComputerName -ComputerName $null } | Should -BeFalse
    }
}

Describe 'Get-UpLocalComputerIdentity' {
    It 'contains the name of this computer' {
        $objIdentity = InModuleScope UpdatePlannerCommon { Get-UpLocalComputerIdentity }
        @($objIdentity.Name) -contains [System.Environment]::MachineName | Should -BeTrue
    }

    It 'makes the real name of this computer a local name' {
        InModuleScope UpdatePlannerCommon -Parameters @{ Name = [System.Environment]::MachineName.ToLowerInvariant() } {
            param ($Name)
            Test-UpLocalComputerName -ComputerName $Name
        } | Should -BeTrue
    }
}

Describe 'Disconnect-UpSite' -Tag 'Full' {
    It 'goes back to the earlier folder and removes a drive that it created' {
        Mock -ModuleName UpdatePlannerCommon Set-Location { }
        Mock -ModuleName UpdatePlannerCommon Remove-PSDrive { }
        InModuleScope UpdatePlannerCommon {
            Disconnect-UpSite -Connection ([pscustomobject]@{ SiteCode = 'ABC'; ComputerName = 'sms01'; PreviousLocation = 'C:\Work'; CreatedDrive = $true })
        }
        Should -Invoke -ModuleName UpdatePlannerCommon Set-Location -Times 1 -Exactly -Scope It -ParameterFilter { $LiteralPath -eq 'C:\Work' }
        Should -Invoke -ModuleName UpdatePlannerCommon Remove-PSDrive -Times 1 -Exactly -Scope It
    }

    It 'keeps a drive that it did not create' {
        Mock -ModuleName UpdatePlannerCommon Set-Location { }
        Mock -ModuleName UpdatePlannerCommon Remove-PSDrive { }
        InModuleScope UpdatePlannerCommon {
            Disconnect-UpSite -Connection ([pscustomobject]@{ SiteCode = 'ABC'; ComputerName = 'sms01'; PreviousLocation = 'C:\Work'; CreatedDrive = $false })
        }
        Should -Invoke -ModuleName UpdatePlannerCommon Remove-PSDrive -Times 0 -Scope It
    }

    It 'ignores a null connection' {
        { InModuleScope UpdatePlannerCommon { Disconnect-UpSite -Connection $null } } | Should -Not -Throw
    }
}

Describe 'Invoke-UpdatePlan' {
    BeforeAll {
        $script:objPlan = New-UpdatePlan -State (New-TestState) -StartDate ([datetime]'2026-12-01')
        Mock -ModuleName UpdatePlannerCommon Connect-UpSite { [pscustomobject]@{ SiteCode = 'ABC'; ComputerName = 'SMS01'; PreviousLocation = 'C:\'; CreatedDrive = $true } }
        Mock -ModuleName UpdatePlannerCommon Disconnect-UpSite { }
        Mock -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateGroup { [pscustomobject]@{ CI_ID = 777 } }
        Mock -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment { [pscustomobject]@{ AssignmentID = 4242 } }
        # The plan starts on 2026-12-01. The clock stands on 2026-11-30, so that the deadline guard passes (Q-276).
        InModuleScope UpdatePlannerCommon { $script:UpClock = { [datetime]'2026-11-30 12:00' } }
    }

    AfterAll {
        InModuleScope UpdatePlannerCommon { $script:UpClock = { Get-Date } }
    }

    It 'changes nothing without -Apply' {
        $arrResult = @(Invoke-UpdatePlan -Plan $script:objPlan -WarningAction SilentlyContinue)
        $arrResult.Count | Should -Be 0
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 0 -Scope It
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateGroup -Times 0 -Scope It
        Should -Invoke -ModuleName UpdatePlannerCommon Connect-UpSite -Times 0 -Scope It
    }

    It 'changes nothing with -Apply -WhatIf' {
        $arrResult = @(Invoke-UpdatePlan -Plan $script:objPlan -Apply -WhatIf)
        $arrResult.Count | Should -Be 2
        $arrResult[0].Status | Should -Be 'Skipped'
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 0 -Scope It
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateGroup -Times 0 -Scope It
        Should -Invoke -ModuleName UpdatePlannerCommon Connect-UpSite -Times 0 -Scope It
    }

    It 'creates one group and one deployment for each wave with -Apply' {
        $strPlanId = $script:objPlan.PlanId
        $arrResult = @(Invoke-UpdatePlan -Plan $script:objPlan -Apply -Confirm:$false)
        $arrResult.Count | Should -Be 2
        $arrResult[0].Status | Should -Be 'Created'
        $arrResult[0].AssignmentId | Should -Be 4242
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateGroup -Times 2 -Exactly -Scope It -ParameterFilter { $Name -like ('UpdatePlanner {0} *' -f $strPlanId) }
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 2 -Exactly -Scope It -ParameterFilter { $DeploymentName -like ('UpdatePlanner {0} *' -f $strPlanId) }
        Should -Invoke -ModuleName UpdatePlannerCommon Connect-UpSite -Times 1 -Exactly -Scope It -ParameterFilter { $SiteCode -eq 'ABC' }
        Should -Invoke -ModuleName UpdatePlannerCommon Disconnect-UpSite -Times 1 -Exactly -Scope It
    }

    It 'sets the collection, update IDs and dates from the wave' {
        [void](Invoke-UpdatePlan -Plan $script:objPlan -Apply -Confirm:$false)
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateGroup -Times 1 -Exactly -Scope It -ParameterFilter { @($SoftwareUpdateId).Count -eq 3 -and $SoftwareUpdateId -contains '4' }
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 1 -Exactly -Scope It -ParameterFilter {
            $CollectionId -eq 'ABC00001' -and $SoftwareUpdateGroupId -eq '777' -and $AvailableDateTime -eq [datetime]'2026-12-01' -and $DeadlineDateTime -eq [datetime]'2026-12-04' -and $DeploymentType -eq 'Required' -and $DeployWithNoPackage
        }
    }

    It 'keeps the old safe settings: no override of the maintenance window, no restart outside it' {
        [void](Invoke-UpdatePlan -Plan $script:objPlan -Apply -Confirm:$false)
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 2 -Exactly -Scope It -ParameterFilter { $SoftwareInstallation -eq $false -and $AllowRestart -eq $false }
    }

    It 'blocks a built-in collection before it opens the site' {
        $objBuiltIn = New-UpdatePlan -State (New-TestState) -StartDate ([datetime]'2026-12-01')
        $objBuiltIn.Waves[0].CollectionId = 'SMS00001'
        { Invoke-UpdatePlan -Plan $objBuiltIn -Apply -Confirm:$false } | Should -Throw '*built in*'
        Should -Invoke -ModuleName UpdatePlannerCommon Connect-UpSite -Times 0 -Scope It
    }

    It 'refuses a past deadline, names the wave and its deadline, and opens no site (Q-276)' {
        InModuleScope UpdatePlannerCommon { $script:UpClock = { [datetime]'2026-12-05 09:00' } }
        try {
            { Invoke-UpdatePlan -Plan $script:objPlan -Apply -Confirm:$false } | Should -Throw '*Wave 1 Pilot: the deadline 2026-12-04 00:00*'
        } finally {
            InModuleScope UpdatePlannerCommon { $script:UpClock = { [datetime]'2026-11-30 12:00' } }
        }
        Should -Invoke -ModuleName UpdatePlannerCommon Connect-UpSite -Times 0 -Scope It
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateGroup -Times 0 -Scope It
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 0 -Scope It
    }

    It 'refuses a plan built yesterday when the clock has moved past its deadlines (Q-276)' {
        # Built on 2026-12-01 with a start of 2026-12-02 and 0 days to the deadline. The deadline is 2026-12-02 00:00.
        $objYesterday = New-UpdatePlan -State (New-TestState) -StartDate ([datetime]'2026-12-02') -DeadlineDays 0
        InModuleScope UpdatePlannerCommon { $script:UpClock = { [datetime]'2026-12-01 12:00' } }
        try {
            (Test-UpdatePlanApplyAllowed -Plan $objYesterday).IsAllowed | Should -BeTrue
            InModuleScope UpdatePlannerCommon { $script:UpClock = { [datetime]'2026-12-02 12:00' } }
            { Invoke-UpdatePlan -Plan $objYesterday -Apply -Confirm:$false } | Should -Throw '*Wave 1 Pilot: the deadline 2026-12-02 00:00*'
        } finally {
            InModuleScope UpdatePlannerCommon { $script:UpClock = { [datetime]'2026-11-30 12:00' } }
        }
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 0 -Scope It
    }

    It 'refuses a plan whose wave dates differ from the plan inputs (Q-276)' {
        $objEdited = New-UpdatePlan -State (New-TestState) -StartDate ([datetime]'2026-12-01')
        $objEdited.Waves[0].DeadlineDate = '2030-01-01'
        { Invoke-UpdatePlan -Plan $objEdited -Apply -Confirm:$false } | Should -Throw '*do not match the plan inputs*'
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 0 -Scope It
    }

    It 'still creates nothing with -WhatIf when the deadline is in the past (Q-276)' {
        InModuleScope UpdatePlannerCommon { $script:UpClock = { [datetime]'2027-01-01 09:00' } }
        try {
            $arrResult = @(Invoke-UpdatePlan -Plan $script:objPlan -Apply -WhatIf)
        } finally {
            InModuleScope UpdatePlannerCommon { $script:UpClock = { [datetime]'2026-11-30 12:00' } }
        }
        $arrResult.Count | Should -Be 2
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 0 -Scope It
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateGroup -Times 0 -Scope It
    }

    It 'names the group that stays behind when the deployment fails' {
        Mock -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment { throw 'deployment refused' }
        $arrResult = @(Invoke-UpdatePlan -Plan $script:objPlan -Apply -Confirm:$false)
        $arrResult[0].Status | Should -Be 'Failed'
        $arrResult[0].Message | Should -BeLike 'The deployment failed. The log file has the details.*'
        $arrResult[0].Message | Should -Not -BeLike '*deployment refused*'
        $arrResult[0].Detail | Should -Be 'deployment refused'
        $arrResult[0].Message | Should -BeLike '*software update group UpdatePlanner * (CI_ID 777) was created and still exists*'
    }

    It 'starts no further wave after Cancel, and lists each wave that was not created (Q-143)' {
        $script:UpCancel = @{ Cancel = $false }
        Mock -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment { $script:UpCancel.Cancel = $true; [pscustomobject]@{ AssignmentID = 4242 } }
        try { $arrResult = @(Invoke-UpdatePlan -Plan $script:objPlan -Apply -Confirm:$false -CancelState $script:UpCancel) }
        finally { $script:UpCancel = $null }
        $arrResult.Count | Should -BeGreaterThan 1
        $arrResult[0].Status | Should -Be 'Created'
        foreach ($objRow in @($arrResult | Select-Object -Skip 1)) {
            $objRow.Status | Should -Be 'Skipped'
            $objRow.Message | Should -Be 'Cancelled before this wave. Nothing was created for it.'
        }
        Should -Invoke -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment -Times 1 -Exactly -Scope It
    }

    It 'reports a failure and continues with the next wave' {
        $script:intCall = 0
        Mock -ModuleName UpdatePlannerCommon New-CMSoftwareUpdateDeployment {
            $script:intCall++
            if ($script:intCall -eq 1) { throw 'provider error' }
            [pscustomobject]@{ AssignmentID = 9 }
        }
        $arrResult = @(Invoke-UpdatePlan -Plan $script:objPlan -Apply -Confirm:$false)
        $arrResult.Count | Should -Be 2
        $arrResult[0].Status | Should -Be 'Failed'
        $arrResult[0].Message | Should -Not -Match 'provider error'
        $arrResult[0].Detail | Should -Be 'provider error'
        $arrResult[1].Status | Should -Be 'Created'
    }

    It 'skips waves without updates' {
        $objEmptyState = New-TestState
        foreach ($objCollection in $objEmptyState.Collections) {
            $objCollection.NeededByUpdate = @{}
        }
        $objEmpty = New-UpdatePlan -State $objEmptyState -StartDate ([datetime]'2026-12-01')
        $arrResult = @(Invoke-UpdatePlan -Plan $objEmpty -Apply -Confirm:$false)
        $arrResult.Count | Should -Be 0
    }
}

Describe 'Plan JSON and the shared ring plan format' {
    BeforeAll {
        $script:strFixturePath = Join-Path -Path (Join-Path -Path $script:strRepositoryRoot -ChildPath 'Tests') -ChildPath 'Fixtures\shared-ring-plan.json'
        $script:strSchemaPath = Join-Path -Path $script:strRepositoryRoot -ChildPath 'docs\schema\ring-plan.schema.json'
        $script:objPlan = New-UpdatePlan -State (New-TestState) -StartDate ([datetime]'2026-12-01') -WaveSpacingDays 7 -DeadlineDays 3
    }

    It 'writes the Deployment Helper ring plan fields' {
        $objDocument = ConvertTo-UpdatePlanJson -Plan $script:objPlan | ConvertFrom-Json
        $objDocument.Format | Should -Be 'SuiteRingPlan'
        $objDocument.SchemaVersion | Should -Be 1
        $objDocument.Name | Should -Be ('UpdatePlanner-{0}' -f $script:objPlan.PlanId)
        $objDocument.TimeBasedOn | Should -Be 'LocalTime'
        $objDocument.HoldLaterRings | Should -BeFalse
        @($objDocument.Rings).Count | Should -Be 2
        $objDocument.Rings[0].CollectionID | Should -Be 'ABC00001'
        $objDocument.Rings[0].Purpose | Should -Be 'Required'
        $objDocument.Rings[0].AvailableOffsetDays | Should -Be 0
        $objDocument.Rings[0].DeadlineOffsetDays | Should -Be 3
        $objDocument.Rings[1].AvailableOffsetDays | Should -Be 7
        $objDocument.Rings[1].DeadlineOffsetDays | Should -Be 10
        $objDocument.Rings[0].UserNotification | Should -Be 'DisplayAll'
        $objDocument.Rings[0].OverrideServiceWindow | Should -BeFalse
        $objDocument.Rings[0].SuccessThresholdPercent | Should -BeNullOrEmpty
        @($objDocument.Rings[0].Updates).Count | Should -Be 3
        $objDocument.UpdatePlanner.PlanId | Should -Be $script:objPlan.PlanId
    }

    It 'reads its own text back to the same plan' {
        $objBack = ConvertFrom-UpdatePlanJson -Json (ConvertTo-UpdatePlanJson -Plan $script:objPlan)
        $objBack.PlanId | Should -Be $script:objPlan.PlanId
        $objBack.SiteCode | Should -Be 'ABC'
        @($objBack.Waves).Count | Should -Be 2
        $objBack.Waves[0].CollectionId | Should -Be 'ABC00001'
        $objBack.Waves[0].StartDate | Should -Be '2026-12-01'
        $objBack.Waves[0].DeadlineDate | Should -Be '2026-12-04'
        @($objBack.Waves[0].Updates).Count | Should -Be 3
        $objBack.Waves[0].Updates[0].CIId | Should -Be 1
        $objBack.Waves[1].MaintenanceWindows[0] | Should -Be 'Occurs every 1 weeks on Saturday'
    }

    It 'rejects text that is not a Suite ring plan' {
        { ConvertFrom-UpdatePlanJson -Json '{"Name":"x","Rings":[]}' } | Should -Throw '*not a Suite ring plan*'
        { ConvertFrom-UpdatePlanJson -Json '{"Format":"SuiteRingPlan","SchemaVersion":2,"Rings":[]}' } | Should -Throw '*Schema version 2*'
        { ConvertFrom-UpdatePlanJson -Json '{"Format":"SuiteRingPlan","SchemaVersion":1,"Rings":[]}' } | Should -Throw '*no UpdatePlanner block*'
        { ConvertFrom-UpdatePlanJson -Json 'not json' } | Should -Throw '*not valid JSON*'
    }

    It 'keeps the same fixture and schema as Deployment Helper' {
        foreach ($objItem in @(
                @{ Path = $script:strFixturePath; Hash = 'd2ea422e6b647ed1c90e619ba6ddd7330ae9826e2e87d5dab1e3e16bf1f85964' }
                @{ Path = $script:strSchemaPath; Hash = '15546c44bb86c9da095d2873986b93ceedc45ea3c62f3cc266a24bec43a3dba8' })) {
            $strText = [System.IO.File]::ReadAllText($objItem.Path).Replace("`r`n", "`n")
            $strHash = [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($strText))).Replace('-', '').ToLowerInvariant()
            $strHash | Should -Be $objItem.Hash -Because $objItem.Path
        }
    }

    It 'loads the shared fixture (the same file as in Deployment Helper)' {        $objDocument = Get-Content -LiteralPath $script:strFixturePath -Raw | ConvertFrom-Json
        $objDocument.Format | Should -Be 'SuiteRingPlan'
        $objDocument.SchemaVersion | Should -Be 1
        $objPlan = ConvertFrom-UpdatePlanJson -Json (Get-Content -LiteralPath $script:strFixturePath -Raw)
        $objPlan.PlanId | Should -Be 'a1b2c3d4'
        @($objPlan.Waves).Count | Should -Be 3
        $objPlan.Waves[0].CollectionId | Should -Be 'MCM00346'
        @($objPlan.Waves[0].Updates).Count | Should -Be 2
        $objPlan.Waves[2].DeadlineDate | Should -Be '2026-12-18'
        @($objPlan.Skipped).Count | Should -Be 1
    }

    It 'writes the fixture ring fields in the order and with the values that Deployment Helper reads' {
        $objDocument = Get-Content -LiteralPath $script:strFixturePath -Raw | ConvertFrom-Json
        $arrRequired = @('Name', 'CollectionID', 'CollectionName', 'Purpose', 'AvailableOffsetDays', 'DeadlineOffsetDays', 'UserNotification', 'OverrideServiceWindow', 'RebootOutsideServiceWindow', 'AllowMeteredConnection', 'DPGroup', 'SuccessThresholdPercent')
        foreach ($objRing in @($objDocument.Rings)) {
            foreach ($strName in $arrRequired) {
                $objRing.PSObject.Properties.Name | Should -Contain $strName
            }
        }
        $arrOffset = @($objDocument.Rings | ForEach-Object { [int]$_.DeadlineOffsetDays })
        $arrOffset | Should -Be @(3, 10, 17)
    }

    It 'validates the fixture and its own output against the schema' -Skip:($PSVersionTable.PSVersion.Major -lt 7) {
        $strSchema = Get-Content -LiteralPath $script:strSchemaPath -Raw
        try { '{}' | Test-Json -Schema $strSchema -ErrorAction Stop | Out-Null } catch { if ($_.Exception.Message -like '*parse the JSON schema*') { Set-ItResult -Skipped -Because 'This PowerShell version cannot parse the schema.'; return } }
        (Get-Content -LiteralPath $script:strFixturePath -Raw) | Test-Json -Schema $strSchema | Should -BeTrue
        (ConvertTo-UpdatePlanJson -Plan $script:objPlan) | Test-Json -Schema $strSchema | Should -BeTrue
    }
}

Describe 'Handoff of the plan to Deployment Helper' {
    BeforeAll {
        $script:objPlan = New-UpdatePlan -State (New-TestState) -StartDate ([datetime]'2026-12-01') -WaveSpacingDays 7 -DeadlineDays 3
        $script:objPlan.SiteCode = 'AB1'
        $script:datetimeNow = [datetime]::SpecifyKind([datetime]'2026-11-23 12:00:00', [System.DateTimeKind]::Utc)
    }

    It 'writes no handoff header when no version is given, so Export JSON stays as it was' {
        $objDocument = ConvertTo-UpdatePlanJson -Plan $script:objPlan | ConvertFrom-Json
        $objDocument.PSObject.Properties.Name | Should -Not -Contain 'Producer'
        $objDocument.PSObject.Properties.Name | Should -Not -Contain 'CreatedUtc'
        $objDocument.PSObject.Properties.Name | Should -Not -Contain 'Site'
    }

    It 'writes the header with the producer, the creation time and the site code' {
        $strText = ConvertTo-UpdatePlanJson -Plan $script:objPlan -ProducerVersion '2026.11.23.0017' -NowUtc $script:datetimeNow
        $strText | Should -Match '"CreatedUtc":\s*"2026-11-23T12:00:00Z"'
        $objDocument = $strText | ConvertFrom-Json
        $objDocument.Producer.Name | Should -Be 'UpdatePlanner'
        $objDocument.Producer.Version | Should -Be '2026.11.23.0017'
        $objDocument.Site.SiteCode | Should -Be 'AB1'
        $objDocument.Format | Should -Be 'SuiteRingPlan'
        $objDocument.SchemaVersion | Should -Be 1
    }

    It 'keeps the plan valid against the schema with the header' -Skip:($PSVersionTable.PSVersion.Major -lt 7) {
        $strSchema = Get-Content -LiteralPath (Join-Path -Path $script:strRepositoryRoot -ChildPath 'docs\schema\ring-plan.schema.json') -Raw
        try { '{}' | Test-Json -Schema $strSchema -ErrorAction Stop | Out-Null } catch { if ($_.Exception.Message -like '*parse the JSON schema*') { Set-ItResult -Skipped -Because 'This PowerShell version cannot parse the schema.'; return } }
        (ConvertTo-UpdatePlanJson -Plan $script:objPlan -ProducerVersion '1.0.0') | Test-Json -Schema $strSchema | Should -BeTrue
    }

    It 'writes the plan to the handoff folder of the site' {
        $strRoot = Join-Path -Path $TestDrive -ChildPath 'h1'
        $objResult = Send-UpdatePlanHandoff -Plan $script:objPlan -ProducerVersion '2026.11.23.0017' -DataRoot $strRoot
        $objResult.Ok | Should -BeTrue
        $objResult.SiteFolder | Should -Be 'AB1'
        $objResult.Path | Should -Be (Join-Path -Path $strRoot -ChildPath 'sites\AB1\handoff\ring-plan.json')
        Test-Path -LiteralPath $objResult.Path | Should -BeTrue
        @(Get-ChildItem -LiteralPath (Split-Path -Path $objResult.Path -Parent) -Force).Count | Should -Be 1
    }

    It 'writes a file that the reader of the suite accepts, with the source and the age' {
        $strRoot = Join-Path -Path $TestDrive -ChildPath 'h2'
        $objResult = Send-UpdatePlanHandoff -Plan $script:objPlan -ProducerVersion '2026.11.23.0017' -DataRoot $strRoot
        $objRead = Read-SuiteHandoff -Path $objResult.Path -ExpectedKind 'SuiteRingPlan' -ActiveSite 'AB1'
        $objRead.Status | Should -Be 'Ok'
        $objRead.ProducerName | Should -Be 'UpdatePlanner'
        $objRead.ProducerVersion | Should -Be '2026.11.23.0017'
        $objRead.SiteCode | Should -Be 'AB1'
        $objRead.SiteMismatch | Should -BeFalse
        $objRead.IsStale | Should -BeFalse
        @($objRead.Data.Rings).Count | Should -Be @($script:objPlan.Waves).Count
    }

    It 'carries every field of the planned updates of each wave' {
        $strRoot = Join-Path -Path $TestDrive -ChildPath 'h3'
        $objResult = Send-UpdatePlanHandoff -Plan $script:objPlan -ProducerVersion '1.0.0' -DataRoot $strRoot
        $objDocument = Get-Content -LiteralPath $objResult.Path -Raw | ConvertFrom-Json
        $objUpdate = $objDocument.Rings[0].Updates[0]
        foreach ($strName in 'Sequence', 'CIId', 'ArticleId', 'Title', 'Severity', 'SeverityName', 'NeededDevices') {
            $objUpdate.PSObject.Properties.Name | Should -Contain $strName
        }
    }

    It 'replaces the previous file of the site and leaves no temp file' {
        $strRoot = Join-Path -Path $TestDrive -ChildPath 'h4'
        $objFirst = Send-UpdatePlanHandoff -Plan $script:objPlan -ProducerVersion '1.0.0' -DataRoot $strRoot
        $objSecond = Send-UpdatePlanHandoff -Plan $script:objPlan -ProducerVersion '2.0.0' -DataRoot $strRoot
        $objSecond.Ok | Should -BeTrue
        (Get-Content -LiteralPath $objSecond.Path -Raw | ConvertFrom-Json).Producer.Version | Should -Be '2.0.0'
        @(Get-ChildItem -LiteralPath (Split-Path -Path $objFirst.Path -Parent) -Force).Count | Should -Be 1
    }

    It 'keeps one folder for each site' {
        $strRoot = Join-Path -Path $TestDrive -ChildPath 'h5'
        $objOther = $script:objPlan | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        $objOther.SiteCode = 'CD2'
        $objOne = Send-UpdatePlanHandoff -Plan $script:objPlan -ProducerVersion '1.0.0' -DataRoot $strRoot
        $objTwo = Send-UpdatePlanHandoff -Plan $objOther -ProducerVersion '1.0.0' -DataRoot $strRoot
        $objOne.Path | Should -Not -Be $objTwo.Path
        (Read-SuiteHandoff -Path $objOne.Path).SiteCode | Should -Be 'AB1'
        (Read-SuiteHandoff -Path $objTwo.Path).SiteCode | Should -Be 'CD2'
    }

    It 'uses the folder of the active site when it has the code of the plan (a reused site code)' {
        $strRoot = Join-Path -Path $TestDrive -ChildPath 'h6'
        $objSite = [pscustomobject]@{ Active = $true; SiteFolder = 'AB1~2'; SiteCode = 'AB1' }
        $objResult = Send-UpdatePlanHandoff -Plan $script:objPlan -ProducerVersion '1.0.0' -Site $objSite -DataRoot $strRoot
        $objResult.Ok | Should -BeTrue
        $objResult.SiteFolder | Should -Be 'AB1~2'
        $objResult.Path | Should -Be (Join-Path -Path $strRoot -ChildPath 'sites\AB1~2\handoff\ring-plan.json')
    }

    It 'ignores the active site when its code is not the code of the plan' {
        $strRoot = Join-Path -Path $TestDrive -ChildPath 'h7'
        $objSite = [pscustomobject]@{ Active = $true; SiteFolder = 'CD2'; SiteCode = 'CD2' }
        (Send-UpdatePlanHandoff -Plan $script:objPlan -ProducerVersion '1.0.0' -Site $objSite -DataRoot $strRoot).SiteFolder | Should -Be 'AB1'
    }

    It 'writes nothing and says why when the plan has no valid site code' {
        $strRoot = Join-Path -Path $TestDrive -ChildPath 'h8'
        $objBad = $script:objPlan | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        foreach ($strCode in '', 'A B', 'SMS', 'TOOLONG') {
            $objBad.SiteCode = $strCode
            $objResult = Send-UpdatePlanHandoff -Plan $objBad -ProducerVersion '1.0.0' -DataRoot $strRoot
            $objResult.Ok | Should -BeFalse -Because "code: $strCode"
            $objResult.Message | Should -Not -BeNullOrEmpty
        }
        Test-Path -LiteralPath $strRoot | Should -BeFalse
    }

    It 'returns a failed result and does not throw when the folder cannot be written' {
        $strBlock = Join-Path -Path $TestDrive -ChildPath 'h9file'
        [System.IO.File]::WriteAllText($strBlock, 'x')
        $objResult = Send-UpdatePlanHandoff -Plan $script:objPlan -ProducerVersion '1.0.0' -DataRoot $strBlock
        $objResult.Ok | Should -BeFalse
        $objResult.Message | Should -Not -BeNullOrEmpty
    }

    It 'holds no credential, token or key name in the file' {
        $strRoot = Join-Path -Path $TestDrive -ChildPath 'h10'
        $objResult = Send-UpdatePlanHandoff -Plan $script:objPlan -ProducerVersion '1.0.0' -DataRoot $strRoot
        (Get-Content -LiteralPath $objResult.Path -Raw) | Should -Not -Match '(?i)"[A-Za-z]*(token|secret|password|apikey|credential|webhook)[A-Za-z]*"\s*:'
    }
}

Describe 'Title Case in the labels of the reports and the save dialogs (D-103)' {
    BeforeAll {
        . (Join-Path -Path (Join-Path -Path $script:strRepositoryRoot -ChildPath 'Tests') -ChildPath 'ThemeGuardHelpers.ps1')
        $script:objPlan = New-UpdatePlan -State (New-TestState) -StartDate ([datetime]'2026-12-01') -WaveSpacingDays 7 -DeadlineDays 3
        $script:strShellText = Get-Content -LiteralPath (Join-Path -Path $script:strRepositoryRoot -ChildPath 'start-updateplanner.ps1') -Raw
    }

    It 'has Title Case for every field label of the Markdown report' {
        $arrLine = @((ConvertTo-UpdatePlanMarkdown -Plan $script:objPlan) -split "`r?`n")
        $arrLabel = @(foreach ($strLine in $arrLine) { if ($strLine -match '^\s*- ([^:|]+):') { $Matches[1] } })
        $arrLabel.Count | Should -BeGreaterThan 8
        $arrLabel | Should -Contain 'Maintenance Windows on the Collection'
        $arrLabel | Should -Contain 'Updates in This Wave'
        @($arrLabel | Where-Object { -not (Test-TitleCase $_) }) | Should -BeNullOrEmpty
    }

    It 'has Title Case for every heading, table header and field label of the Markdown report' {
        $arrLine = @((ConvertTo-UpdatePlanMarkdown -Plan $script:objPlan) -split "`r?`n")
        $arrHeading = @(foreach ($strLine in $arrLine) {
                if ($strLine -match '^#+ ([^:]+)') { $Matches[1] }
                elseif ($strLine -match '^\| (Seq|Reason) ') { $strLine.Trim('|').Split('|') | ForEach-Object { $_.Trim() } }
            })
        $arrHeading.Count | Should -BeGreaterThan 6
        @($arrHeading | Where-Object { -not (Test-TitleCase $_) }) | Should -BeNullOrEmpty
    }

    It 'has Title Case for every heading, table header and meta label of the HTML report' {
        $strHtml = ConvertTo-UpdatePlanHtml -Plan $script:objPlan
        $arrText = @([regex]::Matches($strHtml, '<(?:h1|h2|th)>([^<]+)</(?:h1|h2|th)>') | ForEach-Object { $_.Groups[1].Value } | ForEach-Object { ($_ -replace ':.*$', '') })
        $arrText.Count | Should -BeGreaterThan 8
        @($arrText | Where-Object { -not (Test-TitleCase $_) }) | Should -BeNullOrEmpty
        $strHtml | Should -MatchExactly 'Maintenance Windows: '
        $strHtml | Should -Not -MatchExactly 'Maintenance windows'
    }

    It 'has Title Case for every file type entry of the save dialogs' {
        $arrFilter = @([regex]::Matches($script:strShellText, "-Filter '([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        $arrFilter.Count | Should -Be 3
        $arrEntry = @(foreach ($strFilter in $arrFilter) { ($strFilter -split '\|')[0] -replace '\s*\(.*$', '' })
        $arrEntry | Should -Contain 'JSON Files'
        @($arrEntry | Where-Object { -not (Test-TitleCase $_) }) | Should -BeNullOrEmpty
        # The pattern after the bar is a stored value (the file extension). It stays as it is.
        $arrFilter | Should -Contain 'JSON Files (*.json)|*.json'
    }
}

Describe 'Saved data still loads after the Title Case change (D-103)' {
    It 'reads an old preference file with the stored severity and the wave list unchanged' {
        $strPath = Join-Path -Path $TestDrive -ChildPath 'UpdatePlanner.prefs.json'
        [System.IO.File]::WriteAllText($strPath, '{"DarkMode":false,"SiteCode":"ABC","SMSProvider":"sms01.example.com","WaveSpacingDays":"14","DeadlineDays":"5","Severity":"Important","MaxUpdates":"500","IncludeWsus":true,"Waves":[{"CollectionId":"ABC00001","Name":"Pilot"}]}')
        $hashPref = Read-UpPreference -Path $strPath -Site ([pscustomobject]@{ Active = $false })
        $hashPref.Severity | Should -Be 'Important'
        $hashPref.SiteCode | Should -Be 'ABC'
        $hashPref.SMSProvider | Should -Be 'sms01.example.com'
        $hashPref.WaveSpacingDays | Should -Be '14'
        $hashPref.IncludeWsus | Should -BeTrue
        @($hashPref.Waves).Count | Should -Be 1
        @($hashPref.Waves)[0].CollectionId | Should -Be 'ABC00001'
    }

    It 'keeps the stored skip reasons and the status values of an existing plan file' {
        $strFixture = Join-Path -Path (Join-Path -Path $script:strRepositoryRoot -ChildPath 'Tests') -ChildPath 'Fixtures\shared-ring-plan.json'
        $objPlan = ConvertFrom-UpdatePlanJson -Json ([System.IO.File]::ReadAllText($strFixture))
        $objPlan.Summary.TotalUpdates | Should -Be 519
        @($objPlan.Skipped).Count | Should -Be 1
        [string]@($objPlan.Skipped)[0].Reason | Should -Match '^[A-Z][A-Za-z]+$'
        $arrRow = @(ConvertTo-UpdatePlanResultRow -Result @([pscustomobject]@{ Status = 'Skipped'; Wave = 'W'; CollectionId = 'C'; UpdateCount = 1; AssignmentId = $null; Message = 'm' }) -DryRun)
        $arrRow[0].Status | Should -Be 'Dry run'
    }
}
