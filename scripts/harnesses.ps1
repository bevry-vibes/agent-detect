#!/usr/bin/env pwsh
#Requires -Version 7.6

<#
.SYNOPSIS
agent-detect — one entry point for harness inventory, install, sync, provider config and capture.

.EXAMPLE
pwsh -File ./scripts/harnesses.ps1 check

.EXAMPLE
pwsh -File ./scripts/harnesses.ps1 install -Yes -Harness opencode

.EXAMPLE
pwsh -File ./scripts/harnesses.ps1 capture -FromEnvironment -Free -MaxCaptures 100
#>
[CmdletBinding()]
param(
	[ValidateSet('install', 'upgrade', 'uninstall', 'check', 'list', 'apps', 'keys', 'sync', 'plan', 'targets', 'configure', 'capture', 'identity')]
	[string]$Action,
	[Parameter(ValueFromRemainingArguments = $true)] [string[]]$Arguments
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $Action) {
	@'
usage: pwsh -File ./scripts/harnesses.ps1 <action> [options]

  install | upgrade | uninstall | check | list | apps   local harness lifecycle (install-harnesses.ps1)
  keys                                                   report loaded key NAMES only (lib/harness-keys.ps1)
  sync                                                   host-to-host config transfer (sync-harness-configs.ps1)
  plan | targets | configure | capture | identity        provider + fixture sweep (harness-providers.ps1)

Options are passed through to the selected implementation. Run '<action> -Help' for its own help.
'@ | Write-Host
	exit 0
}

$installer = Join-Path $PSScriptRoot 'install-harnesses.ps1'
$syncer = Join-Path $PSScriptRoot 'sync-harness-configs.ps1'
$providers = Join-Path $PSScriptRoot 'harness-providers.ps1'
$keyLib = Join-Path $PSScriptRoot 'lib/harness-keys.ps1'
$forward = if ($Arguments) { @($Arguments) } else { @() }

function Invoke-Child {
	param([string]$File, [string[]]$ChildArgs)
	& pwsh -NoProfile -File $File @ChildArgs
	exit $LASTEXITCODE
}

function Add-DefaultSwitch {
	param([string]$Switch, [string[]]$ChildArgs)
	if (-not $ChildArgs -or @($ChildArgs | Where-Object { $_ -ieq $Switch }).Count -eq 0) {
		return @($Switch) + $ChildArgs
	}
	return $ChildArgs
}

switch ($Action) {
	'install' { Invoke-Child -File $installer -ChildArgs $forward }
	'upgrade' { Invoke-Child -File $installer -ChildArgs (Add-DefaultSwitch '-Upgrade' $forward) }
	'uninstall' { Invoke-Child -File $installer -ChildArgs (Add-DefaultSwitch '-Uninstall' $forward) }
	'check' { Invoke-Child -File $installer -ChildArgs (Add-DefaultSwitch '-Check' $forward) }
	'list' { Invoke-Child -File $installer -ChildArgs (Add-DefaultSwitch '-List' $forward) }
	'apps' { Invoke-Child -File $installer -ChildArgs (Add-DefaultSwitch '-Apps' $forward) }
	'sync' { Invoke-Child -File $syncer -ChildArgs $forward }
	'plan' { Invoke-Child -File $providers -ChildArgs (@('-Action', 'plan') + $forward) }
	'targets' { Invoke-Child -File $providers -ChildArgs (@('-Action', 'targets') + $forward) }
	'configure' { Invoke-Child -File $providers -ChildArgs (@('-Action', 'configure') + $forward) }
	'capture' { Invoke-Child -File $providers -ChildArgs (@('-Action', 'capture') + $forward) }
	'identity' { Invoke-Child -File $providers -ChildArgs (@('-Action', 'identity') + $forward) }
	'keys' {
		. $keyLib
		$keyArgs = @{}
		if ($forward -contains '-FromEnvironment') { $keyArgs.FromEnvironment = $true }
		$idx = [array]::IndexOf($forward, '-EnvFile')
		if ($idx -ge 0 -and $idx + 1 -lt $forward.Count) { $keyArgs.EnvFile = $forward[$idx + 1] }
		$present = @(Import-HarnessKeys @keyArgs)
		Write-Host ("keys present (names only): " + $(if ($present.Count -gt 0) { $present -join ', ' } else { 'none' }))
	}
}
