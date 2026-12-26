# Logging and settings come from the vendored SuiteCommon copy. The guard keeps a
# -Force import of this module (the background runspace does one) from resetting
# SuiteCommon state during a session.
if (-not (Get-Module -Name SuiteCommon)) {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '..\Lib\SuiteCommon\SuiteCommon.psd1') -Global -DisableNameChecking
}

Set-StrictMode -Version Latest

# The deadline of a Required deployment must be at least this many minutes after now (Q-276).
$script:UpDeadlineMarginMinutes = 60
# The clock of the apply guard. A test replaces this script block to set the time.
$script:UpClock = { Get-Date }

#region Private helpers

function Get-UpNow {
    # .SYNOPSIS
    # Returns the current local time from the clock of the apply guard.
    #
    # .EXAMPLE
    # $datetimeNow = Get-UpNow
    #
    # # $datetimeNow is the time of the clock script block.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [datetime] The current local time.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261223.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([datetime])]
    param ()

    process {
        [datetime](& $script:UpClock)
    }
}

function ConvertTo-UpDateText {
    # .SYNOPSIS
    # Turns a plan date into the text yyyy-MM-dd.
    #
    # .DESCRIPTION
    # ConvertFrom-Json in PowerShell 7 can return a [datetime] for a date text. The function formats a
    # [datetime] with the invariant culture and returns any other value as text.
    #
    # .PARAMETER Value
    # A date text or a [datetime].
    #
    # .EXAMPLE
    # $strText = ConvertTo-UpDateText -Value ([datetime]'2026-12-01')
    #
    # # $strText = '2026-12-01'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The date text.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261223.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        $Value
    )

    process {
        if ($Value -is [datetime]) {
            return $Value.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
        }
        if ($Value -is [datetimeoffset]) {
            return $Value.DateTime.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
        }
        [string]$Value
    }
}

function Get-UpPlanSchedule {
    # .SYNOPSIS
    # Computes the available time and the deadline of each wave from the plan inputs and checks them against now.
    #
    # .DESCRIPTION
    # The function does not trust the date text of a wave. It computes the dates again from the plan inputs
    # (start date, days between waves, days to the deadline) and the wave order, the same way as New-UpdatePlan.
    # It refuses a wave that holds updates when the dates differ from the plan inputs, when a date is not a date,
    # when the available time is after the deadline, or when the deadline is earlier than now plus the margin.
    # A plan without Parameters (a hand-made plan) uses the date text of the waves. A wave without updates is not checked.
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan or ConvertFrom-UpdatePlanJson returns.
    #
    # .PARAMETER MarginMinutes
    # The least number of minutes from now to a deadline.
    #
    # .PARAMETER Now
    # The time to check against. The default is the time of the clock script block.
    #
    # .EXAMPLE
    # $objCheck = Get-UpPlanSchedule -Plan $objPlan -MarginMinutes 60
    #
    # # $objCheck.Reasons holds one text for each refused wave.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties Now, Waves (one item for each wave: Name, HasUpdates, IsValid, Available, Deadline) and Reasons. IsValid is false only when the dates are not readable or do not match the plan inputs.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261223.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 10080)]
        [int]$MarginMinutes = $script:UpDeadlineMarginMinutes,

        [Parameter(Mandatory = $false)]
        [datetime]$Now
    )

    process {
        $objCulture = [System.Globalization.CultureInfo]::InvariantCulture
        if ($PSBoundParameters.ContainsKey('Now')) {
            $datetimeNow = $Now
        } else {
            $datetimeNow = Get-UpNow
        }
        $datetimeLimit = $datetimeNow.AddMinutes($MarginMinutes)
        $listReason = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listWave = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'

        $datetimeBase = $null
        $intSpacing = 0
        $intDeadlineDays = 0
        $boolInputs = $false
        if ($null -ne $Plan.PSObject.Properties['Parameters'] -and $null -ne $Plan.Parameters) {
            $objParameter = $Plan.Parameters
            if ($null -ne $objParameter.PSObject.Properties['StartDate'] -and $null -ne $objParameter.PSObject.Properties['WaveSpacingDays'] -and $null -ne $objParameter.PSObject.Properties['DeadlineDays']) {
                $datetimeParsed = [datetime]::MinValue
                if ([datetime]::TryParseExact((ConvertTo-UpDateText -Value $objParameter.StartDate), 'yyyy-MM-dd', $objCulture, [System.Globalization.DateTimeStyles]::None, [ref]$datetimeParsed) -and
                    [int]::TryParse([string]$objParameter.WaveSpacingDays, [ref]$intSpacing) -and [int]::TryParse([string]$objParameter.DeadlineDays, [ref]$intDeadlineDays)) {
                    $datetimeBase = $datetimeParsed
                    $boolInputs = $true
                }
            }
        }

        foreach ($objWave in @($Plan.Waves)) {
            $strName = [string]$objWave.Name
            $boolHasUpdates = (@($objWave.Updates).Count -gt 0)
            $datetimeAvailable = [datetime]::MinValue
            $datetimeDeadline = [datetime]::MinValue
            $boolValid = $true
            $strTextStart = ''
            $strTextDeadline = ''
            if ($null -ne $objWave.PSObject.Properties['StartDate']) { $strTextStart = ConvertTo-UpDateText -Value $objWave.StartDate }
            if ($null -ne $objWave.PSObject.Properties['DeadlineDate']) { $strTextDeadline = ConvertTo-UpDateText -Value $objWave.DeadlineDate }
            if ($boolInputs -and $null -ne $objWave.PSObject.Properties['Order']) {
                $datetimeAvailable = $datetimeBase.AddDays(([int]$objWave.Order - 1) * $intSpacing)
                $datetimeDeadline = $datetimeAvailable.AddDays($intDeadlineDays)
                if ($boolHasUpdates -and ($strTextStart -ne $datetimeAvailable.ToString('yyyy-MM-dd') -or $strTextDeadline -ne $datetimeDeadline.ToString('yyyy-MM-dd'))) {
                    $boolValid = $false
                    $listReason.Add(('{0}: the dates of the wave ({1} to {2}) do not match the plan inputs ({3} to {4}). Build the plan again.' -f $strName, $strTextStart, $strTextDeadline, $datetimeAvailable.ToString('yyyy-MM-dd'), $datetimeDeadline.ToString('yyyy-MM-dd')))
                }
            } else {
                $boolOk = [datetime]::TryParseExact($strTextStart, 'yyyy-MM-dd', $objCulture, [System.Globalization.DateTimeStyles]::None, [ref]$datetimeAvailable)
                $boolOk = $boolOk -and [datetime]::TryParseExact($strTextDeadline, 'yyyy-MM-dd', $objCulture, [System.Globalization.DateTimeStyles]::None, [ref]$datetimeDeadline)
                if (-not $boolOk) {
                    $boolValid = $false
                    if ($boolHasUpdates) {
                        $listReason.Add(('{0}: the start date or the deadline date is not a date. Build the plan again.' -f $strName))
                    }
                }
            }
            if ($boolValid -and $boolHasUpdates) {
                if ($datetimeAvailable -gt $datetimeDeadline) {
                    $listReason.Add(('{0}: the available time {1} is after the deadline {2}.' -f $strName, $datetimeAvailable.ToString('yyyy-MM-dd HH:mm'), $datetimeDeadline.ToString('yyyy-MM-dd HH:mm')))
                }
                if ($datetimeDeadline -lt $datetimeLimit) {
                    $listReason.Add(('{0}: the deadline {1} is earlier than now ({2}) plus {3} minutes. Set a later start date or more days to the deadline.' -f $strName, $datetimeDeadline.ToString('yyyy-MM-dd HH:mm'), $datetimeNow.ToString('yyyy-MM-dd HH:mm'), $MarginMinutes))
                }
            }
            $listWave.Add([pscustomobject]@{
                    Name = $strName
                    HasUpdates = $boolHasUpdates
                    IsValid = $boolValid
                    Available = $datetimeAvailable
                    Deadline = $datetimeDeadline
                })
        }
        [pscustomobject]@{
            Now = $datetimeNow
            Waves = $listWave.ToArray()
            Reasons = $listReason.ToArray()
        }
    }
}

function Test-UpConsoleModule {
    # .SYNOPSIS
    # Checks that the ConfigurationManager PowerShell module is installed on this computer.
    #
    # .DESCRIPTION
    # The module comes only with the Configuration Manager console. The function finds
    # ConfigurationManager.psd1 with Resolve-ConfigurationManagerModulePath (SuiteCommon)
    # and returns a plain message when the console is not installed. It changes nothing.
    #
    # .EXAMPLE
    # $objCheck = Test-UpConsoleModule
    #
    # # $objCheck.Available = $true when the console is installed.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties: Available, Path, Message.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param ()

    process {
        $strPath = Resolve-ConfigurationManagerModulePath
        if ([string]::IsNullOrEmpty($strPath)) {
            return [pscustomobject]@{
                Available = $false
                Path = ''
                Message = 'The Configuration Manager console is not installed on this computer. Update Planner reads the site with the ConfigurationManager PowerShell module, which comes only with the console. Install the console, then start Update Planner again.'
            }
        }
        [pscustomobject]@{
            Available = $true
            Path = $strPath
            Message = ''
        }
    }
}

function Get-UpLocalComputerIdentity {
    # .SYNOPSIS
    # Gets the names and the IP addresses of this computer.
    #
    # .DESCRIPTION
    # Reads the NetBIOS name, the host name, the DNS name with the primary DNS suffix,
    # and the unicast addresses of all network adapters. It does no DNS lookup. An
    # IPv6 address has no scope ID. It changes nothing.
    #
    # .EXAMPLE
    # $objIdentity = Get-UpLocalComputerIdentity
    #
    # # $objIdentity.Name contains the name of this computer.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties: Name (string[]), Address (string[]).
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. This function is not part of the public API surface.
    #
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261110.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param ()

    process {
        $listName = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listAddress = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listName.Add([System.Environment]::MachineName)
        try {
            $objProperties = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties()
            if (-not [string]::IsNullOrEmpty($objProperties.HostName)) {
                $listName.Add($objProperties.HostName)
                if (-not [string]::IsNullOrEmpty($objProperties.DomainName)) {
                    $listName.Add(('{0}.{1}' -f $objProperties.HostName, $objProperties.DomainName))
                }
            }
        } catch {
            Write-Debug -Message ('Get-UpLocalComputerIdentity cannot read the host name: {0}' -f $_.Exception.Message)
        }
        try {
            foreach ($objAdapter in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
                foreach ($objUnicast in $objAdapter.GetIPProperties().UnicastAddresses) {
                    $listAddress.Add(($objUnicast.Address.ToString() -replace '%.*$', ''))
                }
            }
        } catch {
            Write-Debug -Message ('Get-UpLocalComputerIdentity cannot read the addresses: {0}' -f $_.Exception.Message)
        }
        [pscustomobject]@{
            Name = $listName.ToArray()
            Address = $listAddress.ToArray()
        }
    }
}

function Test-UpLocalComputerName {
    # .SYNOPSIS
    # Tells if a computer name or an IP address is this computer.
    #
    # .DESCRIPTION
    # Returns $true for 'localhost', '.', a loopback address, the short name or the
    # DNS name of this computer, and an IP address of this computer. The test ignores
    # case and spaces at the start and the end. An empty name returns $false.
    #
    # .PARAMETER ComputerName
    # The name or the IP address to test.
    #
    # .EXAMPLE
    # Test-UpLocalComputerName -ComputerName 'localhost'
    #
    # # Returns $true.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [bool]
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. This function is not part of the public API surface.
    #
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261110.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$ComputerName
    )

    process {
        if ([string]::IsNullOrWhiteSpace($ComputerName)) {
            return $false
        }
        $strName = $ComputerName.Trim()
        if (($strName -eq '.') -or ($strName -eq 'localhost')) {
            return $true
        }
        $objIdentity = Get-UpLocalComputerIdentity
        $objAddress = $null
        if ([System.Net.IPAddress]::TryParse($strName, [ref]$objAddress)) {
            if ([System.Net.IPAddress]::IsLoopback($objAddress)) {
                return $true
            }
            $strAddress = $objAddress.ToString() -replace '%.*$', ''
            foreach ($strLocal in @($objIdentity.Address)) {
                if ($strLocal -eq $strAddress) {
                    return $true
                }
            }
            return $false
        }
        foreach ($strLocal in @($objIdentity.Name)) {
            if ($strLocal -eq $strName) {
                return $true
            }
        }
        $false
    }
}

