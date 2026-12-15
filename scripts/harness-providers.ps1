#!/usr/bin/env pwsh
#Requires -Version 7.6

<#
.SYNOPSIS
agent-detect — one maintainer tool for provider planning, config, capture sweeps and identity refresh.

.EXAMPLE
pwsh -File ./scripts/harness-providers.ps1 -Action plan -EnvFile ./.dev.vars

.EXAMPLE
pwsh -File ./scripts/harness-providers.ps1 -Action capture -FromEnvironment -Free -MaxCaptures 100

.EXAMPLE
pwsh -File ./scripts/harness-providers.ps1 -Action configure -EnvFile ./.dev.vars -Model openrouter/museember11 -Apply
#>
[CmdletBinding()]
param(
	[ValidateSet('plan', 'configure', 'capture', 'identity')] [string]$Action,
	[string[]]$Provider = @('openrouter', 'opencodego'),
	[string[]]$Harness,
	[switch]$Free,
	[string]$Fixture,
	[string]$Platform,
	[string]$Model,
	[int]$MaxCaptures = 100,
	[string]$EnvFile,
	[switch]$FromEnvironment,
	[switch]$IncludeConfigSourced,
	[switch]$Apply,
	[switch]$Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$DevBinary = Join-Path $RepoRoot 'zig-out/bin/agent-detect-dev'
if (-not (Test-Path -LiteralPath $DevBinary) -and $IsWindows) { $DevBinary += '.exe' }
$FixturesDir = Join-Path $RepoRoot 'fixtures'
$IndexFile = Join-Path $FixturesDir 'index.json'
$IndexDataFile = Join-Path $FixturesDir 'index-data.json'
$TmpDir = Join-Path $FixturesDir 'tmp'
$CurrentPlatform = if ($IsMacOS) { 'darwin' } elseif ($IsLinux) { 'linux' } elseif ($IsWindows) { 'windows' } else { $null }
if (-not $Platform) { $Platform = $CurrentPlatform }
# Cursor CLI is deprecated; keep fixtures/index/detection, never launch it in captures.
$CaptureBlocked = @('cursor')
# Rule ids differ from strict fixture slugs for a few harnesses.
$FixtureHarnessId = @{ 'kimi-code' = 'kimicode'; 'minimax-code' = 'minimaxcode'; 'github-copilot' = 'githubcopilot' }
$RuleHarnessId = @{ 'kimicode' = 'kimi-code'; 'minimaxcode' = 'minimax-code'; 'githubcopilot' = 'github-copilot' }

	$ThinkingFlags = @{
	cline = @('--thinking', 'none')
	pi = @('--thinking', 'off')
	omp = @('--thinking', 'off')
	freehand = @('--effort', 'low')
	reasonix = @('--effort', 'low')
	vibe = @('--thinking', 'off')
	copilot = @('--reasoning-effort', 'none')
	hermes = @('--reasoning', 'none')
	claude = @('--effort', 'low')
}

$ProviderAlias = @{ openrouter = 'openrouter'; opencodego = 'opencodego'; 'opencode-go' = 'opencodego' }
$Endpoint = @{ openrouter = 'https://openrouter.ai/api/v1'; opencodego = 'https://opencode.ai/zen/go/v1' }
$KeyEnv = @{ openrouter = 'OPENROUTER_API_KEY'; opencodego = 'OPENCODE_API_KEY' }
# Qwen cannot auto-fetch OpenRouter models, so CI must not configure it.
$CIExcluded = @('qwen')
# Only fields with a documented shape in this repo are configured. Never guess a key slot.
$Schema = @{
	cline        = 'json'
	'kimi-code'  = 'toml'
	qwen         = 'json'
	omp          = 'yaml'
	codewhale    = 'toml'
	goose        = 'yaml'
	'minimax-code' = 'yaml'
	vibe         = 'toml'
	mmx          = 'json'
	reasonix     = 'toml-provider-block'
	freehand     = 'json'
	hermes       = 'yaml-model'
	pi           = 'json-pi'
	crush        = 'json'
}

function Ensure-ParentDir {
	param([string]$Path)
	$dir = Split-Path -Parent $Path
	if ($dir) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
}

function Write-Info { param([string]$Message) Write-Host "$($PSStyle.Foreground.BrightBlue)info $Message$($PSStyle.Reset)" }
function Write-WarnHost { Write-Host "$($PSStyle.Foreground.BrightYellow)warning$($PSStyle.Reset) configure mode is intended for CI; a local run edits harness config on this machine" }

function Get-ConfigPath {
	param([string]$Id)
	switch ($Id) {
		'cline' { return Join-Path $HOME '.cline/data/settings/providers.json' }
		'kimi-code' { return Join-Path $HOME '.kimi-code/config.toml' }
		'qwen' { return Join-Path $HOME '.qwen/settings.json' }
		'omp' { return Join-Path $HOME '.omp/agent/config.yml' }
		'codewhale' {
			if ($env:CODEWHALE_CONFIG_PATH) { return $env:CODEWHALE_CONFIG_PATH }
			return (Join-Path $HOME '.codewhale/config.toml')
		}
		'goose' {
			if ($IsWindows) { return (Join-Path $env:APPDATA 'Block/goose/config/config.yaml') }
			return (Join-Path $HOME '.config/goose/config.yaml')
		}
		'minimax-code' {
			$dir = if ($env:MINIMAX_DATA_DIR) { $env:MINIMAX_DATA_DIR } elseif ($env:MAVIS_DATA_DIR) { $env:MAVIS_DATA_DIR } else { (Join-Path $HOME '.minimax') }
			return (Join-Path $dir 'config.yaml')
		}
		'vibe' { return Join-Path $HOME '.vibe/config.toml' }
		'mmx' { return Join-Path $HOME '.mmx/config.json' }
		'reasonix' { return Join-Path $HOME '.reasonix/config.toml' }
		'freehand' {
			if ($env:FREEHAND_HOME) { return (Join-Path $env:FREEHAND_HOME 'config.json') }
			return (Join-Path $HOME '.freehand/config.json')
		}
		'hermes' {
			if ($env:HERMES_HOME) { return (Join-Path $env:HERMES_HOME 'config.yaml') }
			return (Join-Path $HOME '.hermes/config.yaml')
		}
		'pi' { return Join-Path $HOME '.pi/agent/settings.json' }
		'crush' {
			if ($IsWindows) { return (Join-Path $env:LOCALAPPDATA 'Crush/crush.json') }
			return (Join-Path $HOME '.local/share/crush/crush.json')
		}
		default { return $null }
	}
}

function Set-JsonValue {
	# Rewrites only the named property; other providers and keys survive in the hashtable.
	param([string]$Path, [object[]]$PropertyPath, $Value)
	$doc = if (Test-Path -LiteralPath $Path) { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable } else { @{} }
	$node = $doc
	for ($i = 0; $i -lt $PropertyPath.Count - 1; $i++) {
		$part = $PropertyPath[$i]
		if ($node -is [array]) {
			if ("$part" -match '^\d+$') {
				$index = [int]$part
				if ($index -ge $node.Count) { $node += @(@{}) }
				if ($null -eq $node[$index]) { $node[$index] = @{} }
				$node = $node[$index]
			} else {
				if ($node.Count -eq 0) { $node += @(@{}) }
				$node = $node[0]
			}
		} else {
			$key = [string]$part
			if (-not $node.ContainsKey($key)) { $node[$key] = @{} }
			$node = $node[$key]
		}
	}
	$node[[string]$PropertyPath[-1]] = $Value
	$json = $doc | ConvertTo-Json -Depth 32
	Ensure-ParentDir $Path; [IO.File]::WriteAllText($Path, $json + [Environment]::NewLine)
}

function Set-ScalarLine {
	# TOML/YAML scalar: replace only the matching key line, or append it when absent.
	param([string]$Path, [string]$Key, [string]$Value, [string]$Format)
	$lines = [string[]]@()
	if (Test-Path -LiteralPath $Path) { $lines = [string[]]@([IO.File]::ReadAllLines($Path)) }
	$separator = if ($Format -eq 'toml') { '=' } else { ':' }
	$pattern = '^\s*' + [regex]::Escape($Key) + '\s*' + [regex]::Escape($separator) + '\s*.*$'
	$replacement = if ($Format -eq 'toml') { $Key + ' = ' + '"' + $Value + '"' } else { $Key + ': ' + $Value }
	$updated = $false
	for ($i = 0; $i -lt $lines.Count; $i++) {
		if ($lines[$i] -match $pattern) { $lines[$i] = $replacement; $updated = $true }
	}
	if (-not $updated) { $lines += $replacement }
	Ensure-ParentDir $Path; [IO.File]::WriteAllLines($Path, $lines)
}

function Set-TomlSectionField {
	# Add or replace a scalar inside a named TOML table, e.g. [providers.openrouter]. Other tables survive.
	param([string]$Path, [string]$Section, [string]$Field, [string]$Value)
	$lines = [string[]]@()
	if (Test-Path -LiteralPath $Path) { $lines = [string[]]@([IO.File]::ReadAllLines($Path)) }
	$header = '[' + $Section + ']'
	$start = -1
	for ($i = 0; $i -lt $lines.Count; $i++) {
		if ($lines[$i].Trim() -eq $header) { $start = $i; break }
	}
	if ($start -lt 0) {
		$lines += @('', $header)
		$start = $lines.Count - 1
	}
	$end = $start + 1
	while ($end -lt $lines.Count -and -not ($lines[$end].Trim().StartsWith('['))) { $end++ }
	$replacement = $Field + ' = "' + $Value + '"'
	$found = $false
	for ($i = $start + 1; $i -lt $end; $i++) {
		if ($lines[$i] -match ('^\s*' + [regex]::Escape($Field) + '\s*=')) { $lines[$i] = $replacement; $found = $true }
	}
	if (-not $found) {
		$insertAt = $end
		if ($insertAt -ge $lines.Count) { $lines += $replacement }
		else { $lines = @($lines[0..($insertAt - 1)]) + @($replacement) + @($lines[$insertAt..($lines.Count - 1)]) }
	}
	Ensure-ParentDir $Path; [IO.File]::WriteAllLines($Path, $lines)
}

function Set-YamlSectionField {
	# Add or replace a scalar inside a top-level YAML section, e.g. model: -> provider.
	param([string]$Path, [string]$Section, [string]$Field, [string]$Value)
	$lines = [string[]]@()
	if (Test-Path -LiteralPath $Path) { $lines = [string[]]@([IO.File]::ReadAllLines($Path)) }
	$start = -1
	for ($i = 0; $i -lt $lines.Count; $i++) {
		if ($lines[$i] -match ('^' + [regex]::Escape($Section) + '\s*:\s*$')) { $start = $i; break }
	}
	if ($start -lt 0) {
		$lines += @($Section + ':', '  ' + $Field + ': ' + $Value)
		Ensure-ParentDir $Path; [IO.File]::WriteAllLines($Path, $lines)
		return
	}
	$end = $start + 1
	while ($end -lt $lines.Count -and ($lines[$end] -eq '' -or $lines[$end].StartsWith(' '))) { $end++ }
	$replacement = '  ' + $Field + ': ' + $Value
	$found = $false
	for ($i = $start + 1; $i -lt $end; $i++) {
		if ($lines[$i] -match ('^\s+' + [regex]::Escape($Field) + '\s*:')) { $lines[$i] = $replacement; $found = $true }
	}
	if (-not $found) {
		if ($end -ge $lines.Count) { $lines += $replacement }
		else { $lines = @($lines[0..($end - 1)]) + @($replacement) + @($lines[$end..($lines.Count - 1)]) }
	}
	Ensure-ParentDir $Path; [IO.File]::WriteAllLines($Path, $lines)
}

function Set-YamlNestedScalar {
	# omp: modelRoles.default only.
	param([string]$Path, [string]$Section, [string]$Key, [string]$Value)
	$lines = @()
	if (Test-Path -LiteralPath $Path) { $lines = @([IO.File]::ReadAllLines($Path)) }
	$inSection = $false
	$replaced = $false
	$startSection = -1
	for ($i = 0; $i -lt $lines.Count; $i++) {
		if ($lines[$i] -match ('^' + [regex]::Escape($Section) + '\s*:')) { $inSection = $true; if ($startSection -lt 0) { $startSection = $i }; continue }
		if ($inSection -and $lines[$i] -match '^\S') { $inSection = $false }
		if ($inSection -and $lines[$i] -match ('^\s+' + [regex]::Escape($Key) + '\s*:')) {
			$lines[$i] = '  ' + $Key + ': ' + $Value
			$replaced = $true
		}
	}
	if (-not $replaced) {
		$entry = '  ' + $Key + ': ' + $Value
		if ($startSection -ge 0) {
			if ($startSection + 1 -ge $lines.Count) { $lines += $entry }
			else { $lines = @($lines[0..$startSection]) + @($entry) + @($lines[($startSection + 1)..($lines.Count - 1)]) }
		} else {
			$lines += @($Section + ':', $entry)
		}
	}
	Ensure-ParentDir $Path; [IO.File]::WriteAllLines($Path, $lines)
}

function Set-YamlProviderModel {
	# goose: providers.<name>.model only, plus active_provider.
	param([string]$Path, [string]$Name, [string]$Value)
	$lines = [string[]]@()
	if (Test-Path -LiteralPath $Path) { $lines = [string[]]@([IO.File]::ReadAllLines($Path)) }
	$inProviders = $false
	$inTarget = $false
	$replaced = $false
	for ($i = 0; $i -lt $lines.Count; $i++) {
		$line = $lines[$i]
		if ($line -match '^providers\s*:') { $inProviders = $true; continue }
		if ($inProviders -and $line -match '^\S') { $inProviders = $false; $inTarget = $false }
		if ($inProviders -and $line -match '^\s{2}[A-Za-z0-9_-]+\s*:') {
			$inTarget = ($line -match ('^\s{2}' + [regex]::Escape($Name) + '\s*:'))
			continue
		}
		if ($inTarget -and $line -match '^\s{4}model\s*:') {
			$lines[$i] = '    model: ' + $Value
			$replaced = $true
		}
	}
	if (-not $replaced) { $lines += @('providers:', ('  ' + $Name + ':'), ('    model: ' + $Value)) }
	$activeFound = $false
	for ($i = 0; $i -lt $lines.Count; $i++) {
		if ($lines[$i] -match '^active_provider\s*:') { $lines[$i] = 'active_provider: ' + $Name; $activeFound = $true }
	}
	if (-not $activeFound) { $lines = @('active_provider: ' + $Name) + $lines }
	Ensure-ParentDir $Path; [IO.File]::WriteAllLines($Path, $lines)
}

function Set-TomlProviderBlock {
	# reasonix: replace only the [[providers]] block whose name matches the target provider.
	param([string]$Path, [string]$Name, [string]$BaseUrl, [string]$Model)
	$lines = [string[]]@()
	if (Test-Path -LiteralPath $Path) { $lines = [string[]]@([IO.File]::ReadAllLines($Path)) }
	$start = -1
	for ($i = 0; $i -lt $lines.Count; $i++) {
		if ($lines[$i] -match '^\s*\[\[providers\]\]\s*$') {
			for ($j = $i + 1; $j -lt $lines.Count -and $lines[$j] -notmatch '^\s*\['; $j++) {
				if ($lines[$j] -match ('^\s*name\s*=\s*"' + [regex]::Escape($Name) + '"\s*$')) { $start = $i; break }
			}
			if ($start -ge 0) { break }
		}
	}
	$block = @('[[providers]]', ('name = "' + $Name + '"'), 'kind = "openai"', ('base_url = "' + $BaseUrl + '"'), ('default = "' + $Model + '"'), ('models = ["' + $Model + '"]'))
	if ($start -ge 0) {
		$end = $start + 1
		while ($end -lt $lines.Count -and $lines[$end] -notmatch '^\s*\[') { $end++ }
		if ($end -ge $lines.Count) { $lines = @($lines[0..($start - 1)]) + $block }
		else { $lines = @($lines[0..($start - 1)]) + $block + @($lines[$end..($lines.Count - 1)]) }
	} else {
		$lines += $block
	}
	Ensure-ParentDir $Path; [IO.File]::WriteAllLines($Path, $lines)
}


function Get-InvocationParts {
	param([string]$Key, [string[]]$HarnessIds, [string[]]$ProviderIds)
	$plat = @('darwin', 'linux', 'windows') | Where-Object { $Key.EndsWith("-$_") } | Sort-Object Length -Descending | Select-Object -First 1
	if (-not $plat) { return $null }
	$core = $Key.Substring(0, $Key.Length - ($plat.Length + 1))
	$h = @($HarnessIds | Where-Object { $core.StartsWith("$_" + '-') } | Sort-Object Length -Descending | Select-Object -First 1)
	if ($h.Count -eq 0) { return $null }
	$rest = $core.Substring($h[0].Length + 1)
	$p = @($ProviderIds | Where-Object { $rest.StartsWith("$_" + '-') } | Sort-Object Length -Descending | Select-Object -First 1)
	if ($p.Count -eq 0) { return $null }
	return [pscustomobject]@{ Harness = $h[0]; Provider = $p[0]; Model = $rest.Substring($p[0].Length + 1); Platform = $plat }
}

function Invoke-Harness {
	# Returns $true when the process exited zero. Worker output goes to a gitignored log; no key is ever logged here.
	param([string[]]$Argv, [string]$LogPath)
	if ($Argv.Count -eq 0) { return $false }
	$name = $Argv[0]
	$rest = [string[]]@()
	if ($Argv.Count -gt 1) { $rest = [string[]]@($Argv[1..($Argv.Count - 1)]) }
	try {
		& $name @rest *> $LogPath
		return ($LASTEXITCODE -eq 0)
	} catch {
		"launch failed: $($_.Exception.Message)" | Out-File -LiteralPath $LogPath -Encoding utf8
		return $false
	}
}



if ($Help) {
	@'
usage: pwsh -File ./scripts/harness-providers.ps1 -Action <plan|configure|capture|identity> [filters]

  plan       list OpenRouter/OpenCode-Go bootstraps from the invocation of record (no launch)
  configure  apply a provider/model to harness config; -Apply requires -Model
  capture    run selected free invocations, using env/argv first and config fallback per combo
  identity   zero-token from-identity refresh
  -Free / -Provider / -Harness / -Fixture / -Platform / -MaxCaptures scope the sweep
  -EnvFile loads .dev.vars locally; -FromEnvironment uses CI secrets + OIDC key
'@ | Write-Host
	return
}

if (-not $Action) { throw '-Action <plan|configure|capture|identity> is required' }
if (-not (Test-Path -LiteralPath $DevBinary)) { throw "dev binary missing: $DevBinary — build with ./scripts/zig build dev" }
foreach ($file in @($IndexFile, $IndexDataFile)) {
	if (-not (Test-Path -LiteralPath $file)) { throw "fixture store missing: $file" }
}
if (-not $Platform) { throw 'cannot determine platform; pass -Platform darwin|linux|windows' }
New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null

# Dot-sourcing shares scope; snapshot our own selections before bootstrap rebinds parameter names.
$myAction = $Action
$myProvider = @($Provider | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().Replace('opencode-go', 'opencodego') } | Where-Object { $_ })
$myHarness = if ($Harness) { @($Harness | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) } else { $null }
$myFree = $Free
$myFixture = $Fixture
$myModel = $Model
$myMax = $MaxCaptures
$myApply = $Apply
$myInclude = $IncludeConfigSourced
. (Join-Path $PSScriptRoot 'lib/harness-keys.ps1')
$keyArgs = @{}
if ($FromEnvironment) { $keyArgs.FromEnvironment = $true } else { $keyArgs.EnvFile = $EnvFile }
$present = @(Import-HarnessKeys @keyArgs)

