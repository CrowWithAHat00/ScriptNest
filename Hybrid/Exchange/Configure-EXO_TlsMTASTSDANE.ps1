<#
.SYNOPSIS
    Configures MTA-STS and/or SMTP DANE on an outbound connector in Exchange Online.

.DESCRIPTION
    Interactive script:
      1. Connects to Exchange Online (if no session exists yet).
      2. Choice: enable MTA-STS only, DANE only, or both.
      3. Choice: create a new outbound connector OR modify an existing one.
      4. Sets the -MtaStsMode and/or -SmtpDaneMode parameters.
      5. Finally verifies via Get-OutboundConnector that the values were applied.

    Valid values according to Microsoft:
      MtaStsMode   : Opportunistic | None
      SmtpDaneMode : Opportunistic | Mandatory | None

.EXAMPLE
    .\Set-EXOConnectorMtaStsDane.ps1
    .\Set-EXOConnectorMtaStsDane.ps1 -WhatIf    # Dry run without changes

.NOTES
    Requirement : ExchangeOnlineManagement module (Install-Module ExchangeOnlineManagement)
    Permissions : Exchange Administrator (or a role with access to *-OutboundConnector)
    Note        : MTA-STS and DANE are only evaluated with DNS/MX routing (UseMXRecord = $true),
                  not when delivering via smart hosts.
    Exit codes  : 0 = all values applied, 1 = verification failed, 2 = error
#>
[CmdletBinding(SupportsShouldProcess)]
param()

$ErrorActionPreference = 'Stop'

#region Helper functions -----------------------------------------------------

function Read-Choice {
    param(
        [Parameter(Mandatory)][string]   $Title,
        [Parameter(Mandatory)][string[]] $Options
    )
    Write-Host ''
    Write-Host $Title -ForegroundColor Cyan
    for ($i = 0; $i -lt $Options.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), $Options[$i])
    }
    do {
        $answer = Read-Host "Selection (1-$($Options.Count))"
        $num = 0
        $valid = [int]::TryParse($answer, [ref]$num) -and $num -ge 1 -and $num -le $Options.Count
        if (-not $valid) { Write-Host 'Invalid input, please try again.' -ForegroundColor Yellow }
    } until ($valid)
    return $num
}

function Read-NonEmpty {
    param([Parameter(Mandatory)][string]$Prompt)
    do { $v = (Read-Host $Prompt).Trim() } while ([string]::IsNullOrWhiteSpace($v))
    return $v
}

function Connect-EXOIfNeeded {
    if (-not (Get-Module -ListAvailable -Name ExchangeOnlineManagement)) {
        throw "The 'ExchangeOnlineManagement' module is missing. Install it with: Install-Module ExchangeOnlineManagement -Scope CurrentUser"
    }
    Import-Module ExchangeOnlineManagement -ErrorAction Stop

    $connected = $false
    if (Get-Command Get-ConnectionInformation -ErrorAction SilentlyContinue) {
        $connected = [bool](Get-ConnectionInformation | Where-Object { $_.State -eq 'Connected' })
    }
    if (-not $connected) {
        Write-Host 'Connecting to Exchange Online ...' -ForegroundColor Cyan
        Connect-ExchangeOnline -ShowBanner:$false
    }
    else {
        Write-Host 'Using existing Exchange Online session.' -ForegroundColor Green
    }

    # Check that the session already supports the parameters
    foreach ($cmdName in 'New-OutboundConnector', 'Set-OutboundConnector') {
        $cmd = Get-Command $cmdName
        foreach ($p in 'MtaStsMode', 'SmtpDaneMode') {
            if (-not $cmd.Parameters.ContainsKey($p)) {
                throw "The -$p parameter is not available for $cmdName in this session. Please update the module (Update-Module ExchangeOnlineManagement) and reconnect."
            }
        }
    }
}

#endregion

#region Main -----------------------------------------------------------------