function Connect-UpSite {
    # .SYNOPSIS
    # Imports the ConfigurationManager module and opens the site drive.
    #
    # .DESCRIPTION
    # Imports ConfigurationManager.psd1, creates a CMSite PSDrive named after the site
    # code with the SMS Provider computer as root, and sets the location to the drive.
    # The ConfigurationManager cmdlets work only from the site drive. The function
    # throws a plain message when the module is missing or the site is not reachable.
    # Pass the returned object to Disconnect-UpSite.
    #
    # .PARAMETER ComputerName
    # The computer that runs the SMS Provider.
    #
    # .PARAMETER SiteCode
    # The three character site code.
    #
    # .PARAMETER Credential
    # An optional credential for the site drive. When the SMS Provider is this
    # computer, the function does not use it, because Windows does not allow
    # credentials for a local connection. The signed-in account is used.
    #
    # .EXAMPLE
    # $objConnection = Connect-UpSite -ComputerName 'SMS01' -SiteCode 'ABC'
    #
    # # The current location is now ABC:
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties: SiteCode, ComputerName, PreviousLocation, CreatedDrive.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261204.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$ComputerName,

        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z0-9]{3}$')]
        [string]$SiteCode,

        [Parameter(Mandatory = $false)]
        [System.Management.Automation.PSCredential]$Credential
    )

    process {
        $objCheck = Test-UpConsoleModule
        if (-not $objCheck.Available) {
            throw $objCheck.Message
        }
        $objPrevious = Get-Location
        $strSiteDrive = '{0}:' -f $SiteCode
        try {
            if (-not (Get-Module -Name 'ConfigurationManager')) {
                # The module makes a site drive for each saved connection of the console while it loads. Two saved
                # connections of one site give "A drive with the name '<code>' already exists". That error must not
                # stop the work. The cmdlets decide.
                $arrImportError = @()
                Import-Module -Name $objCheck.Path -DisableNameChecking -ErrorAction SilentlyContinue -ErrorVariable arrImportError
                if (-not (Get-Command -Name Get-CMSite -ErrorAction SilentlyContinue)) {
                    throw ('The ConfigurationManager module did not load from {0}. {1}' -f $objCheck.Path, (@($arrImportError) -join '; '))
                }
            }
            # Windows refuses credentials on a local WMI connection, so a local SMS
            # Provider uses the signed-in account.
            $boolUseCredential = $PSBoundParameters.ContainsKey('Credential')
            if ($boolUseCredential -and (Test-UpLocalComputerName -ComputerName $ComputerName)) {
                $boolUseCredential = $false
                Write-Verbose -Message 'The SMS Provider is this computer. Windows does not allow credentials for a local connection, so the signed-in account is used.'
            }
            $objDrive = Get-PSDrive -Name $SiteCode -PSProvider 'CMSite' -ErrorAction SilentlyContinue
            $boolCreated = $false
            if ($null -ne $objDrive -and (($objDrive.Root -ne $ComputerName) -or $boolUseCredential)) {
                Set-Location -LiteralPath $env:SystemDrive
                Remove-PSDrive -Name $SiteCode -PSProvider 'CMSite' -Force -ErrorAction SilentlyContinue
                $objDrive = $null
            }
            if ($null -eq $objDrive) {
                $hashtableDrive = @{ Name = $SiteCode; PSProvider = 'CMSite'; Root = $ComputerName; Scope = 'Global'; ErrorAction = 'Stop' }
                if ($boolUseCredential) {
                    $hashtableDrive['Credential'] = $Credential
                }
                [void](New-PSDrive @hashtableDrive)
                $boolCreated = $true
            }
            Set-Location -LiteralPath $strSiteDrive -ErrorAction Stop
            [void](Get-CMSite -SiteCode $SiteCode -ErrorAction Stop)
        } catch {
            Write-Debug -Message ('Connect-UpSite failed: {0}' -f $_.Exception.Message)
            Set-Location -LiteralPath $objPrevious.Path -ErrorAction SilentlyContinue
            if ($_.Exception.Message -match 'credentials cannot be used for local connections') {
                throw ('Cannot open site {0} on {1}. {1} is this computer, but Update Planner did not find that name in the names and addresses of this computer. Windows does not allow credentials for a local connection. Run Update Planner without -Credential and sign in with an account that has rights on the site, or run it from another computer. {2}' -f $SiteCode, $ComputerName, $_.Exception.Message)
            }
            throw ('Cannot open site {0} on {1}. Check the site code and the SMS Provider name in Options, and the account rights. {2}' -f $SiteCode, $ComputerName, $_.Exception.Message)
        }
        [pscustomobject]@{
            SiteCode = $SiteCode
            ComputerName = $ComputerName
            PreviousLocation = $objPrevious.Path
            CreatedDrive = $boolCreated
        }
    }
}

function Disconnect-UpSite {
    # .SYNOPSIS
    # Leaves the site drive that Connect-UpSite opened.
    #
    # .DESCRIPTION
    # Sets the location back to the folder it had before Connect-UpSite and removes
    # the site drive when Connect-UpSite created it. It never throws.
    #
    # .PARAMETER Connection
    # The object that Connect-UpSite returns. A null value is ignored.
    #
    # .EXAMPLE
    # Disconnect-UpSite -Connection $objConnection
    #
    # # The location is the folder from before.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [pscustomobject]$Connection
    )

    process {
        if ($null -eq $Connection) {
            return
        }
        Set-Location -LiteralPath $Connection.PreviousLocation -ErrorAction SilentlyContinue
        if ($Connection.CreatedDrive) {
            Remove-PSDrive -Name $Connection.SiteCode -PSProvider 'CMSite' -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-UpSiteQuery {
    # .SYNOPSIS
    # Runs one WQL query on the site with Invoke-CMWmiQuery. Read only.
    #
    # .DESCRIPTION
    # Used only where no ConfigurationManager cmdlet returns the data: the update
    # compliance rows of SMS_UpdateComplianceStatus and the folder rows of
    # SMS_ObjectContainerItem. Invoke-CMWmiQuery is a ConfigurationManager cmdlet.
    # It uses the open site drive and the role based access of the account. It exists
    # as a function so that tests can replace the only point of this kind.
    #
    # .PARAMETER Query
    # The WQL query. It must be a SELECT.
    #
    # .EXAMPLE
    # $arrRow = @(Invoke-UpSiteQuery -Query 'SELECT MachineID, CI_ID FROM SMS_UpdateComplianceStatus WHERE Status = 2')
    #
    # # One object for each row.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [object] One object for each row.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. This function is not part of the public API surface.
    # Its parameters, return shape, and positional contract may change without notice.
    #
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([object])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^\s*SELECT\s')]
        [string]$Query
    )

    process {
        Invoke-CMWmiQuery -Query $Query -Option 'Lazy' -ErrorAction Stop
    }
}

function Get-UpCollectionWindow {
    # .SYNOPSIS
    # Reads the maintenance windows that apply to software updates on one collection.
    #
    # .DESCRIPTION
    # Calls Get-CMMaintenanceWindow for the collection. Only windows of type 1 (all
    # deployments) and type 4 (software updates) are returned. The site drive must be
    # open (Connect-UpSite).
    #
    # .PARAMETER CollectionId
    # The collection ID.
    #
    # .EXAMPLE
    # $arrWindow = @(Get-UpCollectionWindow -CollectionId 'ABC00001')
    #
    # # $arrWindow[0].Description = 'Occurs every 1 weeks on Saturday effective 8/15/2026 6:00 AM'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] One object for each window. Properties: Description, WindowType.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. This function is not part of the public API surface.
    # Its parameters, return shape, and positional contract may change without notice.
    #
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$CollectionId
    )

    process {
        foreach ($objWindow in @(Get-CMMaintenanceWindow -CollectionId $CollectionId -ErrorAction Stop)) {
            if ($null -ne $objWindow -and ([int]$objWindow.ServiceWindowType -eq 1 -or [int]$objWindow.ServiceWindowType -eq 4)) {
                [pscustomobject]@{
                    Description = [string]$objWindow.Description
                    WindowType = [int]$objWindow.ServiceWindowType
                }
            }
        }
    }
}

function ConvertTo-UpSeverityName {
    # .SYNOPSIS
    # Converts a ConfigMgr update severity number to its name.
    #
    # .DESCRIPTION
    # SMS_SoftwareUpdate stores severity as a number: 2 Low, 6 Moderate, 8 Important,
    # 10 Critical. Any other value maps to None.
    #
    # .PARAMETER Severity
    # The severity number.
    #
    # .EXAMPLE
    # $strName = ConvertTo-UpSeverityName -Severity 10
    #
    # # $strName = 'Critical'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] One of Critical, Important, Moderate, Low, None.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. This function is not part of the public API surface.
    # Its parameters, return shape, and positional contract may change without notice.
    #
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261105.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [int]$Severity
    )

    process {
        switch ($Severity) {
            10 { 'Critical' }
            8 { 'Important' }
            6 { 'Moderate' }
            2 { 'Low' }
            default { 'None' }
        }
    }
}

function ConvertTo-UpErrorCodeLabel {
    # .SYNOPSIS
    # Returns a ConfigMgr error code as text for a report.
    #
    # .DESCRIPTION
    # 0 and an empty value stay as they are. Any other code is written as hexadecimal, and the
    # text of the code follows in parentheses when Get-SuiteErrorText (SuiteCommon) has one.
    #
    # .PARAMETER Code
    # The error code, as a signed or unsigned 32-bit number.
    #
    # .EXAMPLE
    # $strLabel = ConvertTo-UpErrorCodeLabel -Code -2016410844
    #
    # # $strLabel starts with '0x87D00324'.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The label.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. This function is not part of the public API surface.
    # Its parameters, return shape, and positional contract may change without notice.
    #
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261212.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        [AllowEmptyString()]
        [object]$Code
    )

    process {
        if ([string]::IsNullOrEmpty([string]$Code) -or [long]$Code -eq 0) {
            return [string]$Code
        }
        # The 32 bits of the code as an unsigned number, so that X8 gives 8 digits.
        $longNumber = [long]$Code
        if ($longNumber -lt 0) { $longNumber += 4294967296 }
        $strLabel = '0x{0:X8}' -f $longNumber
        $strText = $(if (Get-Command -Name Get-SuiteErrorText -ErrorAction SilentlyContinue) { Get-SuiteErrorText -Code $Code })
        if ($strText) { $strLabel = '{0} ({1})' -f $strLabel, $strText }
        $strLabel
    }
}

function ConvertTo-UpMarkdown {
    # .SYNOPSIS
    # Renders an update plan as a Markdown review document.
    #
    # .DESCRIPTION
    # Builds one text for a human reviewer: summary counts, one table for each wave,
    # and one table of the skipped updates with the reason for each.
    #
    # .PARAMETER Plan
    # The plan object that New-UpdatePlan returns.
    #
    # .EXAMPLE
    # $strText = ConvertTo-UpMarkdown -Plan $objPlan
    #
    # # $strText holds the Markdown text.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The Markdown text.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. This function is not part of the public API surface.
    # Its parameters, return shape, and positional contract may change without notice.
    #
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261105.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan
    )

    process {
        $listLine = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listLine.Add('# Update Plan')
        $listLine.Add('')
        $listLine.Add(('Plan ID: {0}' -f $Plan.PlanId))
        $listLine.Add(('Generated: {0}' -f $Plan.GeneratedAt))
        $listLine.Add(('Site: {0} on {1}' -f $Plan.SiteCode, $Plan.ComputerName))
        $listLine.Add('Mode: plan only. This file changes nothing on the site.')
        $listLine.Add('')
        $listLine.Add('## Site State')
        $listLine.Add('')
        foreach ($objProperty in $Plan.Summary.PSObject.Properties) {
            $listLine.Add(('- {0}: {1}' -f $objProperty.Name, $objProperty.Value))
        }
        if ($null -ne $Plan.Sync) {
            $listLine.Add(('- Last Successful WSUS Synchronization: {0} (error code {1}, source {2})' -f $Plan.Sync.LastSuccessfulSyncTime, (ConvertTo-UpErrorCodeLabel -Code $Plan.Sync.LastSyncErrorCode), $Plan.Sync.Source))
        }
        if ($null -ne $Plan.Wsus) {
            $listLine.Add(('- WSUS: {0} updates, {1} approved, {2} declined, {3} expired, {4} computers' -f $Plan.Wsus.UpdateCount, $Plan.Wsus.ApprovedUpdateCount, $Plan.Wsus.DeclinedUpdateCount, $Plan.Wsus.ExpiredUpdateCount, $Plan.Wsus.ComputerTargetCount))
        }
        $listLine.Add('')
        foreach ($objWave in $Plan.Waves) {
            $listLine.Add(('## Wave {0}: {1}' -f $objWave.Order, $objWave.Name))
            $listLine.Add('')
            $strDeviceNoun = if ([int]$objWave.MemberCount -eq 1) { 'device' } else { 'devices' }
            $listLine.Add(('- Collection: {0} ({1}), {2} {3}' -f $objWave.CollectionName, $objWave.CollectionId, $objWave.MemberCount, $strDeviceNoun))
            $listLine.Add(('- Start: {0}' -f $objWave.StartDate))
            $listLine.Add(('- Deadline: {0}' -f $objWave.DeadlineDate))
            $listLine.Add(('- Maintenance Windows on the Collection: {0}' -f $objWave.MaintenanceWindowCount))
            foreach ($strWindow in @($objWave.MaintenanceWindows)) {
                $listLine.Add(('  - {0}' -f $strWindow))
            }
            if ($objWave.MaintenanceWindowCount -gt 0) {
                $listLine.Add('- Review: the planner does not move the deadline into a window. Check the deadline against these windows.')
            }
            $listLine.Add(('- Updates in This Wave: {0}' -f @($objWave.Updates).Count))
            $listLine.Add('')
            if (@($objWave.Updates).Count -gt 0) {
                $listLine.Add('| Seq | Article | Severity | Devices That Need It | Title |')
                $listLine.Add('|---|---|---|---|---|')
                foreach ($objUpdate in $objWave.Updates) {
                    $strArticle = if ([string]::IsNullOrEmpty($objUpdate.ArticleId)) { 'none' } else { 'KB{0}' -f $objUpdate.ArticleId }
                    $listLine.Add(('| {0} | {1} | {2} | {3} | {4} |' -f $objUpdate.Sequence, $strArticle, $objUpdate.SeverityName, $objUpdate.NeededDevices, $objUpdate.Title))
                }
                $listLine.Add('')
            }
        }
        $listLine.Add('## Skipped Updates')
        $listLine.Add('')
        if (@($Plan.Skipped).Count -eq 0) {
            $listLine.Add('None.')
        } else {
            $listLine.Add('| Reason | Wave | Article | Title |')
            $listLine.Add('|---|---|---|---|')
            foreach ($objSkip in $Plan.Skipped) {
                $strArticle = if ([string]::IsNullOrEmpty($objSkip.ArticleId)) { 'none' } else { 'KB{0}' -f $objSkip.ArticleId }
                $listLine.Add(('| {0} | {1} | {2} | {3} |' -f $objSkip.Reason, $objSkip.Wave, $strArticle, $objSkip.Title))
            }
        }
        $listLine.Add('')
        $listLine -join [System.Environment]::NewLine
    }
}

