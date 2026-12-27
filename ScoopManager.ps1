#Requires -Version 5.1
<#
.SYNOPSIS
    Interactive menu for the Scoop package manager.
.DESCRIPTION
    Reads packages.txt and buckets.txt (format: key|second) from the script folder.
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\ScoopManager.ps1
#>
[CmdletBinding()]
param(
    [string]$PackageFile = (Join-Path $PSScriptRoot 'packages.txt'),
    [string]$BucketFile  = (Join-Path $PSScriptRoot 'buckets.txt')
)

# Note: StrictMode and ErrorActionPreference='Stop' are intentionally not set,
# because scoop.ps1 runs in a child scope and would inherit them.

#region UI helpers

function Wait-Key { $null = Read-Host "`nPress Enter to continue" }

function Confirm-Action([string]$Message = 'Do you want to continue?', [switch]$DefaultNo) {
    # Enter picks the capitalized option; anything unrecognized asks again
    $hint = if ($DefaultNo) { '[y/N]' } else { '[Y/n]' }
    while ($true) {
        $reply = "$(Read-Host "$Message $hint")".Trim()
        if (-not $reply) { return -not $DefaultNo }
        if ($reply -in 'y', 'yes') { return $true }
        if ($reply -in 'n', 'no') { return $false }
    }
}

function Show-Menu {
    # One reusable multi-select menu for packages, buckets, updates and removals.
    # Selection state lives on the items, so it survives leaving and re-entering a menu.
    param(
        [string]$Title,
        [object[]]$Items,
        [System.Collections.Specialized.OrderedDictionary]$Commands = [ordered]@{},
        [string]$BackLabel = 'Back',
        [switch]$Plain
    )

    while ($true) {
        Clear-Host
        if ($Plain) {
            # Ordinary numbered table: '*' marks the selected rows
            $number = 0
            $Items | ForEach-Object {
                $number++
                $row = [ordered]@{ Sel = $(if ($_.Selected) { '*' } else { '' }); '#' = $number }
                foreach ($key in $_.Columns.Keys) { $row[$key] = $_.Columns[$key] }
                [pscustomobject]$row
            } | Format-Table -AutoSize | Out-Host
            Write-Host "[A] Select All   [D] Deselect All   [0] $BackLabel"
            Write-Host " "
        } else {
            # Original banner; single-quoted strings keep every character literal
            $rule = ' ' * 13 + '-' * 75
            Write-Host
            Write-Host (' ' * 48 + '\\!//')
            Write-Host (' ' * 48 + '(o o)')
            Write-Host (' ' * 13 + '-' * 31 + 'oOOo-(_)-oOOo' + '-' * 31)
            # Center the title over the rule
            Write-Host (' ' * [math]::Floor(50.5 - $Title.Length / 2) + $Title)
            Write-Host $rule
            Write-Host

            # Three columns, filled top to bottom, 25 characters wide (wider only if needed)
            $rows  = [math]::Ceiling($Items.Count / 3)
            $width = [math]::Max(25, ($Items.Label | Measure-Object Length -Maximum).Maximum + 10)
            for ($r = 0; $r -lt $rows; $r++) {
                Write-Host (' ' * 17) -NoNewline
                foreach ($c in 0..2) {
                    $i = $r + $rows * $c
                    if ($i -ge $Items.Count) { continue }
                    $mark  = if ($Items[$i].Selected) { '*' } else { ' ' }
                    $color = if ($Items[$i].Selected) { 'Green' } else { 'Gray' }
                    $cell  = ('{0} [{1}] {2}' -f $mark, ($i + 1), $Items[$i].Label).PadRight($width)
                    Write-Host $cell -ForegroundColor $color -NoNewline
                }
                Write-Host
            }

            Write-Host
            if ($Commands.Count) {
                foreach ($key in $Commands.Keys) { Write-Host "   [$key] $($Commands[$key])" }
                Write-Host
            }
            Write-Host $rule
            Write-Host
            Write-Host (' ' * 19 + "[A] Select All            [D] Deselect All            [0] $BackLabel")
            Write-Host
            Write-Host 'Tip: You can select multiple items, e.g. 1,3,5 or 1-5 or 1-3,7,10-12' -ForegroundColor DarkGray
        }

        $answer = "$(Read-Host '--> Select option(s) and press [S] to Start')".Trim()

        switch ($answer) {
            ''  { break }
            'A' { $Items | ForEach-Object { $_.Selected = $true } }
            'D' { $Items | ForEach-Object { $_.Selected = $false } }
            'S' {
                return [pscustomobject]@{
                    Action = 'S'
                    Items  = @($Items | Where-Object Selected)
                }
            }
            default {
                if ($answer -eq '0' -or $Commands.Contains($answer)) {
                    return [pscustomobject]@{ Action = $answer.ToUpper(); Items = @() }
                }
                # Anything else is a list of numbers and ranges
                $invalid = foreach ($token in ($answer -split '[,\s]+' -ne '')) {
                    if ($token -match '^(\d{1,4})(?:-(\d{1,4}))?$') {
                        $from = [int]$Matches[1]
                        $to   = if ($Matches[2]) { [int]$Matches[2] } else { $from }
                        if ($from -ge 1 -and $from -le $to -and $to -le $Items.Count) {
                            foreach ($n in $from..$to) {
                                $Items[$n - 1].Selected = -not $Items[$n - 1].Selected
                            }
                            continue
                        }
                    }
                    $token
                }
                if ($invalid) {
                    Write-Warning "Invalid or out-of-range input: $($invalid -join ' ')"
                    Wait-Key
                }
            }
        }
    }
}

