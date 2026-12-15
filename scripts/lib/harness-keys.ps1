#!/usr/bin/env pwsh
#Requires -Version 7.6

<#
.SYNOPSIS
Shared key loader for the harness maintainer scripts.

.DESCRIPTION
Loads OpenRouter (required) and OpenCode (optional/cloned from OIDC in CI) from .dev.vars or the process
environment into process-scoped env vars only. Values are never printed or persisted. Dot-source this file
from harnesses.ps1 or harness-providers.ps1, then call Import-HarnessKeys.
#>
Set-StrictMode -Version Latest

$script:BootstrapKeyValue = @{}
$RequiredKeys = @('OPENROUTER_API_KEY')
$OptionalKeys = @('OPENCODE_API_KEY')
$KeyAliases = @{
	OPENROUTER_KEY	 = 'OPENROUTER_API_KEY'
	OPENROUTER_API_KEY	 = 'OPENROUTER_API_KEY'
	OPENCODE_KEY	 = 'OPENCODE_API_KEY'
	OPENCODE_API_KEY	 = 'OPENCODE_API_KEY'
}
$AliasNames = @{
	OPENROUTER_API_KEY	 = @('OPENROUTER_API_KEY', 'OPENROUTER_KEY')
	OPENCODE_API_KEY	 = @('OPENCODE_API_KEY', 'OPENCODE_KEY')
}

function Get-KeyMaterial {
	# Returns a key value for a config slot; never log or print it.
	param([Parameter(Mandatory)] [string]$Name)
	if ($script:BootstrapKeyValue.ContainsKey($Name)) { return $script:BootstrapKeyValue[$Name] }
	return $null
}

function Import-HarnessKeys {
	param([string]$EnvFile, [switch]$FromEnvironment)
	$present = [System.Collections.Generic.List[string]]::new()
	if ($FromEnvironment) {
		foreach ($name in @($RequiredKeys + $OptionalKeys)) {
			$value = $null
			foreach ($alias in $AliasNames[$name]) {
				$value = [Environment]::GetEnvironmentVariable($alias)
				if ($value) { break }
			}
			if (-not $value) { continue }
			foreach ($alias in $AliasNames[$name]) {
				[Environment]::SetEnvironmentVariable($alias, $value, 'Process')
			}
			$script:BootstrapKeyValue[$name] = $value
			$present.Add($name)
		}
		foreach ($name in $RequiredKeys) {
			if (-not $present.Contains($name)) { throw "required key missing from the environment: $name" }
		}
		return @($present)
	}
	if (-not $EnvFile) { throw 'Import-HarnessKeys requires -EnvFile or -FromEnvironment' }
	if (-not (Test-Path -LiteralPath $EnvFile)) {
		throw "key file not found: $EnvFile (pass -FromEnvironment to read keys from the CI environment)"
	}
	foreach ($line in [IO.File]::ReadAllLines($EnvFile)) {
		$entry = $line.Trim()
		if (-not $entry -or $entry.StartsWith('#')) { continue }
		if ($entry.StartsWith('export ')) { $entry = $entry.Substring(7).Trim() }
		$equals = $entry.IndexOf('=')
		if ($equals -le 0) { continue }
		$name = $entry.Substring(0, $equals).Trim()
		if (-not $KeyAliases.ContainsKey($name)) { continue }
		$canonical = $KeyAliases[$name]
		$value = $entry.Substring($equals + 1).Trim()
		if ($value.Length -ge 2 -and (($value[0] -eq '"' -and $value[-1] -eq '"') -or ($value[0] -eq "'" -and $value[-1] -eq "'"))) {
			$value = $value.Substring(1, $value.Length - 2)
		}
		if ($value) {
			foreach ($alias in $AliasNames[$canonical]) {
				[Environment]::SetEnvironmentVariable($alias, $value, 'Process')
			}
			$script:BootstrapKeyValue[$canonical] = $value
			if (-not $present.Contains($canonical)) { $present.Add($canonical) }
		}
	}
	foreach ($name in $RequiredKeys) {
		if (-not $present.Contains($name)) { throw "required key missing from key file: $name" }
	}
	return @($present)
}