function Write-UpTextFile {
    # .SYNOPSIS
    # Writes a text file as UTF-8 without a byte order mark.
    #
    # .DESCRIPTION
    # Resolves the path to an absolute path, creates the parent folder when it is
    # missing, and writes the text with the .NET file API so that Windows PowerShell
    # 5.1 and PowerShell 7 write the same bytes.
    #
    # .PARAMETER Path
    # The target file path.
    #
    # .PARAMETER Text
    # The text to write.
    #
    # .EXAMPLE
    # $strFullPath = Write-UpTextFile -Path '.\plan.json' -Text '{}'
    #
    # # $strFullPath = 'C:\work\plan.json'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The absolute path of the file that was written.
    #
    # .NOTES
    # PRIVATE/INTERNAL HELPER. This function is not part of the public API surface.
    # Its parameters, return shape, and positional contract may change without notice.
    #
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261105.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text
    )

    process {
        $strFullPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
        $strFolder = [System.IO.Path]::GetDirectoryName($strFullPath)
        [void][System.IO.Directory]::CreateDirectory($strFolder)
        $objEncoding = New-Object -TypeName 'System.Text.UTF8Encoding' -ArgumentList $false
        [System.IO.File]::WriteAllText($strFullPath, $Text, $objEncoding)
        $strFullPath
    }
}

#endregion Private helpers

#region Public functions

function Get-UpdatePlannerState {
    # .SYNOPSIS
    # Reads the software update state of a ConfigMgr site. Read only.
    #
    # .DESCRIPTION
    # Opens the site drive with the ConfigurationManager module and reads: the update
    # catalog (needed, installed, superseded and expired counts), the last WSUS
    # synchronization, the target device collections with their members and
    # maintenance windows, the devices that need each update in each target
    # collection, and the existing update deployments. With -IncludeWsus it also
    # reads update counts from the WSUS server through PowerShell remoting. The
    # function changes nothing.
    #
    # Cmdlets: Get-CMSoftwareUpdateSyncStatus, Get-CMSoftwareUpdate, Get-CMCollection,
    # Get-CMCollectionMember, Get-CMMaintenanceWindow, Get-CMSoftwareUpdateDeployment.
    # The per device update status has no cmdlet. It comes from Invoke-CMWmiQuery on
    # SMS_UpdateComplianceStatus (documented fallback).
    #
    # .PARAMETER ComputerName
    # The computer that runs the SMS Provider. The default is the local computer.
    #
    # .PARAMETER Credential
    # An optional credential for the site drive and for WSUS remoting.
    #
    # .PARAMETER SiteCode
    # The three character site code.
    #
    # .PARAMETER TargetCollection
    # The device collections that receive updates, as names or collection IDs.
    # The order of this list is the order of the waves.
    #
    # .PARAMETER IncludeWsus
    # Also reads update counts from the WSUS server with Get-WsusServer on the
    # provider computer. A failure here is a warning, not an error.
    #
    # .EXAMPLE
    # $objState = Get-UpdatePlannerState -ComputerName 'SMS01' -SiteCode 'ABC' -TargetCollection 'Pilot','Broad'
    #
    # # $objState.Summary.NeededUpdates = 5
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] The site state. Properties: ComputerName, SiteCode, Sync, Wsus,
    # Updates, Collections, Deployments, Summary.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 2.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $false)]
        [ValidateNotNullOrEmpty()]
        [string]$ComputerName = $env:COMPUTERNAME,

        [Parameter(Mandatory = $false)]
        [System.Management.Automation.PSCredential]$Credential,

        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z0-9]{3}$')]
        [string]$SiteCode,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string[]]$TargetCollection,

        [Parameter(Mandatory = $false)]
        [switch]$IncludeWsus,

        [Parameter(Mandatory = $false)]
        [System.Collections.IDictionary]$State
    )

    process {
        $objConnection = $null
        # Every slice is read through Invoke-SuiteCMRead (retry of transient faults). A slice that fails for good adds one
        # note and the rest still loads; the result says IsComplete = $false then. State (optional) carries Notes, Step and
        # Cancel of the background work. Assigned in a statement: an empty list would unroll to $null in an if expression.
        $listNote = New-Object -TypeName 'System.Collections.ArrayList'
        if ($null -ne $State -and $null -ne $State['Notes']) { $listNote = $State['Notes'] }
        $scriptStep = {
            param($Text)
            if ($null -ne $State) {
                $State['Step'] = $Text
                if ($State['Cancel']) { throw (New-Object -TypeName 'System.OperationCanceledException' -ArgumentList 'The read of the site state was cancelled.') }
            }
        }
        try {
            $hashtableConnect = @{ ComputerName = $ComputerName; SiteCode = $SiteCode }
            if ($PSBoundParameters.ContainsKey('Credential')) {
                $hashtableConnect['Credential'] = $Credential
            }
            Write-Verbose -Message ('Opening site drive {0}: on {1}' -f $SiteCode, $ComputerName)
            $objConnection = Connect-UpSite @hashtableConnect

            & $scriptStep 'Reading the synchronization status...'
            $objSyncRow = Invoke-SuiteCMRead -Description 'Software update synchronization status' -Notes $listNote -Default $null -ScriptBlock {
                Get-CMSoftwareUpdateSyncStatus -ErrorAction Stop | Select-Object -First 1
            }
            $objSync = $null
            if ($null -ne $objSyncRow) {
                $objSync = [pscustomobject]@{
                    WsusServerName = [string]$objSyncRow.WSUSServerName
                    Source = [string]$objSyncRow.WSUSSourceServer
                    LastSuccessfulSyncTime = $objSyncRow.LastSuccessfulSyncTime
                    LastSyncErrorCode = $objSyncRow.LastSyncErrorCode
                    LastSyncErrorText = [string]$(if (Get-Command -Name Get-SuiteErrorText -ErrorAction SilentlyContinue) { Get-SuiteErrorText -Code $objSyncRow.LastSyncErrorCode })
                }
            }

            $listUpdate = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
            & $scriptStep 'Reading the software updates...'
            $arrUpdateRow = @(Invoke-SuiteCMRead -Description 'Software updates' -Notes $listNote -Default @() -ScriptBlock { Get-CMSoftwareUpdate -Fast -ErrorAction Stop })
            foreach ($objRow in $arrUpdateRow) {
                $listUpdate.Add([pscustomobject]@{
                        CIId = [int]$objRow.CI_ID
                        ArticleId = [string]$objRow.ArticleID
                        Title = [string]$objRow.LocalizedDisplayName
                        Severity = [int]$objRow.Severity
                        IsExpired = [bool]$objRow.IsExpired
                        IsSuperseded = [bool]$objRow.IsSuperseded
                        IsDeployed = [bool]$objRow.IsDeployed
                        NumMissing = [int]$objRow.NumMissing
                        NumPresent = [int]$objRow.NumPresent
                        NumTotal = [int]$objRow.NumTotal
                        DateRevised = $objRow.DateRevised
                    })
            }

            $listCollection = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
            foreach ($strTarget in $TargetCollection) {
                & $scriptStep ('Reading the target collection {0}...' -f $strTarget)
                $arrFound = @()
                if ($strTarget -match '^[A-Za-z0-9]{8}$') {
                    $arrFound = @(Invoke-SuiteCMRead -Description ('Collection {0}' -f $strTarget) -Notes $listNote -Default @() -ScriptBlock { Get-CMCollection -Id $strTarget -ErrorAction Stop })
                    # The ID lookup is a first try: a name that looks like an ID is looked up by name next, and the note of a miss is dropped.
                    if ($arrFound.Count -eq 0 -and $listNote.Count -gt 0 -and [string]$listNote[$listNote.Count - 1] -like ('Collection {0} failed*' -f $strTarget)) { $listNote.RemoveAt($listNote.Count - 1) }
                }
                if ($arrFound.Count -eq 0) {
                    $arrFound = @(Invoke-SuiteCMRead -Description ('Collection {0}' -f $strTarget) -ScriptBlock { Get-CMCollection -Name $strTarget -DisableWildcardHandling -WarningAction SilentlyContinue -ErrorAction Stop })
                }
                if ($arrFound.Count -ne 1) {
                    throw ('Target collection "{0}" matched {1} collections. It must match exactly one.' -f $strTarget, $arrFound.Count)
                }
                $objFound = $arrFound[0]
                if ([int]$objFound.CollectionType -ne 2) {
                    throw ('Target collection "{0}" is not a device collection.' -f $strTarget)
                }
                $strCollectionId = [string]$objFound.CollectionID
                # The member count comes with the collection: the members are not read. The devices that need an update
                # are counted by the provider with a join on the members of this collection (status 2 = update required;
                # no cmdlet returns this per device status, so this is the documented fallback, Invoke-CMWmiQuery).
                & $scriptStep ('Reading the update status of {0}...' -f [string]$objFound.Name)
                $strQuery = ('SELECT ucs.MachineID, ucs.CI_ID FROM SMS_UpdateComplianceStatus AS ucs INNER JOIN SMS_CM_RES_COLL_{0} AS c ON c.ResourceID = ucs.MachineID WHERE ucs.Status = 2' -f $strCollectionId)
                $hashtableNeeded = @{}
                $arrRequired = @(Invoke-SuiteCMRead -Description ('Update status of collection {0}' -f $strCollectionId) -Notes $listNote -Default @() -ScriptBlock { Invoke-UpSiteQuery -Query $strQuery })
                foreach ($objRow in $arrRequired) {
                    $strKey = [string]$objRow.CI_ID
                    if ($hashtableNeeded.ContainsKey($strKey)) { $hashtableNeeded[$strKey]++ } else { $hashtableNeeded[$strKey] = 1 }
                }
                $arrWindow = @(Invoke-SuiteCMRead -Description ('Maintenance windows of collection {0}' -f $strCollectionId) -Notes $listNote -Default @() -ScriptBlock { Get-UpCollectionWindow -CollectionId $strCollectionId })
                $listCollection.Add([pscustomobject]@{
                        CollectionId = $strCollectionId
                        Name = [string]$objFound.Name
                        MemberCount = [int]$objFound.MemberCount
                        MaintenanceWindowCount = $arrWindow.Count
                        MaintenanceWindows = $arrWindow
                        NeededByUpdate = $hashtableNeeded
                    })
            }

            $listDeployment = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
            & $scriptStep 'Reading the existing deployments...'
            $arrDeploymentRow = @(Invoke-SuiteCMRead -Description 'Software update deployments' -Notes $listNote -Default @() -ScriptBlock { Get-CMSoftwareUpdateDeployment -ErrorAction Stop })
            foreach ($objRow in $arrDeploymentRow) {
                $listDeployment.Add([pscustomobject]@{
                        AssignmentId = [int]$objRow.AssignmentID
                        Name = [string]$objRow.AssignmentName
                        CollectionId = [string]$objRow.TargetCollectionID
                        AssignedCIds = @($objRow.AssignedCIs | ForEach-Object { [int]$_ })
                        EnforcementDeadline = $objRow.EnforcementDeadline
                    })
            }

            $objWsus = $null
            if ($IncludeWsus) {
                try {
                    $hashtableRemote = @{ ComputerName = $ComputerName; ErrorAction = 'Stop' }
                    if ($PSBoundParameters.ContainsKey('Credential')) {
                        $hashtableRemote['Credential'] = $Credential
                    }
                    $objWsus = Invoke-Command @hashtableRemote -ScriptBlock {
                        $objServer = Get-WsusServer -Name 'localhost' -PortNumber 8530
                        $objStatus = $objServer.GetStatus()
                        [pscustomobject]@{
                            UpdateCount = $objStatus.UpdateCount
                            ApprovedUpdateCount = $objStatus.ApprovedUpdateCount
                            DeclinedUpdateCount = $objStatus.DeclinedUpdateCount
                            ExpiredUpdateCount = $objStatus.ExpiredUpdateCount
                            ComputerTargetCount = $objStatus.ComputerTargetCount
                        }
                    }
                } catch {
                    Write-Warning -Message ('WSUS state is not available: {0}' -f $_.Exception.Message)
                }
            }

            $intExpired = 0
            $intSuperseded = 0
            $intNeeded = 0
            $intInstalledSomewhere = 0
            foreach ($objUpdate in $listUpdate) {
                if ($objUpdate.IsExpired) { $intExpired++ }
                if ($objUpdate.IsSuperseded) { $intSuperseded++ }
                if ($objUpdate.NumMissing -gt 0) { $intNeeded++ }
                if ($objUpdate.NumPresent -gt 0) { $intInstalledSomewhere++ }
            }
            [pscustomobject]@{
                ComputerName = $ComputerName
                SiteCode = $SiteCode
                Sync = $objSync
                Wsus = $objWsus
                Updates = $listUpdate.ToArray()
                Collections = $listCollection.ToArray()
                Deployments = $listDeployment.ToArray()
                Notes = @($listNote)
                IsComplete = ($listNote.Count -eq 0)
                Summary = [pscustomobject]@{
                    TotalUpdates = $listUpdate.Count
                    NeededUpdates = $intNeeded
                    InstalledUpdates = $intInstalledSomewhere
                    SupersededUpdates = $intSuperseded
                    ExpiredUpdates = $intExpired
                    ExistingDeployments = $listDeployment.Count
                }
            }
        } catch {
            Write-Debug -Message ('Get-UpdatePlannerState failed: {0}' -f $_.Exception.Message)
            throw
        } finally {
            Disconnect-UpSite -Connection $objConnection
        }
    }
}