#endregion

#region Data helpers

function New-MenuItem([string]$Name, [string]$Label = $Name, [string]$Url, $Columns) {
    [pscustomobject]@{ Name = $Name; Label = $Label; Url = $Url; Columns = $Columns; Selected = $false }
}

function Import-List([string]$Path, [switch]$SecondIsUrl) {
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Warning "List file not found: $Path"
        return
    }
    Get-Content -LiteralPath $Path |
        Where-Object { $_.Trim() -and $_.Trim() -notmatch '^#' } |
        ForEach-Object {
            $name, $second = $_.Split([char[]]'|', 2).Trim()
            if (-not $name) { return }
            if ($SecondIsUrl) {
                New-MenuItem -Name $name -Url $second
            } else {
                $label = if ($second) { $second } else { $name }
                New-MenuItem -Name $name -Label $label
            }
        }
}

function Get-ScoopState {
    # 'scoop export' returns JSON with both apps and buckets
    try { scoop export | Out-String | ConvertFrom-Json }
    catch { Write-Warning "Could not read Scoop state: $_" }
}

function Get-InstalledApp {
    (Get-ScoopState).apps | Where-Object { $_.Name -and $_.Info -notmatch 'Install failed' } |
        ForEach-Object Name
}

#endregion

#region Scoop actions

# Every scoop call inside a function is piped to Out-Host,
# otherwise its output would become part of the function's return value.

function Sync-7ZipSetting {
    $hasExternal = [bool](Get-Command 7z.exe -ErrorAction Ignore)
    scoop config use_external_7zip "$hasExternal".ToLower() *> $null
}

function Install-ScoopPackage([string[]]$Name) {
    Sync-7ZipSetting
    foreach ($package in $Name) { scoop install -k $package | Out-Host }

    # Verify the real result instead of trusting exit codes
    $installed = @(Get-InstalledApp)
    $failed = $Name | Where-Object { ($_ -split '/')[-1] -replace '@.*$' -notin $installed }
    if ($failed) { Write-Warning "Failed packages: $($failed -join ', ')" }
}

function Add-ScoopBucket([object[]]$Bucket) {
    foreach ($b in $Bucket) {
        $arguments = @($b.Name)
        if ($b.Url) { $arguments += $b.Url }   # Official buckets need no URL
        scoop bucket add @arguments | Out-Host
    }
    $present = @((Get-ScoopState).buckets.Name)
    $failed = $Bucket.Name | Where-Object { $_ -notin $present }
    if ($failed) { Write-Warning "Failed buckets: $($failed -join ', ')" }
}

function Invoke-Confirmed {
    # Show the targets, ask once, then run the action
    param([string]$Verb, [string[]]$Target, [scriptblock]$Action, [switch]$DefaultNo)

    if (-not $Target) {
        Write-Warning 'Nothing selected'
        Wait-Key
        return $false
    }
    Write-Host "`n${Verb}:" -ForegroundColor Yellow
    $Target | ForEach-Object { Write-Host "    - $_" }

    if (-not (Confirm-Action -DefaultNo:$DefaultNo)) { return $false }

    & $Action $Target | Out-Host
    Write-Host "`nThe operation is done." -ForegroundColor Green
    Wait-Key
    return $true
}

