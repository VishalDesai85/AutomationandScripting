[CmdletBinding()]
param([string]$SetupLogPath = "")

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$syntaxTrees = @{}
foreach ($file in Get-ChildItem $projectRoot -Filter '*.ps1' -Recurse) {
    $tokens = $null
    $parseErrors = $null
    $syntaxTrees[$file.Name] = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count) { throw "$($file.Name): $($parseErrors.Message -join '; ')" }
}

function Assert-Condition {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Get-TestFunction {
    param($Tree, [string]$Name)
    $definition = $Tree.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
    }, $true)
    if (-not $definition) { throw "Function not found: $Name" }
    [scriptblock]::Create($definition.Extent.Text)
}

function New-TestMutex {
    $mutex = [pscustomobject]@{}
    $mutex | Add-Member ScriptMethod WaitOne { param($Milliseconds) return $true }
    $mutex | Add-Member ScriptMethod ReleaseMutex {}
    $mutex | Add-Member ScriptMethod Dispose {}
    return $mutex
}

foreach ($name in @('ConvertFrom-UpgradePhaseHistory','Write-UpgradeJsonFile','Assert-UpgradeWinRMTarget','Test-UpgradeTcpPort','Get-UpgradeWinRMFailureHint')) {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] $name)
}

& {
    $tree = $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1']
    $initialization = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.IfStatementAst] -and
        $_.Extent.Text.StartsWith('if ([string]::IsNullOrWhiteSpace($SourceFilesPath))')
    } | Select-Object -First 1
    Assert-Condition ($null -ne $initialization) 'Source directory must be resolved after parameter binding'
    $probeRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('OSUpgradeStartup_' + [guid]::NewGuid().ToString('N'))
    $probeDirectory = Join-Path $probeRoot 'ServerA-Orchestrator'
    $probePath = Join-Path $probeDirectory 'StartupProbe.ps1'
    try {
        [System.IO.Directory]::CreateDirectory($probeDirectory) | Out-Null
        $probe = $tree.ParamBlock.Extent.Text + [Environment]::NewLine +
            '$ErrorActionPreference = "Stop"' + [Environment]::NewLine +
            $initialization.Extent.Text + [Environment]::NewLine +
            '$SourceFilesPath | ConvertTo-Json -Compress'
        [System.IO.File]::WriteAllText($probePath, $probe)
        $expected = Join-Path $probeRoot 'ServerB-Target'
        $powershellPath = Join-Path $PSHOME 'powershell.exe'
        $actual = & $powershellPath -NoProfile -ExecutionPolicy Bypass -File $probePath -TargetComputer 'offline-test'
        Assert-Condition ($LASTEXITCODE -eq 0 -and ($actual | ConvertFrom-Json) -eq $expected) 'Default source directory failed under powershell.exe -File'
        $explicit = Join-Path $probeRoot 'Custom Scripts'
        $actual = & $powershellPath -NoProfile -ExecutionPolicy Bypass -File $probePath -TargetComputer 'offline-test' -SourceFilesPath $explicit
        Assert-Condition ($LASTEXITCODE -eq 0 -and ($actual | ConvertFrom-Json) -eq $explicit) 'Explicit source directory was not preserved'
        'PASS: powershell.exe -File startup default and explicit source paths (startup-only extracted code)'
    } finally {
        if ([System.IO.Directory]::Exists($probeRoot)) { [System.IO.Directory]::Delete($probeRoot, $true) }
    }
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Get-UpgradePendingRebootState')
    $fixture = @{ Queue = $null; PendingKey = ''; RegistryFailure = $false }
    function Test-Path { param($Path, $ErrorAction) return ($Path -eq $fixture.PendingKey) }
    function Get-ItemProperty {
        param($Path, $ErrorAction)
        if ($fixture.RegistryFailure) { throw 'Access denied' }
        [pscustomobject]@{ PendingFileRenameOperations = $fixture.Queue }
    }
    foreach ($case in @(
        @{ Queue = $null; Pending = $false; Actions = '' },
        @{ Queue = @('', ''); Pending = $false; Actions = '' },
        @{ Queue = @('\??\C:\old.dll', '\??\C:\new.dll'); Pending = $true; Actions = 'RenameOrReplace' },
        @{ Queue = @('\??\C:\old.tmp', ''); Pending = $true; Actions = 'Delete' },
        @{ Queue = @('', '\??\C:\new.dll'); Pending = $true; Actions = 'InvalidEntry' },
        @{ Queue = @('\??\C:\old.tmp'); Pending = $true; Actions = 'Delete' },
        @{ Queue = @('\??\C:\old.tmp', '', '\??\C:\old.dll', '\??\C:\new.dll'); Pending = $true; Actions = 'Delete,RenameOrReplace' }
    )) {
        $fixture.Queue = $case.Queue
        $result = Get-UpgradePendingRebootState
        Assert-Condition ($result.RebootPending -eq $case.Pending) 'Wrong reboot gate decision'
        Assert-Condition ($result.UpgradeBlocked -eq $case.Pending) 'Default reboot gate must retain every blocker'
        Assert-Condition (($result.Operations.Action -join ',') -eq $case.Actions) 'Wrong operation parsing'
        $bypassed = Get-UpgradePendingRebootState -SkipPendingFileRenameCheck
        Assert-Condition ($bypassed.RebootPending -eq $case.Pending -and -not $bypassed.UpgradeBlocked) 'Rename bypass must preserve observed state while removing only that blocker'
        Assert-Condition ($bypassed.PendingFileRenameCheckSkipped -and ($bypassed.Operations.Action -join ',') -eq $case.Actions) 'Bypass lost queued-operation diagnostics'
        Assert-Condition ($bypassed.BlockingReasons.Count -eq 0) 'Rename bypass left a queue-only blocker'
    }
    $fixture.Queue = $null
    foreach ($key in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )) {
        $fixture.PendingKey = $key
        Assert-Condition (Get-UpgradePendingRebootState).RebootPending 'Servicing gate lost'
        $fixture.Queue = @('\??\C:\old.tmp', '')
        $bypassed = Get-UpgradePendingRebootState -SkipPendingFileRenameCheck
        Assert-Condition ($bypassed.UpgradeBlocked -and $bypassed.BlockingReasons.Count -eq 1 -and $bypassed.Reasons.Count -eq 2) 'Rename bypass must never suppress CBS or Windows Update blockers'
    }
    $fixture.RegistryFailure = $true
    $failed = $false
    try { Get-UpgradePendingRebootState | Out-Null } catch { $failed = $true }
    Assert-Condition $failed 'Unreadable registry must fail closed'
    $failed = $false
    try { Get-UpgradePendingRebootState -SkipPendingFileRenameCheck | Out-Null } catch { $failed = $true }
    Assert-Condition $failed 'Rename bypass must not suppress registry-query failures'
    'PASS: pending reboot parsing and safety gates'
}