function New-UpdatePlan {
    # .SYNOPSIS
    # Builds an update plan from a site state. Pure computation, no site access.
    #
    # .DESCRIPTION
    # Takes the state from Get-UpdatePlannerState and decides which updates go to
    # which collection, in which order, in which wave, and on which dates.
    #
    # Rules:
    # 1. An expired update is skipped (Expired).
    # 2. A superseded update is skipped (Superseded).
    # 3. An update that no device needs is skipped (NotNeeded).
    # 4. One wave exists for each target collection, in the order given. Wave n
    #    starts StartDate + (n - 1) * WaveSpacingDays. The deadline is the start
    #    plus DeadlineDays.
    # 5. A wave holds the remaining updates that at least one device in its
    #    collection needs. Others are skipped for that wave (NotNeededInCollection).
    # 6. An update that an existing deployment already targets at the collection is
    #    skipped for that wave (AlreadyDeployed).
    # 7. Updates below MinimumSeverity are skipped (BelowMinimumSeverity).
    # 8. Order inside a wave: severity high to low, then devices that need the
    #    update high to low, then article ID, then CI ID.
    # 9. A wave holds at most MaxUpdatesPerWave updates. The rest are skipped
    #    (WaveLimit).
    #
    # .PARAMETER State
    # The object that Get-UpdatePlannerState returns.
    #
    # .PARAMETER StartDate
    # The start date of the first wave. The default is tomorrow.
    #
    # .PARAMETER WaveSpacingDays
    # Days between wave start dates. The default is 7.
    #
    # .PARAMETER DeadlineDays
    # Days from the start of a wave to its deadline. The default is 3.
    #
    # .PARAMETER MinimumSeverity
    # The lowest severity number to plan: 0 all, 2 Low, 6 Moderate, 8 Important,
    # 10 Critical. The default is 0.
    #
    # .PARAMETER MaxUpdatesPerWave
    # The most updates in one wave. The default is 1000, the ConfigMgr limit for
    # one software update group.
    #
    # .EXAMPLE
    # $objPlan = New-UpdatePlan -State $objState -StartDate ([datetime]'2026-12-01')
    #
    # # $objPlan.Waves[0].StartDate = '2026-12-01'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] The plan. Properties: PlanId, GeneratedAt, ComputerName,
    # SiteCode, Parameters, Summary, Waves, Skipped.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261105.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$State,

        [Parameter(Mandatory = $false)]
        [datetime]$StartDate = (Get-Date).Date.AddDays(1),

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 365)]
        [int]$WaveSpacingDays = 7,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 365)]
        [int]$DeadlineDays = 3,

        [Parameter(Mandatory = $false)]
        [ValidateSet(0, 2, 6, 8, 10)]
        [int]$MinimumSeverity = 0,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 1000)]
        [int]$MaxUpdatesPerWave = 1000
    )

    process {
        $listSkipped = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
        $listCandidate = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
        $intTotalSkippedGlobal = 0

        foreach ($objUpdate in $State.Updates) {
            $strReason = $null
            if ($objUpdate.IsExpired) {
                $strReason = 'Expired'
            } elseif ($objUpdate.IsSuperseded) {
                $strReason = 'Superseded'
            } elseif ($objUpdate.NumMissing -le 0) {
                $strReason = 'NotNeeded'
            } elseif ($objUpdate.Severity -lt $MinimumSeverity) {
                $strReason = 'BelowMinimumSeverity'
            }
            if ($null -ne $strReason) {
                $intTotalSkippedGlobal++
                # Only report updates that could matter. Unneeded and expired catalog
                # entries are counted in the summary but not listed one by one.
                if (($strReason -eq 'Superseded' -and $objUpdate.NumMissing -gt 0) -or $strReason -eq 'BelowMinimumSeverity') {
                    $listSkipped.Add([pscustomobject]@{
                            Reason = $strReason
                            Wave = ''
                            CIId = $objUpdate.CIId
                            ArticleId = $objUpdate.ArticleId
                            Title = $objUpdate.Title
                        })
                }
            } else {
                $listCandidate.Add($objUpdate)
            }
        }

        $arrOrdered = @($listCandidate | Sort-Object -Property @{ Expression = 'Severity'; Descending = $true }, @{ Expression = 'NumMissing'; Descending = $true }, 'ArticleId', 'CIId')

        $listWave = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
        $intWaveNumber = 0
        $intPlannedTotal = 0
        foreach ($objCollection in $State.Collections) {
            $intWaveNumber++
            $datetimeStart = $StartDate.Date.AddDays(($intWaveNumber - 1) * $WaveSpacingDays)
            $datetimeDeadline = $datetimeStart.AddDays($DeadlineDays)
            $setDeployedHere = New-Object -TypeName 'System.Collections.Generic.HashSet[int]'
            foreach ($objDeployment in $State.Deployments) {
                if ($objDeployment.CollectionId -eq $objCollection.CollectionId) {
                    foreach ($intAssigned in @($objDeployment.AssignedCIds)) {
                        [void]$setDeployedHere.Add([int]$intAssigned)
                    }
                }
            }
            $strWaveName = 'Wave {0} {1}' -f $intWaveNumber, $objCollection.Name
            $listWaveUpdate = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
            foreach ($objUpdate in $arrOrdered) {
                $strKey = [string]$objUpdate.CIId
                $intDevices = 0
                if ($objCollection.NeededByUpdate.ContainsKey($strKey)) {
                    $intDevices = [int]$objCollection.NeededByUpdate[$strKey]
                }
                $strReason = $null
                if ($intDevices -le 0) {
                    $strReason = 'NotNeededInCollection'
                } elseif ($setDeployedHere.Contains([int]$objUpdate.CIId)) {
                    $strReason = 'AlreadyDeployed'
                } elseif ($listWaveUpdate.Count -ge $MaxUpdatesPerWave) {
                    $strReason = 'WaveLimit'
                }
                if ($null -ne $strReason) {
                    # NotNeededInCollection is the normal case for most of the catalog.
                    # It is counted on the wave, not listed.
                    if ($strReason -ne 'NotNeededInCollection') {
                        $listSkipped.Add([pscustomobject]@{
                                Reason = $strReason
                                Wave = $strWaveName
                                CIId = $objUpdate.CIId
                                ArticleId = $objUpdate.ArticleId
                                Title = $objUpdate.Title
                            })
                    }
                    continue
                }
                $listWaveUpdate.Add([pscustomobject]@{
                        Sequence = $listWaveUpdate.Count + 1
                        CIId = $objUpdate.CIId
                        ArticleId = $objUpdate.ArticleId
                        Title = $objUpdate.Title
                        Severity = $objUpdate.Severity
                        SeverityName = ConvertTo-UpSeverityName -Severity $objUpdate.Severity
                        NeededDevices = $intDevices
                    })
            }
            $intPlannedTotal += $listWaveUpdate.Count
            $listWave.Add([pscustomobject]@{
                    Order = $intWaveNumber
                    Name = $strWaveName
                    CollectionId = $objCollection.CollectionId
                    CollectionName = $objCollection.Name
                    MemberCount = $objCollection.MemberCount
                    MaintenanceWindowCount = $objCollection.MaintenanceWindowCount
                    MaintenanceWindows = @($objCollection.MaintenanceWindows | ForEach-Object { $_.Description })
                    StartDate = $datetimeStart.ToString('yyyy-MM-dd')
                    DeadlineDate = $datetimeDeadline.ToString('yyyy-MM-dd')
                    Updates = $listWaveUpdate.ToArray()
                })
        }

        [pscustomobject]@{
            PlanId = [guid]::NewGuid().ToString('N').Substring(0, 8)
            GeneratedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            ComputerName = $State.ComputerName
            SiteCode = $State.SiteCode
            Parameters = [pscustomobject]@{
                StartDate = $StartDate.ToString('yyyy-MM-dd')
                WaveSpacingDays = $WaveSpacingDays
                DeadlineDays = $DeadlineDays
                MinimumSeverity = $MinimumSeverity
                MaxUpdatesPerWave = $MaxUpdatesPerWave
            }
            Summary = [pscustomobject]@{
                TotalUpdates = $State.Summary.TotalUpdates
                NeededUpdates = $State.Summary.NeededUpdates
                InstalledUpdates = $State.Summary.InstalledUpdates
                SupersededUpdates = $State.Summary.SupersededUpdates
                ExpiredUpdates = $State.Summary.ExpiredUpdates
                ExistingDeployments = $State.Summary.ExistingDeployments
                UpdatesNotCandidates = $intTotalSkippedGlobal
                WavesPlanned = $listWave.Count
                UpdateAssignmentsPlanned = $intPlannedTotal
                SkippedListed = $listSkipped.Count
            }
            Sync = $State.Sync
            Wsus = $State.Wsus
            Waves = $listWave.ToArray()
            Skipped = $listSkipped.ToArray()
        }
    }
}