try {
    Connect-EXOIfNeeded

    # --- 1. Which parameters? ---------------------------------------------
    $featureChoice = Read-Choice -Title 'Which parameters should be enabled?' -Options @(
        'MTA-STS only',
        'DANE only',
        'MTA-STS and DANE'
    )

    $desired = [ordered]@{}
    if ($featureChoice -in 1, 3) {
        # MTA-STS only supports Opportunistic (enabled) and None (disabled).
        # Whether it is enforced is determined by the destination domain's policy (mode: enforce/testing).
        $desired['MtaStsMode'] = 'Opportunistic'
    }
    if ($featureChoice -in 2, 3) {
        $daneChoice = Read-Choice -Title 'Select the DANE mode:' -Options @(
            'Opportunistic - validate DANE if the destination domain supports DANE/DNSSEC (recommended)',
            'Mandatory     - enforce DANE; mail to domains without DANE/DNSSEC will NOT be delivered'
        )
        $desired['SmtpDaneMode'] = @('Opportunistic', 'Mandatory')[$daneChoice - 1]
    }

    # --- 2. New or existing connector? ------------------------------------
    $modeChoice = Read-Choice -Title 'What would you like to do?' -Options @(
        'Create a new outbound connector',
        'Modify an existing outbound connector'
    )

    if ($modeChoice -eq 1) {
        # ---------- Create a new connector ----------
        do {
            $name  = Read-NonEmpty 'Name of the new connector (max. 64 characters)'
            $retry = $false
            if ($name.Length -gt 64) {
                Write-Host 'The name is too long.' -ForegroundColor Yellow; $retry = $true
            }
            elseif (Get-OutboundConnector -Identity $name -ErrorAction SilentlyContinue) {
                Write-Host "A connector named '$name' already exists." -ForegroundColor Yellow; $retry = $true
            }
        } while ($retry)

        $domainsInput = Read-NonEmpty 'Recipient domains, comma-separated (e.g. contoso.com,*.fabrikam.com or * for all)'
        [string[]]$recipientDomains = $domainsInput -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }

        $tlsChoice = Read-Choice -Title 'TLS setting of the connector:' -Options @(
            'CertificateValidation - TLS with certificate validation (recommended)',
            'EncryptionOnly        - encryption only, no certificate validation',
            'No setting            - Exchange Online default'
        )

        $newParams = @{
            Name             = $name
            ConnectorType    = 'Partner'
            RecipientDomains = $recipientDomains
            UseMXRecord      = $true      # MTA-STS/DANE only apply with MX routing
            Enabled          = $true
            Comment          = "Created by script on $(Get-Date -Format 'yyyy-MM-dd HH:mm') - MTA-STS/DANE"
        }
        switch ($tlsChoice) {
            1 { $newParams['TlsSettings'] = 'CertificateValidation' }
            2 { $newParams['TlsSettings'] = 'EncryptionOnly' }
        }
        foreach ($k in $desired.Keys) { $newParams[$k] = $desired[$k] }

        Write-Host ''
        Write-Host 'The following connector will be created:' -ForegroundColor Cyan
        $newParams.GetEnumerator() | Sort-Object Name |
            Format-Table @{n='Parameter';e={$_.Name}}, @{n='Value';e={$_.Value -join ', '}} -AutoSize | Out-Host

        if ($PSCmdlet.ShouldProcess($name, 'New-OutboundConnector')) {
            New-OutboundConnector @newParams | Out-Null
            Write-Host "Connector '$name' has been created." -ForegroundColor Green
        }
        $connectorId = $name
    }
    else {
        # ---------- Modify an existing connector ----------
        $connectors = @(Get-OutboundConnector | Sort-Object Name)
        if ($connectors.Count -eq 0) {
            throw 'No outbound connectors exist. Please run the script again and choose "Create a new outbound connector".'
        }

        [string[]]$options = $connectors | ForEach-Object {
            '{0}  (Type: {1}, MX routing: {2}, MTA-STS: {3}, DANE: {4})' -f `
                $_.Name, $_.ConnectorType, $_.UseMXRecord, $_.MtaStsMode, $_.SmtpDaneMode
        }
        $sel         = Read-Choice -Title 'Which connector would you like to modify?' -Options $options
        $connector   = $connectors[$sel - 1]
        $connectorId = $connector.Identity.ToString()

        if (-not $connector.UseMXRecord) {
            Write-Warning "Connector '$($connector.Name)' delivers via smart hosts (UseMXRecord = False). MTA-STS/DANE are not evaluated in this case. The values will be set anyway."
        }

        Write-Host ''
        Write-Host "Changes to '$($connector.Name)':" -ForegroundColor Cyan
        foreach ($k in $desired.Keys) {
            Write-Host ("  {0,-13}: {1}  ->  {2}" -f $k, $connector.$k, $desired[$k])
        }

        $setParams = @{ Identity = $connectorId }
        foreach ($k in $desired.Keys) { $setParams[$k] = $desired[$k] }

        if ($PSCmdlet.ShouldProcess($connector.Name, 'Set-OutboundConnector')) {
            Set-OutboundConnector @setParams
            Write-Host "Connector '$($connector.Name)' has been updated." -ForegroundColor Green
        }
    }

    # --- 3. Verification --------------------------------------------------
    if ($WhatIfPreference) {
        Write-Host 'WhatIf mode: nothing was changed, verification skipped.' -ForegroundColor Yellow
        exit 0
    }

    Write-Host ''
    Write-Host 'Verifying applied values ...' -ForegroundColor Cyan

    # Several attempts in case the change has not replicated yet
    $maxTries = 5
    for ($try = 1; $try -le $maxTries; $try++) {
        $check   = Get-OutboundConnector -Identity $connectorId
        $results = foreach ($k in $desired.Keys) {
            $actual = [string]$check.$k
            [pscustomobject]@{
                Connector = $check.Name
                Parameter = $k
                Expected  = $desired[$k]
                Actual    = $actual
                Result    = if ($actual -eq $desired[$k]) { 'OK' } else { 'FAILED' }
            }
        }
        if (-not ($results | Where-Object Result -ne 'OK')) { break }
        if ($try -lt $maxTries) {
            Write-Host "  Values not applied yet, retrying in 10 s ($try/$maxTries) ..." -ForegroundColor DarkGray
            Start-Sleep -Seconds 10
        }
    }

    $results | Format-Table -AutoSize | Out-Host

    if ($results | Where-Object Result -ne 'OK') {
        Write-Host 'At least one value was NOT applied correctly.' -ForegroundColor Red
        exit 1
    }
    Write-Host 'All values were applied successfully.' -ForegroundColor Green
    exit 0
}
catch {
    Write-Host ''
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

#endregion
