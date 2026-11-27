<#
    Tests for the functions in Get-Latest-GitHub-Release.ps1. The script runs its
    main body on load and has mandatory parameters, so the function definitions are
    taken from its syntax tree instead of dot-sourcing the file. Nothing here touches
    a real service, process, network or file outside the test drive.
#>

BeforeAll {
    $scriptPath = Join-Path $PSScriptRoot '..\Get-Latest-GitHub-Release.ps1'
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors) { throw "The script does not parse: $($parseErrors[0].Message)" }
    foreach ($function in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
        . ([scriptblock]::Create($function.Extent.Text))
    }
}

Describe 'Test-PatternMatch' {
    It 'uses wildcards by default and regular expressions with -Regex' {
        Test-PatternMatch -Value 'filebrowser.zip' -Pattern 'filebrowser.zip' | Should -BeTrue
        Test-PatternMatch -Value 'filebrowser-arm64.zip' -Pattern 'filebrowser.zip' | Should -BeFalse
        Test-PatternMatch -Value 'v2.2.0-beta' -Pattern '^v2\..*-beta$' -Regex | Should -BeTrue
    }
}

Describe 'Get-InstallProcessCount' {
    It 'counts processes under the folder, ignoring case and sibling folders' {
        Mock Get-CimInstance {
            @(
                [pscustomobject]@{ ExecutablePath = 'C:\github\FileBrowserQuantum\filebrowser.exe' }
                [pscustomobject]@{ ExecutablePath = 'C:\GitHub\FileBrowserQuantumOld\filebrowser.exe' }
                [pscustomobject]@{ ExecutablePath = 'C:\Program Files\FireDaemon\FireDaemon.exe' }
                [pscustomobject]@{ ExecutablePath = $null }
            )
        }
        Get-InstallProcessCount -Path 'C:\GitHub\FileBrowserQuantum' | Should -Be 1
    }

    It 'returns 0 when nothing runs from the folder' {
        Mock Get-CimInstance { @() }
        Get-InstallProcessCount -Path 'C:\GitHub\App' | Should -Be 0
    }
}

Describe 'Test-UpdateHealth' {
    BeforeEach {
        Mock Start-Sleep {}
        Mock Get-Service { [pscustomobject]@{ Status = 'Running' } }
        Mock Get-InstallProcessCount { 1 }
    }

    It 'passes when the service and the program stay up for the whole window' {
        $result = Test-UpdateHealth -ServiceName 'App' -InstallPath 'C:\App' -Seconds 30 -ExpectProcess
        $result.Healthy | Should -BeTrue
        $result.Elapsed | Should -Be 30
        Should -Invoke Get-InstallProcessCount -Times 6 -Exactly
    }

    It 'covers a window that is not a multiple of the interval exactly' {
        $result = Test-UpdateHealth -ServiceName 'App' -InstallPath 'C:\App' -Seconds 12
        $result.Elapsed | Should -Be 12
        Should -Invoke Start-Sleep -Times 3 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
    }

    It 'fails when the service stops' {
        $script:calls = 0
        Mock Get-Service { $script:calls++; if ($script:calls -ge 2) { [pscustomobject]@{ Status = 'Stopped' } } else { [pscustomobject]@{ Status = 'Running' } } }
        $result = Test-UpdateHealth -ServiceName 'App' -InstallPath 'C:\App' -Seconds 30
        $result.Healthy | Should -BeFalse
        $result.Reason | Should -BeLike '*App is Stopped after 10s*'
    }

    It 'fails when the program exits while a wrapper service stays Running' {
        $script:calls = 0
        Mock Get-InstallProcessCount { $script:calls++; if ($script:calls -ge 3) { 0 } else { 1 } }
        $result = Test-UpdateHealth -ServiceName 'App' -InstallPath 'C:\App' -Seconds 30 -ExpectProcess
        $result.Healthy | Should -BeFalse
        $result.Reason | Should -BeLike '*program exited*C:\App after 15s*'
    }

    It 'gives a slow program the whole window to start' {
        $script:calls = 0
        Mock Get-InstallProcessCount { $script:calls++; if ($script:calls -ge 4) { 1 } else { 0 } }
        $result = Test-UpdateHealth -ServiceName 'App' -InstallPath 'C:\App' -Seconds 30 -ExpectProcess
        $result.Healthy | Should -BeTrue
    }

    It 'fails a program that never starts, at the end of the window' {
        Mock Get-InstallProcessCount { 0 }
        $result = Test-UpdateHealth -ServiceName 'App' -InstallPath 'C:\App' -Seconds 30 -ExpectProcess
        $result.Healthy | Should -BeFalse
        $result.Elapsed | Should -Be 30
        $result.Reason | Should -BeLike '*did not start*within 30s*'
    }

    It 'ignores the process when none is expected' {
        Mock Get-InstallProcessCount { 0 }
        (Test-UpdateHealth -ServiceName 'App' -InstallPath 'C:\App' -Seconds 10).Healthy | Should -BeTrue
        Should -Invoke Get-InstallProcessCount -Times 0 -Exactly
    }

    It 'passes once the health URL has answered, and stops asking it' {
        $script:calls = 0
        Mock Invoke-WebRequest { $script:calls++; if ($script:calls -lt 2) { throw 'connection refused' } else { [pscustomobject]@{ StatusCode = 200 } } }
        $result = Test-UpdateHealth -ServiceName 'App' -InstallPath 'C:\App' -Seconds 30 -HealthUrl 'http://127.0.0.1:8082/health'
        $result.Healthy | Should -BeTrue
        Should -Invoke Invoke-WebRequest -Times 2 -Exactly
    }

    It 'fails when the health URL never answers with 2xx' {
        Mock Invoke-WebRequest { throw 'connection refused' }
        $result = Test-UpdateHealth -ServiceName 'App' -InstallPath 'C:\App' -Seconds 15 -HealthUrl 'http://127.0.0.1:8082/health'
        $result.Healthy | Should -BeFalse
        $result.Reason | Should -BeLike '*did not answer*15s*connection refused*'
    }
}