function Export-UpdatePlan {
    # .SYNOPSIS
    # Writes an update plan to a JSON file and a Markdown review file.
    #
    # .DESCRIPTION
    # Writes the plan as JSON (the file that Invoke-UpdatePlan reads) and as Markdown
    # (the file a person reviews). Both files use UTF-8 without a byte order mark.
    # The function only writes the two files. It does not touch the site.
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan returns.
    #
    # .PARAMETER Path
    # The path of the JSON file. The Markdown file gets the same name with the
    # extension .md.
    #
    # .EXAMPLE
    # $objFile = Export-UpdatePlan -Plan $objPlan -Path 'C:\plans\plan.json'
    #
    # # $objFile.JsonPath = 'C:\plans\plan.json'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties JsonPath and MarkdownPath, the absolute paths written.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261105.0
    [CmdletBinding(PositionalBinding = $false, SupportsShouldProcess = $true)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    process {
        $strJsonPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
        $strMarkdownPath = [System.IO.Path]::ChangeExtension($strJsonPath, '.md')
        if (-not $PSCmdlet.ShouldProcess($strJsonPath, 'Write update plan files')) {
            return
        }
        try {
            $strJson = ConvertTo-UpdatePlanJson -Plan $Plan
            [void](Write-UpTextFile -Path $strJsonPath -Text $strJson)
            [void](Write-UpTextFile -Path $strMarkdownPath -Text (ConvertTo-UpMarkdown -Plan $Plan))
        } catch {
            Write-Debug -Message ('Export-UpdatePlan failed: {0}' -f $_.Exception.Message)
            throw
        }
        [pscustomobject]@{
            JsonPath = $strJsonPath
            MarkdownPath = $strMarkdownPath
        }
    }
}

function Invoke-UpdatePlan {
    # .SYNOPSIS
    # Applies an update plan to the site. Needs the explicit -Apply switch.
    #
    # .DESCRIPTION
    # Without -Apply the function changes nothing and writes a warning. With -Apply
    # it creates, for each wave that holds updates, one software update group
    # (New-CMSoftwareUpdateGroup) and one software update deployment
    # (New-CMSoftwareUpdateDeployment) of that group, targeted at the wave
    # collection, with the planned start time and deadline. The group and the
    # deployment are named "UpdatePlanner <PlanId> <wave name>". The deployment does
    # not distribute content (DeployWithNoPackage). The function supports -WhatIf and
    # asks for confirmation before each wave (ConfirmImpact is High). It never deletes
    # or edits an existing group or deployment. To undo a run, delete the deployments
    # and the groups that carry the plan ID. Before it opens the site, it computes the dates of each
    # wave again from the plan inputs and the current clock. It throws, and creates nothing, when a
    # deadline is earlier than now plus the margin (Q-276).
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan returns, or the object that ConvertFrom-UpdatePlanJson returns.
    #
    # .PARAMETER ComputerName
    # The computer that runs the SMS Provider. The default is the plan computer.
    #
    # .PARAMETER Credential
    # An optional credential for the site drive.
    #
    # .PARAMETER Apply
    # Required to change anything on the site.
    #
    # .PARAMETER MarginMinutes
    # The least number of minutes from now to the deadline of a wave. The default is 60.
    #
    # .PARAMETER CancelState
    # A hashtable with a Cancel key. When the key is true, no further wave starts, and each wave that did not start
    # returns Status Skipped.
    #
    # .EXAMPLE
    # Invoke-UpdatePlan -Plan $objPlan -Apply -WhatIf
    #
    # # Shows each deployment that would be created. Creates nothing.
    #
    # .EXAMPLE
    # $arrResult = @(Invoke-UpdatePlan -Plan $objPlan -Apply -Confirm:$false)
    #
    # # $arrResult[0].Status = 'Created'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] One object for each wave with updates. Properties: Wave,
    # CollectionId, UpdateCount, Status (Created, Skipped, Failed), AssignmentId, Message.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 2.1.20261223.0
    [CmdletBinding(PositionalBinding = $false, SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan,

        [Parameter(Mandatory = $false)]
        [ValidateNotNullOrEmpty()]
        [string]$ComputerName,

        [Parameter(Mandatory = $false)]
        [System.Management.Automation.PSCredential]$Credential,

        [Parameter(Mandatory = $false)]
        [switch]$Apply,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 10080)]
        [int]$MarginMinutes = $script:UpDeadlineMarginMinutes,

        # The state of the background work. When its Cancel key is true, no further wave is started.
        [Parameter(Mandatory = $false)]
        [System.Collections.IDictionary]$CancelState
    )

    process {
        if (-not $Apply) {
            Write-Warning -Message 'Plan only. No change was made. Add -Apply to create the deployments.'
            return
        }
        if ([string]::IsNullOrEmpty($ComputerName)) {
            $ComputerName = [string]$Plan.ComputerName
        }
        if (-not $WhatIfPreference) {
            foreach ($objCheckWave in @($Plan.Waves)) {
                if (@($objCheckWave.Updates).Count -gt 0 -and ([string]$objCheckWave.CollectionId).StartsWith('SMS', [System.StringComparison]::OrdinalIgnoreCase)) {
                    throw ('{0}: the collection {1} is built in. Deployments to built-in collections are blocked.' -f $objCheckWave.Name, $objCheckWave.CollectionId)
                }
            }
        }
        # The dates come from the plan inputs and the clock of this moment, not from the plan as it was built (Q-276).
        $objSchedule = Get-UpPlanSchedule -Plan $Plan -MarginMinutes $MarginMinutes
        if (-not $WhatIfPreference -and @($objSchedule.Reasons).Count -gt 0) {
            throw ('The deployments were not created. {0}' -f (@($objSchedule.Reasons) -join ' '))
        }
        $intWaveIndex = -1
        $objConnection = $null
        try {
            if ($WhatIfPreference) {
                Write-Verbose -Message 'WhatIf: the site drive is not opened.'
            } else {
                $hashtableConnect = @{ ComputerName = $ComputerName; SiteCode = [string]$Plan.SiteCode }
                if ($PSBoundParameters.ContainsKey('Credential')) {
                    $hashtableConnect['Credential'] = $Credential
                }
                $objConnection = Connect-UpSite @hashtableConnect
            }
            foreach ($objWave in $Plan.Waves) {
                $intWaveIndex++
                $arrUpdate = @($objWave.Updates)
                if ($arrUpdate.Count -eq 0) {
                    continue
                }
                # Cancel is read between two waves only: a wave that started (its group and its deployment) finishes.
                if ($CancelState -and $CancelState['Cancel']) {
                    [pscustomobject]@{
                        Wave = $objWave.Name
                        CollectionId = $objWave.CollectionId
                        UpdateCount = $arrUpdate.Count
                        Status = 'Skipped'
                        AssignmentId = $null
                        Message = 'Cancelled before this wave. Nothing was created for it.'
                        Detail = ''
                    }
                    continue
                }
                $strName = 'UpdatePlanner {0} {1}' -f $Plan.PlanId, $objWave.Name
                $strTarget = '{0} ({1} updates to {2})' -f $strName, $arrUpdate.Count, $objWave.CollectionId
                if (-not $PSCmdlet.ShouldProcess($strTarget, 'Create software update group and deployment')) {
                    [pscustomobject]@{
                        Wave = $objWave.Name
                        CollectionId = $objWave.CollectionId
                        UpdateCount = $arrUpdate.Count
                        Status = 'Skipped'
                        AssignmentId = $null
                        Message = 'Not confirmed or WhatIf.'
                        Detail = ''
                    }
                    continue
                }
                try {
                    $datetimeStart = $objSchedule.Waves[$intWaveIndex].Available
                    $datetimeDeadline = $objSchedule.Waves[$intWaveIndex].Deadline
                    [string[]]$arrCIId = @($arrUpdate | ForEach-Object { [string][int]$_.CIId })
                    $objGroup = $null
                    $objGroup = New-CMSoftwareUpdateGroup -Name $strName -Description ('Created by Update Planner plan {0}' -f $Plan.PlanId) -SoftwareUpdateId $arrCIId -ErrorAction Stop
                    $hashtableDeployment = @{
                        SoftwareUpdateGroupId = [string]$objGroup.CI_ID
                        CollectionId = [string]$objWave.CollectionId
                        DeploymentName = $strName
                        Comment = 'Created by Update Planner plan {0}' -f $Plan.PlanId
                        DeploymentType = 'Required'
                        AvailableDateTime = $datetimeStart
                        DeadlineDateTime = $datetimeDeadline
                        TimeBasedOn = 'LocalTime'
                        UserNotification = 'DisplayAll'
                        SoftwareInstallation = $false
                        AllowRestart = $false
                        DeployWithNoPackage = $true
                        ErrorAction = 'Stop'
                    }
                    $objCreated = New-CMSoftwareUpdateDeployment @hashtableDeployment
                    [pscustomobject]@{
                        Wave = $objWave.Name
                        CollectionId = $objWave.CollectionId
                        UpdateCount = $arrUpdate.Count
                        Status = 'Created'
                        AssignmentId = [int]$objCreated.AssignmentID
                        Message = ''
                        Detail = ''
                    }
                } catch {
                    Write-Debug -Message ('Deployment failed: {0}' -f $_.Exception.Message)
                    $strDetail = $_.Exception.Message
                    $strFailure = 'The deployment failed. The log file has the details.'
                    if ($null -ne $objGroup) {
                        $strFailure = '{0} The software update group {1} (CI_ID {2}) was created and still exists. Delete it in the console or by name.' -f $strFailure, $strName, $objGroup.CI_ID
                    }
                    [pscustomobject]@{
                        Wave = $objWave.Name
                        CollectionId = $objWave.CollectionId
                        UpdateCount = $arrUpdate.Count
                        Status = 'Failed'
                        AssignmentId = $null
                        Message = $strFailure
                        Detail = $strDetail
                    }
                }
            }
        } finally {
            Disconnect-UpSite -Connection $objConnection
        }
    }
}

#endregion Public functions

#region Window support

function Get-UpdatePlannerCollection {
    # .SYNOPSIS
    # Reads the device collections and the console folders of a site. Read only.
    #
    # .DESCRIPTION
    # Opens the site drive and returns the data in the shape that the collection
    # picker of the window needs: collections with a folder ID, and the folder tree.
    # Collections come from one SELECT of plain columns on SMS_Collection. Get-CMDeviceCollection
    # makes one provider round trip for each collection (89 s at 2,000 collections on a LAN), so it is
    # not used for the list. Folders come from Get-CMFolder (TypeName SMS_Collection_Device). No cmdlet
    # returns which folder holds a collection, so that link comes from Invoke-CMWmiQuery on
    # SMS_ObjectContainerItem (documented fallback).
    #
    # .PARAMETER ComputerName
    # The computer that runs the SMS Provider.
    #
    # .PARAMETER Credential
    # An optional credential for the site drive.
    #
    # .PARAMETER SiteCode
    # The three character site code.
    #
    # .EXAMPLE
    # $objList = Get-UpdatePlannerCollection -ComputerName 'sms01.example.com' -SiteCode 'ABC'
    #
    # # $objList.Collections holds one object for each device collection.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties SiteCode, Collections (CollectionID, Name, MemberCount,
    # FolderID, IsBuiltIn) and Folders (FolderID, ParentID, Name).
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 2.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$ComputerName,

        [Parameter(Mandatory = $false)]
        [System.Management.Automation.PSCredential]$Credential,

        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z0-9]{3}$')]
        [string]$SiteCode
    )

    process {
        $objConnection = $null
        try {
            $hashtableConnect = @{ ComputerName = $ComputerName; SiteCode = $SiteCode }
            if ($PSBoundParameters.ContainsKey('Credential')) {
                $hashtableConnect['Credential'] = $Credential
            }
            $objConnection = Connect-UpSite @hashtableConnect

            $hashtableFolderOf = @{}
            foreach ($objItem in (Invoke-UpSiteQuery -Query 'SELECT InstanceKey, ContainerNodeID FROM SMS_ObjectContainerItem WHERE ObjectType = 5000')) {
                $hashtableFolderOf[[string]$objItem.InstanceKey] = [int]$objItem.ContainerNodeID
            }
            $listFolder = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
            foreach ($objNode in (Get-CMFolder -TypeName 'SMS_Collection_Device' -ErrorAction Stop)) {
                $listFolder.Add([pscustomobject]@{
                        FolderID = [int]$objNode.ContainerNodeID
                        ParentID = [int]$objNode.ParentContainerNodeID
                        Name = [string]$objNode.Name
                    })
            }
            $listCollection = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
            foreach ($objRow in (Invoke-UpSiteQuery -Query 'SELECT CollectionID, Name, MemberCount FROM SMS_Collection WHERE CollectionType = 2')) {
                $strId = [string]$objRow.CollectionID
                $intFolder = 0
                if ($hashtableFolderOf.ContainsKey($strId)) {
                    $intFolder = $hashtableFolderOf[$strId]
                }
                $listCollection.Add([pscustomobject]@{
                        CollectionID = $strId
                        Name = [string]$objRow.Name
                        MemberCount = [int]$objRow.MemberCount
                        FolderID = $intFolder
                        IsBuiltIn = $strId.StartsWith('SMS', [System.StringComparison]::OrdinalIgnoreCase)
                    })
            }
            [pscustomobject]@{
                SiteCode = $SiteCode
                Collections = $listCollection.ToArray()
                Folders = $listFolder.ToArray()
            }
        } catch {
            Write-Debug -Message ('Get-UpdatePlannerCollection failed: {0}' -f $_.Exception.Message)
            throw
        } finally {
            Disconnect-UpSite -Connection $objConnection
        }
    }
}