& {
    $tree = $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1']
    $loop = $tree.Find({
        param($node)
        $node -is [System.Management.Automation.Language.WhileStatementAst] -and
        $node.Condition.Extent.Text -eq '$remoteJob.State -eq ''Running'''
    }, $true)
    Assert-Condition ($null -ne $loop) 'Kickoff loop not found'
    $reader = $tree.FindAll({param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Read-RemoteStatusJsonViaWinRM'
    }, $true)
    Assert-Condition ($reader.Count -eq 1 -and $reader[0].Extent.StartOffset -lt $loop.Extent.StartOffset) 'WinRM reader must be defined once, before kickoff'
    $fixture = @{ SMB = $null; WinRM = $null; Reads = 0; Displayed = $null; Banner = ''; Observation = $null }
    function Receive-Job { $remoteJob.State = 'Completed' }
    function Read-RemoteFileWithTimeout { return $fixture.SMB }
    function Read-RemoteStatusJsonViaWinRM { $fixture.Reads++; return $fixture.WinRM }
    function Write-LocalStatusMirror { param($ProducerStatus, $ObservationStatus, $ObservationError) $fixture.Observation = $ObservationStatus }
    function Write-Progress { param($Activity, $Status, $PercentComplete) $fixture.Displayed = $PercentComplete; $fixture.Banner = $Status }
    function Write-Log { param($Message, $Level) }
    function Start-Sleep { param($Seconds) }
    $TargetComputer = 'mock-target'
    $StatusJsonPath = 'D:\upgrade_status.json'
    $stage12UncPath = '\\mock-target\D$\upgrade_status.json'
    $spinnerChars = @('|', '/', '-', '\')
    $stage12Start = Get-Date
    $TimeoutMinutes = 180
    $stage12Pct = $null
    $stage12StagePct = $null
    $stage12PhaseName = $null
    $stage12ReadWarningLogged = $false
    $PollIntervalSeconds = 15
    $existing = $null
    $allReceived = @()
    foreach ($sample in @(
        @{ Raw = $null; Expected = $null; Text = 'Awaiting target status' },
        @{ Raw = '{"Phase":1,"PercentComplete":2,"StagePercentComplete":29,"PhaseName":"Prechecks"}'; Expected = 2; Text = 'Overall 2%; stage 29%' },
        @{ Raw = '{"Phase":2,"PercentComplete":17,"StagePercentComplete":50,"PhaseName":"Backup"}'; Expected = 17; Text = 'Overall 17%; stage 50%' },
        @{ Raw = 'invalid-json'; Expected = 17; Text = 'cached' },
        @{ Raw = $null; Expected = 17; Text = 'cached' }
    )) {
        $fixture.WinRM = $sample.Raw
        $spinnerIdx = 0
        $stage12LastReadAt = [datetime]::MinValue
        $remoteJob = [pscustomobject]@{ State = 'Running' }
        . ([scriptblock]::Create($loop.Extent.Text))
        Assert-Condition ($fixture.Displayed -eq $sample.Expected) 'Wrong banner percentage'
        Assert-Condition ($fixture.Banner.Contains($sample.Text)) 'Wrong banner stage/cache label'
        Assert-Condition ($fixture.Observation.Source -eq "WinRM($StatusJsonPath)") 'Wrong fallback source'
    }
    $previousReads = $fixture.Reads
    $fixture.SMB = '{"Phase":2,"PercentComplete":25,"PhaseName":"Backup"}'
    $spinnerIdx = 0
    $stage12LastReadAt = [datetime]::MinValue
    $remoteJob = [pscustomobject]@{ State = 'Running' }
    . ([scriptblock]::Create($loop.Extent.Text))
    Assert-Condition ($fixture.Reads -eq $previousReads -and $fixture.Displayed -eq 25) 'SMB success should not use fallback'
    'PASS: kickoff WinRM fallback, stage display, cache, missing status, SMB success'
}

& {
    $tree = $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1']
    $probeDefinition = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $_.Left.Extent.Text -eq '$script:WinRMProbeScript'
    } | Select-Object -First 1
    Assert-Condition ($null -ne $probeDefinition) 'WinRM probe definition is missing'
    . ([scriptblock]::Create($probeDefinition.Extent.Text))
    foreach ($name in @('Get-WinRMSessionParams','Test-WinRMTransport','Test-RemoteWinRM','Resolve-WinRMTransport','Get-WinRMTransportLabel')) {
        . (Get-TestFunction $tree $name)
    }
    $fixture = @{ Last = $null; RemovedSessions = 0; Ports = @(); TcpPorts = @(); BlockHttp = $false; SessionError = ''; IdentifyDenied = $false; TcpState = $true }
    function Test-UpgradeTcpPort {
        param($ComputerName, $Port)
        $fixture.TcpPorts += $Port
        [pscustomobject]@{
            Connected = ($fixture.TcpState -and -not ($fixture.BlockHttp -and $Port -eq 5985))
            ErrorMessage = 'Connection refused'
        }
    }
    function Test-WSMan {
        param($ComputerName, $Credential, $Authentication, $Port, [switch]$UseSSL, $ErrorAction)
        $fixture.Last = $PSBoundParameters
        $fixture.Ports += $Port
        if ($Credential -and $Authentication -ne 'Negotiate') { throw 'Explicit credentials require Negotiate in this customer configuration' }
        if ($fixture.BlockHttp -and $Port -eq 5985) { throw 'HTTP blocked' }
        if ($fixture.IdentifyDenied) { throw 'WSMan Identify is restricted on this endpoint' }
        return 'WSMan response'
    }
    function New-PSSession {
        param($ComputerName, $Credential, $Authentication, $Port, [switch]$UseSSL, $SessionOption, $ErrorAction)
        $fixture.Last = $PSBoundParameters
        $fixture.Ports += $Port
        if ($Credential -and $Authentication -ne 'Negotiate') { throw 'Explicit credentials require Negotiate in this customer configuration' }
        if ($fixture.SessionError) { throw $fixture.SessionError }
        return [pscustomobject]@{ State = 'Opened' }
    }
    function New-PSSessionOption {
        param($OpenTimeout, $OperationTimeout, [switch]$SkipCACheck, [switch]$SkipCNCheck, [switch]$SkipRevocationCheck)
        if ($SkipCACheck -or $SkipCNCheck -or $SkipRevocationCheck) { return 'SkipChecks' }
        return 'NormalChecks'
    }
    function Remove-PSSession { param($Session, $ErrorAction) $fixture.RemovedSessions++ }
    function Start-Job { param($ScriptBlock, [object[]]$ArgumentList) [pscustomobject]@{ Output = (& $ScriptBlock @ArgumentList) } }
    function Wait-Job { param($Job, $Timeout) return $Job }
    function Receive-Job { param($Job, $ErrorVariable, $ErrorAction) return $Job.Output }
    function Stop-Job { param($Job, $ErrorAction) }
    function Remove-Job { param($Job, [switch]$Force, $ErrorAction) }
    function Write-Log { param($Message, $Level) }
    $testCredential = [pscredential]::new('test-user', (ConvertTo-SecureString 'test-placeholder' -AsPlainText -Force))
    $TargetComputer = 'mock-target'
    $failedWithoutNegotiate = $false
    try { Test-WSMan -ComputerName $TargetComputer -Credential $testCredential -Port 5985 | Out-Null }
    catch { $failedWithoutNegotiate = $true }
    Assert-Condition $failedWithoutNegotiate 'Customer authentication requirement was not reproduced by the mock'
    foreach ($withCredential in @($false, $true)) {
        $Credential = if ($withCredential) { $testCredential } else { $null }
        foreach ($transport in @('Http','Https','HttpsSkipCert')) {
            $script:WinRMTransport = $transport
            $connected = Test-RemoteWinRM -ComputerName $TargetComputer -Cred $Credential
            Assert-Condition $connected "Negotiate-enabled recurring probe failed for $transport, explicit credentials=$withCredential"
            Assert-Condition ($fixture.Last.Credential -eq $Credential -and $fixture.Last.ComputerName -eq $TargetComputer) 'Probe lost target or credentials'
            if ($withCredential) {
                Assert-Condition ($fixture.Last.Authentication -eq 'Negotiate') 'Probe did not explicitly select Negotiate'
            } elseif ($transport -ne 'HttpsSkipCert') {
                Assert-Condition ($fixture.Last.Authentication -eq 'Default') 'Current-user WSMan probe must authenticate rather than identify anonymously'
            } else {
                Assert-Condition (-not $fixture.Last.ContainsKey('Authentication')) 'Current-user PSSession probe must retain its normal authentication'
            }
            Assert-Condition ($fixture.Last.Port -eq $(if ($transport -eq 'Http') { 5985 } else { 5986 })) 'Probe changed the transport port'
            Assert-Condition (($fixture.Last.SessionOption -eq 'SkipChecks') -eq ($transport -eq 'HttpsSkipCert')) 'Probe bypassed certificate validation without the explicit mode'

            $sessionParams = Get-WinRMSessionParams
            Assert-Condition ($sessionParams.ComputerName -eq $TargetComputer -and $sessionParams.Credential -eq $Credential) 'Resume/staging session builder lost connection identity'
            Assert-Condition ($sessionParams.ContainsKey('Authentication') -eq $withCredential) 'Session builder changed implicit authentication'
            if ($withCredential) { Assert-Condition ($sessionParams.Authentication -eq 'Negotiate') 'Resume/staging session must use Negotiate with credentials' }
            Assert-Condition ([bool]$sessionParams.UseSSL -eq ($transport -ne 'Http')) 'Session builder changed HTTP/HTTPS selection'
            Assert-Condition (($sessionParams.SessionOption -eq 'SkipChecks') -eq ($transport -eq 'HttpsSkipCert')) 'Session builder changed certificate validation'
        }
    }
    Assert-Condition ($fixture.RemovedSessions -eq 2) 'HTTPS certificate-bypass probes must dispose their temporary sessions'
    $fixture.BlockHttp = $true; $fixture.Ports = @(); $fixture.TcpPorts = @()
    $UseSSL = $false; $SkipCertificateCheck = $false
    $resolved = Resolve-WinRMTransport -ComputerName $TargetComputer -Cred $testCredential
    Assert-Condition ($resolved -eq 'Https' -and ($fixture.TcpPorts -join ',') -eq '5985,5986' -and ($fixture.Ports -join ',') -eq '5986' -and $fixture.Last.Authentication -eq 'Negotiate') 'Authenticated HTTP-to-HTTPS fallback regressed'
    $fixture.Ports = @(); $UseSSL = $true
    $resolved = Resolve-WinRMTransport -ComputerName $TargetComputer -Cred $testCredential
    Assert-Condition ($resolved -eq 'Https' -and ($fixture.Ports -join ',') -eq '5986') 'UseSSL must not attempt HTTP'
    foreach ($account in @('CONTOSO\UpgradeAdmin','TARGET01\UpgradeAdmin')) {
        $ipCredential = [pscredential]::new($account, (ConvertTo-SecureString 'test-placeholder' -AsPlainText -Force))
        $fixture.BlockHttp = $false; $fixture.IdentifyDenied = $true; $fixture.Ports = @(); $fixture.TcpPorts = @()
        $UseSSL = $false
        $resolved = Resolve-WinRMTransport -ComputerName '192.0.2.10' -Cred $ipCredential
        Assert-Condition ($resolved -eq 'Http' -and $fixture.Last.Credential -eq $ipCredential -and $fixture.Last.Authentication -eq 'Negotiate') 'Initial IP/local/domain verification must open the actual authenticated session even if WSMan Identify is restricted'
        Assert-Condition (($fixture.TcpPorts -join ',') -eq '5985' -and ($fixture.Ports -join ',') -eq '5985' -and -not $fixture.Last.UseSSL) 'Successful HTTP/IP/local-account access must never require or attempt HTTPS/5986'
    }
    $fixture.IdentifyDenied = $false
    foreach ($message in @(
        'The WinRM client cannot process the request. Add the destination to TrustedHosts.',
        'The server certificate has an invalid name.',
        'Access is denied.',
        'The WSMan service could not launch a host process.'
    )) {
        $fixture.SessionError = $message
        $detail = $null
        $connected = Test-WinRMTransport -ComputerName '192.0.2.10' -Cred $testCredential -Transport Https `
            -VerifyPowerShellSession -ProbeResult ([ref]$detail)
        Assert-Condition (-not $connected -and $detail.TcpReachable -eq $true -and $detail.FailureStage -eq 'PowerShellSession' -and $detail.ErrorMessage -eq $message) 'Open-port authentication/certificate/endpoint errors must not be hidden or reported as closed TCP ports'
    }
    $fixture.SessionError = ''; $fixture.TcpState = $false
    $detail = $null
    Assert-Condition (-not (Test-WinRMTransport -ComputerName '192.0.2.10' -Cred $testCredential -Transport Http -VerifyPowerShellSession -ProbeResult ([ref]$detail))) 'Failed TCP probe must not count as authenticated connectivity'
    Assert-Condition ($detail.FailureStage -eq 'TCP' -and $detail.TcpReachable -eq $false) 'Failed TCP connection must be distinguished from WinRM authentication'
    $fixture.TcpState = $true
    $fixture.SessionError = 'Access is denied.'
    $UseSSL = $true; $SkipCertificateCheck = $false
    $resolved = Resolve-WinRMTransport -ComputerName '192.0.2.10' -Cred $testCredential
    Assert-Condition ($null -eq $resolved -and $script:WinRMConnectionDiagnostics.Count -eq 1 -and $script:WinRMConnectionDiagnostics[0] -like '*TCP open*PowerShellSession*Access is denied*') 'Resolver must retain transport diagnostics and honor HTTPS-only policy after auth failure'
    $script:WinRMTransport = $null
    'PASS: authenticated IP/local/domain session verification, anonymous-probe correction, per-transport failures and HTTPS fallback (mocked)'
}

& {
    . (Get-TestFunction $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'] 'Read-RemoteStatusJsonViaWinRM')
    $fixture = @{ Invoke = $null; TimedOut = $false; Removed = 0 }
    function Invoke-Command {
        param($ComputerName, $Credential, $Authentication, [switch]$UseSSL, $Port, $SessionOption, $ScriptBlock, $ArgumentList, $ErrorAction)
        $fixture.Invoke = $PSBoundParameters
        if ($Credential -and $Authentication -ne 'Negotiate') { throw 'Explicit credentials require Negotiate' }
        return '{"Phase":1,"PercentComplete":2}'
    }
    function New-PSSessionOption { param([switch]$SkipCACheck, [switch]$SkipCNCheck, [switch]$SkipRevocationCheck) return 'SkipChecks' }
    function Start-Job { param($ScriptBlock, $ArgumentList) [pscustomobject]@{ Output = (& $ScriptBlock @ArgumentList) } }
    function Wait-Job { param($Job, $Timeout) if (-not $fixture.TimedOut) { return $Job } }
    function Receive-Job { param($Job, $ErrorVariable, $ErrorAction) return $Job.Output }
    function Stop-Job { param($Job, $ErrorAction) }
    function Remove-Job { param($Job, [switch]$Force, $ErrorAction) $fixture.Removed++ }
    $credential = [pscredential]::new('test-user', (ConvertTo-SecureString 'test-placeholder' -AsPlainText -Force))
    foreach ($withCredential in @($false, $true)) {
      $selectedCredential = if ($withCredential) { $credential } else { $null }
      foreach ($transport in @('Http', 'Https', 'HttpsSkipCert')) {
        $detail = $null
        $raw = Read-RemoteStatusJsonViaWinRM -ComputerName 'mock-target' -Cred $selectedCredential -JsonPath 'D:\upgrade_status.json' -Transport $transport -ErrorDetail ([ref]$detail)
        Assert-Condition (($raw | ConvertFrom-Json).PercentComplete -eq 2) 'JSON reader lost data'
        Assert-Condition ($fixture.Invoke.Credential -eq $selectedCredential -and $fixture.Invoke.ComputerName -eq 'mock-target') 'Wrong connection identity'
        Assert-Condition ($fixture.Invoke.ContainsKey('Authentication') -eq $withCredential) 'JSON reader changed implicit authentication'
        if ($withCredential) { Assert-Condition ($fixture.Invoke.Authentication -eq 'Negotiate') 'JSON reader must use Negotiate with credentials' }
        Assert-Condition ($fixture.Invoke.ArgumentList -eq 'D:\upgrade_status.json') 'Wrong remote path'
        Assert-Condition ([bool]$fixture.Invoke.UseSSL -eq ($transport -ne 'Http')) 'Wrong SSL setting'
        if ($transport -ne 'Http') { Assert-Condition ($fixture.Invoke.Port -eq 5986) 'Wrong HTTPS port' }
        Assert-Condition (($fixture.Invoke.SessionOption -eq 'SkipChecks') -eq ($transport -eq 'HttpsSkipCert')) 'Certificate checks changed unexpectedly'
      }
    }
    $fixture.TimedOut = $true
    $raw = Read-RemoteStatusJsonViaWinRM -ComputerName 'mock-target' -JsonPath 'D:\upgrade_status.json' -Transport Http -ErrorDetail ([ref]$detail)
    Assert-Condition ($null -eq $raw -and $detail -like 'Timed out*' -and $fixture.Removed -eq 7) 'Timeout/cleanup failed'
    'PASS: WinRM transport, credentials, path, timeout and cleanup (mocked)'
}

& {
    $fixture = @{ Queue = @('\??\C:\installer.tmp', ''); Warning = ''; Connection = $null; PendingKey = '' }
    function Test-Path { param($Path, $ErrorAction) return ($Path -eq $fixture.PendingKey) }
    function Get-ItemProperty { param($Path, $ErrorAction) [pscustomobject]@{ PendingFileRenameOperations = $fixture.Queue } }
    function Get-CimInstance { param($ClassName, $ErrorAction) [pscustomobject]@{ Caption = 'Test OS'; BuildNumber = '17763'; LastBootUpTime = [datetime]'2026-01-01' } }
    function Invoke-Command {
        param($ComputerName, $Credential, $Authentication, [switch]$UseSSL, $Port, $SessionOption, $ScriptBlock, [object[]]$ArgumentList, $ErrorAction)
        $fixture.Connection = $PSBoundParameters
        if ($Credential -and $Authentication -ne 'Negotiate') { throw 'Explicit credentials require Negotiate' }
        & $ScriptBlock @ArgumentList
    }
    function New-PSSessionOption { param([switch]$SkipCACheck, [switch]$SkipCNCheck, [switch]$SkipRevocationCheck) return 'SkipChecks' }
    function Write-Warning { param($Message) $fixture.Warning = $Message }
    function Write-Host { param($Object) }
    function Out-Host { process {} }
    $readinessPath = Join-Path $projectRoot 'ServerA-Orchestrator\Test-UpgradeReadiness.ps1'
    $result = & $readinessPath -TargetComputer 'mock-target'
    Assert-Condition ($result.RebootPending -and $result.Operations[0].Action -eq 'Delete') 'Readiness lost pending operation'
    Assert-Condition ($fixture.Warning -like '*BLOCKED*' -and $result.Build -eq '17763') 'Readiness summary incorrect'
    Assert-Condition (-not $fixture.Connection.UseSSL) 'HTTP readiness must not force SSL'
    $fixture.Queue = $null
    $fixture.Warning = ''
    $result = & $readinessPath -TargetComputer 'mock-target' -UseSSL
    Assert-Condition (-not $result.RebootPending -and -not $fixture.Warning) 'Clear reboot gate reported blocked'
    Assert-Condition ($fixture.Connection.UseSSL -and $fixture.Connection.Port -eq 5986 -and -not $fixture.Connection.SessionOption) 'HTTPS readiness must verify certificates'
    $fixture.Queue = @('\??\C:\installer.tmp', '')
    $result = & $readinessPath -TargetComputer 'mock-target' -SkipPendingFileRenameCheck
    Assert-Condition ($result.RebootPending -and -not $result.UpgradeBlocked -and $result.PendingFileRenameCheckSkipped) 'Read-only readiness must distinguish observed pending operations from the bypassed gate'
    Assert-Condition ($fixture.Warning -like '*BYPASSED*' -and $result.Operations.Count -eq 1) 'Read-only bypass must warn and retain the queue'
    $fixture.PendingKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
    $result = & $readinessPath -TargetComputer 'mock-target' -SkipPendingFileRenameCheck
    Assert-Condition ($result.UpgradeBlocked -and $fixture.Warning -like '*BLOCKED*') 'Read-only rename bypass must not ignore servicing reboot requirements'
    $credential = [pscredential]::new('test-user', (ConvertTo-SecureString 'test-placeholder' -AsPlainText -Force))
    foreach ($withCredential in @($false, $true)) {
        foreach ($transport in @('Http','Https','HttpsSkipCert')) {
            $readinessParams = @{ TargetComputer = 'mock-target' }
            if ($withCredential) { $readinessParams['Credential'] = $credential }
            if ($transport -ne 'Http') { $readinessParams['UseSSL'] = $true }
            if ($transport -eq 'HttpsSkipCert') { $readinessParams['SkipCertificateCheck'] = $true }
            & $readinessPath @readinessParams | Out-Null
            Assert-Condition ($fixture.Connection.ContainsKey('Authentication') -eq $withCredential) 'Readiness must preserve implicit authentication without credentials'
            if ($withCredential) {
                Assert-Condition ($fixture.Connection.Authentication -eq 'Negotiate' -and $fixture.Connection.Credential -eq $credential) 'Readiness must use the same explicit Negotiate credentials as kickoff'
            }
            Assert-Condition ([bool]$fixture.Connection.UseSSL -eq ($transport -ne 'Http')) 'Readiness changed transport'
            Assert-Condition (($fixture.Connection.SessionOption -eq 'SkipChecks') -eq ($transport -eq 'HttpsSkipCert')) 'Readiness bypassed certificate checks without permission'
        }
    }
    'PASS: read-only readiness command, reboot warning, boot metadata and HTTPS (mocked)'
}

& {
    . (Get-TestFunction $syntaxTrees['Update-UpgradeStatus.ps1'] 'Get-SetupPhaseEvidence')
    $path = Join-Path ([IO.Path]::GetTempPath()) ('SetupPhaseFixture_' + [guid]::NewGuid().ToString('N') + '.log')
    try {
        [IO.File]::WriteAllLines($path, @(
            '2025-01-01 10:00:00, Info SP Executing phase [Safe OS]',
            '2026-01-01 10:00:00, Info SP OPERATIONTRACK: Add phase: 4|Safe OS',
            '2026-01-01 10:00:01, Info SP OPERATIONTRACK: Enqueue Operation: Prepare SafeOS for rollback',
            '2026-01-01 10:00:02, Info SP OPERATIONTRACK ExecuteOperations: Start execution phase Downlevel',
            '2026-01-01 10:00:03, Info MOUPG Mapped Global progress: [100%]',
            '2026-01-01 10:00:04, Info SP Executing phase [Safe OS]',
            '2026-01-01 10:00:05, Info SP Executing phase [Pre SysPrep]',
            '2026-01-01 10:00:06, Info SP OPERATIONTRACK ExecuteOperations: Start execution phase Post First Boot',
            '2026-01-01 10:00:07, Info SP Executing phase [Pre OOBE]',
            '2026-01-01 10:00:08, Info SP Executing phase [Post OOBE]',
            '2026-01-01 10:00:09, Info SP Execution phase [Post OOBE] exiting with HRESULT [0x00000000]'
        ))
        $start = [DateTimeOffset]([datetime]'2026-01-01 10:00:00')
        $events = @(Get-SetupPhaseEvidence -Paths $path -StartedAtUtc $start)
        Assert-Condition (($events.Phase -join ',') -eq '3,4,5,5,6,6') 'Phase parser confused planned, completed, old-run or numeric progress lines with execution starts'
        Assert-Condition ($events[1].StartedAtUtc -eq $start.AddSeconds(4).ToUniversalTime().ToString('o')) 'Phase timestamp conversion is incorrect'
        Assert-Condition ($events[1].Evidence.Contains('Executing phase [Safe OS]')) 'Safe OS must retain the actual execution evidence'
        if ($SetupLogPath) {
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $actual = @(Get-SetupPhaseEvidence -Paths $SetupLogPath -StartedAtUtc ([DateTimeOffset]'2026-09-29T00:00:00Z'))
            $watch.Stop()
            $distinct = @($actual | Group-Object Phase | ForEach-Object { $_.Group | Sort-Object StartedAtUtc | Select-Object -First 1 } | Sort-Object Phase)
            Assert-Condition (($distinct.Phase -join ',') -eq '3,4,5,6') 'Supplied setup log must confirm all four execution phases'
            foreach ($phase in $distinct) { "EVIDENCE: $($phase.PhaseName) $($phase.StartedAtUtc)" }
            "PASS: supplied setup log phase replay ($($watch.Elapsed.TotalSeconds.ToString('F2'))s, $($actual.Count) execution events)"
        }
        'PASS: current-run Setup phase evidence, timestamp conversion, and exclusion of planned operations'
    } finally {
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
}

& {
    foreach ($name in @('Get-UpgradeStageMetadata','ConvertTo-OverallUpgradePercent','Set-Phase','Get-UpgradeStatusSnapshot','Update-UpgradeBootEvidence')) {
        . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] $name)
    }
    $state = @{}
    $writeOrder = [Collections.Generic.List[string]]::new()
    function Get-UpgradeRegistryValue { param($Name, $Default = $null) if ($state.ContainsKey($Name)) { return $state[$Name] }; return $Default }
    function Set-UpgradeRegistryValue { param($Name, $Value, $Type) $state[$Name] = $Value; $writeOrder.Add($Name) }
    function Write-Log { param($Message, $Level) }
    function Write-StatusJson {}
    function New-Object { param($TypeName, $ArgumentList) if ($TypeName -ne 'System.Threading.Mutex') { throw "Unexpected type: $TypeName" }; New-TestMutex }
    function Get-ItemProperty { param($Path, $ErrorAction) return [pscustomobject]$state }
    foreach ($case in @(
        @{ Phase = 1; Local = 100; Overall = 10 },
        @{ Phase = 2; Local = 0; Overall = 10 },
        @{ Phase = 2; Local = 100; Overall = 25 },
        @{ Phase = 3; Local = 0; Overall = 25 },
        @{ Phase = 3; Local = 100; Overall = 50 },
        @{ Phase = 4; Local = 0; Overall = 50 },
        @{ Phase = 5; Local = 0; Overall = 70 },
        @{ Phase = 5; Local = 100; Overall = 85 },
        @{ Phase = 6; Local = 0; Overall = 85 },
        @{ Phase = 6; Local = 100; Overall = 95 },
        @{ Phase = 7; Local = 0; Overall = 95 },
        @{ Phase = 7; Local = 100; Overall = 99 }
    )) {
        Set-Phase -Phase $case.Phase -PhaseName "Phase $($case.Phase)" -PercentComplete $case.Local
        Assert-Condition ($state.PercentComplete -eq $case.Overall) "Incorrect workflow mapping for Phase $($case.Phase), local $($case.Local)"
        Assert-Condition ($state.PhasePercentComplete -eq $case.Local) 'Phase percentage must reset at phase boundaries, not inherit Downlevel 100'
    }
    Set-Phase -Phase 3 -PhaseName 'Late downlevel sample' -PercentComplete 100
    Assert-Condition ($state.Phase -eq 7 -and $state.PercentComplete -eq 99) 'Late monitor publication regressed the phase'
    Set-Phase -Phase 7 -PhaseName 'Completed' -Status Completed -PercentComplete 100
    Assert-Condition ($state.PercentComplete -eq 100) 'Only verified completion may reach 100'
    Assert-Condition ($writeOrder[$writeOrder.Count - 1] -eq 'Status') 'Terminal status must be committed after its percentage/evidence'
    Set-Phase -Phase 4 -PhaseName 'Late reboot' -Status InProgress
    Assert-Condition ($state.Status -eq 'Completed' -and $state.Phase -eq 7) 'A restart event must not resurrect a completed run'

    $state.Clear()
    Set-Phase -Phase 3 -PhaseName Downlevel -PercentComplete 50
    $priorPercent = $state.PercentComplete
    Set-Phase -Phase 99 -PhaseName 'Rolled Back' -Status Failed -PercentComplete 0 -ProgressFreshness Terminal
    Assert-Condition ($state.PercentComplete -eq $priorPercent -and $state.Status -eq 'Failed') 'Rollback must retain real achieved progress, not reset or advance it'
    $state['SetupPhaseHistory'] = '[{"Phase":4,"PhaseName":"Safe OS Phase","StartedAtUtc":"2026-01-01T10:00:00Z","Source":"WindowsSetup.ExecutionLog"}]'
    $state['UserProfileCount'] = 12
    $state['TotalProfileCount'] = 15
    $state['UserProfileCountLimit'] = 25
    $state['UserProfileCountCheckStatus'] = 'Passed'
    $state['OrphanedProfileCheckStatus'] = 'Skipped'
    $state['PendingFileRenameCheckStatus'] = 'Skipped'
    $state['ArtifactRoot'] = 'E:\Upgrade Data\Artifacts'
    $state['BackupRoot'] = 'E:\Upgrade Data\Backup'
    $state['StatusJsonPath'] = 'E:\Upgrade Data\upgrade_status.json'
    $state['VMwareToolsVersion'] = '12.4.5'
    $state['VMwareToolsCheckStatus'] = 'Warning'
    $snapshot = Get-UpgradeStatusSnapshot
    Assert-Condition ($snapshot.IsTerminal -and $snapshot.SetupPhaseHistory[0].Phase -eq 4) 'Structured history or terminal flag missing from target snapshot'
    Assert-Condition ($snapshot.UserProfileCount -eq 12 -and $snapshot.TotalProfileCount -eq 15 -and $snapshot.OrphanedProfileCheckStatus -eq 'Skipped') 'Readiness reporting fields missing from target snapshot'
    Assert-Condition (-not $snapshot.Contains('UserProfileCountLimit') -and -not $snapshot.Contains('UserProfileCountCheckStatus')) 'Retired profile gate fields must not be published, even if old registry values remain'
    Assert-Condition ($snapshot.PendingFileRenameCheckStatus -eq 'Skipped') 'Pending-file-rename gate reporting missing from target snapshot'
    Assert-Condition ($snapshot.ArtifactRoot -eq $state.ArtifactRoot -and $snapshot.StatusJsonPath -eq $state.StatusJsonPath -and $snapshot.VMwareToolsVersion -eq '12.4.5') 'Custom path and VMware fields must survive target status publication'

    $bootFixture = @{ Time = [datetime]'2026-01-01 10:00:00' }
    function Get-CimInstance { param($ClassName, $OperationTimeoutSec, $ErrorAction) [pscustomobject]@{ LastBootUpTime = $bootFixture.Time } }
    function Get-WinEvent { param($FilterHashtable, $MaxEvents, $ErrorAction) return $null }
    Assert-Condition (-not (Update-UpgradeBootEvidence)) 'Initial boot baseline must not count as a reboot'
    Assert-Condition (-not (Update-UpgradeBootEvidence)) 'Repeated event trigger must not count the same boot twice'
    $bootFixture.Time = $bootFixture.Time.AddMinutes(10)
    Assert-Condition (Update-UpgradeBootEvidence) 'Boot-time change must detect a reset even without Event 1074'
    Assert-Condition ($state.RebootCount -eq 1) 'Reset counted incorrectly'
    'PASS: phase-scoped progress, stage high-water, terminal guards, status schema, and unique reboot evidence'
}

& {
    foreach ($name in @('Get-UpgradeStageMetadata','ConvertTo-OverallUpgradePercent','Set-Phase')) {
        . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] $name)
    }
    . (Get-TestFunction $syntaxTrees['Update-UpgradeStatus.ps1'] 'Invoke-UpgradeStatusUpdate')
    $state = @{}
    $fixture = @{ Build = '17763'; Processes = @('setuphost'); Setup = 0; OOBE = 0; Marker = ''; BootChanged = $false; Unexpected = $false; Validation = 0; History = @(); HistoryScans = 0 }
    $script:MarkerRB = 'C:\OfflineTest\rollback.marker'
    $script:MarkerOOBE = 'C:\OfflineTest\postoobe.marker'
    $script:RegRoot = 'HKLM:\SOFTWARE\OfflineUpgradeTest'
    function Get-UpgradeRegistryValue { param($Name, $Default = $null) if ($state.ContainsKey($Name)) { return $state[$Name] }; return $Default }
    function Set-UpgradeRegistryValue { param($Name, $Value, $Type) $state[$Name] = $Value }
    function Remove-ItemProperty { param($Path, $Name, $ErrorAction) $state.Remove($Name) }
    function New-Object { param($TypeName, $ArgumentList) New-TestMutex }
    function Write-StatusJson {}
    function Write-Log { param($Message, $Level) }
    function Test-Path { param($Path, $LiteralPath) return ($Path -eq $fixture.Marker) }
    function Get-ItemProperty {
        param($Path, $ErrorAction)
        if ($Path -like '*CurrentVersion') { return [pscustomobject]@{ CurrentBuildNumber = $fixture.Build } }
        if ($Path -eq 'HKLM:\SYSTEM\Setup') { return [pscustomobject]@{ SystemSetupInProgress = $fixture.Setup; OOBEInProgress = $fixture.OOBE } }
        throw "Unexpected registry query: $Path"
    }
    function Update-UpgradeBootEvidence { return $fixture.BootChanged }
    function Update-SetupPhaseHistory { $fixture.HistoryScans++; return $fixture.History }
    function Get-WinEvent { param($FilterHashtable, $MaxEvents, $ErrorAction) if ($fixture.Unexpected) { [pscustomobject]@{ Id = 41 } } }
    function Get-Process { param($Name, $ErrorAction) return $fixture.Processes }
    function Get-SetupProgressPercent { [pscustomobject]@{ Percent = 100; Source = 'MoSetupRegistry' } }
    function Get-SetupLogTail { param($Path) return $null }
    function Get-ScheduledTaskInfo { param($TaskName, $ErrorAction) [pscustomobject]@{ LastTaskResult = 123 } }
    function Unregister-ScheduledTask { param($TaskName, $Confirm, $ErrorAction) }
    function Invoke-PostUpgradeValidation { $fixture.Validation++; Set-Phase -Phase 7 -PhaseName Completed -Status Completed -PercentComplete 100 }
    function Reset-MonitorFixture {
        $state.Clear()
        $state.SourceBuild = '17763'; $state.TargetBuild = '20348'; $state.Phase = 3
        $state.PhaseName = 'Downlevel Phase'; $state.Status = 'InProgress'
        $state.SetupLaunchTimeUtc = [DateTimeOffset]::UtcNow.AddMinutes(-30).ToString('o')
        $state.LastObservedBootTimeUtc = [DateTimeOffset]::UtcNow.AddMinutes(-2).ToString('o')
        $fixture.Build = '17763'; $fixture.Processes = @('setuphost'); $fixture.Marker = ''
        $fixture.Setup = 0; $fixture.OOBE = 0; $fixture.BootChanged = $false
        $fixture.Unexpected = $false; $fixture.Validation = 0; $fixture.History = @()
    }
    $RebootInitiated = $false
    Reset-MonitorFixture
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Phase -eq 3 -and $state.PercentComplete -eq 50) 'Downlevel 100 must not produce overall 95'
    Assert-Condition ($fixture.HistoryScans -eq 0) 'Normal Downlevel polling must not scan the growing setup log'

    $fixture.Processes = @()
    $fixture.BootChanged = $true
    $fixture.Unexpected = $true
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Status -eq 'InProgress' -and $state.Notes -like 'ATTENTION*') 'Forced reset must immediately surface missing-process diagnostics'
    Assert-Condition ([bool]$state.UnexpectedRestartAtUtc -and $state.ExpectedDisconnect -eq 0) 'Unexpected reset evidence was lost'
    $fixture.BootChanged = $false
    $state.SetupProcessMissingSinceUtc = [DateTimeOffset]::UtcNow.AddMinutes(-11).ToString('o')
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Status -eq 'Failed' -and $state.Phase -eq 3 -and $state.Notes -like '*Kindly check*') 'Stopped setup after reset must fail with the stage and diagnostics'
    Assert-Condition ($state.PercentComplete -eq 50) 'Reset failure must retain the achieved percentage'

    Reset-MonitorFixture
    $fixture.Processes = @()
    $state.Phase = 4; $state.PhaseName = 'Safe OS Phase'; $state.ExpectedDisconnect = 1
    $state.SetupProcessMissingSinceUtc = [DateTimeOffset]::UtcNow.AddMinutes(-11).ToString('o')
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Status -eq 'Failed') 'Legacy ExpectedDisconnect/Phase 4 must not bypass process-liveness failure forever'

    Reset-MonitorFixture
    $fixture.Processes = @()
    $state.SetupProcessMissingSinceUtc = [DateTimeOffset]::UtcNow.AddMinutes(-9.9).ToString('o')
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Status -eq 'InProgress') 'Missing-process grace must not fail before ten minutes'
    $state.SetupProcessMissingSinceUtc = [DateTimeOffset]::UtcNow.AddMinutes(-10).ToString('o')
    $fixture.History = @([pscustomobject]@{ Phase = 5; PhaseName = 'First Boot Phase' })
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Status -eq 'Failed' -and $state.Phase -eq 5 -and $state.Notes -like '*last confirmed phase*First Boot*') 'Failure reporting must use recovered execution evidence instead of an obsolete Downlevel sample'

    Reset-MonitorFixture
    $state.SetupProcessMissingSinceUtc = [DateTimeOffset]::UtcNow.AddMinutes(-11).ToString('o')
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Status -eq 'InProgress' -and -not $state.ContainsKey('SetupProcessMissingSinceUtc')) 'A resumed Setup process must clear the missing-process grace timer'

    Reset-MonitorFixture
    $fixture.Build = '20348'; $fixture.Setup = 1
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Phase -eq 5 -and $state.PercentComplete -eq 85) 'Live target build during Setup must identify First Boot and cap progress'
    $fixture.OOBE = 1
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Phase -eq 6 -and $fixture.Validation -eq 0) 'Active OOBE must not be called complete'

    foreach ($withMarker in @($false, $true)) {
        Reset-MonitorFixture
        $state.Phase = 7; $state.PhaseName = 'Post-Upgrade Validation'
        $state.OverallPercentComplete = 95
        $fixture.Build = '20348'; $fixture.Processes = @()
        if ($withMarker) { $fixture.Marker = $script:MarkerOOBE }
        Invoke-UpgradeStatusUpdate
        Assert-Condition ($fixture.Validation -eq 1 -and $state.PercentComplete -eq 100) "Interrupted Phase 7 must resume validation (marker=$withMarker)"
    }
    Reset-MonitorFixture
    $fixture.Build = '20348'; $fixture.Processes = @(); $fixture.Setup = $null; $fixture.OOBE = $null
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($fixture.Validation -eq 0 -and $state.Status -eq 'InProgress') 'Missing Setup flags must not be interpreted as completion'

    Reset-MonitorFixture
    $RebootInitiated = $true
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Phase -eq 3 -and $state.ExpectedDisconnect -eq 1) 'Event 1074 alone must not label Safe OS'
    $state.Status = 'Completed'; $state.Phase = 7
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Status -eq 'Completed' -and $state.Phase -eq 7) 'Late reboot watcher must preserve terminal completion'
    $RebootInitiated = $false
    Reset-MonitorFixture
    $fixture.Marker = $script:MarkerRB
    $fixture.History = @([pscustomobject]@{ Phase = 5; PhaseName = 'First Boot Phase' })
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Phase -eq 99 -and $state.Status -eq 'Failed') 'Rollback hook must take precedence'
    $rollbackNotes = $state.Notes
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Notes -eq $rollbackNotes -and $rollbackNotes -like '*First Boot*') 'Repeated rollback callbacks must preserve the last confirmed failure phase'
    Reset-MonitorFixture
    $fixture.Build = '99999'
    Invoke-UpgradeStatusUpdate
    Assert-Condition ($state.Status -eq 'Failed' -and $state.Notes -like '*Unexpected live build*') 'Unexpected build must not silently stall'
    'PASS: reset recovery, missing processes, legacy reboot trap, First Boot/OOBE, interrupted validation, missing hooks/flags, and rollback'
}

& {
    . (Get-TestFunction $syntaxTrees['Update-UpgradeStatus.ps1'] 'Invoke-PostUpgradeValidation')
    $fixture = @{ Build = '17763'; Calls = @(); Unregistered = 0 }
    $targetBuild = '20348'
    function Set-Phase { param($Phase, $PhaseName, $Status, $PercentComplete, $PercentSource, $ProgressSource, $ProgressFreshness, $Notes) $fixture.Calls += [pscustomobject]$PSBoundParameters }
    function Get-CimInstance {
        param($ClassName, $OperationTimeoutSec, $ErrorAction)
        if ($ClassName -eq 'Win32_OperatingSystem') { return [pscustomobject]@{ BuildNumber = $fixture.Build; Caption = 'Test OS' } }
        if ($ClassName -eq 'SoftwareLicensingProduct') { return [pscustomobject]@{ PartialProductKey = 'TEST'; LicenseStatus = 1 } }
        throw "Unexpected class $ClassName"
    }
    function Get-ItemProperty { param($Path, $Name, $ErrorAction) [pscustomobject]@{ CurrentBuildNumber = $fixture.Build; EditionID = 'ServerDatacenter' } }
    function Get-UpgradeRegistryValue { param($Name, $Default) if ($Name -eq 'SourceEditionId') { return 'ServerDatacenter' }; return $Default }
    function Set-UpgradeRegistryValue { param($Name, $Value, $Type) }
    function Get-Service { param($Name, $ErrorAction) [pscustomobject]@{ Status = 'Running' } }
    function Write-Log { param($Message, $Level) }
    function Unregister-ScheduledTask { param($TaskName, $Confirm, $ErrorAction) $fixture.Unregistered++ }
    Invoke-PostUpgradeValidation
    Assert-Condition ($fixture.Calls[-1].Status -eq 'Failed' -and $fixture.Unregistered -eq 0) 'Wrong build must not become CompletedWithWarnings or stop all retries as success'
    $fixture.Build = '20348'; $fixture.Calls = @()
    Invoke-PostUpgradeValidation
    Assert-Condition ($fixture.Calls[-1].Status -eq 'Completed' -and $fixture.Calls[-1].PercentComplete -eq 100) 'Verified target build and successful validation must complete'
    Assert-Condition ($fixture.Unregistered -eq 3) 'Successful validation must clean up the three monitoring/launch tasks'
    'PASS: actual validation rejects wrong-build success and completes a verified target'
}

& {
    foreach ($name in @('Add-UpgradeObservation','Get-UpgradeHealthWarning','Get-UpgradeCompletionCheck','ConvertTo-ProducerStatusRecord')) {
        . (Get-TestFunction $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'] $name)
    }
    function Write-Log { param($Message, $Level) }
    $now = [DateTimeOffset]::UtcNow
    $script:ExpectedRunId = 'run-current'
    $script:LastProducerStatus = @{ RunId = 'run-current'; Sequence = 10 }
    $record = [pscustomobject]@{
        RunId = 'run-current'; Sequence = 11; Phase = 3; PhaseName = 'Downlevel'
        Status = 'InProgress'; PercentComplete = 50; StatusUpdatedAtUtc = $now.AddMinutes(-6).ToString('o')
    }
    $accepted = Add-UpgradeObservation -Record $record -WinRmOk $true -PingOk $false -Source 'test'
    Assert-Condition ($accepted.Mode -eq 'ActivePolling' -and -not $accepted.PingOk) 'Blocked ICMP must not force Offline mode'
    $warning = Get-UpgradeHealthWarning -Status $accepted -LastProducer $accepted -LastAdvanceAtUtc $now -StaleMinutes 5 -NowUtc $now
    Assert-Condition ($warning -like '*stale/unavailable*' -and $warning -like '*Downlevel*') 'Repeatedly readable stale JSON must still trigger the watchdog'
    $offline = [pscustomobject]@{ Mode = 'Offline' }
    $record.StatusUpdatedAtUtc = $now.ToString('o')
    $warning = Get-UpgradeHealthWarning -Status $offline -LastProducer $record -LastAdvanceAtUtc $now.AddMinutes(-6) -StaleMinutes 5 -NowUtc $now
    Assert-Condition ($warning -like '*Completion is NOT confirmed*') 'Offline timeout must not fabricate success or failure'
    $record.Sequence = 9
    Assert-Condition ($null -eq (Add-UpgradeObservation -Record $record -Source 'stale')) 'Older sequence must be rejected'
    $record.Sequence = 11; $record.RunId = 'other-run'
    Assert-Condition ($null -eq (Add-UpgradeObservation -Record $record -Source 'wrong-run')) 'Wrong run identity must be rejected'
    $complete = [pscustomobject]@{
        Status = 'Completed'; Mode = 'ActivePolling'
        LiveState = [pscustomobject]@{ CurrentBuild = '20348'; SystemSetupInProgress = 0; OOBEInProgress = 0 }
    }
    Assert-Condition (Get-UpgradeCompletionCheck -Status $complete -TargetBuild '20348').Confirmed 'Live target build and clear Setup flags must complete'
    foreach ($badBuild in @('', '17763')) {
        $check = Get-UpgradeCompletionCheck -Status $complete -TargetBuild $badBuild
        Assert-Condition (-not $check.Confirmed -and [bool]$check.Reason) 'Missing/wrong expected build must explicitly block completion'
    }
    $complete.LiveState.OOBEInProgress = 1
    Assert-Condition (-not (Get-UpgradeCompletionCheck -Status $complete -TargetBuild '20348').Confirmed) 'Active OOBE must block completion'
    $complete.LiveState.OOBEInProgress = $null
    Assert-Condition (-not (Get-UpgradeCompletionCheck -Status $complete -TargetBuild '20348').Confirmed) 'Unknown OOBE must block completion'
    $complete.LiveState = $null
    for ($attempt = 0; $attempt -lt 10; $attempt++) {
        Assert-Condition (-not (Get-UpgradeCompletionCheck -Status $complete -TargetBuild '20348').Confirmed) 'Repeated verification failures must never turn into success'
    }
    $producerOnly = ConvertTo-ProducerStatusRecord -Status $complete
    Assert-Condition (-not $producerOnly.Contains('LiveState')) 'Live observer data must not overwrite the producer contract'
    $script:ExpectedRunId = $null; $script:LastProducerStatus = $null
    'PASS: stale-file/offline watchdog, run/sequence validation, blocked ICMP and strict terminal verification'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Get-UpgradeDiskDirtyState')
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Get-UpgradeUserProfileInventory')
    $fixture = @{
        Exit = 0; Text = 'Volume C: is not dirty'; NativeCalls = @()
        Volumes = @([pscustomobject]@{ DriveLetter = $env:SystemDrive; DirtyBitSet = $false })
        Profiles = @(
            [pscustomobject]@{ SID = 'local-user'; LocalPath = 'C:\Users\local'; Special = $false; Loaded = $true },
            [pscustomobject]@{ SID = 'domain-or-orphan'; LocalPath = 'C:\Users\domain'; Special = $false; Loaded = $false },
            [pscustomobject]@{ SID = 'system'; LocalPath = 'C:\Windows\System32\config\systemprofile'; Special = $true; Loaded = $true }
        )
    }
    function Get-CimInstance {
        param($ClassName, $Filter, $ErrorAction)
        if ($ClassName -eq 'Win32_Volume') { return $fixture.Volumes }
        if ($ClassName -eq 'Win32_UserProfile') { return $fixture.Profiles }
        throw "Unexpected class: $ClassName"
    }
    function fsutil.exe { param($Verb, $Operation, $Volume) $fixture.NativeCalls += "$Verb $Operation $Volume"; $global:LASTEXITCODE = $fixture.Exit; return $fixture.Text }
    Assert-Condition (-not (Get-UpgradeDiskDirtyState).IsDirty) 'Clean volume interpreted as dirty'
    $fixture.Text = 'Volume C: is dirty'
    Assert-Condition (Get-UpgradeDiskDirtyState).IsDirty 'Dirty volume must be detected even when fsutil exits zero'
    $fixture.Text = 'Localized utility output'; $fixture.Volumes[0].DirtyBitSet = $true
    Assert-Condition (Get-UpgradeDiskDirtyState).IsDirty 'Non-English fsutil output must use the typed CIM bit'
    $fixture.Volumes[0].DirtyBitSet = $null
    $threw = $false; try { Get-UpgradeDiskDirtyState | Out-Null } catch { $threw = $true }
    Assert-Condition $threw 'Unknown dirty bit must fail closed, not pass'
    $fixture.Exit = 5
    $threw = $false; try { Get-UpgradeDiskDirtyState | Out-Null } catch { $threw = $true }
    Assert-Condition $threw 'fsutil failure must fail closed'
    Assert-Condition (@($fixture.NativeCalls | Where-Object { $_ -notlike 'dirty query *' }).Count -eq 0) 'Dirty-bit precheck must never set/clear or repair volumes'
    $global:LASTEXITCODE = 0
    $profiles = Get-UpgradeUserProfileInventory
    Assert-Condition ($profiles.UserProfileCount -eq 2 -and $profiles.TotalProfileCount -eq 3 -and $profiles.SpecialProfileCount -eq 1 -and $profiles.LoadedUserProfileCount -eq 1) 'Profile count must include local/domain/orphan users and distinguish system profiles'
    $fixture.Profiles = @()
    Assert-Condition ((Get-UpgradeUserProfileInventory).TotalProfileCount -eq 0) 'Empty successful profile enumeration must be zero'
    $fixture.Profiles = @([pscustomobject]@{ SID = 'invalid'; Special = $null })
    $threw = $false; try { Get-UpgradeUserProfileInventory | Out-Null } catch { $threw = $true }
    Assert-Condition $threw 'Incomplete profile metadata must be reported as unknown'
    'PASS: read-only dirty-bit checks, localized output, fail-closed errors, and exact profile counts'
}

& {
    $tree = $syntaxTrees['Start-TargetUpgrade.ps1']
    $bypass = $tree.Find({
        param($node)
        $node -is [System.Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '$SkipOrphanedProfileCheck'
    }, $true)
    Assert-Condition ($null -ne $bypass) 'Explicit orphan-profile bypass is missing'
    $fixture = @{ Status = ''; Result = ''; Reads = 0 }
    function Set-UpgradeRegistryValue { param($Name, $Value, $Type) $fixture.Status = $Value }
    function Add-PreCheckResult { param($Name, $Result, $Detail) $fixture.Result = $Result }
    function Get-ChildItem { $fixture.Reads++; throw 'SID enumeration must not run when bypassed' }
    $SkipOrphanedProfileCheck = $true
    . ([scriptblock]::Create($bypass.Extent.Text))
    Assert-Condition ($fixture.Status -eq 'Skipped' -and $fixture.Result -eq 'WARN' -and $fixture.Reads -eq 0) 'Bypass must explicitly report WARN/Skipped and avoid account resolution'
    $SkipOrphanedProfileCheck = $false
    . ([scriptblock]::Create($bypass.Extent.Text))
    Assert-Condition ($fixture.Status -eq 'Unknown' -and $fixture.Result -eq 'WARN' -and $fixture.Reads -eq 1) 'Registry enumeration failure must not be reported as no orphaned profiles'
    $names = @($tree.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Add-PreCheckResult'
    }, $true) | ForEach-Object {
        for ($i = 0; $i -lt $_.CommandElements.Count - 1; $i++) {
            if ($_.CommandElements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $_.CommandElements[$i].ParameterName -eq 'Name') {
                $_.CommandElements[$i + 1].Value
            }
        }
    } | ForEach-Object {
        if ($_ -like 'ISO edition matches current OS*') { 'ISO edition matches current OS' }
        elseif ($_ -like 'VMware Tools*') { 'VMware Tools check' }
        else { $_ }
    } | Sort-Object -Unique)
    Assert-Condition ($names.Count -eq 16) "Expected exactly 16 distinct prechecks, found $($names.Count)"
    foreach ($file in @('Start-TargetUpgrade.ps1','Start-RemoteUpgradeOrchestrator.ps1')) {
        foreach ($flag in @('SkipOrphanedProfileCheck','SkipUserProfileCountCheck','SkipPendingFileRenameCheck','SkipDirtyBitCheck')) {
            $parameter = $syntaxTrees[$file].ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $flag }
            Assert-Condition ($null -ne $parameter -and $null -eq $parameter.DefaultValue) "$file $flag must default off"
            Assert-Condition ($syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'].Extent.Text -match ($flag + '\s*=\s*\[bool\]\$' + $flag)) "$flag is not passed through to the target"
        }
    }
    Assert-Condition ($syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'].Extent.Text -match 'SkipOrphanedProfileCheck\s*=\s*\[bool\]\$SkipOrphanedProfileCheck') 'Orphan bypass is not passed through to the target'
    'PASS: explicit default-off orphan bypass, passthrough, and 16-check accounting'
}

& {
    . (Get-TestFunction $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'] 'Get-RemoteUpgradeObservation')
    $helperPath = Join-Path $projectRoot 'ServerB-Target\OSUpgradeStatus.ps1'
    $bootTime = [datetime]'2026-01-01 10:00:00'
    $fixture = @{
        Invoke = $null; Starts = 0; Registers = 0; TaskState = 'Ready'; MissingScript = $false; TaskReads = 0
        CurrentBuild = '17763'; Setup = 0; Processes = @('setuphost'); Removed = 0
        Settings = $null; FailJson = $false
        Registry = [pscustomobject]@{
            RunId = 'test-run'; Sequence = 1; Phase = 3; Status = 'InProgress'
            StatusJsonPath = 'D:\upgrade_status.json'
            SourceBuild = '17763'; TargetBuild = '20348'
            LastObservedBootTimeUtc = $bootTime.ToUniversalTime().ToString('o')
            StatusUpdatedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
            SetupPhaseHistory = '[]'
        }
    }
    function New-Object { param($TypeName, $ArgumentList) New-TestMutex }
    function Join-Path {
        param($Path, $ChildPath)
        if ($ChildPath -eq 'Scripts\OSUpgradeStatus.ps1') { return $helperPath }
        [IO.Path]::Combine($Path, $ChildPath)
    }
    function Test-Path { param($LiteralPath, $Path) return (-not ($fixture.MissingScript -and $LiteralPath -like '*Update-UpgradeStatus.ps1')) }
    function Get-ItemProperty {
        param($Path, $Name, $ErrorAction)
        switch ($Path) {
            'HKLM:\SOFTWARE\OSUpgradeAutomation' { return $fixture.Registry }
            'HKLM:\SYSTEM\Setup' { return [pscustomobject]@{ SystemSetupInProgress = $fixture.Setup; OOBEInProgress = 0 } }
            'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' { return [pscustomobject]@{ CurrentBuildNumber = $fixture.CurrentBuild } }
        }
        throw "Unexpected registry read: $Path"
    }
    function Get-Process { param($Name, $ErrorAction) return $fixture.Processes }
    function Get-Content {
        param($LiteralPath, [switch]$Raw, $ErrorAction)
        if ($fixture.FailJson) { throw 'Status JSON temporarily unavailable' }
        return ($fixture.Registry | ConvertTo-Json -Depth 6)
    }
    function Get-CimInstance {
        [CmdletBinding()]
        param($ClassName, $OperationTimeoutSec)
        throw 'Routine status reads must not query CIM'
    }
    function Get-ScheduledTask { param($TaskName, $ErrorAction) $fixture.TaskReads++; if ($fixture.TaskState) { return [pscustomobject]@{ State = $fixture.TaskState } } }
    function New-ScheduledTaskAction { param($Execute, $Argument) $fixture.LastActionArgument = $Argument; Assert-Condition ($Argument -like '*Update-UpgradeStatus.ps1*') 'Recovery must launch only the status monitor'; return 'action' }
    function New-ScheduledTaskTrigger { param([switch]$Once, $At, $RepetitionInterval, $RepetitionDuration, [switch]$AtStartup) return 'trigger' }
    function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) return 'principal' }
    function New-ScheduledTaskSettingsSet {
        param([switch]$StartWhenAvailable, $MultipleInstances, [switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, $ExecutionTimeLimit)
        $fixture.Settings = $PSBoundParameters
        return 'settings'
    }
    function Register-ScheduledTask { param($TaskName, $Action, $Trigger, $Principal, $Settings) $fixture.Registers++; Assert-Condition ($TaskName -eq 'OSUpgradePhaseMonitor') 'Recovery must not register Setup again' }
    function Start-ScheduledTask { param($TaskName, $ErrorAction) $fixture.Starts++; Assert-Condition ($TaskName -eq 'OSUpgradePhaseMonitor') 'Recovery must not restart Setup' }
    function New-PSSessionOption {
        param($OpenTimeout, $OperationTimeout, [switch]$SkipCACheck, [switch]$SkipCNCheck, [switch]$SkipRevocationCheck)
        return [pscustomobject]$PSBoundParameters
    }
    function Invoke-Command {
        param($ComputerName, $Credential, $Authentication, [switch]$UseSSL, $Port, $SessionOption, $ScriptBlock, [object[]]$ArgumentList, $ErrorAction)
        $fixture.Invoke = $PSBoundParameters
        if ($Credential -and $Authentication -ne 'Negotiate') { throw 'Explicit credentials require Negotiate' }
        & $ScriptBlock @ArgumentList
    }
    function Start-Job { param($ScriptBlock, [object[]]$ArgumentList) [pscustomobject]@{ Output = (& $ScriptBlock @ArgumentList) } }
    function Wait-Job { param($Job, $Timeout) return $Job }
    function Receive-Job { param($Job, $ErrorVariable, $ErrorAction) return $Job.Output }
    function Stop-Job { param($Job, $ErrorAction) }
    function Remove-Job { param($Job, [switch]$Force, $ErrorAction) $fixture.Removed++ }
    $credential = [pscredential]::new('test-user', (ConvertTo-SecureString 'test-placeholder' -AsPlainText -Force))
    foreach ($withCredential in @($false, $true)) {
      $selectedCredential = if ($withCredential) { $credential } else { $null }
      foreach ($transport in @('Http','Https','HttpsSkipCert')) {
        $observation = Get-RemoteUpgradeObservation -ComputerName 'mock-target' -Cred $selectedCredential -Transport $transport
        Assert-Condition ($observation.ProducerStatus.RunId -eq 'test-run' -and $observation.LiveState.CurrentBuild -eq '17763') 'Live probe lost registry/build evidence'
        Assert-Condition (-not $observation.LiveState.ProbeWarning) 'Authenticated remote observation must not pass unsupported Credential to Get-CimInstance'
        Assert-Condition ($fixture.Invoke.Credential -eq $selectedCredential -and $fixture.Invoke.SessionOption.OpenTimeout -eq 5000) 'Live probe lost credentials or timeout'
        Assert-Condition ($fixture.Invoke.ContainsKey('Authentication') -eq $withCredential) 'Live/final validation reader changed implicit authentication'
        if ($withCredential) { Assert-Condition ($fixture.Invoke.Authentication -eq 'Negotiate') 'Live/final validation reader must use Negotiate with credentials' }
        Assert-Condition ([bool]$fixture.Invoke.UseSSL -eq ($transport -ne 'Http')) 'Live probe used the wrong transport'
        Assert-Condition ([bool]$fixture.Invoke.SessionOption.SkipCACheck -eq ($transport -eq 'HttpsSkipCert')) 'Live probe bypassed certificate checks without permission'
      }
    }
    Assert-Condition ($fixture.Starts -eq 0 -and $fixture.Registers -eq 0) 'Healthy source-OS monitor must not be needlessly repaired'
    Assert-Condition ($fixture.TaskReads -eq 0) 'Passive observations must not query Task Scheduler on every poll'
    $fixture.FailJson = $true
    $fallback = Get-RemoteUpgradeObservation -ComputerName 'mock-target' -Transport Http
    Assert-Condition ($fallback.ProducerStatus.RunId -eq 'test-run' -and $fallback.LiveState.ProbeWarning -like '*registry fallback*') 'A missing JSON file must permit an explicitly reported read-only registry fallback without a writer mutex'
    Assert-Condition ($fixture.TaskReads -eq 0) 'Registry fallback must not start target task recovery by itself'
    $fixture.FailJson = $false
    $fixture.CurrentBuild = '20348'; $fixture.Processes = @()
    $observation = Get-RemoteUpgradeObservation -ComputerName 'mock-target' -Transport Http
    Assert-Condition ($fixture.Starts -eq 0 -and $fixture.TaskReads -eq 0) 'A target-build read alone must not start recovery work'
    $observation = Get-RemoteUpgradeObservation -ComputerName 'mock-target' -Transport Http -RefreshMonitor
    Assert-Condition ($fixture.Starts -eq 1 -and $observation.LiveState.MonitorRecovery -like '*immediate*') 'Target build with stale Downlevel status must trigger validation refresh'
    $fixture.TaskState = 'Running'
    Get-RemoteUpgradeObservation -ComputerName 'mock-target' -Transport Http -RefreshMonitor | Out-Null
    Assert-Condition ($fixture.Starts -eq 1) 'Do not create overlapping validation runs'
    $fixture.TaskState = $null
    $observation = Get-RemoteUpgradeObservation -ComputerName 'mock-target' -Transport Http -RefreshMonitor
    Assert-Condition ($fixture.Registers -eq 1 -and $fixture.Starts -eq 2) 'Lost monitor task must be recreated and started'
    Assert-Condition ($fixture.Settings.ExecutionTimeLimit.TotalMinutes -eq 10) 'Recovered monitor must have a bounded execution time'
    $fixture.MissingScript = $true
    $observation = Get-RemoteUpgradeObservation -ComputerName 'mock-target' -Transport Http -RefreshMonitor
    Assert-Condition ($observation.LiveState.MonitorRecoveryError -like '*Monitor script missing*' -and $fixture.Starts -eq 2) 'Failed recovery must be explicit, not success-shaped'
    Assert-Condition ($fixture.Removed -eq 12) 'Every live observation must clean up its job'
    $fixture.MissingScript = $false
    $fixture.Registry | Add-Member -NotePropertyName ArtifactRoot -NotePropertyValue 'E:\Upgrade Data\Artifacts'
    $fixture.Registry.StatusJsonPath = 'E:\Upgrade Data\current.json'
    $observation = Get-RemoteUpgradeObservation -ComputerName 'mock-target' -Transport Http -JsonPath $fixture.Registry.StatusJsonPath -RefreshMonitor
    Assert-Condition ($fixture.LastActionArgument -like '*E:\Upgrade Data\Artifacts\Scripts\Update-UpgradeStatus.ps1*' -and
        $observation.ProducerStatus.StatusJsonPath -eq $fixture.Registry.StatusJsonPath) 'Lost-monitor recovery must honor persisted custom runtime/status paths rather than ProgramData'
    'PASS: live registry/build probing, HTTP/HTTPS identity, missing monitor repair, and no Setup relaunch (mocked)'
}

& {
    foreach ($name in @('Get-RemoteStatusViaCimDcom','Get-RemoteUpgradeObservation')) {
        . (Get-TestFunction $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'] $name)
    }
    function Start-Job {
        param($ScriptBlock, $ArgumentList)
        # Replace remote work with a local sleep; exercise real job deadlines and cleanup.
        Microsoft.PowerShell.Core\Start-Job -ScriptBlock { Start-Sleep -Seconds 30 }
    }
    foreach ($reader in @('Get-RemoteStatusViaCimDcom','Get-RemoteUpgradeObservation')) {
        $beforeJobs = @(Get-Job).Count
        $detail = $null
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $argsForReader = @{ ComputerName = 'unused'; TimeoutSec = 1; ErrorDetail = [ref]$detail }
        if ($reader -eq 'Get-RemoteUpgradeObservation') { $argsForReader['Transport'] = 'Http' }
        $result = & $reader @argsForReader
        $watch.Stop()
        Assert-Condition ($null -eq $result -and $detail -like '*timed out*') "$reader must report a bounded timeout"
        Assert-Condition ($watch.Elapsed.TotalSeconds -lt 8) "$reader blocked past its hard deadline/cleanup allowance"
        Assert-Condition (@(Get-Job).Count -eq $beforeJobs) "$reader leaked its timed-out job"
    }
    'PASS: actual job timeout and cleanup for entire DCOM and live WinRM reads (local sleeps, no network)'
}

& {
    foreach ($name in @('Get-UpgradeStatus','Add-UpgradeObservation')) {
        . (Get-TestFunction $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'] $name)
    }
    $script:ExpectedRunId = 'test-run'; $script:LastProducerStatus = $null; $script:WinRMTransport = 'Http'
    $fixture = @{ WinRM = $true; Observation = $null; File = $null; DCOM = $null; FileReads = 0; DcomReads = 0 }
    function New-Object {
        param($TypeName)
        if ($TypeName -ne 'System.Net.NetworkInformation.Ping') { throw "Unexpected type: $TypeName" }
        $ping = [pscustomobject]@{}
        $ping | Add-Member ScriptMethod Send { param($ComputerName, $Timeout) return [pscustomobject]@{ Status = 'TimedOut' } }
        $ping | Add-Member ScriptMethod Dispose {}
        return $ping
    }
    function Test-RemoteWinRM { param($ComputerName, $Cred, $TimeoutSec) return $fixture.WinRM }
    function Get-RemoteUpgradeObservation { param($ComputerName, $Cred, $Transport, $JsonPath, $ErrorDetail, [switch]$RefreshMonitor) return $fixture.Observation }
    function Read-RemoteFileWithTimeout { param($Path, $TimeoutSec, $ErrorDetail) $fixture.FileReads++; return $fixture.File }
    function Get-RemoteStatusViaCimDcom { param($ComputerName, $Cred, $ErrorDetail) $fixture.DcomReads++; return $fixture.DCOM }
    function Read-RemoteStatusJsonViaWinRM { param($ComputerName, $Cred, $JsonPath, $Transport, $ErrorDetail) return $null }
    function Write-Log { param($Message, $Level) }
    $fresh = [pscustomobject]@{ RunId = 'test-run'; Sequence = 12; Phase = 7; Status = 'Completed'; PercentComplete = 100; StatusUpdatedAtUtc = [DateTimeOffset]::UtcNow.ToString('o') }
    $fixture.Observation = [pscustomobject]@{ ProducerStatus = $fresh; LiveState = [pscustomobject]@{ CurrentBuild = '20348'; SystemSetupInProgress = 0; OOBEInProgress = 0 } }
    $fixture.File = '{"RunId":"test-run","Sequence":10,"Phase":3,"Status":"InProgress","PercentComplete":95,"StatusUpdatedAtUtc":"2026-01-01T00:00:00Z"}'
    $status = Get-UpgradeStatus -ComputerName 'mock-target' -JsonPath 'D:\upgrade_status.json'
    Assert-Condition ($status.PercentComplete -eq 100 -and $status.Source -eq 'WinRM(Status)' -and $fixture.FileReads -eq 1 -and $fixture.DcomReads -eq 0) 'Stale SMB at 95 must not shadow live completion or delay WinRM-only status'
    $fixture.Observation = $null; $fixture.DCOM = $fresh
    $status = Get-UpgradeStatus -ComputerName 'mock-target' -JsonPath 'D:\upgrade_status.json'
    Assert-Condition ($status.Source -eq 'CIM(DCOM)' -and $status.Sequence -eq 12) 'Newer DCOM state must win over stale SMB when live WinRM read fails'
    $fixture.WinRM = $false; $fixture.File = $null; $fixture.DCOM = $null
    $status = Get-UpgradeStatus -ComputerName 'mock-target' -JsonPath 'D:\upgrade_status.json'
    Assert-Condition ($status.Mode -eq 'Offline' -and $null -eq $status.Phase -and $status.Status -eq 'Unknown') 'Loss of all channels must not assert Safe OS or successful completion'
    $script:ExpectedRunId = $null; $script:LastProducerStatus = $null
    'PASS: actual status acquisition prefers live completion, handles blocked SMB, and avoids connectivity-based phase guesses'
}

& {
    foreach ($name in @('Write-LocalStatusMirror','ConvertTo-ProducerStatusRecord')) {
        . (Get-TestFunction $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'] $name)
    }
    function Write-Log { param($Message, $Level) throw "Unexpected mirror error: $Message" }
    $TargetComputer = 'offline-test'
    $script:LocalStatusMirrorPath = Join-Path ([IO.Path]::GetTempPath()) ('UpgradeMirror_' + [guid]::NewGuid().ToString('N') + '.json')
    $script:LastProducerStatus = $null; $script:LastProducerReadAtUtc = $null
    $script:ProducerCacheRecovered = $false; $script:MirrorWriteWarningLogged = $false
    $producer = [pscustomobject]@{
        RunId = 'mirror-run'; Sequence = 10; Phase = 3; Status = 'InProgress'
        PhaseName = 'Downlevel Phase'; PercentComplete = 50
        StatusUpdatedAtUtc = [DateTimeOffset]::UtcNow.AddMinutes(-6).ToString('o')
        SetupPhaseHistory = @([pscustomobject]@{ Phase = 4; PhaseName = 'Safe OS Phase' })
    }
    try {
        Write-LocalStatusMirror -ProducerStatus $producer -ObservationStatus ([pscustomobject]@{ Mode = 'ActivePolling'; HealthWarning = 'stale publisher' })
        $first = Get-Content -LiteralPath $script:LocalStatusMirrorPath -Raw | ConvertFrom-Json
        Assert-Condition ($first.Observer.CacheState -eq 'Fresh' -and $first.Observer.ProducerStatusAgeSeconds -ge 360) 'Mirror must distinguish fresh reads from stale publication'
        Write-LocalStatusMirror -ObservationStatus ([pscustomobject]@{ Mode = 'Offline'; HealthWarning = 'check target' })
        $cached = Get-Content -LiteralPath $script:LocalStatusMirrorPath -Raw | ConvertFrom-Json
        Assert-Condition ($cached.RunId -eq 'mirror-run' -and $cached.Sequence -eq 10 -and $cached.PercentComplete -eq 50 -and $cached.Phase -eq 3) 'Connectivity outage changed producer phase/progress'
        Assert-Condition ($cached.SetupPhaseHistory[0].Phase -eq 4 -and $cached.Observer.CacheState -eq 'CarriedForward' -and $cached.Observer.HealthWarning -eq 'check target') 'Mirror lost phase evidence or observer health'
        Assert-Condition ($cached.Observer.LastProducerReadAtUtc -eq $first.Observer.LastProducerReadAtUtc) 'An offline observation must not refresh producer-read time'
        'PASS: persisted atomic mirror preserves producer state and reports independent status age/health during outages'
    } finally {
        if ([IO.File]::Exists($script:LocalStatusMirrorPath)) { [IO.File]::Delete($script:LocalStatusMirrorPath) }
        $script:LastProducerStatus = $null; $script:LastProducerReadAtUtc = $null
    }
}

& {
    $tree = $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1']
    foreach ($name in @('Get-UpgradeHealthWarning','Get-UpgradeCompletionCheck','Add-UpgradeObservation','Wait-UpgradeCompletion')) {
        . (Get-TestFunction $tree $name)
    }
    $loop = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.WhileStatementAst] -and $_.Condition.Extent.Text -eq '$true'
    } | Select-Object -First 1
    $initialization = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$startTime'
    } | Select-Object -First 1
    Assert-Condition ($null -ne $loop -and $null -ne $initialization) 'Main monitor loop/initialization missing'
    $monitorCode = [scriptblock]::Create($tree.Extent.Text.Substring($initialization.Extent.StartOffset, $loop.Extent.EndOffset - $initialization.Extent.StartOffset))
    $fixture = @{ Queue = [Collections.Generic.Queue[object]]::new(); Messages = @(); Percentages = @(); Sleeps = 0 }
    function Get-UpgradeStatus { param($ComputerName, $Cred, $JsonPath) if (-not $fixture.Queue.Count) { throw 'Fixture exhausted before a terminal decision' }; return $fixture.Queue.Dequeue() }
    function Write-Log { param($Message, $Level, [switch]$LogOnly) if (-not $LogOnly) { $fixture.Messages += $Message } }
    function Write-Progress { param($Activity, $Status, $PercentComplete) }
    function Get-RemoteUpgradeObservation {
        param($ComputerName, $Cred, $Transport, $TimeoutSec, $ErrorDetail)
        $next = Get-UpgradeStatus
        [pscustomobject]@{ ProducerStatus = $next; LiveState = $next.LiveState }
    }
    function Write-LocalStatusMirror { param($ProducerStatus, $ObservationStatus, $ObservationError) if ($ProducerStatus) { $script:LastProducerStatus = $ProducerStatus } }
    function Show-ProgressBar {
        param($PercentComplete, $PhaseName, $Status, $PingOk, $Mode, $Source, $PercentSource, $ProgressSource, $ProgressFreshness, $Stage)
        $fixture.Percentages += $PercentComplete
    }
    function Start-Sleep { param($Seconds, $Milliseconds) $fixture.Sleeps++; if ($fixture.Sleeps -gt 6) { throw 'Monitor failed to reach a bounded terminal decision' } }
    $TargetComputer = 'offline-test'; $StatusJsonPath = 'D:\upgrade_status.json'
    $resumeExisting = $false; $PollIntervalSeconds = 15; $FastPollIntervalSeconds = 5
    $PhaseStallWarningMinutes = 45; $StatusStaleWarningMinutes = 5; $TimeoutMinutes = 180
    $FinalValidationTimeoutSeconds = 60; $script:WinRMTransport = 'Http'
    $script:LastProducerStatus = $null
    $history = @(
        [pscustomobject]@{ Phase = 4; PhaseName = 'Safe OS Phase'; StartedAtUtc = '2026-01-01T10:00:00Z'; Source = 'WindowsSetup.ExecutionLog' },
        [pscustomobject]@{ Phase = 5; PhaseName = 'First Boot Phase'; StartedAtUtc = '2026-01-01T10:00:16Z'; Source = 'WindowsSetup.ExecutionLog' }
    )
    $fixture.Queue.Enqueue([pscustomobject]@{
        RunId = 'loop-run'; Sequence = 10; Phase = 3; PhaseName = 'Downlevel Phase'; Status = 'InProgress'
        PercentComplete = 50; StatusUpdatedAtUtc = [DateTimeOffset]::UtcNow.AddMinutes(-6).ToString('o')
        Mode = 'ActivePolling'; TargetBuild = '20348'
    })
    $fixture.Queue.Enqueue([pscustomobject]@{ Mode = 'Offline'; Status = 'Unknown'; Notes = 'No channel answered' })
    $fixture.Queue.Enqueue([pscustomobject]@{
        RunId = 'loop-run'; Sequence = 10; Phase = 3; PhaseName = 'Downlevel Phase'; Status = 'InProgress'
        PercentComplete = 50; StatusUpdatedAtUtc = [DateTimeOffset]::UtcNow.AddMinutes(-6).ToString('o')
        Mode = 'ActivePolling'; TargetBuild = '20348'
    })
    foreach ($mode in @('Heartbeat','ActivePolling')) {
        $fixture.Queue.Enqueue([pscustomobject]@{
            RunId = 'loop-run'; Sequence = 20; Phase = 7; PhaseName = 'Completed'; Status = 'Completed'
            PercentComplete = 100; StatusUpdatedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
            Mode = $mode; TargetBuild = '20348'; SetupPhaseHistory = $history
            LiveState = $(if ($mode -eq 'ActivePolling') { [pscustomobject]@{ CurrentBuild = '20348'; SystemSetupInProgress = 0; OOBEInProgress = 0 } } else { $null })
        })
    }
    . $monitorCode
    Assert-Condition ($finalOutcome -eq 'Completed' -and $fixture.Queue.Count -eq 0) 'Main loop must wait for live verification, then finish immediately'
    Assert-Condition (($fixture.Percentages -join ',') -eq '50,50,50,100' -and $status.PercentComplete -eq 100) 'Main loop lost cached progress or remained stuck below completion'
    Assert-Condition (@($fixture.Messages | Where-Object { $_ -like '*stale/unavailable*Downlevel*' }).Count -gt 0) 'Console did not report stale publication and its phase'
    Assert-Condition (@($fixture.Messages | Where-Object { $_ -like 'Validating update for a few seconds*' }).Count -eq 1) 'Final verification must show a single clean validation message'
    Assert-Condition (@($fixture.Messages | Where-Object { $_ -like '*Final validation pending*' }).Count -eq 0) 'Retry diagnostics must not clutter the console'
    Assert-Condition (@($fixture.Messages | Where-Object { $_ -like 'Confirmed Setup history: Safe OS Phase*' }).Count -eq 1) 'Missed Safe OS history must be printed exactly once'
    Assert-Condition (@($fixture.Messages | Where-Object { $_ -like 'Confirmed Setup history: First Boot Phase*' }).Count -eq 1) 'Missed First Boot history must be printed exactly once'
    Assert-Condition (@($fixture.Messages | Where-Object { $_ -like '*connectivity outage WAS observed*' }).Count -eq 1 -and
        @($fixture.Messages | Where-Object { $_ -like '*No connectivity outage was sampled*' }).Count -eq 0) 'A cached same-phase reading must not erase the outage before a later phase jump explains it'

    $fixture.Messages = @(); $fixture.Percentages = @(); $fixture.Sleeps = 0; $script:LastProducerStatus = $null
    $fixture.Queue.Enqueue([pscustomobject]@{
        RunId = 'failed-run'; Sequence = 30; Phase = 3; PhaseName = 'Downlevel Phase'
        Status = 'Failed'; PercentComplete = 50; Mode = 'ActivePolling'
        Notes = "Setup interrupted at Downlevel Phase. Kindly check Panther logs."
    })
    . $monitorCode
    Assert-Condition ($finalOutcome -eq 'Failed' -and $fixture.Sleeps -eq 0) 'Main loop must stop immediately on target failure'
    Assert-Condition (@($fixture.Messages | Where-Object { $_ -like '*Status=Failed*Downlevel*Kindly check*' }).Count -eq 1) 'Main loop must report the failure stage and action, not just a frozen percentage'

    $TimeoutMinutes = 0
    . $monitorCode
    Assert-Condition ($finalOutcome -eq 'Timeout') 'Overall deadline must end an unverified run, not claim success'
    $script:ExpectedRunId = $null; $script:LastProducerStatus = $null
    'PASS: actual orchestrator loop reports stale/reset failures, replays missed phases once, verifies completion, and enforces timeout'
}

& {
    $tree = $syntaxTrees['Start-TargetUpgrade.ps1']
    $inventory = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.TryStatementAst] -and
            $_.Body.Extent.Text.Contains('$profileInventory = Get-UpgradeUserProfileInventory')
    } | Select-Object -First 1
    $compatibilityNotice = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.IfStatementAst] -and
            $_.Clauses[0].Item1.Extent.Text -eq '$SkipUserProfileCountCheck'
    } | Select-Object -First 1
    $gate = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.IfStatementAst] -and
            $_.Clauses[0].Item1.Extent.Text -eq '$hardFailures.Count -gt 0'
    } | Select-Object -First 1
    Assert-Condition ($inventory -and $compatibilityNotice -and $gate) 'Profile inventory, compatibility notice or aggregated precheck gate is missing'
    $checkCode = [scriptblock]::Create($tree.Extent.Text.Substring($compatibilityNotice.Extent.StartOffset, $inventory.Extent.EndOffset - $compatibilityNotice.Extent.StartOffset))
    $fixture = @{ Count = 0; FailRead = $false; FailCsv = $false; Reads = 0; State = @{}; Results = @(); Messages = @() }
    $script:LogDir = [IO.Path]::GetTempPath(); $script:RunStamp = 'offline-test'
    function Get-UpgradeUserProfileInventory {
        $fixture.Reads++
        if ($fixture.FailRead) { throw 'Profile inventory access denied' }
        [pscustomobject]@{
            UserProfileCount = $fixture.Count; TotalProfileCount = $fixture.Count + 3
            SpecialProfileCount = 3; LoadedUserProfileCount = 0
            Profiles = @([pscustomobject]@{ SID = 'test-user'; Special = $false })
        }
    }
    function Export-Csv {
        param($LiteralPath, [switch]$NoTypeInformation, $Encoding, $ErrorAction)
        process { if ($fixture.FailCsv) { throw 'Inventory CSV write denied' } }
    }
    function Set-UpgradeRegistryValue { param($Name, $Value, $Type) $fixture.State[$Name] = $Value }
    function Add-PreCheckResult {
        param($Name, $Result, $Detail)
        $fixture.Results += [pscustomobject]$PSBoundParameters
        if ($Result -eq 'FAIL') { $hardFailures.Add($Detail) }
    }
    function Set-Phase { param($Phase, $PhaseName, $Status, $PercentComplete, $ProgressSource, $ProgressFreshness, $Notes) }
    function Write-Log { param($Message, $Level) $fixture.Messages += $Message }
    foreach ($case in @(
        @{ Count = 0; Skip = $false; ReadError = $false; CsvError = $false },
        @{ Count = 24; Skip = $false; ReadError = $false; CsvError = $false },
        @{ Count = 25; Skip = $false; ReadError = $false; CsvError = $false },
        @{ Count = 26; Skip = $false; ReadError = $false; CsvError = $false },
        @{ Count = 1000; Skip = $false; ReadError = $false; CsvError = $false },
        @{ Count = 26; Skip = $true; ReadError = $false; CsvError = $false },
        @{ Count = 25; Skip = $true; ReadError = $false; CsvError = $false },
        @{ Count = 1000; Skip = $true; ReadError = $false; CsvError = $false },
        @{ Count = 26; Skip = $false; ReadError = $false; CsvError = $true },
        @{ Count = 25; Skip = $false; ReadError = $false; CsvError = $true },
        @{ Count = 0; Skip = $false; ReadError = $true; CsvError = $false },
        @{ Count = 0; Skip = $true; ReadError = $true; CsvError = $false }
    )) {
        $fixture.Count = $case.Count; $fixture.FailRead = $case.ReadError; $fixture.FailCsv = $case.CsvError
        $fixture.State = @{}; $fixture.Results = @(); $fixture.Messages = @()
        $hardFailures = [Collections.Generic.List[string]]::new()
        $script:KickoffMutex = New-TestMutex
        $SkipUserProfileCountCheck = $case.Skip
        $SkipOrphanedProfileCheck = $true
        $SkipPendingFileRenameCheck = $true
        $priorReads = $fixture.Reads
        . $checkCode
        Assert-Condition ($fixture.Results.Count -eq 1 -and $fixture.Results[0].Result -eq 'WARN') "Profile inventory must be warning-only: count=$($case.Count), legacy flag=$($case.Skip), read/csv errors=$($case.ReadError)/$($case.CsvError)"
        Assert-Condition (-not $fixture.State.ContainsKey('UserProfileCountLimit') -and -not $fixture.State.ContainsKey('UserProfileCountCheckStatus')) 'Warning-only inventory must not persist a profile gate or limit'
        Assert-Condition ($fixture.Reads -eq $priorReads + 1) 'Inventory must still run with the legacy compatibility switch'
        if (-not $case.ReadError) {
            $expectedWarning = "Detected $($case.Count) user profiles on the target server. Systems with a higher number of user profiles may experience increased upgrade time due to additional profile migration and processing activities during setup."
            Assert-Condition ($fixture.Results[0].Detail.StartsWith($expectedWarning)) 'Profile warning does not match the requested wording and actual count'
            Assert-Condition ($fixture.State.UserProfileCount -eq $case.Count -and $fixture.State.TotalProfileCount -eq $case.Count + 3) 'Warning must use non-special user count while still reporting the total inventory'
            Assert-Condition ($fixture.State.UserProfileInventoryStatus -eq 'Collected') 'Collected profile count must remain available even if CSV creation fails'
        } else {
            Assert-Condition (-not $fixture.State.ContainsKey('UserProfileCount')) 'Unknown profile count must not be published as zero'
            Assert-Condition ($fixture.State.UserProfileInventoryStatus -eq 'Unavailable' -and $fixture.Results[0].Detail -like '*Profile inventory access denied*') 'Inventory errors must remain explicit without blocking'
        }
        $blocked = $false
        try { . ([scriptblock]::Create($gate.Extent.Text)) } catch { $blocked = $true }
        Assert-Condition (-not $blocked -and $hardFailures.Count -eq 0) 'Profile count or inventory warning must not halt the upgrade'
        Assert-Condition (@($fixture.Messages | Where-Object { $_ -like 'UPGRADE BLOCKED:*' }).Count -eq 0) 'Profile counting must not display a blocking banner'
        Assert-Condition (@($fixture.Messages | Where-Object { $_ -like '-SkipUserProfileCountCheck is deprecated*' }).Count -eq [int]$case.Skip) 'Legacy switch must be explicitly reported as unnecessary, not suppress inventory'
        $hardFailures.Add('Independent safety check failed')
        $blocked = $false
        try { . ([scriptblock]::Create($gate.Extent.Text)) } catch { $blocked = $true }
        Assert-Condition $blocked 'Making profile inventory warning-only must not disable other precheck failures'
    }
    'PASS: exact warning for 0/24/25/26/1000 profiles, no count-related blocking, compatibility switch, inventory errors, and independent safety gates'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Get-UpgradePendingRebootState')
    $tree = $syntaxTrees['Start-TargetUpgrade.ps1']
    $check = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.TryStatementAst] -and
            $_.Body.Extent.Text.Contains('$pendingReboot = Get-UpgradePendingRebootState')
    } | Select-Object -First 1
    $fixture = @{ Queue = @('\??\C:\installer.tmp', ''); PendingKey = ''; Result = $null; State = @{} }
    function Test-Path { param($Path, $ErrorAction) return ($Path -eq $fixture.PendingKey) }
    function Get-ItemProperty { param($Path, $ErrorAction) [pscustomobject]@{ PendingFileRenameOperations = $fixture.Queue } }
    function Set-UpgradeRegistryValue { param($Name, $Value, $Type) $fixture.State[$Name] = $Value }
    function Add-PreCheckResult { param($Name, $Result, $Detail) $fixture.Result = [pscustomobject]$PSBoundParameters }
    function Write-Log { param($Message, $Level) }
    $SkipPendingFileRenameCheck = $false
    . ([scriptblock]::Create($check.Extent.Text))
    Assert-Condition ($fixture.Result.Result -eq 'FAIL' -and $fixture.State.PendingFileRenameCheckStatus -eq 'Failed') 'Default rename gate must remain blocking'
    $SkipPendingFileRenameCheck = $true
    . ([scriptblock]::Create($check.Extent.Text))
    Assert-Condition ($fixture.Result.Result -eq 'WARN' -and $fixture.State.PendingFileRenameCheckStatus -eq 'Skipped' -and $fixture.Result.Detail -like '*BYPASSED*') 'Full upgrade precheck must explicitly record the rename-only bypass'
    foreach ($key in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )) {
        $fixture.PendingKey = $key
        . ([scriptblock]::Create($check.Extent.Text))
        Assert-Condition ($fixture.Result.Result -eq 'FAIL' -and $fixture.State.PendingFileRenameCheckStatus -eq 'Skipped') 'CBS/WU must block the full upgrade even with rename bypass'
    }
    'PASS: actual target reboot check preserves CBS/WU blocking and persists an explicit narrow bypass'
}

& {
    $tree = $syntaxTrees['Start-TargetUpgrade.ps1']
    $backupLoop = $tree.Find({
        param($node)
        $node -is [System.Management.Automation.Language.ForEachStatementAst] -and
            $node.Variable.VariablePath.UserPath -eq 'hive'
    }, $true)
    Assert-Condition ($null -ne $backupLoop) 'Registry backup loop missing'
    $fixture = @{ Calls = @(); Logs = @(); FailDefault = $false }
    $regBackupDir = Join-Path ([IO.Path]::GetTempPath()) 'OfflineRegistryBackup'
    function reg.exe {
        param($Verb, $Hive, $Destination, $Overwrite)
        $fixture.Calls += [pscustomobject]@{ Verb = $Verb; Hive = $Hive; Destination = $Destination; Overwrite = $Overwrite }
        $global:LASTEXITCODE = if ($fixture.FailDefault -and $Hive -eq 'HKU\.DEFAULT') { 5 } else { 0 }
    }
    function Write-Log { param($Message, $Level) $fixture.Logs += [pscustomobject]@{ Message = $Message; Level = $Level } }
    . ([scriptblock]::Create($backupLoop.Extent.Text))
    Assert-Condition (($fixture.Calls.Hive -join ',') -eq 'HKLM\SYSTEM,HKLM\SOFTWARE,HKLM\SAM,HKLM\SECURITY,HKU\.DEFAULT') 'Backup must retain existing hives and add exactly HKU\.DEFAULT'
    Assert-Condition ($fixture.Calls[-1].Destination -eq (Join-Path $regBackupDir 'HKU_.DEFAULT.hiv')) 'Default-user hive backup has the wrong output filename'
    Assert-Condition (@($fixture.Calls | Where-Object { $_.Verb -ne 'save' -or $_.Overwrite -ne '/y' }).Count -eq 0) 'Hive backup must only save, never export/restore/delete'
    $fixture.FailDefault = $true; $fixture.Logs = @()
    . ([scriptblock]::Create($backupLoop.Extent.Text))
    Assert-Condition (@($fixture.Logs | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*exit code 5*HKU\.DEFAULT*' }).Count -eq 1) 'Default-user save failure must be explicit'
    Assert-Condition (@($fixture.Logs | Where-Object { $_.Message -like 'Registry hive saved: HKU\.DEFAULT*' }).Count -eq 0) 'A failed default-user save must not be reported as successful'
    $global:LASTEXITCODE = 0

    $dismCalls = @($tree.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Dism.exe'
    }, $true))
    $sfcCalls = @($tree.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'sfc.exe'
    }, $true))
    Assert-Condition ($dismCalls.Count -eq 1 -and $dismCalls[0].Extent.Text -match '/ScanHealth' -and $dismCalls[0].Extent.Text -notmatch '/RestoreHealth') 'Script must not launch a DISM repair'
    Assert-Condition ($sfcCalls.Count -eq 1 -and $dismCalls[0].Extent.StartOffset -lt $sfcCalls[0].Extent.StartOffset) 'Read-only DISM scan must remain before SFC, not a new repair after it'
    'PASS: exact HKU_.DEFAULT.hiv backup, native-command failure reporting, and unchanged DISM-before-SFC scan order'
}

& {
    $tree = $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1']
    foreach ($name in @('Get-UpgradeCompletionCheck','Add-UpgradeObservation','Wait-UpgradeCompletion')) {
        . (Get-TestFunction $tree $name)
    }
    $script:ExpectedRunId = 'validation-run'
    $fixture = @{
        Queue = [Collections.Generic.Queue[object]]::new(); Console = @(); Log = @()
        Calls = @(); Progress = @(); Mirror = $null; RealSleep = $false; Fallback = $null
    }
    function New-ValidationRecord {
        param([string]$Build = '20348', [string]$Status = 'Completed')
        [pscustomobject]@{
            RunId = 'validation-run'; Sequence = 10; Phase = 7; PhaseName = 'Completed'
            Status = $Status; PercentComplete = 100; TargetBuild = '20348'
            Notes = $null
            Mode = 'ActivePolling'; PingOk = $false; WinRmOk = $true
            LiveState = [pscustomobject]@{ CurrentBuild = $Build; SystemSetupInProgress = 0; OOBEInProgress = 0 }
        }
    }
    function Write-Log {
        param($Message, $Level, [switch]$LogOnly)
        $fixture.Log += $Message
        if (-not $LogOnly) { $fixture.Console += [pscustomobject]@{ Message = $Message; Level = $Level } }
    }
    function Write-LocalStatusMirror {
        param($ProducerStatus, $ObservationStatus, $ObservationError)
        if ($ProducerStatus) { $script:LastProducerStatus = $ProducerStatus }
        $fixture.Mirror = [pscustomobject]@{ Observation = $ObservationStatus; Error = $ObservationError }
    }
    function Write-Progress { param($Activity, $Status, $PercentComplete) $fixture.Progress += $Status }
    function Start-Sleep {
        param($Milliseconds)
        if ($fixture.RealSleep) { Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds $Milliseconds }
    }
    function Get-RemoteUpgradeObservation {
        param($ComputerName, $Cred, $Transport, $TimeoutSec, [ref]$ErrorDetail)
        $fixture.Calls += [pscustomobject]$PSBoundParameters
        $response = if ($fixture.Queue.Count) { $fixture.Queue.Dequeue() } else { $fixture.Fallback }
        if ($response -is [string]) { $ErrorDetail.Value = $response; return $null }
        if ($response) { [pscustomobject]@{ ProducerStatus = $response; LiveState = $response.LiveState } }
    }
    function Reset-ValidationFixture {
        $fixture.Queue.Clear(); $fixture.Console = @(); $fixture.Log = @(); $fixture.Calls = @()
        $fixture.Progress = @(); $fixture.Mirror = $null; $fixture.RealSleep = $false; $fixture.Fallback = $null
        $script:LastProducerStatus = $null
    }
    $credential = [pscredential]::new('test-user', (ConvertTo-SecureString 'test-placeholder' -AsPlainText -Force))
    Reset-ValidationFixture
    $result = Wait-UpgradeCompletion -InitialStatus (New-ValidationRecord) -ComputerName 'mock-target' -Transport Http -TargetBuild '20348'
    Assert-Condition ($result.Outcome -eq 'Completed' -and $fixture.Calls.Count -eq 0) 'Already-verified completion must not add an unnecessary delay or probe'
    foreach ($withCredential in @($false, $true)) {
        Reset-ValidationFixture
        $fixture.Queue.Enqueue("Transient live OS query error")
        $fixture.Queue.Enqueue((New-ValidationRecord -Status CompletedWithWarnings))
        $params = @{ InitialStatus = (New-ValidationRecord -Build '17763'); ComputerName = 'mock-target'; Transport = 'Https'; TargetBuild = '20348' }
        if ($withCredential) { $params['Cred'] = $credential }
        $result = Wait-UpgradeCompletion @params
        Assert-Condition ($result.Outcome -eq 'CompletedWithWarnings' -and $fixture.Calls.Count -eq 2) 'Temporary query/build lag must recover and retain validation warnings'
        Assert-Condition ($fixture.Console.Count -eq 1 -and $fixture.Console[0].Message -like 'Validating update for a few seconds*') 'Validation retries must show one informational message, not repeated warnings'
        Assert-Condition (@($fixture.Log | Where-Object { $_ -like '*Transient live OS query error*' }).Count -eq 1) 'Quiet validation must still log diagnostic details'
        Assert-Condition (@($fixture.Progress | Where-Object { $_ -like 'Validating update*' }).Count -gt 0) 'Validation wait must remain visible in the progress UI'
        Assert-Condition ([bool]$fixture.Calls[-1].Cred -eq $withCredential -and $fixture.Calls[-1].Transport -eq 'Https') 'Final retry must preserve authentication and HTTPS'
        Assert-Condition ($fixture.Mirror.Observation.Status -eq 'CompletedWithWarnings') 'Recovered verification must update the status mirror'
    }
    foreach ($failureCase in @('NoResponse','WrongBuild','MissingFlags','WrongRun')) {
        Reset-ValidationFixture
        $fixture.RealSleep = $true
        $initial = New-ValidationRecord
        $initial.LiveState = $null
        $fixture.Fallback = switch ($failureCase) {
            'NoResponse' { 'Timed out querying live OS' }
            'WrongBuild' { New-ValidationRecord -Build '17763' }
            'MissingFlags' { $record = New-ValidationRecord; $record.LiveState.OOBEInProgress = $null; $record }
            'WrongRun' { $record = New-ValidationRecord; $record.RunId = 'unrelated-run'; $record }
        }
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $result = Wait-UpgradeCompletion -InitialStatus $initial -ComputerName 'mock-target' -Transport Http -TargetBuild '20348' -TimeoutSeconds 2
        $watch.Stop()
        Assert-Condition ($result.Outcome -eq 'ValidationFailed' -and $result.Error -like '*success is NOT being assumed*') "$failureCase must end in explicit unverified failure"
        Assert-Condition ($watch.Elapsed.TotalSeconds -lt 4 -and $fixture.Calls.Count -ge 1) "$failureCase did not respect the short verification deadline"
        Assert-Condition ($fixture.Calls[0].TimeoutSec -le 2) 'A single final-verification probe must not exceed the remaining budget'
        Assert-Condition ($fixture.Console.Count -eq 1 -and $fixture.Mirror.Observation.Mode -eq 'ValidationFailed') 'Final validation failure must be persisted without console retry spam'
        Assert-Condition ($script:LastProducerStatus.Status -eq 'Completed') 'Observer validation failure must not rewrite the target producer status'
    }
    Reset-ValidationFixture
    $failed = New-ValidationRecord -Status Failed
    $failed.Phase = 99; $failed.Notes = 'Rollback during verification'
    $fixture.Queue.Enqueue($failed)
    $initial = New-ValidationRecord; $initial.LiveState = $null
    $result = Wait-UpgradeCompletion -InitialStatus $initial -ComputerName 'mock-target' -Transport Http -TargetBuild '20348'
    Assert-Condition ($result.Outcome -eq 'Failed' -and $result.Error -like '*Rollback*') 'A target rollback must override completion during the grace period'
    $script:ExpectedRunId = $null; $script:LastProducerStatus = $null
    'PASS: quiet bounded final validation, immediate/transient success, credentials, incomplete evidence, wrong runs and rollback'
}

& {
    $tree = $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1']
    $summarySwitch = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.SwitchStatementAst] -and $_.Condition.Extent.Text -eq '$finalOutcome'
    } | Select-Object -First 1
    $path = Join-Path ([IO.Path]::GetTempPath()) ('UpgradeValidationExit_' + [guid]::NewGuid().ToString('N') + '.ps1')
    try {
        $preamble = @'
$finalOutcome = 'ValidationFailed'
$finalValidationError = 'Live OS validation remained unavailable; check the target.'
function Write-FinalSummary { param($UpgradeStatus) Write-Output $UpgradeStatus }
function Write-Log { param($Message, $Level) Write-Output "$Level : $Message" }
'@
        [IO.File]::WriteAllText($path, $preamble + [Environment]::NewLine + $summarySwitch.Extent.Text)
        $output = & (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $path
        Assert-Condition ($LASTEXITCODE -eq 3 -and ($output -join ' ') -like '*ERROR*validation unconfirmed*') 'Unverified final validation must print an error and exit 3'
        Assert-Condition (($output -join ' ') -notlike '*Success*') 'Unverified final validation must not print a success summary'
    } finally {
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
    $global:LASTEXITCODE = 0
    'PASS: actual final-summary branch exits 3 with an explicit validation error'
}

& {
    . (Get-TestFunction $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'] 'Write-Log')
    $fixture = @{ Console = @() }
    function Write-Host { param($Object, $ForegroundColor) $fixture.Console += $Object }
    $script:LocalLogFile = Join-Path ([IO.Path]::GetTempPath()) ('UpgradeQuietLog_' + [guid]::NewGuid().ToString('N') + '.log')
    try {
        Write-Log 'Validating update for a few seconds...'
        Write-Log 'Transient verification error retained for diagnostics' -Level WARN -LogOnly
        $lines = @(Get-Content -LiteralPath $script:LocalLogFile)
        Assert-Condition ($fixture.Console.Count -eq 1 -and $lines.Count -eq 2) 'Quiet retry logging must retain file diagnostics without printing another console line'
        Assert-Condition ($lines[1] -like '*[WARN]*Transient verification error*') 'Quiet log lost the warning and its diagnostic text'
    } finally {
        if ([IO.File]::Exists($script:LocalLogFile)) { [IO.File]::Delete($script:LocalLogFile) }
    }
    'PASS: real log writer keeps retry diagnostics on disk without console noise'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Get-UpgradeStatusSnapshot')
    $fixture = @{ History = '[]'; DenyMutex = $false }
    function Get-ItemProperty { param($Path, $ErrorAction) [pscustomobject]@{ SetupPhaseHistory = $fixture.History; Status = 'InProgress' } }
    function New-Object {
        param($TypeName, $ArgumentList)
        if ($fixture.DenyMutex) { throw [UnauthorizedAccessException]::new("Access to the path 'Global\OSUpgradeAutomationStatus' is denied.") }
        New-TestMutex
    }
    function Write-Log { param($Message, $Level) }
    $empty = Get-UpgradeStatusSnapshot
    Assert-Condition ($empty.SetupPhaseHistory.Count -eq 0) 'An empty phase history must serialize as [], not [[]] or a blank phase event'
    $fixture.History = '[[],[{"Phase":4,"PhaseName":"Safe OS Phase","StartedAtUtc":"2026-10-08T10:00:00Z","Source":"WindowsSetup.ExecutionLog"}]]'
    $record = Get-UpgradeStatusSnapshot
    Assert-Condition ($record.SetupPhaseHistory.Count -eq 1 -and $record.SetupPhaseHistory[0].Phase -is [int]) 'Legacy nested histories must become a flat list of actual phase records'
    $fixture.DenyMutex = $true
    $record = Get-UpgradeStatusSnapshot
    Assert-Condition ($record.Status -eq 'InProgress') 'Reading a status snapshot must not open a SYSTEM-owned writer mutex'
    'PASS: reported blank/nested phase history and reader mutex denial regressions'
}

& {
    . (Get-TestFunction $syntaxTrees['Update-UpgradeStatus.ps1'] 'Update-SetupPhaseHistory')
    $state = @{ SetupLaunchTimeUtc = '2026-10-08T09:00:00Z'; SetupPhaseHistory = '[]' }
    $fixture = @{ Revision = 1; Scans = 0; Messages = @() }
    function Get-UpgradeRegistryValue { param($Name, $Default) if ($state.ContainsKey($Name)) { $state[$Name] } else { $Default } }
    function Set-UpgradeRegistryValue { param($Name, $Value, $Type) $state[$Name] = $Value }
    function Test-Path { param($LiteralPath) return $true }
    function Get-Item { param($LiteralPath, $ErrorAction) [pscustomobject]@{ Length = $fixture.Revision; LastWriteTimeUtc = [datetime]'2026-10-08T10:00:00Z' } }
    function Write-Log { param($Message, $Level) $fixture.Messages += $Message }
    function Get-SetupPhaseEvidence {
        param($Paths, $StartedAtUtc)
        $fixture.Scans++
        foreach ($phase in @(3,4,5,6)) {
            [pscustomobject]@{
                Phase = $phase; PhaseName = "Phase $phase"; StartedAtUtc = "2026-10-08T10:0${phase}:00Z"
                Source = 'WindowsSetup.ExecutionLog'; Path = 'test-setupact.log'; Evidence = "Execution phase $phase"
            }
        }
    }
    for ($poll = 0; $poll -lt 8; $poll++) {
        if ($poll % 2 -eq 0) { $fixture.Revision++ }
        $history = @(Update-SetupPhaseHistory)
        Assert-Condition (($history.Phase -join ',') -eq '3,4,5,6') 'Repeated JSON round trips corrupted the Setup phase list'
        $saved = $state.SetupPhaseHistory | ConvertFrom-Json
        Assert-Condition ($saved.Count -eq 4 -and $saved[0].Phase -is [int]) 'Persisted phase history must be a flat array, not nested arrays'
    }
    Assert-Condition ($fixture.Scans -eq 4) 'Unchanged setup logs must not be rescanned'
    Assert-Condition (@($fixture.Messages | Where-Object { $_ -like 'Setup log confirms*' }).Count -eq 4) 'Each real phase must be reported once, never a blank placeholder'
    $state.SetupPhaseHistory = '[[],["damaged legacy entry"]]'
    $history = @(Update-SetupPhaseHistory)
    Assert-Condition (($history.Phase -join ',') -eq '3,4,5,6' -and $fixture.Scans -eq 5) 'Damaged cached history must trigger evidence recovery even if log signatures have not changed'
    $nested = [Collections.ArrayList]::new()
    [void]$nested.Add([Collections.ArrayList]@($history))
    $normalized = @(ConvertFrom-UpgradePhaseHistory -History $nested)
    Assert-Condition (($normalized.Phase -join ',') -eq '3,4,5,6' -and $normalized[0].Phase -is [int]) 'Remoting ArrayList wrappers must also normalize correctly'
    'PASS: phase-history persistence across repeated polls, legacy repair, and remoting collection normalization'
}

& {
    foreach ($name in @('Get-UpgradeStageMetadata','ConvertTo-OverallUpgradePercent','Set-Phase')) {
        . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] $name)
    }
    . (Get-TestFunction $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'] 'Add-UpgradeObservation')
    $state = @{}
    $fixture = @{ Messages = @() }
    function Get-UpgradeRegistryValue { param($Name, $Default) if ($state.ContainsKey($Name)) { $state[$Name] } else { $Default } }
    function Set-UpgradeRegistryValue { param($Name, $Value, $Type) $state[$Name] = $Value }
    function New-Object { param($TypeName, $ArgumentList) New-TestMutex }
    function Write-StatusJson {}
    function Write-Log { param($Message, $Level, [switch]$LogOnly) $fixture.Messages += $Message }
    $previousJsonPath = $script:StatusJson
    $script:StatusJson = Join-Path ([IO.Path]::GetTempPath()) ('UpgradeSequence_' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        $published = [pscustomobject]@{
            RunId = 'current-run'; Sequence = 56; Phase = 3; Status = 'InProgress'
            PercentComplete = 47; PhasePercentComplete = 88
        }
        [IO.File]::WriteAllText($script:StatusJson, ($published | ConvertTo-Json))
        foreach ($targetPhase in @(3,5,7)) {
            $state.Clear()
            $state.RunId = 'current-run'; $state.Sequence = 54; $state.Phase = 3; $state.Status = 'InProgress'
            $state.OverallPercentComplete = 45; $state.PhasePercentComplete = 80
            $newStatus = if ($targetPhase -eq 7) { 'Completed' } else { 'InProgress' }
            $phasePercent = if ($targetPhase -eq 7) { 100 } else { -1 }
            Set-Phase -Phase $targetPhase -PhaseName "Phase $targetPhase" -Status $newStatus -PercentComplete $phasePercent
            Assert-Condition ($state.Sequence -eq 57 -and $state.OverallPercentComplete -ge 47) 'Applied-OS registry rewind must not regress sequence or achieved progress'
            if ($targetPhase -eq 7) { Assert-Condition ($state.Status -eq 'Completed' -and $state.PercentComplete -eq 100) 'Migrated sequence must not prevent completion publication' }
        }
        $state.Clear()
        $state.RunId = 'new-run'; $state.Sequence = 1
        Set-Phase -Phase 1 -PhaseName Prechecks -PercentComplete 0
        Assert-Condition ($state.Sequence -eq 2 -and $state.PercentComplete -eq 0) 'A different run must not inherit an old run sequence or percentage'

        $script:ExpectedRunId = 'current-run'
        $script:LastProducerStatus = @{ RunId = 'current-run'; Sequence = 56; LastObservedBootTimeUtc = '2026-10-08T09:00:00Z' }
        $record = [pscustomobject]@{
            RunId = 'current-run'; Sequence = 54; Phase = 5; Status = 'InProgress'
            LastObservedBootTimeUtc = '2026-10-08T10:00:00Z'
        }
        Assert-Condition ($null -ne (Add-UpgradeObservation -Record $record -Source 'new-boot')) 'A confirmed new boot must not be rejected solely for a migrated sequence'
        $script:LastProducerStatus = @{ RunId = 'current-run'; Sequence = 54; LastObservedBootTimeUtc = '2026-10-08T10:00:00Z' }
        $record.Sequence = 56; $record.LastObservedBootTimeUtc = '2026-10-08T09:00:00Z'
        Assert-Condition ($null -eq (Add-UpgradeObservation -Record $record -Source 'old-file')) 'An older-boot snapshot must not replace a new-boot reading even with a higher sequence'
        $record.Sequence = 53; $record.LastObservedBootTimeUtc = '2026-10-08T10:00:00Z'
        Assert-Condition ($null -eq (Add-UpgradeObservation -Record $record -Source 'same-boot-stale')) 'Genuinely stale same-boot sequences must still be rejected'
        'PASS: reproduced 56-to-54 registry rewind, durable publisher reconciliation, and boot-aware stale-reader rejection'
    } finally {
        if ([IO.File]::Exists($script:StatusJson)) { [IO.File]::Delete($script:StatusJson) }
        $script:StatusJson = $previousJsonPath
        $script:ExpectedRunId = $null; $script:LastProducerStatus = $null
    }
}

& {
    foreach ($name in @('Get-UpgradeStatus','Add-UpgradeObservation')) {
        . (Get-TestFunction $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'] $name)
    }
    $fixture = @{ Raw = $null; LiveReads = 0; RefreshRequests = 0; DcomReads = 0; FailLive = $false; Warnings = 0 }
    $record = [pscustomobject]@{
        RunId = 'passive-run'; Sequence = 10; Phase = 3; PhaseName = 'Downlevel Phase'; Status = 'InProgress'
        PercentComplete = 47; StatusUpdatedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
    }
    $fixture.Raw = $record | ConvertTo-Json
    $script:ExpectedRunId = 'passive-run'; $script:LastProducerStatus = $null
    $script:LastMonitorRefreshAtUtc = [DateTimeOffset]::MinValue; $script:WinRMTransport = 'Http'
    $script:LiveReadFailureLogged = $false
    function New-Object {
        param($TypeName)
        $ping = [pscustomobject]@{}
        $ping | Add-Member ScriptMethod Send { param($ComputerName, $Timeout) [pscustomobject]@{ Status = 'TimedOut' } }
        $ping | Add-Member ScriptMethod Dispose {}
        return $ping
    }
    function Test-RemoteWinRM { param($ComputerName, $Cred, $TimeoutSec) return $true }
    function Read-RemoteFileWithTimeout { param($Path, $TimeoutSec, $ErrorDetail) Assert-Condition ($TimeoutSec -ge 5) 'SMB deadline must allow process startup'; return $fixture.Raw }
    function Get-RemoteUpgradeObservation {
        param($ComputerName, $Cred, $Transport, $JsonPath, [switch]$RefreshMonitor, [ref]$ErrorDetail)
        $fixture.LiveReads++
        if ($RefreshMonitor) { $fixture.RefreshRequests++ }
        if ($fixture.FailLive) { $ErrorDetail.Value = 'WSMan could not launch a host process'; return $null }
        [pscustomobject]@{ ProducerStatus = $record; LiveState = [pscustomobject]@{ CurrentBuild = '17763' } }
    }
    function Get-RemoteStatusViaCimDcom { param($ComputerName, $Cred, $ErrorDetail) $fixture.DcomReads++; return $null }
    function Write-Log { param($Message, $Level, [switch]$LogOnly) if ($Level -eq 'WARN' -and -not $LogOnly) { $fixture.Warnings++ } }
    for ($poll = 0; $poll -lt 10; $poll++) {
        $status = Get-UpgradeStatus -ComputerName 'mock-target' -JsonPath 'D:\upgrade_status.json'
        Assert-Condition ($status.Source -like 'File(*' -and $status.PercentComplete -eq 47) 'Fresh published status should use the passive file reader'
    }
    Assert-Condition ($fixture.LiveReads -eq 0 -and $fixture.DcomReads -eq 0 -and $fixture.RefreshRequests -eq 0) 'Healthy SMB polling must not open extra target shells or query/repair tasks'
    $fixture.Raw = $null; $script:LastProducerStatus = $record
    Get-UpgradeStatus -ComputerName 'mock-target' -JsonPath 'D:\upgrade_status.json' | Out-Null
    Assert-Condition ($fixture.LiveReads -eq 1 -and $fixture.RefreshRequests -eq 0) 'Blocked SMB must need only one WinRM read, with no task repair while status is fresh'
    $record.StatusUpdatedAtUtc = [DateTimeOffset]::UtcNow.AddMinutes(-3).ToString('o')
    for ($poll = 0; $poll -lt 3; $poll++) { Get-UpgradeStatus -ComputerName 'mock-target' -JsonPath 'D:\upgrade_status.json' | Out-Null }
    Assert-Condition ($fixture.RefreshRequests -eq 1) 'Stale-monitor refresh must be rate-limited, not started every poll'
    $fixture.FailLive = $true
    $fixture.Raw = $record | ConvertTo-Json
    for ($poll = 0; $poll -lt 3; $poll++) { Get-UpgradeStatus -ComputerName 'mock-target' -JsonPath 'D:\upgrade_status.json' | Out-Null }
    Assert-Condition ($fixture.Warnings -eq 1) 'Repeated WinRM payload failures must remain logged without repeating console warnings'
    $script:ExpectedRunId = $null; $script:LastProducerStatus = $null
    'PASS: reduced remote work on healthy polls, single WinRM fallback, throttled recovery, and non-spamming diagnostics'
}

& {
    $helperPath = Join-Path $projectRoot 'ServerB-Target\OSUpgradeStatus.ps1'
    $prefix = Join-Path ([IO.Path]::GetTempPath()) ('UpgradeAtomic_' + [guid]::NewGuid().ToString('N'))
    $path = "$prefix.json"
    $retrySignal = "$prefix.retry"
    $job = $null
    $reader = $null
    try {
        Write-UpgradeJsonFile -Path $path -Json '{"Sequence":1}'
        $reader = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $job = Start-Job -ScriptBlock {
            param($helperPath, $path, $retrySignal)
            $ErrorActionPreference = 'Stop'
            . $helperPath
            function Start-Sleep {
                param($Milliseconds)
                [IO.File]::WriteAllText($retrySignal, 'replacement retry')
                Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds $Milliseconds
            }
            Write-UpgradeJsonFile -Path $path -Json '{"Sequence":2}'
            'published'
        } -ArgumentList $helperPath, $path, $retrySignal
        $deadline = [datetime]::UtcNow.AddSeconds(15)
        while (-not [IO.File]::Exists($retrySignal) -and [datetime]::UtcNow -lt $deadline -and $job.State -eq 'Running') {
            Start-Sleep -Milliseconds 10
        }
        $reader.Dispose(); $reader = $null
        Assert-Condition ([IO.File]::Exists($retrySignal)) 'The real open-reader replacement conflict was not retried'
        if (-not (Wait-Job -Job $job -Timeout 10)) { throw 'Atomic publication did not finish after the reader released its handle' }
        $result = Receive-Job -Job $job -ErrorAction Stop
        Assert-Condition ($result -eq 'published' -and (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).Sequence -eq 2) 'Atomic replace failed to recover without deleting the existing status'
        Assert-Condition (@(Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($path)) -Filter ([IO.Path]::GetFileName($path) + '.*.tmp')).Count -eq 0) 'Atomic writer leaked a temporary file'
        'PASS: real Windows file-sharing conflict retries and preserves atomic JSON replacement without Move-Item overwrite fallback'
    } finally {
        if ($reader) { $reader.Dispose() }
        if ($job) { Stop-Job -Job $job -ErrorAction SilentlyContinue; Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
        foreach ($temporaryFile in @($path, $retrySignal)) {
            if ([IO.File]::Exists($temporaryFile)) { [IO.File]::Delete($temporaryFile) }
        }
    }
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Resolve-UpgradeTargetPaths')
    $paths = Resolve-UpgradeTargetPaths
    Assert-Condition ($paths.BackupRoot -eq 'D:\UpgradeBackup' -and $paths.StatusJsonPath -eq 'D:\upgrade_status.json') 'Unspecified storage must preserve legacy defaults'
    Assert-Condition ($paths.ArtifactRoot -eq (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'OSUpgradeAutomation')) 'Default persistent artifacts must follow target ProgramData'
    $paths = Resolve-UpgradeTargetPaths -TargetDataRoot 'E:\Upgrade Data' -RemoteStagingPath 'E:\Stage Files'
    Assert-Condition ($paths.ArtifactRoot -eq 'E:\Upgrade Data\Artifacts' -and $paths.BackupRoot -eq 'E:\Upgrade Data\Backup' -and $paths.StatusJsonPath -eq 'E:\Upgrade Data\upgrade_status.json' -and $paths.RemoteStagingPath -eq 'E:\Stage Files') 'One target root must relocate every automation-owned output while staging remains independent'
    $paths = Resolve-UpgradeTargetPaths -TargetDataRoot 'E:\Upgrade Data' -BackupRoot 'F:\Protected Backup' -StatusJsonPath 'G:\Status Files\current.json'
    Assert-Condition ($paths.BackupRoot -eq 'F:\Protected Backup' -and $paths.StatusJsonPath -eq 'G:\Status Files\current.json') 'Explicit backup/status overrides must take precedence over root defaults'
    foreach ($case in @(
        @{ TargetDataRoot = 'E:\' },
        @{ TargetDataRoot = '..\Upgrade' },
        @{ TargetDataRoot = '\\server\share\Upgrade' },
        @{ TargetDataRoot = 'E:\Upgrade*' },
        @{ TargetDataRoot = 'E:\Bad"Path' },
        @{ TargetDataRoot = 'E:\%TEMP%\Upgrade' },
        @{ TargetDataRoot = 'E:\Upgrade:stream' },
        @{ TargetDataRoot = 'E:\NUL\Upgrade' },
        @{ TargetDataRoot = 'E:\Trailing.\Upgrade' },
        @{ TargetDataRoot = 'E:\Upgrade'; BackupRoot = 'E:\Upgrade\Artifacts\Backup' },
        @{ TargetDataRoot = 'E:\Upgrade'; RemoteStagingPath = 'E:\Upgrade\Artifacts' },
        @{ TargetDataRoot = 'E:\Upgrade'; RemoteStagingPath = 'E:\Upgrade' },
        @{ TargetDataRoot = 'E:\Upgrade'; StatusJsonPath = 'E:\Upgrade\Artifacts\Scripts\Update-UpgradeStatus.ps1' },
        @{ TargetDataRoot = 'E:\Upgrade'; StatusJsonPath = 'E:\Stage\status.json'; RemoteStagingPath = 'E:\Stage' },
        @{ TargetDataRoot = 'E:\Upgrade'; StatusJsonPath = 'E:\Status\' },
        @{ BackupRoot = "$env:SystemDrive\UnsafeBackup" }
    )) {
        $blocked = $false
        try { Resolve-UpgradeTargetPaths @case | Out-Null } catch { $blocked = $true }
        Assert-Condition $blocked "Unsafe or conflicting target path was accepted: $($case | ConvertTo-Json -Compress)"
    }
    $fixture = @{ Missing = 'D:\'; Mapped = '' }
    function Test-Path { param($LiteralPath, $PathType, $ErrorAction) return ($LiteralPath -ne $fixture.Missing) }
    function Get-PSDrive { param($Name, $PSProvider, $ErrorAction) [pscustomobject]@{ DisplayRoot = $fixture.Mapped } }
    $paths = Resolve-UpgradeTargetPaths -TargetDataRoot 'E:\Upgrade' -RemoteStagingPath 'C:\Temp\Stage' -CheckDrives
    Assert-Condition ($paths.StatusJsonPath -like 'E:\*') 'Missing D drive must not be required when a complete custom target root is provided'
    $blocked = $false
    try { Resolve-UpgradeTargetPaths -CheckDrives | Out-Null } catch { $blocked = $_.Exception.Message -like "*Target drive 'D:\' is unavailable*" }
    Assert-Condition $blocked 'An unavailable default drive must fail before expensive prechecks/backup instead of silently publishing elsewhere'
    $fixture.Mapped = '\\fileserver\share'
    $blocked = $false
    try { Resolve-UpgradeTargetPaths -TargetDataRoot 'E:\Upgrade' -CheckDrives | Out-Null } catch { $blocked = $_.Exception.Message -like '*Mapped network drive*' }
    Assert-Condition $blocked 'User-session mapped output drives must not be offered to SYSTEM tasks'
    'PASS: default/custom storage layout, explicit overrides, unavailable drives, unsafe paths, overlap and mapped-drive rejection'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Initialize-UpgradeOutputDirectory')
    $root = Join-Path ([IO.Path]::GetTempPath()) ('UpgradeWriteProbe_' + [guid]::NewGuid().ToString('N'))
    try {
        Initialize-UpgradeOutputDirectory -Path (Join-Path $root 'Logs')
        Assert-Condition ([IO.Directory]::Exists((Join-Path $root 'Logs'))) 'Output preflight must create the selected directory'
        Assert-Condition (@(Get-ChildItem -LiteralPath (Join-Path $root 'Logs') -Force).Count -eq 0) 'Output preflight must clean its access-probe file'
        $file = Join-Path $root 'existing-file'
        [IO.File]::WriteAllText($file, 'do not overwrite')
        $blocked = $false
        try { Initialize-UpgradeOutputDirectory -Path $file } catch { $blocked = $true }
        Assert-Condition ($blocked -and [IO.File]::ReadAllText($file) -eq 'do not overwrite') 'Invalid/unwritable output locations must fail without overwriting existing data'
    } finally {
        if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root, $true) }
    }
    'PASS: real output-directory write verification and probe cleanup (temporary files only)'
}

& {
    $tree = $syntaxTrees['Start-TargetUpgrade.ps1']
    $dirtyCheck = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.IfStatementAst] -and
            $_.Clauses[0].Item1.Extent.Text -eq '$SkipDirtyBitCheck'
    } | Select-Object -First 1
    Assert-Condition ($null -ne $dirtyCheck) 'Explicit dirty-bit bypass is missing'
    $fixture = @{ Queries = 0; State = @{}; Result = $null; Dirty = $false; Error = $false }
    function Get-UpgradeDiskDirtyState {
        $fixture.Queries++
        if ($fixture.Error) { throw 'Volume query denied' }
        [pscustomobject]@{ Volume = 'C:'; IsDirty = $fixture.Dirty; Output = 'test dirty-bit evidence' }
    }
    function Set-UpgradeRegistryValue { param($Name, $Value, $Type) $fixture.State[$Name] = $Value }
    function Add-PreCheckResult { param($Name, $Result, $Detail) $fixture.Result = [pscustomobject]$PSBoundParameters }
    foreach ($skip in @($false, $true)) {
        foreach ($case in @('Clean','Dirty','Unknown')) {
            $fixture.Dirty = $case -eq 'Dirty'; $fixture.Error = $case -eq 'Unknown'
            $before = $fixture.Queries; $SkipDirtyBitCheck = $skip
            . ([scriptblock]::Create($dirtyCheck.Extent.Text))
            if ($skip) {
                Assert-Condition ($fixture.Queries -eq $before -and $fixture.Result.Result -eq 'WARN' -and $fixture.State.DirtyBitCheckStatus -eq 'Skipped') 'Dirty-bit override must perform no volume query and explicitly report WARN/Skipped'
            } else {
                $expected = if ($case -eq 'Clean') { 'PASS' } else { 'FAIL' }
                Assert-Condition ($fixture.Queries -eq $before + 1 -and $fixture.Result.Result -eq $expected) 'Default dirty-bit checks must still block dirty and unknown volumes'
            }
        }
    }
    'PASS: explicit default-off dirty-bit bypass with no query/repair and unchanged clean/dirty/unknown gates'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Get-UpgradeVMwareToolsState')
    $fixture = @{ VMware = $true; Installed = $true; Raw = '12.4.5.23787635'; RegistryVersion = ''; Service = 'Running'; Exit = 0; HasExecutable = $true; Results = @(); State = @{}; Warnings = @() }
    $minimum = '12.0.0'
    function Get-CimInstance {
        param($ClassName, $OperationTimeoutSec, $ErrorAction)
        [pscustomobject]@{ Manufacturer = $(if ($fixture.VMware) { 'VMware, Inc.' } else { 'Microsoft Corporation' }); Model = 'Virtual Machine' }
    }
    function Test-Path { param($LiteralPath, $ErrorAction) if ($LiteralPath -like '*.exe') { return $fixture.HasExecutable }; return $fixture.Installed }
    function Get-ItemProperty { param($LiteralPath, $ErrorAction) [pscustomobject]@{ InstallPath = 'C:\VMware Tools'; Version = $fixture.RegistryVersion } }
    function Join-Path { param($Path, $ChildPath) return 'VMwareToolboxCmd.exe' }
    function VMwareToolboxCmd.exe { param([switch]$v) $global:LASTEXITCODE = $fixture.Exit; return $fixture.Raw }
    function Get-Service { param($Name, $ErrorAction) if ($fixture.Service) { [pscustomobject]@{ Status = $fixture.Service } } }
    function Write-Log { param($Message, $Level) if ($Level -eq 'WARN') { $fixture.Warnings += $Message } }
    function Set-UpgradeRegistryValue { param($Name, $Value, $Type) $fixture.State[$Name] = $Value }
    function Add-PreCheckResult { param($Name, $Result, $Detail) $fixture.Results += [pscustomobject]$PSBoundParameters }
    $check = $syntaxTrees['Start-TargetUpgrade.ps1'].EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.TryStatementAst] -and
            $_.Body.Extent.Text.Contains('$tools = Get-UpgradeVMwareToolsState')
    } | Select-Object -First 1
    $MinVMwareToolsVersion = $minimum
    foreach ($case in @(
        @{ VMware = $true; Installed = $true; Raw = '12.4.5.23787635'; Service = 'Running'; Result = 'WARN'; Version = '12.4.5.23787635' },
        @{ VMware = $true; Installed = $true; Raw = '11.3.0'; Service = 'Running'; Result = 'FAIL'; Version = '11.3.0' },
        @{ VMware = $true; Installed = $true; Raw = '12.4.5'; Service = 'Stopped'; Result = 'FAIL'; Version = '12.4.5' },
        @{ VMware = $true; Installed = $true; Raw = 'unparseable'; Service = 'Running'; Result = 'FAIL'; Version = 'Unknown' },
        @{ VMware = $true; Installed = $false; Raw = ''; Service = ''; Result = 'FAIL'; Version = 'NotInstalled' },
        @{ VMware = $false; Installed = $false; Raw = ''; Service = ''; Result = 'PASS'; Version = 'NotInstalled' },
        @{ VMware = $false; Installed = $true; Raw = '12.4.5'; Service = 'Running'; Result = 'WARN'; Version = '12.4.5' }
    )) {
        foreach ($name in @('VMware','Installed','Raw','Service')) { $fixture[$name] = $case[$name] }
        $fixture.Results = @(); $fixture.Warnings = @()
        . ([scriptblock]::Create($check.Extent.Text))
        Assert-Condition ($fixture.Results.Count -eq 1 -and $fixture.Results[0].Result -eq $case.Result -and $fixture.State.VMwareToolsVersion -eq $case.Version) "VMware gate/version regression: $($case | ConvertTo-Json -Compress)"
        if ($case.Installed) {
            Assert-Condition (@($fixture.Warnings | Where-Object { $_ -like "VMware Tools detected: version=$($case.Version)*" }).Count -eq 1) 'Installed VMware Tools must always produce a visible version warning'
        }
    }
    $fixture.VMware = $true; $fixture.Installed = $true; $fixture.RegistryVersion = '12.4.5'; $fixture.HasExecutable = $false
    Assert-Condition (Get-UpgradeVMwareToolsState -MinimumVersion $minimum).MeetsMinimum 'Registry version fallback must preserve known installed version when CLI is absent'
    $fixture.RegistryVersion = ''; $fixture.HasExecutable = $true; $fixture.Exit = 5
    Assert-Condition (-not (Get-UpgradeVMwareToolsState -MinimumVersion $minimum).MeetsMinimum) 'Native version-query failure must not report a passing VMware gate'
    $global:LASTEXITCODE = 0
    'PASS: VMware version warnings, registry fallback, non-VMware leftovers, and preserved minimum/service blockers'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Get-UpgradeArtifactRoot')
    $fixture = @{ Root = 'E:\Upgrade Data\Artifacts'; Backup = 'E:\Upgrade Data\Backup'; StatusPath = 'E:\Upgrade Data\upgrade_status.json'; State = 'Completed'; Reparse = $false; Removed = @(); Unregistered = @() }
    function Get-ItemProperty {
        param($Path, $Name, $ErrorAction)
        [pscustomobject]@{ ArtifactRoot = $fixture.Root; BackupRoot = $fixture.Backup; StatusJsonPath = $fixture.StatusPath; Status = $fixture.State }
    }
    function Test-Path { param($Path, $LiteralPath) return $true }
    function Get-Item { param($LiteralPath, [switch]$Force, $ErrorAction) [pscustomobject]@{ Attributes = $(if ($fixture.Reparse) { [IO.FileAttributes]::ReparsePoint } else { [IO.FileAttributes]::Directory }) } }
    function Remove-Item { param($Path, [switch]$Recurse, [switch]$Force, $ErrorAction) $fixture.Removed += $Path }
    function Unregister-ScheduledTask { param($TaskName, $Confirm, $ErrorAction) $fixture.Unregistered += $TaskName }
    $cleanup = Join-Path $projectRoot 'ServerB-Target\Remove-UpgradeArtifacts.ps1'
    & $cleanup | Out-Null
    Assert-Condition ($fixture.Removed -contains $fixture.Root -and $fixture.Removed -contains $fixture.StatusPath) 'Cleanup must use persisted custom artifact/status paths'
    Assert-Condition ($fixture.Removed -notcontains $fixture.Backup -and $fixture.Unregistered.Count -eq 4) 'Cleanup must preserve backups and remove the four known tasks'
    foreach ($case in @('Active','Unknown','Reparse','BackupOverlap','BroadRoot')) {
        $fixture.Removed = @(); $fixture.Unregistered = @()
        $fixture.State = 'Completed'; $fixture.Root = 'E:\Upgrade Data\Artifacts'; $fixture.Backup = 'E:\Upgrade Data\Backup'; $fixture.Reparse = $false
        switch ($case) {
            'Active' { $fixture.State = 'InProgress' }
            'Unknown' { $fixture.State = $null }
            'Reparse' { $fixture.Reparse = $true }
            'BackupOverlap' { $fixture.Backup = 'E:\Upgrade Data\Artifacts\Backup' }
            'BroadRoot' { $fixture.Root = 'E:\' }
        }
        try { & $cleanup | Out-Null } catch {}
        Assert-Condition ($fixture.Removed.Count -eq 0) "Cleanup must not delete files for $case configuration"
    }
    'PASS: custom cleanup paths, terminal gating, preserved backups, and broad/redirected/overlapping-path refusal (all removals mocked)'
}

& {
    $root = Join-Path ([IO.Path]::GetTempPath()) ("Upgrade Hooks O'Brien & " + [guid]::NewGuid().ToString('N'))
    $artifacts = Join-Path $root 'Artifacts'
    $scripts = Join-Path $artifacts 'Scripts'
    $fixture = @{ ArtifactRoot = $artifacts; StatusJsonPath = (Join-Path $root 'status.json') }
    try {
        [IO.Directory]::CreateDirectory($scripts) | Out-Null
        $probe = @'
param([string]$CompletionHook)
[pscustomobject]@{ Hook = $CompletionHook; ScriptPath = $PSCommandPath }
'@
        [IO.File]::WriteAllText((Join-Path $scripts 'Update-UpgradeStatus.ps1'), $probe)
        function Get-ItemProperty { param($Path, $LiteralPath, $Name, $ErrorAction) [pscustomobject]$fixture }
        function Test-Path {
            param($Path, $LiteralPath, $ErrorAction)
            $candidate = if ($LiteralPath) { $LiteralPath } else { $Path }
            if ($candidate -eq 'HKLM:\SOFTWARE\OSUpgradeAutomation') { return $true }
            Microsoft.PowerShell.Management\Test-Path -LiteralPath $candidate -ErrorAction Stop
        }
        foreach ($hook in @(@{ File = 'setupcomplete.cmd'; Name = 'OOBE' }, @{ File = 'setuprollback.cmd'; Name = 'Rollback' })) {
            $lines = @(Get-Content -LiteralPath (Join-Path $projectRoot ('ServerB-Target\' + $hook.File)))
            $command = $lines | Where-Object { $_ -like 'powershell.exe *' }
            $scriptText = $command.Substring($command.IndexOf('-Command "') + 10).TrimEnd('"')
            $result = & ([scriptblock]::Create($scriptText))
            Assert-Condition ($result.Hook -eq $hook.Name -and $result.ScriptPath -eq (Join-Path $scripts 'Update-UpgradeStatus.ps1')) 'Setup hooks must resolve persisted storage safely, including spaces, apostrophes and ampersands'
            Assert-Condition ($lines -contains 'exit /b %errorlevel%') 'Hook failures must propagate instead of returning success'
        }
        $tree = $syntaxTrees['Update-UpgradeStatus.ps1']
        $logFunction = $tree.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-Log' }, $true)
        $hookIf = $tree.EndBlock.Statements | Where-Object {
            $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$CompletionHook'
        } | Select-Object -First 1
        $bootstrap = [scriptblock]::Create('param([string]$BootstrapScriptDirectory)' + [Environment]::NewLine +
            '$PSScriptRoot = $BootstrapScriptDirectory' + [Environment]::NewLine +
            $tree.Extent.Text.Substring($tree.ParamBlock.Extent.EndOffset, $logFunction.Extent.EndOffset - $tree.ParamBlock.Extent.EndOffset) +
            [Environment]::NewLine + $hookIf.Extent.Text)
        foreach ($name in @('OOBE','Rollback')) {
            $CompletionHook = $name
            . $bootstrap -BootstrapScriptDirectory (Join-Path $projectRoot 'ServerB-Target')
            $markerName = if ($name -eq 'OOBE') { 'postoobe.marker' } else { 'rollback.marker' }
            Assert-Condition ([IO.File]::Exists((Join-Path $artifacts $markerName))) 'Real monitor bootstrap must write hook evidence beneath the selected artifact root'
            Assert-Condition ($script:StatusJson -eq $fixture.StatusJsonPath -and $script:LogFile -eq (Join-Path $artifacts 'Logs\Update-UpgradeStatus.log')) 'Monitor log/status bootstrap must not fall back to hardcoded drives'
        }
    } finally {
        if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root, $true) }
    }
    'PASS: both Setup hook commands and actual monitor bootstrap honor custom artifact roots and preserve marker/log placement'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'ConvertTo-OverallUpgradePercent')
    $prechecks = @(1..16 | ForEach-Object {
        ConvertTo-OverallUpgradePercent -Phase 1 -StageNumber 1 -StagePercentComplete ([int](100.0 * $_ / 16))
    })
    $backups = @(1..8 | ForEach-Object {
        ConvertTo-OverallUpgradePercent -Phase 2 -StageNumber 2 -StagePercentComplete ([int](100.0 * $_ / 8))
    })
    Assert-Condition (($prechecks -join ',') -eq '0,1,1,2,3,3,4,5,5,6,6,7,8,8,9,10') 'Published precheck percentage table differs from actual rounding'
    Assert-Condition (($backups -join ',') -eq '11,13,15,17,19,21,23,25') 'Published backup percentage table differs from actual rounding'
    foreach ($case in @(@{ Phase = 3; Start = 25; End = 50 }, @{ Phase = 4; Start = 50; End = 70 }, @{ Phase = 5; Start = 70; End = 85 }, @{ Phase = 6; Start = 85; End = 95 }, @{ Phase = 7; Start = 95; End = 99 })) {
        Assert-Condition ((ConvertTo-OverallUpgradePercent -Phase $case.Phase -StageNumber 3 -StagePercentComplete 0) -eq $case.Start -and
            (ConvertTo-OverallUpgradePercent -Phase $case.Phase -StageNumber 3 -StagePercentComplete 100) -eq $case.End) 'Documented phase endpoints differ from the actual workflow mapping'
    }
    'PASS: exact task-count percentages and Setup/validation range endpoints'
}

& {
    $tree = $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1']
    . (Get-TestFunction $tree 'Get-WinRMSessionParams')
    . (Get-TestFunction $tree 'Read-RemoteStatusJsonViaWinRM')
    . (Get-TestFunction $tree 'Get-RemoteUpgradeObservation')
    $fixture = @{ Connections = @() }
    function New-PSSessionOption {
        param($OpenTimeout, $OperationTimeout, [switch]$SkipCACheck, [switch]$SkipCNCheck, [switch]$SkipRevocationCheck)
        [pscustomobject]$PSBoundParameters
    }
    function Invoke-Command {
        param($ComputerName, $Credential, $Authentication, [switch]$UseSSL, $Port, $SessionOption, $ScriptBlock, $ArgumentList, $ErrorAction)
        $fixture.Connections += [pscustomobject]$PSBoundParameters
        if ($ScriptBlock.ToString().Contains('$basePath')) {
            return [pscustomobject]@{
                ProducerStatus = [pscustomobject]@{ RunId = 'auth-test'; Phase = 7; Status = 'Completed' }
                LiveState = [pscustomobject]@{ CurrentBuild = '20348'; SystemSetupInProgress = 0; OOBEInProgress = 0 }
            }
        }
        return '{"RunId":"auth-test","Phase":3,"PercentComplete":50}'
    }
    function Start-Job { param($ScriptBlock, [object[]]$ArgumentList) [pscustomobject]@{ Output = (& $ScriptBlock @ArgumentList) } }
    function Wait-Job { param($Job, $Timeout) return $Job }
    function Receive-Job { param($Job, $ErrorVariable, $ErrorAction) return $Job.Output }
    function Stop-Job { param($Job, $ErrorAction) }
    function Remove-Job { param($Job, [switch]$Force, $ErrorAction) }
    foreach ($account in @('', 'CONTOSO\UpgradeAdmin', 'TARGET01\UpgradeAdmin')) {
        $Credential = if ($account) { [pscredential]::new($account, (ConvertTo-SecureString 'test-placeholder' -AsPlainText -Force)) } else { $null }
        foreach ($transport in @('Http','Https','HttpsSkipCert')) {
            $TargetComputer = 'target01.contoso.test'
            $script:WinRMTransport = $transport
            $parameters = Get-WinRMSessionParams
            Assert-Condition ($parameters.Credential -eq $Credential -and [bool]$parameters.Authentication -eq [bool]$Credential) 'Domain and target-local credentials must remain unchanged in the staging-session builder'
            $json = Read-RemoteStatusJsonViaWinRM -ComputerName $TargetComputer -Cred $Credential -JsonPath 'E:\Upgrade Data\current.json' -Transport $transport
            $observation = Get-RemoteUpgradeObservation -ComputerName $TargetComputer -Cred $Credential -JsonPath 'E:\Upgrade Data\current.json' -Transport $transport
            Assert-Condition (($json | ConvertFrom-Json).Phase -eq 3 -and $observation.LiveState.CurrentBuild -eq '20348') 'Both account modes must support status and final OS-state reads in the mocked endpoint'
            foreach ($connection in @($fixture.Connections | Select-Object -Last 2)) {
                Assert-Condition ($connection.Credential -eq $Credential) 'A domain/local credential must not be rewritten or silently replaced by the orchestrator account'
                Assert-Condition ([bool]$connection.Authentication -eq [bool]$Credential) 'Implicit current-user authentication must remain unchanged'
                if ($Credential) { Assert-Condition ($connection.Authentication -eq 'Negotiate') 'Explicit domain/local accounts must use Negotiate consistently' }
                Assert-Condition ([bool]$connection.UseSSL -eq ($transport -ne 'Http')) 'Identity selection must not alter HTTP/HTTPS policy'
                Assert-Condition ([bool]$connection.SessionOption.SkipCACheck -eq ($transport -eq 'HttpsSkipCert')) 'Local credentials must never implicitly bypass TLS validation'
            }
        }
    }
    $script:WinRMTransport = $null
    'PASS: integrated AD, explicit domain and target-local account parameter consistency across HTTP/HTTPS and both status readers (mocked)'
}

& {
    $tree = $syntaxTrees['Start-TargetUpgrade.ps1']
    $handoff = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.TryStatementAst] -and
            $_.Body.Extent.Text.Contains('$osInfo      = Get-CimInstance')
    } | Select-Object -First 1
    Assert-Condition ($null -ne $handoff) 'Target task/staging failure guard is missing'
    $fixture = @{ Terminal = $null; Messages = @() }
    function Get-CimInstance { param($ClassName) throw 'Injected baseline query failure before Setup handoff' }
    function Get-UpgradeRegistryValue { param($Name, $Default) switch ($Name) { 'Status' { 'InProgress' } 'Phase' { 2 } 'PhaseName' { 'State & Policy Backup' } default { $Default } } }
    function Set-Phase { param($Phase, $PhaseName, $Status, $ProgressSource, $ProgressFreshness, $Notes) $fixture.Terminal = [pscustomobject]$PSBoundParameters }
    function Write-Log { param($Message, $Level) $fixture.Messages += $Message }
    $script:KickoffMutex = New-TestMutex
    $kickoffLockTaken = $true
    $caught = $false
    try { . ([scriptblock]::Create($handoff.Extent.Text)) } catch { $caught = $_.Exception.Message -like '*Injected baseline query failure*' }
    Assert-Condition ($caught -and $fixture.Terminal.Status -eq 'Failed' -and $fixture.Terminal.Phase -eq 2 -and $fixture.Terminal.Notes -like '*State & Policy Backup*Injected baseline query failure*') 'An unexpected task/staging error must preserve the failure phase and diagnostic, not leave InProgress forever'
    $controlled = @($tree.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '$UseControlledReboot'
    }, $true) | Where-Object { $_.Extent.Text.Contains('Restart-Computer') })[0]
    $fixture.Restarts = 0; $fixture.TaskResult = 1
    function Get-Process { param($Name, $ErrorAction) return $null }
    function Get-ScheduledTaskInfo { param($TaskName, $ErrorAction) [pscustomobject]@{ LastTaskResult = $fixture.TaskResult } }
    function Start-Sleep { param($Seconds) }
    function Restart-Computer { param([switch]$Force) $fixture.Restarts++ }
    $UseControlledReboot = $true
    foreach ($result in @(1,1618,267009,0,3010)) {
        $fixture.TaskResult = $result
        $before = $fixture.Restarts
        $caught = $false
        try { . ([scriptblock]::Create($controlled.Extent.Text)) } catch { $caught = $true }
        Assert-Condition (($fixture.Restarts -gt $before) -eq ($result -in @(0,3010))) 'Controlled reboot must require a successful/reboot-required Setup task result'
        Assert-Condition ($caught -eq ($result -notin @(0,3010))) 'A failed/running Setup task must explicitly refuse controlled reboot'
    }
    'PASS: target handoff failures are terminal/actionable and failed/running Setup tasks cannot trigger controlled reboot'
}

& {
    $tree = $syntaxTrees['Start-TargetUpgrade.ps1']
    $sfcCheck = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.TryStatementAst] -and $_.Body.Extent.Text.Contains('$sfcScanStart = Get-Date')
    } | Select-Object -First 1
    $fixture = @{ Text = ''; Result = $null }
    $script:LogDir = [IO.Path]::GetTempPath(); $script:RunStamp = 'mock-sfc'
    function sfc.exe { param([switch]$scannow) $fixture.Text }
    function Test-Path { param($Path) return $true }
    function Get-Content {
        param($Path, $Tail, $ErrorAction)
        '2000-01-01 10:00:00, Info CSI [SR] Cannot repair old file'
        "$(Get-Date -Date (Get-Date).AddSeconds(1) -Format 'yyyy-MM-dd HH:mm:ss'), Info CSI [SR] Cannot repair current file"
    }
    function Add-Content { param($Path, $Value, $Encoding) }
    function Write-Log { param($Message, $Level) }
    function Add-PreCheckResult { param($Name, $Result, $Detail) $fixture.Result = [pscustomobject]$PSBoundParameters }
    $fixture.Text = [string]::Join([char]0, 'Windows Resource Protection did not find any integrity violations.'.ToCharArray())
    . ([scriptblock]::Create($sfcCheck.Extent.Text))
    Assert-Condition ($fixture.Result.Result -eq 'PASS') 'NUL-padded SFC console text must not become an unexplained inconclusive result'
    $fixture.Text = 'Windows Resource Protection found corrupt files and successfully repaired them.'
    . ([scriptblock]::Create($sfcCheck.Extent.Text))
    Assert-Condition ($fixture.Result.Result -eq 'FAIL' -and $fixture.Result.Detail -like '*entries this run: 1*') 'CBS timestamp must survive the second regex match and only count current-run repair evidence'
    'PASS: SFC NUL-text normalization and timestamp-correct current-run CBS evidence'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Resolve-UpgradeTargetPaths')
    function Get-UpgradeExecutionIdentity { 'CONTOSO\UpgradeAdmin' }
    $tree = $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1']
    $configurationCommand = $tree.Find({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Invoke-Command' -and $node.Extent.Text.Contains('$PathsDefinition')
    }, $true)
    Assert-Condition ($null -ne $configurationCommand) 'Remote path/privilege preflight must run before staging'
    $fixture = @{ Connections = 0; Denied = $false; Messages = @() }
    function Test-Path { param($LiteralPath, $PathType, $ErrorAction) return $true }
    function Get-PSDrive { param($Name, $PSProvider, $ErrorAction) [pscustomobject]@{ DisplayRoot = '' } }
    function Invoke-Command {
        param($ComputerName, $Credential, $Authentication, $ScriptBlock, [object[]]$ArgumentList, $ErrorAction)
        $fixture.Connections++
        if ($fixture.Denied) { throw 'Target access denied; prior upgrade state cannot be read' }
        & $ScriptBlock @ArgumentList
    }
    function Write-Log { param($Message, $Level) $fixture.Messages += $Message }
    $sessionParams = @{ ComputerName = 'mock-target' }
    $TargetDataRoot = 'E:\OSUpgrade'; $BackupRoot = ''; $StatusJsonPath = ''; $RemoteStagingPath = 'E:\OSUpgrade\Staging'
    $resolved = & ([scriptblock]::Create($configurationCommand.Extent.Text))
    Assert-Condition ($resolved.ExecutionIdentity -eq 'CONTOSO\UpgradeAdmin' -and $resolved.BackupRoot -eq 'E:\OSUpgrade\Backup' -and $resolved.StatusJsonPath -eq 'E:\OSUpgrade\upgrade_status.json') 'Actual preflight argument transfer must derive all target output paths, not use orchestrator-local defaults'
    $resumeBlock = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$resumeExisting'
    } | Select-Object -First 1
    $resumeExisting = $true
    $existing = [pscustomobject]@{ StatusJsonPath = $resolved.StatusJsonPath; BackupRoot = $resolved.BackupRoot; ArtifactRoot = $resolved.ArtifactRoot; TargetDataRoot = $resolved.TargetDataRoot }
    $TargetDataRoot = ''; $BackupRoot = ''; $StatusJsonPath = ''
    $before = $fixture.Connections
    . ([scriptblock]::Create($resumeBlock.Extent.Text))
    Assert-Condition ($StatusJsonPath -eq $existing.StatusJsonPath -and $BackupRoot -eq $existing.BackupRoot -and $fixture.Connections -eq $before) 'Resume must reuse persisted custom paths without staging or running a fresh preflight'
    foreach ($case in @('Status','Backup','Root')) {
        $StatusJsonPath = ''; $BackupRoot = ''; $TargetDataRoot = ''
        switch ($case) { 'Status' { $StatusJsonPath = 'F:\Other\status.json' } 'Backup' { $BackupRoot = 'F:\Other\Backup' } 'Root' { $TargetDataRoot = 'F:\Other' } }
        $caught = $false
        try { . ([scriptblock]::Create($resumeBlock.Extent.Text)) } catch { $caught = $true }
        Assert-Condition $caught 'Conflicting resume relocation must not silently monitor or clean the wrong path'
    }
    $inspection = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.TryStatementAst] -and $_.Body.Extent.Text.Contains('$existing = Invoke-Command')
    } | Select-Object -First 1
    $fixture.Denied = $true
    $caught = $false
    try { . ([scriptblock]::Create($inspection.Extent.Text)) } catch { $caught = $true }
    Assert-Condition ($caught -and @($fixture.Messages | Where-Object { $_ -like '*No staging or Setup launch will be attempted*' }).Count -eq 1) 'Unreadable prior state must fail closed instead of assuming no existing upgrade'
    $exitGate = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '-not $upgradeKickoffOk'
    } | Select-Object -First 1
    Assert-Condition ($exitGate.Extent.Text -match 'exit 1') 'Failed kickoff/prechecks must return a nonzero process outcome'
    'PASS: actual remote path preflight transfer, persisted resume paths, relocation refusal, and fail-closed prior-state inspection'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Get-UpgradeExecutionIdentity')
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $expectedName = $identity.Name
        $isAdministrator = [Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally { $identity.Dispose() }
    $actualName = $null
    $failure = $null
    try { $actualName = Get-UpgradeExecutionIdentity } catch { $failure = $_.Exception.Message }
    if ($isAdministrator) {
        Assert-Condition ($actualName -eq $expectedName -and -not $failure) 'Administrative-token preflight must preserve the authenticated Windows identity'
    } else {
        Assert-Condition ($null -eq $actualName -and $failure -like '*does not have a full administrative token*') 'A filtered/non-administrative token must receive an explicit authorization failure'
    }
    'PASS: actual local administrative-token gate matches Windows identity metadata (no privilege or policy changes)'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Assert-UpgradeWinRMTarget')
    $credential = [pscredential]::new('TARGET01\UpgradeAdmin', (ConvertTo-SecureString 'test-placeholder' -AsPlainText -Force))
    foreach ($target in @('192.0.2.10','2001:db8::10','[2001:db8::10]')) {
        $message = ''
        try { Assert-UpgradeWinRMTarget -ComputerName $target } catch { $message = $_.Exception.Message }
        Assert-Condition ($message -like '*requires explicit -Credential*' -and $message -like '*TrustedHosts*') 'An IP target without credentials must receive its actual prerequisite error, not a closed-port error'
        Assert-UpgradeWinRMTarget -ComputerName $target -Credential $credential
    }
    Assert-UpgradeWinRMTarget -ComputerName 'target01.contoso.test'
    Assert-UpgradeWinRMTarget -ComputerName 'TARGET01' -Credential $credential
    $blocked = $false
    try { Assert-UpgradeWinRMTarget -ComputerName ' ' } catch { $blocked = $true }
    Assert-Condition $blocked 'Blank connection identities must be rejected before attempting remoting'
    foreach ($case in @(
        @{ Stage = 'TCP'; Message = 'Connection refused'; Hint = '*listener/service*' },
        @{ Stage = 'PowerShellSession'; Message = 'Destination must be in TrustedHosts'; Hint = '*exact target*' },
        @{ Stage = 'PowerShellSession'; Message = 'The server certificate has an invalid name'; Hint = '*valid for that IP*' },
        @{ Stage = 'PowerShellSession'; Message = 'Access is denied'; Hint = '*TARGETSERVER\User*' },
        @{ Stage = 'ProbeTimeout'; Message = 'Timed out before result'; Hint = '*not a verified PowerShell connection*' }
    )) {
        $hint = Get-UpgradeWinRMFailureHint -Stage $case.Stage -ErrorMessage $case.Message -ComputerName '192.0.2.10'
        Assert-Condition ($hint -like $case.Hint) 'WinRM failure guidance must distinguish network, trust, certificate and account authorization cases'
    }
    'PASS: literal-IP credential prerequisites and targeted network/trust/certificate/local-account guidance'
}

& {
    . (Get-TestFunction $syntaxTrees['OSUpgradeStatus.ps1'] 'Test-UpgradeTcpPort')
    $fixture = @{ Timeout = $false; Error = $false; ClientClosed = 0; HandleClosed = 0 }
    function New-Object {
        param($TypeName)
        Assert-Condition ($TypeName -eq 'Net.Sockets.TcpClient') 'Unexpected network factory'
        $handle = [pscustomobject]@{}
        $handle | Add-Member ScriptMethod WaitOne { param($Milliseconds) return (-not $fixture.Timeout) }
        $handle | Add-Member ScriptMethod Close { $fixture.HandleClosed++ }
        $client = [pscustomobject]@{ Pending = [pscustomobject]@{ AsyncWaitHandle = $handle } }
        $client | Add-Member ScriptMethod BeginConnect { param($ComputerName, $Port, $Callback, $State) return $this.Pending }
        $client | Add-Member ScriptMethod EndConnect { param($Pending) if ($fixture.Error) { throw 'Connection refused' } }
        $client | Add-Member ScriptMethod Close { $fixture.ClientClosed++ }
        return $client
    }
    foreach ($case in @('Open','Refused','Timeout')) {
        $fixture.Timeout = $case -eq 'Timeout'; $fixture.Error = $case -eq 'Refused'
        $result = Test-UpgradeTcpPort -ComputerName '192.0.2.10' -Port 5985 -TimeoutMilliseconds 50
        Assert-Condition ($result.Connected -eq ($case -eq 'Open')) 'TCP result misclassified an open/refused/timed-out connection'
        if ($case -ne 'Open') { Assert-Condition ([bool]$result.ErrorMessage) 'Failed TCP detection must return diagnostic details' }
    }
    Assert-Condition ($fixture.ClientClosed -eq 3 -and $fixture.HandleClosed -eq 3) 'TCP diagnostics must close the client and wait handle on success, refusal and timeout'
    'PASS: bounded TCP diagnostic decisions and resource cleanup (mocked, no network)'
}

& {
    . (Get-TestFunction $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1'] 'Test-WinRMTransport')
    $script:WinRMProbeScript = { throw 'Remote work must be replaced by the fixture' }
    $fixture = @{ Raw = $null; TimedOut = $false; Removed = 0 }
    function Start-Job { param($ScriptBlock, [object[]]$ArgumentList) return [pscustomobject]@{ Output = $fixture.Raw } }
    function Wait-Job { param($Job, $Timeout) if (-not $fixture.TimedOut) { return $Job } }
    function Receive-Job { param($Job, $ErrorVariable, $ErrorAction) return $Job.Output }
    function Stop-Job { param($Job, $ErrorAction) }
    function Remove-Job { param($Job, [switch]$Force, $ErrorAction) $fixture.Removed++ }
    foreach ($case in @(
        @{ Raw = [pscustomobject]@{ Connected = $false; TcpReachable = $true; FailureStage = 'PowerShellSession'; ErrorMessage = 'Access is denied' }; Expected = $false },
        @{ Raw = @('unexpected output', [pscustomobject]@{ Connected = $false; ErrorMessage = 'Certificate invalid' }); Expected = $false },
        @{ Raw = $true; Expected = $false },
        @{ Raw = $null; Expected = $false },
        @{ Raw = [pscustomobject]@{ Connected = $true; ErrorMessage = $null }; Expected = $true }
    )) {
        $fixture.Raw = $case.Raw
        $detail = $null
        $result = Test-WinRMTransport -ComputerName '192.0.2.10' -Transport Http -ProbeResult ([ref]$detail)
        Assert-Condition ($result -eq $case.Expected) 'A structured failed probe or unrelated pipeline object must not be cast to successful connectivity'
        Assert-Condition ($null -ne $detail) 'Probe outcome must be available to the transport resolver'
    }
    $fixture.TimedOut = $true
    $detail = $null
    $result = Test-WinRMTransport -ComputerName '192.0.2.10' -Transport Https -TimeoutSec 1 -ProbeResult ([ref]$detail)
    Assert-Condition (-not $result -and $detail.FailureStage -eq 'ProbeTimeout' -and $null -eq $detail.TcpReachable -and $detail.ErrorMessage -like '*not established*') 'A whole-job deadline must not claim that authentication failed or TCP ports are closed'
    Assert-Condition ($fixture.Removed -eq 6) 'Every probe job must be cleaned up on all output/deadline paths'
    'PASS: strict probe-result handling, useful timeout state and job cleanup'
}

& {
    $fixture = @{ Calls = 0; Error = ''; Warnings = @() }
    function Invoke-Command {
        param($ComputerName, $Credential, $Authentication, $UseSSL, $Port, $SessionOption, $ScriptBlock, $ArgumentList, $ErrorAction)
        $fixture.Calls++
        throw $fixture.Error
    }
    function Write-Warning { param($Message) $fixture.Warnings += $Message }
    function New-PSSessionOption { param([switch]$SkipCACheck, [switch]$SkipCNCheck, [switch]$SkipRevocationCheck) 'explicit-cert-exception' }
    $path = Join-Path $projectRoot 'ServerA-Orchestrator\Test-UpgradeReadiness.ps1'
    $message = ''
    try { & $path -TargetComputer '192.0.2.10' | Out-Null } catch { $message = $_.Exception.Message }
    Assert-Condition ($fixture.Calls -eq 0 -and $message -like '*requires explicit -Credential*') 'Readiness must reject missing IP credentials before making an anonymous/incompatible remote request'
    $credential = [pscredential]::new('TARGET01\UpgradeAdmin', (ConvertTo-SecureString 'test-placeholder' -AsPlainText -Force))
    $fixture.Error = 'Destination must be added to TrustedHosts'
    $message = ''
    try { & $path -TargetComputer '192.0.2.10' -Credential $credential | Out-Null } catch { $message = $_.Exception.Message }
    Assert-Condition ($fixture.Calls -eq 1 -and $message -like '*HTTP/5985*Destination must be added to TrustedHosts*' -and $message -like '*-TestConnectionOnly*') 'Readiness must preserve the real trust failure and direct users to safe transport diagnostics'
    'PASS: IP/readiness errors are explicit, preserve the original cause and never launch Setup'
}

& {
    $tree = $syntaxTrees['Start-RemoteUpgradeOrchestrator.ps1']
    $connectionOnly = $tree.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.IfStatementAst] -and
            $_.Clauses[0].Item1.Extent.Text -eq '$TestConnectionOnly'
    } | Select-Object -First 1
    Assert-Condition ($null -ne $connectionOnly) 'Safe connection-only diagnostic mode is missing'
    $fixture = @{ Continued = $false; Message = '' }
    function Write-Log { param($Message, $Level) $fixture.Message = $Message }
    $TestConnectionOnly = $true
    & ([scriptblock]::Create($connectionOnly.Extent.Text + [Environment]::NewLine + '$fixture.Continued = $true'))
    Assert-Condition (-not $fixture.Continued -and $fixture.Message -like '*Setup was not launched*') 'Connection-only success must return before target staging/prechecks/Setup'
    $staging = $tree.Find({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Copy-Item' -and $node.Extent.Text.Contains('-ToSession')
    }, $true)
    Assert-Condition ($connectionOnly.Extent.EndOffset -lt $staging.Extent.StartOffset) 'Connection-only return must precede all target file staging'
    'PASS: connection-only mode returns before target-changing actions'
}

"PASS: all $($syntaxTrees.Count) PowerShell files parse; no upgrades, network calls or registry writes performed"