#endregion

#region Setup

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]$identity).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Install-Tool {
    # Returns 'Present', 'Installed' or 'Missing'
    param([string]$Command, [string]$Package = $Command, [string]$Reason)

    if (Get-Command $Command -ErrorAction Ignore) { return 'Present' }

    Write-Host "`n$Package $Reason"
    if (-not (Confirm-Action "Do you want to install $Package?")) { return 'Missing' }

    Install-ScoopPackage $Package
    if (Get-Command $Command -ErrorAction Ignore) { return 'Installed' }

    Write-Warning "Failed to install $Package or PATH not updated in this session"
    Wait-Key
    return 'Missing'
}

function Initialize-Scoop {
    if (Get-Command scoop -ErrorAction Ignore) { return $true }

    if (-not (Confirm-Action 'Scoop is not installed. Do you want to install it?')) {
        Write-Warning 'Scoop is required for this script to work'
        return $false
    }

    # Run the installer in a child process so it cannot exit or alter this session
    $shell = (Get-Process -Id $PID).Path
    & $shell -NoProfile -ExecutionPolicy Bypass -Command 'irm get.scoop.sh | iex' | Out-Host

    # Make the shims visible without restarting the terminal
    $root = @(
        $env:SCOOP
        [Environment]::GetEnvironmentVariable('SCOOP', 'User')
        Join-Path $HOME 'scoop'
    ) | Where-Object { $_ } | Select-Object -First 1
    $env:PATH = "$(Join-Path $root 'shims');$env:PATH"

    if (-not (Get-Command scoop -ErrorAction Ignore)) {
        Write-Warning 'Installation failed or PATH not updated in this session'
        return $false
    }

    $git = Install-Tool -Command git -Package mingit -Reason '(necessary for updating Scoop and buckets)'
    if ($git -eq 'Installed') {
        $gitSettings = [ordered]@{
            'init.defaultBranch'   = 'main'
            'core.autocrlf'        = 'true'
            'pull.rebase'          = 'false'
            'core.longpaths'       = 'true'
            'push.autoSetupRemote' = 'true'
            'fetch.prune'          = 'true'
            'merge.conflictStyle'  = 'zdiff3'
        }
        $gitSettings.GetEnumerator() | ForEach-Object { git config --global $_.Key $_.Value }
    }

    $aria = Install-Tool -Command aria2c -Package aria2 -Reason '(optional, multi-connection downloads)'
    if ($aria -ne 'Missing') {
        $ariaSettings = [ordered]@{
            'aria2-enabled'                   = 'true'
            'aria2-warning-enabled'           = 'false'
            'aria2-split'                     = 8
            'aria2-max-connection-per-server' = 8
            'aria2-min-split-size'            = '10M'
            'aria2-retry-wait'                = 3
        }
        $ariaSettings.GetEnumerator() | ForEach-Object { scoop config $_.Key $_.Value | Out-Host }
    }
    return $true
}

#endregion

#region Screens

function Update-App {
    Clear-Host
    scoop update | Out-Host
    # 'scoop status' emits objects, so only outdated apps are listed
    $items = @(scoop status | Where-Object Name | ForEach-Object {
        New-MenuItem -Name $_.Name -Columns ([ordered]@{
            Name      = $_.Name
            Installed = $_.'Installed Version'
            Latest    = $_.'Latest Version'
        })
    })
    if (-not $items) {
        Write-Host 'Everything is up to date.' -ForegroundColor Green
        Wait-Key
        return
    }
    $result = Show-Menu -Plain -Items $items
    if ($result.Action -ne 'S') { return }

    $null = Invoke-Confirmed -Verb 'Updating' -Target $result.Items.Name -Action {
        param($names)
        Sync-7ZipSetting
        scoop update -k @names
        scoop cleanup -k @names
    }
}

function Remove-App {
    $items = @((Get-ScoopState).apps | Where-Object { $_.Name -and $_.Info -notmatch 'Install failed' } |
        ForEach-Object {
            New-MenuItem -Name $_.Name -Columns ([ordered]@{
                Name    = $_.Name
                Version = $_.Version
                Source  = $_.Source
            })
        })
    if (-not $items) { Write-Warning 'No installed packages found'; Wait-Key; return }

    $result = Show-Menu -Plain -Items $items
    if ($result.Action -ne 'S') { return }

    $null = Invoke-Confirmed -DefaultNo -Verb 'Removing (persisted data will be deleted too)' -Target $result.Items.Name -Action {
        param($names)
        scoop uninstall @names --purge
    }
}