function Resolve-UpdatePlannerSetting {
    # .SYNOPSIS
    # Checks the plan settings that a person typed in the window.
    #
    # .DESCRIPTION
    # Converts the text of each setting to its typed value and collects one message
    # for each wrong value. The function reads nothing and changes nothing.
    #
    # .PARAMETER SiteCode
    # The site code as typed. When the parameter is not passed, it is not checked.
    #
    # .PARAMETER ComputerName
    # The SMS Provider computer name as typed.
    #
    # .PARAMETER StartDateText
    # The start date of wave 1.
    #
    # .PARAMETER WaveSpacingText
    # Days between wave start dates, 0 to 365.
    #
    # .PARAMETER DeadlineText
    # Days from a wave start to its deadline, 0 to 365.
    #
    # .PARAMETER SeverityName
    # One of All, Low, Moderate, Important, Critical.
    #
    # .PARAMETER MaxUpdatesText
    # The most updates in one wave, 1 to 1000.
    #
    # .PARAMETER TargetCollection
    # The wave collections, as IDs, in wave order.
    #
    # .EXAMPLE
    # $objSetting = Resolve-UpdatePlannerSetting -ComputerName 'sms01' -StartDateText '2026-11-09' -TargetCollection 'ABC00015'
    #
    # # $objSetting.IsValid = $true
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties IsValid, Errors and the typed values.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ComputerName = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$SiteCode = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$StartDateText = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$WaveSpacingText = '7',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$DeadlineText = '3',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$SeverityName = 'All',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$MaxUpdatesText = '1000',

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [string[]]$TargetCollection = @()
    )

    process {
        $listError = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $strComputer = $ComputerName.Trim()
        if ($strComputer -notmatch '^[A-Za-z0-9_.-]{1,255}$') {
            $listError.Add('Enter the SMS Provider computer name in Options.')
        }
        if ($PSBoundParameters.ContainsKey('SiteCode') -and $SiteCode.Trim() -notmatch '^[A-Za-z0-9]{3}$') {
            $listError.Add('Enter the site code in Options. It is three letters or digits.')
        }
        $datetimeStart = [datetime]::MinValue
        if (-not [datetime]::TryParse($StartDateText.Trim(), [System.Globalization.CultureInfo]::CurrentCulture, [System.Globalization.DateTimeStyles]::None, [ref]$datetimeStart)) {
            $listError.Add('The start date is not a date.')
        }
        $intSpacing = 0
        if (-not [int]::TryParse($WaveSpacingText.Trim(), [ref]$intSpacing) -or $intSpacing -lt 0 -or $intSpacing -gt 365) {
            $listError.Add('Days between waves must be a whole number from 0 to 365.')
        }
        $intDeadline = 0
        if (-not [int]::TryParse($DeadlineText.Trim(), [ref]$intDeadline) -or $intDeadline -lt 0 -or $intDeadline -gt 365) {
            $listError.Add('Days to the deadline must be a whole number from 0 to 365.')
        }
        $hashtableSeverity = @{ All = 0; Low = 2; Moderate = 6; Important = 8; Critical = 10 }
        $intSeverity = 0
        if ($hashtableSeverity.ContainsKey($SeverityName)) {
            $intSeverity = [int]$hashtableSeverity[$SeverityName]
        } else {
            $listError.Add('The lowest severity must be All, Low, Moderate, Important or Critical.')
        }
        $intMaxUpdates = 0
        if (-not [int]::TryParse($MaxUpdatesText.Trim(), [ref]$intMaxUpdates) -or $intMaxUpdates -lt 1 -or $intMaxUpdates -gt 1000) {
            $listError.Add('The most updates in a wave must be a whole number from 1 to 1000.')
        }
        $arrTarget = @($TargetCollection | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($arrTarget.Count -eq 0) {
            $listError.Add('Add at least one wave collection.')
        }
        if (@($arrTarget | Select-Object -Unique).Count -ne $arrTarget.Count) {
            $listError.Add('A collection is in the wave list more than once.')
        }
        [pscustomobject]@{
            IsValid = ($listError.Count -eq 0)
            Errors = $listError.ToArray()
            ComputerName = $strComputer
            StartDate = $datetimeStart.Date
            WaveSpacingDays = $intSpacing
            DeadlineDays = $intDeadline
            MinimumSeverity = $intSeverity
            MaxUpdatesPerWave = $intMaxUpdates
            TargetCollection = $arrTarget
        }
    }
}

function ConvertTo-UpdatePlanRow {
    # .SYNOPSIS
    # Flattens the waves of a plan into one row for each planned update.
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan returns.
    #
    # .EXAMPLE
    # $arrRow = ConvertTo-UpdatePlanRow -Plan $objPlan
    #
    # # One row for each update in each wave.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties Wave, Collection, Start, Deadline, Sequence, Article,
    # Severity, Devices, Title.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan
    )

    process {
        foreach ($objWave in @($Plan.Waves)) {
            foreach ($objUpdate in @($objWave.Updates)) {
                $strArticle = ''
                if (-not [string]::IsNullOrEmpty($objUpdate.ArticleId)) {
                    $strArticle = 'KB{0}' -f $objUpdate.ArticleId
                }
                [pscustomobject]@{
                    Wave = [int]$objWave.Order
                    Collection = [string]$objWave.CollectionName
                    Start = [string]$objWave.StartDate
                    Deadline = [string]$objWave.DeadlineDate
                    Sequence = [int]$objUpdate.Sequence
                    Article = $strArticle
                    Severity = [string]$objUpdate.SeverityName
                    Devices = [int]$objUpdate.NeededDevices
                    Title = [string]$objUpdate.Title
                }
            }
        }
    }
}

function ConvertTo-UpdatePlanSkippedRow {
    # .SYNOPSIS
    # Flattens the skipped updates of a plan into rows for a grid.
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan returns.
    #
    # .EXAMPLE
    # $arrRow = ConvertTo-UpdatePlanSkippedRow -Plan $objPlan
    #
    # # One row for each skipped update.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties Reason, Wave, Article, Title.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan
    )

    process {
        foreach ($objSkip in @($Plan.Skipped)) {
            $strArticle = ''
            if (-not [string]::IsNullOrEmpty($objSkip.ArticleId)) {
                $strArticle = 'KB{0}' -f $objSkip.ArticleId
            }
            [pscustomobject]@{
                Reason = [string]$objSkip.Reason
                Wave = [string]$objSkip.Wave
                Article = $strArticle
                Title = [string]$objSkip.Title
            }
        }
    }
}

function ConvertTo-UpdatePlanMarkdown {
    # .SYNOPSIS
    # Returns the Markdown review text of a plan.
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan returns.
    #
    # .EXAMPLE
    # $strText = ConvertTo-UpdatePlanMarkdown -Plan $objPlan
    #
    # # The text that Export-UpdatePlan writes to the .md file.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The Markdown text.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan
    )

    process {
        ConvertTo-UpMarkdown -Plan $Plan
    }
}

function ConvertTo-UpdatePlanJson {
    # .SYNOPSIS
    # Returns the JSON text of a plan, the format that Export-UpdatePlan writes.
    #
    # .DESCRIPTION
    # The text is a Suite ring plan (docs/plan-format.md). Deployment Helper
    # loads it as a ring plan: Name, Description, HoldLaterRings, TimeBasedOn and Rings
    # hold the fields of a Deployment Helper plan. One ring is one wave. The fields
    # Format, SchemaVersion, UpdatePlanner and the Updates list of each ring are
    # extra. Deployment Helper ignores them. ConvertFrom-UpdatePlanJson reads the
    # text back into a plan.
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan returns.
    #
    # .PARAMETER ProducerVersion
    # The version of Update Planner. When it is set, the text carries the handoff header: Producer
    # (Name and Version), CreatedUtc and Site (SiteCode). A plan that Export JSON saves has no header.
    # The header lets Deployment Helper show the source and the age of the plan.
    #
    # .PARAMETER NowUtc
    # The time that the header holds as CreatedUtc. The default is the current time.
    #
    # .EXAMPLE
    # $strJson = ConvertTo-UpdatePlanJson -Plan $objPlan
    #
    # # The JSON text of the plan.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The JSON text.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 2.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan,

        [Parameter(Mandatory = $false)]
        [string]$ProducerVersion = '',

        [Parameter(Mandatory = $false)]
        [datetime]$NowUtc
    )

    process {
        $datetimeBase = [datetime]::ParseExact([string]$Plan.Parameters.StartDate, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
        $listRing = New-Object -TypeName 'System.Collections.Generic.List[object]'
        foreach ($objWave in @($Plan.Waves)) {
            $intAvailable = [int]([datetime]::ParseExact([string]$objWave.StartDate, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture) - $datetimeBase).TotalDays
            $intDeadline = [int]([datetime]::ParseExact([string]$objWave.DeadlineDate, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture) - $datetimeBase).TotalDays
            $listRing.Add([ordered]@{
                    Name = [string]$objWave.Name
                    CollectionID = [string]$objWave.CollectionId
                    CollectionName = [string]$objWave.CollectionName
                    Purpose = 'Required'
                    AvailableOffsetDays = $intAvailable
                    DeadlineOffsetDays = $intDeadline
                    UserNotification = 'DisplayAll'
                    OverrideServiceWindow = $false
                    RebootOutsideServiceWindow = $false
                    AllowMeteredConnection = $false
                    DPGroup = ''
                    SuccessThresholdPercent = $null
                    MemberCount = [int]$objWave.MemberCount
                    MaintenanceWindows = @($objWave.MaintenanceWindows | ForEach-Object { [string]$_ })
                    StartDate = [string]$objWave.StartDate
                    DeadlineDate = [string]$objWave.DeadlineDate
                    Updates = @($objWave.Updates | ForEach-Object {
                            [ordered]@{
                                Sequence = [int]$_.Sequence
                                CIId = [int]$_.CIId
                                ArticleId = [string]$_.ArticleId
                                Title = [string]$_.Title
                                Severity = [int]$_.Severity
                                SeverityName = [string]$_.SeverityName
                                NeededDevices = [int]$_.NeededDevices
                            }
                        })
                })
        }
        $objDocument = [ordered]@{
            Format = 'SuiteRingPlan'
            SchemaVersion = 1
            Name = 'UpdatePlanner-{0}' -f $Plan.PlanId
            Description = 'Update Planner plan {0}, {1} waves, start {2}.' -f $Plan.PlanId, $listRing.Count, $Plan.Parameters.StartDate
            HoldLaterRings = $false
            TimeBasedOn = 'LocalTime'
            Rings = $listRing.ToArray()
            UpdatePlanner = [ordered]@{
                PlanId = [string]$Plan.PlanId
                GeneratedAt = [string]$Plan.GeneratedAt
                ComputerName = [string]$Plan.ComputerName
                SiteCode = [string]$Plan.SiteCode
                Parameters = $Plan.Parameters
                Summary = $Plan.Summary
                Sync = $Plan.Sync
                Wsus = $Plan.Wsus
                Skipped = @($Plan.Skipped)
            }
        }
        if ($ProducerVersion) {
            if (-not $PSBoundParameters.ContainsKey('NowUtc')) { $NowUtc = [datetime]::UtcNow }
            $objDocument['Producer'] = [ordered]@{ Name = 'UpdatePlanner'; Version = $ProducerVersion }
            $objDocument['CreatedUtc'] = $NowUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
            $objDocument['Site'] = [ordered]@{ SiteCode = [string]$Plan.SiteCode }
        }
        $objDocument | ConvertTo-Json -Depth 8
    }
}