Describe 'Invoke-UpdateRollback' {
    BeforeAll {
        # Read by the function from its caller's scope for the notification text.
        # Set-Variable, because the analyzer cannot see a read through dynamic scope.
        Set-Variable -Name Name -Value 'App'
        Set-Variable -Name repo -Value 'owner/app'
        Set-Variable -Name releaseTag -Value 'v2.0.0'
        Set-Variable -Name localTag -Value 'v1.0.0'
        Set-Variable -Name selectedAsset -Value ([pscustomobject]@{ name = 'app.zip' })
        Set-Variable -Name releaseUrl -Value 'https://example.invalid/release'
    }

    BeforeEach {
        Mock Write-Log {}
        Mock Stop-Service {}
        Mock Restore-FromBackup { $true }
        Mock Start-GitService {}
        Mock Send-PushoverNotification {}
        Mock Test-UpdateHealth { [pscustomobject]@{ Healthy = $true; Reason = $null; Elapsed = 30 } }
    }

    It 'does nothing without a backup' {
        $result = Invoke-UpdateRollback -Reason 'test' -BackupZip '' -TargetPath 'C:\App' -ServiceName 'App'
        $result.Performed | Should -BeFalse
        Should -Invoke Restore-FromBackup -Times 0 -Exactly
        Should -Invoke Send-PushoverNotification -Times 0 -Exactly
    }

    It 'stops, restores, starts, checks the restored version and notifies once' {
        $result = Invoke-UpdateRollback -Reason 'health check failed: the program exited' -BackupZip 'C:\b.zip' -TargetPath 'C:\App' -ServiceName 'App' -CheckSeconds 30
        $result.Performed | Should -BeTrue
        $result.Started | Should -BeTrue
        Should -Invoke Stop-Service -Times 1 -Exactly
        Should -Invoke Restore-FromBackup -Times 1 -Exactly
        Should -Invoke Start-GitService -Times 1 -Exactly
        Should -Invoke Test-UpdateHealth -Times 1 -Exactly
        Should -Invoke Send-PushoverNotification -Times 1 -Exactly -ParameterFilter {
            $Type -eq 'Rollback' -and $Message -like '*the program exited*v1.0.0 (files restored, healthy)*'
        }
    }

    It 'reports a restored version that does not start' {
        Mock Start-GitService { throw 'start failed' }
        $result = Invoke-UpdateRollback -Reason 'test' -BackupZip 'C:\b.zip' -TargetPath 'C:\App' -ServiceName 'App' -CheckSeconds 30
        $result.Started | Should -BeFalse
        Should -Invoke Test-UpdateHealth -Times 0 -Exactly
        Should -Invoke Send-PushoverNotification -Times 1 -Exactly -ParameterFilter { $Message -like '*service did NOT start*' }
    }

    It 'skips the second health check when it is turned off' {
        Invoke-UpdateRollback -Reason 'test' -BackupZip 'C:\b.zip' -TargetPath 'C:\App' -ServiceName 'App' -CheckSeconds 0 | Out-Null
        Should -Invoke Test-UpdateHealth -Times 0 -Exactly
    }
}