function Remove-Bucket {
    $items = @((Get-ScoopState).buckets | Where-Object Name | ForEach-Object {
        New-MenuItem -Name $_.Name -Columns ([ordered]@{
            Name      = $_.Name
            Source    = $_.Source
            Manifests = $_.Manifests
        })
    })
    if (-not $items) { Write-Warning 'No installed buckets found'; Wait-Key; return }

    $result = Show-Menu -Plain -Items $items
    if ($result.Action -ne 'S') { return }

    $null = Invoke-Confirmed -DefaultNo -Verb 'Removing buckets' -Target $result.Items.Name -Action {
        param($names)
        foreach ($name in $names) { scoop bucket rm $name }
    }
}

function Search-Package {
    foreach ($tool in 'scoop-search', 'fzf') {
        if ((Install-Tool -Command $tool -Reason '(required for interactive search)') -eq 'Missing') { return }
    }

    Clear-Host
    Write-Host 'Loading package list...'
    # Turn scoop-search output into "bucket/name (version)" lines, all in memory
    $bucket = $null
    $list = @(scoop-search . 2>$null | ForEach-Object {
        if ($_ -match "^'([^']+)'") { $bucket = $Matches[1] }
        elseif ($bucket -and $_.Trim()) { "$bucket/$($_.Trim())" }
    })
    if (-not $list) { Write-Warning 'scoop-search returned no packages'; Wait-Key; return }

    # No temp files: pipe straight into fzf and capture the selection
    $picked = @($list | fzf --multi --prompt='Search> ' `
        --header='[TAB] multi-select | [ENTER] confirm | [ESC] cancel | [?] toggle preview' `
        --bind 'tab:toggle+down,shift-tab:toggle+up,?:toggle-preview' `
        --preview 'scoop info {1}' --preview-window 'right:55%:wrap')
    if ($LASTEXITCODE -ne 0 -or -not $picked) { return }

    $names = $picked | ForEach-Object { (-split $_)[0] }
    $null = Invoke-Confirmed -Verb 'Installing' -Target $names -Action {
        param($targets)
        Install-ScoopPackage $targets
    }
}

function Show-BucketManager([object[]]$Buckets) {
    if (-not $Buckets) { Wait-Key; return }
    $commands = [ordered]@{ U = 'Update buckets'; R = 'Remove buckets' }

    while ($true) {
        $result = Show-Menu -Title 'Buckets Manager' -Items $Buckets -Commands $commands
        switch ($result.Action) {
            '0' { return }
            'U' { scoop update | Out-Host; Wait-Key }
            'R' { Remove-Bucket }
            'S' {
                $done = Invoke-Confirmed -Verb 'Adding buckets' -Target $result.Items.Name -Action {
                    Add-ScoopBucket $result.Items
                }
                if ($done) { $Buckets | ForEach-Object { $_.Selected = $false } }
            }
        }
    }
}

#endregion

#region Main

if (Test-Administrator) {
    Write-Warning 'Running as Administrator. Scoop is designed for per-user installs; use a normal terminal.'
    Wait-Key
    exit 1
}

if (-not (Initialize-Scoop)) { Wait-Key; exit 1 }

$packages = @(Import-List $PackageFile)
if (-not $packages) { Write-Warning 'No packages to show'; Wait-Key; exit 1 }
$buckets = @(Import-List $BucketFile -SecondIsUrl)

$commands = [ordered]@{
    U = 'Update packages'
    R = 'Remove packages'
    B = 'Manage buckets'
    M = 'More'
}

while ($true) {
    $result = Show-Menu -Title 'Scoop Package Manager' -Items $packages -Commands $commands -BackLabel 'Exit'
    switch ($result.Action) {
        '0' { exit 0 }
        'U' { Update-App }
        'R' { Remove-App }
        'B' { Show-BucketManager $buckets }
        'M' { Search-Package }
        'S' {
            $done = Invoke-Confirmed -Verb 'Installing' -Target $result.Items.Name -Action {
                param($names)
                Install-ScoopPackage $names
            }
            if ($done) { $packages | ForEach-Object { $_.Selected = $false } }
        }
    }
}

#endregion