function Send-UpdatePlanHandoff {
    # .SYNOPSIS
    # Writes the plan to the handoff folder of its site, where Deployment Helper offers it for import.
    #
    # .DESCRIPTION
    # The file is sites\<SITE>\handoff\ring-plan.json in the data root of the suite. It is the Suite ring plan
    # that Export JSON writes, with the handoff header (Producer, CreatedUtc and Site). Each run overwrites
    # the file of the site. The write goes through a temp file and a swap. The site folder is the active
    # site when its code is the code of the plan, else the site code of the plan. The function returns
    # a result and never throws. The plan is not changed and nothing changes on the site.
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan returns.
    #
    # .PARAMETER ProducerVersion
    # The version of Update Planner.
    #
    # .PARAMETER Site
    # The result of Resolve-SuiteToolSite, or $null for no site.
    #
    # .PARAMETER DataRoot
    # The data root. The default is the data root of the suite.
    #
    # .EXAMPLE
    # $objResult = Send-UpdatePlanHandoff -Plan $objPlan -ProducerVersion '2026.11.23.0017' -Site $script:Site
    #
    # # $objResult.Ok is $true and $objResult.Path is the file that Deployment Helper reads.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties: Ok, Path, SiteFolder, Message.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261123.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Writes one handoff file that the user asked for with a button.')]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan,

        [Parameter(Mandatory = $true)]
        [string]$ProducerVersion,

        [Parameter(Mandatory = $false)]
        $Site,

        [Parameter(Mandatory = $false)]
        [string]$DataRoot = ''
    )

    process {
        $objResult = [pscustomobject]@{ Ok = $false; Path = ''; SiteFolder = ''; Message = '' }
        try {
            $strPlanSite = ([string]$Plan.SiteCode).Trim().ToUpperInvariant()
            $strFolder = ''
            if ($Site -and $Site.Active -and $Site.SiteFolder) {
                $objParsed = ConvertFrom-SuiteSiteFolderName -Name ([string]$Site.SiteFolder)
                if ($objParsed -and $objParsed.SiteCode -eq $strPlanSite) { $strFolder = $objParsed.FolderName }
            }
            if (-not $strFolder -and (Test-SuiteSiteCode -SiteCode $strPlanSite)) { $strFolder = $strPlanSite }
            if (-not $strFolder) {
                $objResult.Message = 'The plan has no valid site code, so no handoff file was written.'
                return $objResult
            }
            $objResult.SiteFolder = $strFolder
            $strJson = ConvertTo-UpdatePlanJson -Plan $Plan -ProducerVersion $ProducerVersion
            $hashArgument = @{ SiteCode = $strFolder; Kind = 'ring-plan'; Json = $strJson }
            if ($DataRoot) { $hashArgument['DataRoot'] = $DataRoot }
            $objWrite = Write-SuiteHandoff @hashArgument
            $objResult.Ok = [bool]$objWrite.Ok
            $objResult.Path = [string]$objWrite.Path
            $objResult.Message = [string]$objWrite.Message
        }
        catch {
            $objResult.Message = $_.Exception.Message
        }
        $objResult
    }
}
function ConvertFrom-UpdatePlanJson {
    # .SYNOPSIS
    # Reads the JSON text of a Suite ring plan into an update plan.
    #
    # .DESCRIPTION
    # The reverse of ConvertTo-UpdatePlanJson. It accepts a plan that carries the
    # Updates list in each ring (an Update Planner plan) and rebuilds the waves.
    # It throws a plain message when Format is not SuiteRingPlan, when SchemaVersion
    # is not 1, or when the UpdatePlanner block is missing.
    #
    # .PARAMETER Json
    # The JSON text.
    #
    # .EXAMPLE
    # $objPlan = ConvertFrom-UpdatePlanJson -Json (Get-Content -LiteralPath 'plan.json' -Raw)
    #
    # # $objPlan.Waves[0].Name = 'Wave 1 - Pilot'
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] The plan, in the shape that New-UpdatePlan returns.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Json
    )

    process {
        try {
            $objDocument = $Json | ConvertFrom-Json -ErrorAction Stop
        } catch {
            throw ('The plan file is not valid JSON. {0}' -f $_.Exception.Message)
        }
        $strFormat = ''
        if ($null -ne $objDocument.PSObject.Properties['Format']) { $strFormat = [string]$objDocument.Format }
        if ($strFormat -ne 'SuiteRingPlan') {
            throw 'The file is not a Suite ring plan (Format must be SuiteRingPlan).'
        }
        $strVersion = ''
        if ($null -ne $objDocument.PSObject.Properties['SchemaVersion']) { $strVersion = [string]$objDocument.SchemaVersion }
        if ($strVersion -ne '1') {
            throw ('Schema version {0} is not supported. This version reads version 1.' -f $strVersion)
        }
        if ($null -eq $objDocument.PSObject.Properties['UpdatePlanner'] -or $null -eq $objDocument.UpdatePlanner) {
            throw 'The ring plan has no UpdatePlanner block. It was not written by Update Planner.'
        }
        $listWave = New-Object -TypeName 'System.Collections.Generic.List[pscustomobject]'
        $intOrder = 0
        foreach ($objRing in @($objDocument.Rings)) {
            $intOrder++
            $arrWindow = @($objRing.MaintenanceWindows | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
            $listWave.Add([pscustomobject]@{
                    Order = $intOrder
                    Name = [string]$objRing.Name
                    CollectionId = [string]$objRing.CollectionID
                    CollectionName = [string]$objRing.CollectionName
                    MemberCount = [int]$objRing.MemberCount
                    MaintenanceWindowCount = $arrWindow.Count
                    MaintenanceWindows = $arrWindow
                    StartDate = ConvertTo-UpDateText -Value $objRing.StartDate
                    DeadlineDate = ConvertTo-UpDateText -Value $objRing.DeadlineDate
                    Updates = @($objRing.Updates | Where-Object { $null -ne $_ } | ForEach-Object {
                            [pscustomobject]@{
                                Sequence = [int]$_.Sequence
                                CIId = [int]$_.CIId
                                ArticleId = [string]$_.ArticleId
                                Title = [string]$_.Title
                                Severity = [int]$_.Severity
                                SeverityName = [string]$_.SeverityName
                                NeededDevices = [int]$_.NeededDevices
                            }
                        })
                })
        }
        $objMeta = $objDocument.UpdatePlanner
        [pscustomobject]@{
            PlanId = [string]$objMeta.PlanId
            GeneratedAt = [string]$objMeta.GeneratedAt
            ComputerName = [string]$objMeta.ComputerName
            SiteCode = [string]$objMeta.SiteCode
            Parameters = $objMeta.Parameters
            Summary = $objMeta.Summary
            Sync = $objMeta.Sync
            Wsus = $objMeta.Wsus
            Waves = $listWave.ToArray()
            Skipped = @($objMeta.Skipped | Where-Object { $null -ne $_ })
        }
    }
}

function ConvertTo-UpdatePlanHtml {
    # .SYNOPSIS
    # Returns a self-contained HTML report of a plan.
    #
    # .DESCRIPTION
    # The page has no script and no external resource. Every value is HTML encoded.
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan returns.
    #
    # .EXAMPLE
    # $strHtml = ConvertTo-UpdatePlanHtml -Plan $objPlan
    #
    # # A complete HTML document.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The HTML text.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan
    )

    process {
        $scriptBlockEncode = { param($objValue) [System.Net.WebUtility]::HtmlEncode([string]$objValue) }
        $listLine = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $listLine.Add('<!DOCTYPE html>')
        $listLine.Add('<html lang="en"><head><meta charset="utf-8">')
        $listLine.Add('<title>Update Plan</title>')
        $listLine.Add('<style>body{font-family:Segoe UI,Arial,sans-serif;margin:24px;color:#1b1b1b}h1{font-size:22px}h2{font-size:17px;margin-top:28px;border-bottom:1px solid #ccc;padding-bottom:4px}table{border-collapse:collapse;margin:8px 0;font-size:13px}th,td{border:1px solid #c8c8c8;padding:4px 10px;text-align:left}th{background:#0078d4;color:#fff}tr:nth-child(even) td{background:#f3f3f3}.meta{color:#555;font-size:13px}</style>')
        $listLine.Add('</head><body>')
        $listLine.Add('<h1>Update Plan</h1>')
        $listLine.Add(('<p class="meta">Plan ID {0}. Generated {1}. Site {2} on {3}. Plan only: this report changes nothing on the site.</p>' -f (& $scriptBlockEncode $Plan.PlanId), (& $scriptBlockEncode $Plan.GeneratedAt), (& $scriptBlockEncode $Plan.SiteCode), (& $scriptBlockEncode $Plan.ComputerName)))
        $listLine.Add('<h2>Site State</h2><table>')
        foreach ($objProperty in $Plan.Summary.PSObject.Properties) {
            $listLine.Add(('<tr><th>{0}</th><td>{1}</td></tr>' -f (& $scriptBlockEncode $objProperty.Name), (& $scriptBlockEncode $objProperty.Value)))
        }
        if ($null -ne $Plan.Sync) {
            $listLine.Add(('<tr><th>Last Successful WSUS Synchronization</th><td>{0} (error code {1})</td></tr>' -f (& $scriptBlockEncode $Plan.Sync.LastSuccessfulSyncTime), (& $scriptBlockEncode (ConvertTo-UpErrorCodeLabel -Code $Plan.Sync.LastSyncErrorCode))))
        }
        $listLine.Add('</table>')
        foreach ($objWave in @($Plan.Waves)) {
            $listLine.Add(('<h2>Wave {0}: {1}</h2>' -f (& $scriptBlockEncode $objWave.Order), (& $scriptBlockEncode $objWave.Name)))
            $strDeviceNoun = if ([int]$objWave.MemberCount -eq 1) { 'device' } else { 'devices' }
            $listLine.Add(('<p class="meta">Collection {0} ({1}), {2} {6}. Start {3}. Deadline {4}. Maintenance Windows: {5}.</p>' -f (& $scriptBlockEncode $objWave.CollectionName), (& $scriptBlockEncode $objWave.CollectionId), (& $scriptBlockEncode $objWave.MemberCount), (& $scriptBlockEncode $objWave.StartDate), (& $scriptBlockEncode $objWave.DeadlineDate), (& $scriptBlockEncode $objWave.MaintenanceWindowCount), $strDeviceNoun))
            if (@($objWave.Updates).Count -gt 0) {
                $listLine.Add('<table><tr><th>Seq</th><th>Article</th><th>Severity</th><th>Devices That Need It</th><th>Title</th></tr>')
                foreach ($objUpdate in @($objWave.Updates)) {
                    $strArticle = 'none'
                    if (-not [string]::IsNullOrEmpty($objUpdate.ArticleId)) {
                        $strArticle = 'KB{0}' -f $objUpdate.ArticleId
                    }
                    $listLine.Add(('<tr><td>{0}</td><td>{1}</td><td>{2}</td><td>{3}</td><td>{4}</td></tr>' -f (& $scriptBlockEncode $objUpdate.Sequence), (& $scriptBlockEncode $strArticle), (& $scriptBlockEncode $objUpdate.SeverityName), (& $scriptBlockEncode $objUpdate.NeededDevices), (& $scriptBlockEncode $objUpdate.Title)))
                }
                $listLine.Add('</table>')
            } else {
                $listLine.Add('<p>No update in this wave.</p>')
            }
        }
        $listLine.Add('<h2>Skipped Updates</h2>')
        if (@($Plan.Skipped).Count -eq 0) {
            $listLine.Add('<p>None.</p>')
        } else {
            $listLine.Add('<table><tr><th>Reason</th><th>Wave</th><th>Article</th><th>Title</th></tr>')
            foreach ($objSkip in @($Plan.Skipped)) {
                $strArticle = 'none'
                if (-not [string]::IsNullOrEmpty($objSkip.ArticleId)) {
                    $strArticle = 'KB{0}' -f $objSkip.ArticleId
                }
                $listLine.Add(('<tr><td>{0}</td><td>{1}</td><td>{2}</td><td>{3}</td></tr>' -f (& $scriptBlockEncode $objSkip.Reason), (& $scriptBlockEncode $objSkip.Wave), (& $scriptBlockEncode $strArticle), (& $scriptBlockEncode $objSkip.Title)))
            }
            $listLine.Add('</table>')
        }
        $listLine.Add('</body></html>')
        $listLine -join [System.Environment]::NewLine
    }
}

function Get-UpdatePlanDeploymentPreview {
    # .SYNOPSIS
    # Lists the deployments that Invoke-UpdatePlan -Apply would create. Reads only the plan.
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan returns.
    #
    # .EXAMPLE
    # $arrPreview = Get-UpdatePlanDeploymentPreview -Plan $objPlan
    #
    # # One row for each wave that holds updates.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties Name, CollectionId, Collection, UpdateCount, Start, Deadline,
    # AvailableTime and DeadlineTime (date and time as Invoke-UpdatePlan -Apply sets them).
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.1.20261223.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan
    )

    process {
        $arrSchedule = @((Get-UpPlanSchedule -Plan $Plan).Waves)
        $intWaveIndex = -1
        foreach ($objWave in @($Plan.Waves)) {
            $intWaveIndex++
            if (@($objWave.Updates).Count -eq 0) {
                continue
            }
            $strAvailableTime = ConvertTo-UpDateText -Value $objWave.StartDate
            $strDeadlineTime = ConvertTo-UpDateText -Value $objWave.DeadlineDate
            if ($arrSchedule[$intWaveIndex].IsValid) {
                $strAvailableTime = $arrSchedule[$intWaveIndex].Available.ToString('yyyy-MM-dd HH:mm')
                $strDeadlineTime = $arrSchedule[$intWaveIndex].Deadline.ToString('yyyy-MM-dd HH:mm')
            }
            [pscustomobject]@{
                Name = 'UpdatePlanner {0} {1}' -f $Plan.PlanId, $objWave.Name
                CollectionId = [string]$objWave.CollectionId
                Collection = [string]$objWave.CollectionName
                UpdateCount = @($objWave.Updates).Count
                Start = ConvertTo-UpDateText -Value $objWave.StartDate
                Deadline = ConvertTo-UpDateText -Value $objWave.DeadlineDate
                AvailableTime = $strAvailableTime
                DeadlineTime = $strDeadlineTime
            }
        }
    }
}