$index = Get-Content -LiteralPath $IndexFile -Raw | ConvertFrom-Json
$indexData = Get-Content -LiteralPath $IndexDataFile -Raw | ConvertFrom-Json
$harnessIds = @($indexData.harnesses | ForEach-Object { $_.id })
$providerIds = @($indexData.providers | ForEach-Object { $_.id })
$freeMap = $indexData.provider_map_to_free_models
$selected = if ($myHarness) { @($myHarness) } else { $harnessIds }
$selectedFixtureIds = @($selected | ForEach-Object { if ($FixtureHarnessId.ContainsKey($_)) { $FixtureHarnessId[$_] } else { $_ } })
$launchPrompt = 'run ' + $DevBinary + ' fixtures capture in the current working directory and report the result'

if ($myAction -eq 'identity') {
	$done = 0
	foreach ($h in $selected) {
		if ($harnessIds -notcontains $h) { Write-Fail "unknown harness id: $h"; continue }
		& $DevBinary fixtures identity "--harness=$h"
		if ($LASTEXITCODE -eq 0) { $done++ } else { Write-Fail "identity failed: $h" }
	}
	Write-Host "$done identity refresh(es) completed"
	return
}

if ($myAction -eq 'plan') {
	foreach ($h in @($selected | Where-Object { $CaptureBlocked -contains $_ })) {
		Write-Host "[blacklist] $h — deprecated; capture runs disabled (rule and fixtures retained)"
	}
	$plans = 0
	$skipped = 0
	foreach ($entry in $index.invocations.PSObject.Properties) {
		if ($myFixture -and $entry.Name -ne $myFixture) { continue }
		$parts = Get-InvocationParts -Key $entry.Name -HarnessIds $harnessIds -ProviderIds $providerIds
		if (-not $parts -or $parts.Platform -ne $Platform) { continue }
		if ($selectedFixtureIds -notcontains $parts.Harness) { continue }
		if ($myProvider.Count -gt 0 -and $myProvider -notcontains $parts.Provider) { continue }
		if ($myFree) {
			$freeModels = if ($freeMap.PSObject.Properties[$parts.Provider]) { @($freeMap.PSObject.Properties[$parts.Provider].Value) } else { @() }
			if ($freeModels -notcontains $parts.Model) { continue }
		}
		$argv = @($entry.Value.prompt_invocation)
		if ($argv.Count -eq 0) { continue }
		$joined = $argv -join ' '
		$pinned = ($joined -match '--model|-m\\s|openrouter/|opencode-go/|--api-base')
		$envBacked = @('opencode', 'kilo', 'goose', 'copilot', 'cursor', 'vibe', 'codewhale', 'pi') -contains $parts.Harness
		if (-not $pinned -and -not $envBacked -and -not $myInclude) { $skipped++; continue }
		$label = if ($RuleHarnessId.ContainsKey($parts.Harness)) { $RuleHarnessId[$parts.Harness] } else { $parts.Harness }
		Write-Host ('[plan] ' + $label.PadRight(14) + ' ' + $parts.Provider.PadRight(11) + ' ' + $parts.Model.PadRight(22) + ($argv -join ' '))
		$plans++
	}
	Write-Host "$plans plan(s), $skipped config-sourced skipped"
	return
}