function ConvertTo-UpdatePlanResultRow {
    # .SYNOPSIS
    # Turns the results of Invoke-UpdatePlan into rows for a grid.
    #
    # .DESCRIPTION
    # For a dry run, a Skipped result becomes a Dry run row and the message says that
    # nothing was created. Other results pass through unchanged.
    #
    # .PARAMETER Result
    # The result objects that Invoke-UpdatePlan returns.
    #
    # .PARAMETER DryRun
    # Set when the results come from a run with -WhatIf.
    #
    # .EXAMPLE
    # $arrRow = ConvertTo-UpdatePlanResultRow -Result $arrResult -DryRun
    #
    # # Rows with Status Dry run.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties Status, Wave, CollectionId, UpdateCount, AssignmentId, Message.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Result,

        [Parameter(Mandatory = $false)]
        [switch]$DryRun
    )

    process {
        foreach ($objResult in @($Result)) {
            $strStatus = [string]$objResult.Status
            $strMessage = [string]$objResult.Message
            if ($DryRun -and $strStatus -eq 'Skipped') {
                $strStatus = 'Dry run'
                $strMessage = 'Would create this deployment. Nothing was created.'
            }
            [pscustomobject]@{
                Status = $strStatus
                Wave = [string]$objResult.Wave
                CollectionId = [string]$objResult.CollectionId
                UpdateCount = [int]$objResult.UpdateCount
                AssignmentId = $objResult.AssignmentId
                Message = $strMessage
            }
        }
    }
}
function Test-UpdatePlanApplyAllowed {
    # .SYNOPSIS
    # Checks whether a plan may be applied and returns the reasons when it may not.
    #
    # .DESCRIPTION
    # A plan is blocked when it holds no update to deploy, or when a wave targets a
    # built-in collection (an ID that starts with SMS, for example All Systems). A plan
    # is also blocked when the deadline of a wave is earlier than now plus the margin,
    # when the available time is after the deadline, or when the dates of a wave do not
    # match the plan inputs. The function computes the dates again from the plan inputs
    # at each call. It reads only the plan.
    #
    # .PARAMETER Plan
    # The plan that New-UpdatePlan returns.
    #
    # .PARAMETER MarginMinutes
    # The least number of minutes from now to the deadline of a wave. The default is 60.
    #
    # .EXAMPLE
    # $objCheck = Test-UpdatePlanApplyAllowed -Plan $objPlan
    #
    # # $objCheck.IsAllowed = $true when nothing blocks the apply step.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties IsAllowed and Reasons.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.1.20261223.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 10080)]
        [int]$MarginMinutes = $script:UpDeadlineMarginMinutes
    )

    process {
        $listReason = New-Object -TypeName 'System.Collections.Generic.List[string]'
        $intDeployable = 0
        foreach ($objWave in @($Plan.Waves)) {
            if (@($objWave.Updates).Count -gt 0) {
                $intDeployable++
                if (([string]$objWave.CollectionId).StartsWith('SMS', [System.StringComparison]::OrdinalIgnoreCase)) {
                    $listReason.Add(('{0}: the collection {1} is built in. Deployments to built-in collections are blocked.' -f $objWave.Name, $objWave.CollectionId))
                }
            }
        }
        if ($intDeployable -eq 0) {
            $listReason.Add('The plan holds no update to deploy.')
        }
        foreach ($strScheduleReason in @((Get-UpPlanSchedule -Plan $Plan -MarginMinutes $MarginMinutes).Reasons)) {
            $listReason.Add($strScheduleReason)
        }
        [pscustomobject]@{
            IsAllowed = ($listReason.Count -eq 0)
            Reasons = $listReason.ToArray()
        }
    }
}
function Write-UpdatePlanFile {
    # .SYNOPSIS
    # Writes text to a file as UTF-8 without a byte order mark.
    #
    # .PARAMETER Path
    # The file path. The function creates the folder when it is missing.
    #
    # .PARAMETER Text
    # The text to write.
    #
    # .EXAMPLE
    # $strPath = Write-UpdatePlanFile -Path 'C:\plans\plan.html' -Text $strHtml
    #
    # # Returns the absolute path written.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string] The absolute path written.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text
    )

    process {
        Write-UpTextFile -Path $Path -Text $Text
    }
}

function Write-UpdatePlanAudit {
    # .SYNOPSIS
    # Appends one record to the action log, a JSON Lines file.
    #
    # .DESCRIPTION
    # The window writes one record for each dry run and each apply, with the plan ID,
    # the user, the computer and the result of each wave.
    #
    # .PARAMETER Path
    # The path of the JSON Lines file. The function creates the folder when it is missing.
    #
    # .PARAMETER Record
    # The record to append.
    #
    # .EXAMPLE
    # Write-UpdatePlanAudit -Path 'C:\logs\actions.jsonl' -Record ([pscustomobject]@{ Action = 'DryRun' })
    #
    # # Appends one line.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # None.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261106.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([void])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Record
    )

    process {
        $strFullPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
        [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($strFullPath))
        $strLine = ($Record | ConvertTo-Json -Depth 6 -Compress) + [System.Environment]::NewLine
        $objEncoding = New-Object -TypeName 'System.Text.UTF8Encoding' -ArgumentList $false
        [System.IO.File]::AppendAllText($strFullPath, $strLine, $objEncoding)
    }
}

#region Site data (Q-112f)

function Get-UpPreferenceDefault {
    # .SYNOPSIS
    # Returns the default preferences of Update Planner as a hashtable.
    #
    # .DESCRIPTION
    # The keys SiteCode, SMSProvider and Waves are site keys: they are saved for one site.
    # The other keys are global.
    #
    # .EXAMPLE
    # $hashDefault = Get-UpPreferenceDefault
    #
    # # $hashDefault.MaxUpdates = '1000'.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [hashtable] The default preferences.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261122.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([hashtable])]
    param ()

    process {
        return @{
            DarkMode = $true; SiteCode = ''; SMSProvider = ''
            WaveSpacingDays = '7'; DeadlineDays = '3'; Severity = 'All'; MaxUpdates = '1000'; DeadlineMarginMinutes = '60'
            IncludeWsus = $false; Waves = @()
        }
    }
}

function Get-UpPreferenceSiteKey {
    # .SYNOPSIS
    # Returns the names of the preferences that belong to one site.
    #
    # .EXAMPLE
    # $arrKey = Get-UpPreferenceSiteKey
    #
    # # $arrKey = SiteCode, SMSProvider, Waves.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [string[]] The key names.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261122.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([string[]])]
    param ()

    process {
        return [string[]]@('SiteCode', 'SMSProvider', 'Waves')
    }
}

function Resolve-UpDeadlineMargin {
    # .SYNOPSIS
    # Returns the deadline margin in minutes that the DeadlineMarginMinutes setting gives.
    #
    # .DESCRIPTION
    # The setting is valid when it is a whole number from 0 to 10080. A missing setting or a
    # setting that is not valid gives the default of the module. The window and the command
    # line script both call this function, so that one preferences file gives one margin.
    #
    # .PARAMETER Preference
    # The preferences that Read-UpPreference returns.
    #
    # .EXAMPLE
    # $intMargin = Resolve-UpDeadlineMargin -Preference @{ DeadlineMarginMinutes = '120' }
    #
    # # $intMargin = 120.
    #
    # .EXAMPLE
    # $intMargin = Resolve-UpDeadlineMargin -Preference @{ DeadlineMarginMinutes = '20000' }
    #
    # # $intMargin = 60, the default, because 20000 is more than 10080.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [int] The margin in minutes.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261226.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([int])]
    param (
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [System.Collections.IDictionary]$Preference
    )

    process {
        $intMargin = 0
        if ($null -ne $Preference -and [int]::TryParse([string]$Preference['DeadlineMarginMinutes'], [ref]$intMargin) -and $intMargin -ge 0 -and $intMargin -le 10080) {
            return $intMargin
        }
        return [int]$script:UpDeadlineMarginMinutes
    }
}

function Get-UpSitePath {
    # .SYNOPSIS
    # Returns the paths of the site stores of Update Planner.
    #
    # .DESCRIPTION
    # With an active site, the reports folder and the action log are below
    # sites\<SITE>\tools\update-planner. With no site they are the old paths beside the script:
    # Reports and Logs\update-planner-actions.jsonl. The prefs file stays beside the script
    # because it holds the global keys. -Create makes the folders that the site paths need.
    # When a site folder cannot be created, the function throws.
    #
    # .PARAMETER Site
    # The result of Resolve-SuiteToolSite. $null means no site.
    #
    # .PARAMETER ToolRoot
    # The tool folder (the script folder).
    #
    # .PARAMETER Create
    # Create the folders of the site paths.
    #
    # .EXAMPLE
    # $objPath = Get-UpSitePath -Site $script:Site -ToolRoot $PSScriptRoot -Create
    #
    # # $objPath.ReportsDir and $objPath.ActionLogPath.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [pscustomobject] Properties: PrefsPath, ReportsDir, ActionLogPath.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261122.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory = $false)]
        $Site,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$ToolRoot,

        [Parameter(Mandatory = $false)]
        [switch]$Create
    )

    process {
        $strRoot = $ToolRoot.TrimEnd('\', '/')
        $strOldReports = Join-Path -Path $strRoot -ChildPath 'Reports'
        $strOldLog = Join-Path -Path (Join-Path -Path $strRoot -ChildPath 'Logs') -ChildPath 'update-planner-actions.jsonl'
        $strReports = $strOldReports
        $strLog = $strOldLog
        if ($Site -and $Site.Active) {
            # A failure to create a site folder throws. The caller then switches to the old paths for both stores.
            $strReports = Resolve-SuiteToolPath -Site $Site -Name 'reports' -LegacyPath $strOldReports -Create:$Create -ErrorAction Stop
            $strLog = Resolve-SuiteToolPath -Site $Site -Name 'update-planner-actions.jsonl' -LegacyPath $strOldLog -File -Create:$Create -ErrorAction Stop
        }
        return [pscustomobject]@{
            PrefsPath     = Join-Path -Path $strRoot -ChildPath 'UpdatePlanner.prefs.json'
            ReportsDir    = $strReports
            ActionLogPath = $strLog
        }
    }
}

function Read-UpPreference {
    # .SYNOPSIS
    # Reads the preferences: the site keys from the site, the other keys from the prefs file beside the script.
    #
    # .DESCRIPTION
    # With no active site, the launcher values SUITE_CM_SITECODE and SUITE_CM_PROVIDER fill an empty
    # site code and an empty provider. With a site, the site code is the code of the site, and the
    # launcher variables are not read.
    #
    # .PARAMETER Path
    # The prefs file beside the script.
    #
    # .PARAMETER Site
    # The result of Resolve-SuiteToolSite. $null means no site.
    #
    # .EXAMPLE
    # $hashPref = Read-UpPreference -Path $strPrefsPath -Site $script:Site
    #
    # # $hashPref.Waves holds the wave list of the site.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [hashtable] The preferences.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261122.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([hashtable])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        $Site
    )

    process {
        if (-not $Site) { $Site = [pscustomobject]@{ Active = $false } }
        $hashPref = Read-SuiteToolPrefs -Path $Path -Defaults (Get-UpPreferenceDefault) -Site $Site -SiteKeys (Get-UpPreferenceSiteKey)
        if (-not $Site.Active) {
            if (-not $hashPref.SiteCode -and $env:SUITE_CM_SITECODE) { $hashPref.SiteCode = [string]$env:SUITE_CM_SITECODE }
            if (-not $hashPref.SMSProvider -and $env:SUITE_CM_PROVIDER) { $hashPref.SMSProvider = [string]$env:SUITE_CM_PROVIDER }
        }
        return $hashPref
    }
}

function Save-UpPreference {
    # .SYNOPSIS
    # Saves the preferences: the site keys for the site, the other keys in the prefs file beside the script.
    #
    # .PARAMETER Path
    # The prefs file beside the script.
    #
    # .PARAMETER Preference
    # The preferences to save.
    #
    # .PARAMETER Site
    # The result of Resolve-SuiteToolSite. $null means no site.
    #
    # .EXAMPLE
    # $boolSaved = Save-UpPreference -Path $strPrefsPath -Preference $hashPref -Site $script:Site
    #
    # # $boolSaved = $true when every file was written.
    #
    # .INPUTS
    # None. You can't pipe objects to this function.
    #
    # .OUTPUTS
    # [bool] $true when every file was written.
    #
    # .NOTES
    # This function does not support positional parameters.
    #
    # Version: 1.0.20261122.0
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [hashtable]$Preference,

        [Parameter(Mandatory = $false)]
        $Site
    )

    process {
        if (-not $Site) { $Site = [pscustomobject]@{ Active = $false } }
        return [bool](Save-SuiteToolPrefs -Path $Path -Settings $Preference -Site $Site -SiteKeys (Get-UpPreferenceSiteKey))
    }
}

#endregion Site data (Q-112f)

#endregion Window support

Export-ModuleMember -Function 'Get-UpdatePlannerState', 'New-UpdatePlan', 'Export-UpdatePlan', 'Invoke-UpdatePlan', 'Get-UpdatePlannerCollection', 'Resolve-UpdatePlannerSetting', 'ConvertTo-UpdatePlanRow', 'ConvertTo-UpdatePlanSkippedRow', 'ConvertTo-UpdatePlanResultRow', 'ConvertTo-UpdatePlanMarkdown', 'ConvertTo-UpdatePlanJson', 'ConvertFrom-UpdatePlanJson', 'Test-UpConsoleModule', 'ConvertTo-UpdatePlanHtml', 'Get-UpdatePlanDeploymentPreview', 'Test-UpdatePlanApplyAllowed', 'Write-UpdatePlanFile', 'Write-UpdatePlanAudit', 'Get-UpPreferenceDefault', 'Get-UpPreferenceSiteKey', 'Resolve-UpDeadlineMargin', 'Get-UpSitePath', 'Read-UpPreference', 'Save-UpPreference', 'Send-UpdatePlanHandoff'