if ($myAction -eq 'configure') {
	if ($myApply -and -not $myModel) { throw '-Action configure -Apply requires -Model <exact-provider/model>' }
	if ($myApply -and -not $FromEnvironment) { Write-WarnHost }
	$targets = if ($myHarness) { @($myHarness) } else { @($Schema.Keys) }
	$planned = 0
	foreach ($id in $targets) {
		foreach ($provider in $myProvider) {
			if (-not $Schema.ContainsKey($id)) { Write-Host "[unsupported] $id/$provider — no documented config shape"; continue }
			if ($id -in @('codex', 'chatgpt')) { Write-Host "[unsupported] $id/$provider — no external model configuration supported"; continue }
			if ($id -eq 'claude') { Write-Host "[unsupported] claude/$provider — Anthropic/Bedrock/Foundry/Vertex only"; continue }
			if ($id -in @('copilot', 'github-copilot')) { Write-Host "[unsupported] $id/$provider — no OpenRouter/OpenCode Go"; continue }
			if ($id -eq 'dsh') { Write-Host "[unsupported] dsh/$provider — no config surface"; continue }
			if (($env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') -and $CIExcluded -contains $id) { Write-Host "[skip] $id/$provider — excluded in CI"; continue }
			$cfgPath = Get-ConfigPath -Id $id
			if (-not $cfgPath) { Write-Host "[unsupported] $id/$provider — no config path"; continue }
			Write-Host ('[plan] ' + $id.PadRight(14) + ' ' + $provider.PadRight(11) + ' ' + $cfgPath + ' (' + $Schema[$id] + ')')
			$planned++
			if (-not $myApply) { continue }
			$baseUrl = $Endpoint[$provider]
			$keyEnvName = $KeyEnv[$provider]
			$keyValue = Get-KeyMaterial -Name $keyEnvName
			$model = $myModel
			switch ($Schema[$id]) {
				'json' {
					switch ($id) {
						'cline' {
							Set-JsonValue -Path $cfgPath -PropertyPath @('lastUsedProvider') -Value $provider
							Set-JsonValue -Path $cfgPath -PropertyPath @('providers', $provider, 'settings', 'provider') -Value $provider
							Set-JsonValue -Path $cfgPath -PropertyPath @('providers', $provider, 'settings', 'model') -Value $model
							if ($keyValue) { Set-JsonValue -Path $cfgPath -PropertyPath @('providers', $provider, 'settings', 'apiKey') -Value $keyValue }
						}
						'crush' {
							if ($keyValue) { Set-JsonValue -Path $cfgPath -PropertyPath @('providers', $provider, 'api_key') -Value $keyValue }
							Set-JsonValue -Path $cfgPath -PropertyPath @('models', 'large', 'provider') -Value $provider
							Set-JsonValue -Path $cfgPath -PropertyPath @('models', 'large', 'model') -Value $model
						}
						'mmx' { Set-JsonValue -Path $cfgPath -PropertyPath @('defaultTextModel') -Value $model }
						'freehand' {
							Set-JsonValue -Path $cfgPath -PropertyPath @('provider') -Value 'openai-chat'
							Set-JsonValue -Path $cfgPath -PropertyPath @('api_base') -Value $baseUrl
							Set-JsonValue -Path $cfgPath -PropertyPath @('model') -Value $model
							if ($keyValue) { Set-JsonValue -Path $cfgPath -PropertyPath @('api_key_env') -Value $keyEnvName }
						}
					}
				}
				'json-pi' {
					Set-JsonValue -Path $cfgPath -PropertyPath @('defaultProvider') -Value $provider
					Set-JsonValue -Path $cfgPath -PropertyPath @('defaultModel') -Value $model
				}
				'toml' {
					switch ($id) {
						'kimi-code' {
							Set-ScalarLine -Path $cfgPath -Key 'default_model' -Value $model -Format 'toml'
							Set-TomlSectionField -Path $cfgPath -Section ('providers.' + $provider) -Field 'base_url' -Value $baseUrl
							Set-TomlSectionField -Path $cfgPath -Section ('providers.' + $provider) -Field 'type' -Value 'openai'
							if ($keyValue) { Set-TomlSectionField -Path $cfgPath -Section ('providers.' + $provider) -Field 'api_key' -Value $keyValue }
						}
						'codewhale' {
							Set-ScalarLine -Path $cfgPath -Key 'provider' -Value $provider -Format 'toml'
							Set-ScalarLine -Path $cfgPath -Key 'default_text_model' -Value $model -Format 'toml'
						}
						'vibe' { Set-ScalarLine -Path $cfgPath -Key 'active_model' -Value $model -Format 'toml' }
					}
				}
				'yaml' {
					switch ($id) {
						'goose' { Set-YamlProviderModel -Path $cfgPath -Name 'opencode_go' -Value $model }
						'minimax-code' { Set-ScalarLine -Path $cfgPath -Key 'defaultModel' -Value $model -Format 'yaml' }
						'omp' { Set-YamlNestedScalar -Path $cfgPath -Section 'modelRoles' -Key 'default' -Value $model }
					}
				}
				'yaml-model' {
					Set-YamlSectionField -Path $cfgPath -Section 'model' -Field 'provider' -Value $provider
					Set-YamlSectionField -Path $cfgPath -Section 'model' -Field 'base_url' -Value $baseUrl
					Set-YamlSectionField -Path $cfgPath -Section 'model' -Field 'default' -Value $model
					if ($keyValue) { Set-YamlSectionField -Path $cfgPath -Section 'model' -Field 'api_key' -Value $keyValue }
				}
				'toml-provider-block' { Set-TomlProviderBlock -Path $cfgPath -Name $provider -BaseUrl $baseUrl -Model $model }
			}
		}
	}
	Write-Host "$planned config target(s)$(if ($myApply) { ' applied' } else { ' planned' })"
	return
}

# capture
$env:AGENT_DETECT_FIXTURES_DIR = $FixturesDir
$env:PATH = (@($env:PATH) + (Split-Path -Parent $DevBinary)) -join [IO.Path]::PathSeparator
$workdir = Join-Path ([IO.Path]::GetTempPath()) ('agent-detect-ci-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
New-Item -ItemType Directory -Force -Path $workdir | Out-Null
Push-Location -LiteralPath $workdir
try {
	$attempted = 0
	$ok = 0
	$bad = 0
	foreach ($entry in $index.invocations.PSObject.Properties) {
		if ($attempted -ge $myMax) { Write-Info "capture budget reached ($myMax)"; break }
		if ($myFixture -and $entry.Name -ne $myFixture) { continue }
		$parts = Get-InvocationParts -Key $entry.Name -HarnessIds $harnessIds -ProviderIds $providerIds
		if (-not $parts -or $parts.Platform -ne $Platform) { continue }
		if ($selectedFixtureIds -notcontains $parts.Harness) { continue }
		if ($myProvider.Count -gt 0 -and $myProvider -notcontains $parts.Provider) { continue }
		if ($myFree) {
			$freeModels = if ($freeMap.PSObject.Properties[$parts.Provider]) { @($freeMap.PSObject.Properties[$parts.Provider].Value) } else { @() }
			if ($freeModels -notcontains $parts.Model) { continue }
		}
		$promptInvocation = @($entry.Value.prompt_invocation)
		$versionInvocation = @($entry.Value.version_invocation)
		if ($promptInvocation.Count -eq 0 -or $versionInvocation.Count -eq 0) { continue }
		$joined = $promptInvocation -join ' '
		$argvPinned = ($joined -match '--model|-m\\s|openrouter/|opencode-go/|--api-base')
		$selectorVars = @('OPENCODE_MODEL', 'KILO_MODEL', 'GOOSE_PROVIDER', 'GOOSE_MODEL', 'GOOSE_THINKING_EFFORT', 'COPILOT_MODEL', 'CURSOR_MODEL', 'VIBE_ACTIVE_PROVIDER', 'VIBE_ACTIVE_MODEL', 'CODEWHALE_PROVIDER', 'CODEWHALE_MODEL', 'PI_PROVIDER', 'PI_MODEL')
		foreach ($var in $selectorVars) { [Environment]::SetEnvironmentVariable($var, $null, 'Process') }
		$modelNode = $indexData.models | Where-Object { $_.id -eq $parts.Model } | Select-Object -First 1
		$providerSlug = if ($parts.Provider -eq 'opencodego') { 'opencode-go' } else { $parts.Provider }
		$modelSpec = if ($modelNode) { $providerSlug + '/' + $modelNode.name } else { $providerSlug + '/' + $parts.Model }
		$usedEnv = $false
		if (-not $argvPinned) {
			switch ($parts.Harness) {
				'opencode' { [Environment]::SetEnvironmentVariable('OPENCODE_MODEL', $modelSpec, 'Process'); $usedEnv = $true }
				'kilo' { [Environment]::SetEnvironmentVariable('KILO_MODEL', $modelSpec, 'Process'); $usedEnv = $true }
				'goose' {
					[Environment]::SetEnvironmentVariable('GOOSE_PROVIDER', $(if ($parts.Provider -eq 'opencodego') { 'opencode_go' } else { $parts.Provider }), 'Process')
					[Environment]::SetEnvironmentVariable('GOOSE_MODEL', $(if ($modelNode) { $modelNode.name } else { $parts.Model }), 'Process')
					[Environment]::SetEnvironmentVariable('GOOSE_THINKING_EFFORT', 'none', 'Process')
					$usedEnv = $true
				}
				'copilot' { [Environment]::SetEnvironmentVariable('COPILOT_MODEL', $modelSpec, 'Process'); $usedEnv = $true }
				'cursor' { [Environment]::SetEnvironmentVariable('CURSOR_MODEL', $modelSpec, 'Process'); $usedEnv = $true }
				'vibe' {
					[Environment]::SetEnvironmentVariable('VIBE_ACTIVE_PROVIDER', $parts.Provider, 'Process')
					[Environment]::SetEnvironmentVariable('VIBE_ACTIVE_MODEL', $modelSpec, 'Process')
					$usedEnv = $true
				}
				'codewhale' {
					[Environment]::SetEnvironmentVariable('CODEWHALE_PROVIDER', $parts.Provider, 'Process')
					[Environment]::SetEnvironmentVariable('CODEWHALE_MODEL', $modelSpec, 'Process')
					$usedEnv = $true
				}
				'pi' {
					[Environment]::SetEnvironmentVariable('PI_PROVIDER', $parts.Provider, 'Process')
					[Environment]::SetEnvironmentVariable('PI_MODEL', $modelSpec, 'Process')
					$usedEnv = $true
				}
			}
		}
		if (-not $usedEnv -and -not $argvPinned) {
			$ruleId = if ($RuleHarnessId.ContainsKey($parts.Harness)) { $RuleHarnessId[$parts.Harness] } else { $parts.Harness }
			$cfgArgs = @('-File', (Join-Path $PSScriptRoot 'harness-providers.ps1'), '-Action', 'configure', '-Harness', $ruleId, '-Provider', $parts.Provider, '-Model', $modelSpec, '-Apply')
			if ($FromEnvironment) { $cfgArgs += '-FromEnvironment' } else { $cfgArgs += @('-EnvFile', $EnvFile) }
			& pwsh @cfgArgs | Out-Host
			if ($LASTEXITCODE -ne 0) { $bad++; Write-Fail "config apply failed: $($entry.Name)"; continue }
		}
		$attempted++
		$log = Join-Path $TmpDir "$($entry.Name).ci.log"
		$fixture = Join-Path $FixturesDir "$($entry.Name).json"
		$before = if (Test-Path -LiteralPath $fixture) { (Get-Item -LiteralPath $fixture).LastWriteTimeUtc } else { [datetime]::MinValue }
		Write-Info "capture: $($entry.Name)"
		if (-not (Invoke-Harness -Argv $versionInvocation -LogPath "$log.version")) { $bad++; Write-Fail "version probe failed: $($entry.Name)"; continue }
		$argv = @($promptInvocation | ForEach-Object { if ($_ -eq '<prompt>') { $launchPrompt } else { $_ } })
		if ($ThinkingFlags.ContainsKey($parts.Harness)) {
			$flag = @($ThinkingFlags[$parts.Harness])
			$argv = @($argv[0]) + $flag + @($argv | Select-Object -Skip 1)
		}
		Write-Info "invoke: $($argv -join ' ')"
		if (-not (Invoke-Harness -Argv $argv -LogPath $log)) { $bad++; Write-Fail "launch failed: $($entry.Name)"; continue }
		$after = if (Test-Path -LiteralPath $fixture) { (Get-Item -LiteralPath $fixture).LastWriteTimeUtc } else { [datetime]::MinValue }
		if ($after -gt $before) { $ok++ } else { $bad++; Write-Fail "no fixture written: $($entry.Name)" }
	}
	Write-Host "$ok capture(s) landed, $bad failed, of $attempted attempted"
} finally {
	Pop-Location
}
