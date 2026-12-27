#!/usr/bin/env pwsh
#Requires -Version 7.6

<#
.SYNOPSIS
agent-detect — install the test-matrix harnesses (macOS, Linux, Windows).

.DESCRIPTION
Interactive on a user machine: pick harnesses and actions from the multiselect. Each row's radios sit beneath its title and description — a missing harness offers `○ install`; an installed harness offers `○ upgrade    ○ uninstall`. The radios are a hybrid: at most one set per row, none required — space sets the focused action (clearing its sibling), space again unsets, left/right or h/l move between a row's actions. After Enter, each chosen action walks a method menu before anything runs.
Non-interactive on CI: pass -Yes (or run under CI=true) and every missing harness installs through its first available method — the flow the daemon runner uses.
Pass -Upgrade to upgrade only the harnesses already installed, through each one's first available method; missing harnesses are reported and skipped.

Method preference (policy - see CONTRIBUTING.md "per-harness install"):

- Windows: scoop before winget before the app store; npm before custom installers
  - exception: OpenCode Desktop uses the official direct NSIS installer (exe) only - never Scoop; the app self-updates into
    %LOCALAPPDATA%\Programs\ai.opencode.desktop and a Scoop copy becomes stale and duplicates the install
- macOS: homebrew before npm for the harnesses with a native tap; custom installers last
- Linux: npm before anything; soar appimages before flatpak (both wait for verified package ids); custom installers last
  - a method whose tool is missing prompts to install it (non-interactive runs bootstrap it); if the tool cannot be added, the next method in the list is tried

The per-harness registry (probe binary, per-OS methods, package names, custom installers) lives in this one script — add a harness here when its rule lands.

.EXAMPLE
pwsh -File ./scripts/install-harnesses.ps1

.EXAMPLE
pwsh -File ./scripts/install-harnesses.ps1 -Yes

.EXAMPLE
pwsh -File ./scripts/install-harnesses.ps1 -Upgrade

.EXAMPLE
pwsh -File ./scripts/install-harnesses.ps1 -Check

.EXAMPLE
pwsh -File ./scripts/install-harnesses.ps1 -Apps
#>
[CmdletBinding()]
param(
	[switch]$Yes,
	[switch]$Upgrade,
	[switch]$Check,
	[switch]$List,
	[switch]$Apps,
	[switch]$Uninstall,
	[switch]$PurgeData,
	[switch]$DryRun,
	[string[]]$Harness,
	[switch]$Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

if ($Help) {
	@'
usage: pwsh -File ./scripts/install-harnesses.ps1 [-Yes] [-Upgrade] [-Check] [-List] [-Apps] [-Uninstall [-PurgeData] [-DryRun]] [-Harness <id>[,<id>]]

  (no flags)  interactive: pick harnesses and actions from the radios, then a method per action
  -Yes        non-interactive: install every harness through its first available method
  -Upgrade    non-interactive: upgrade every installed harness through its first available method; install nothing
  -Check      probe every harness binary and desktop app and print the state + app install source; install nothing
  -List       print the registry (id, probe, methods for this platform) and the desktop-app patterns, then exit
  -Apps       list detected desktop apps with their install source (Homebrew cask / Mac App Store / manual) and exit
  -Uninstall  non-interactive: remove selected harnesses through their package manager (casks use --zap)
  -PurgeData  with -Uninstall: also delete each harness's config/cache/session data, even if the harness binary is already gone (destructive)
  -DryRun     print the uninstall + purge plan without changing anything
  -Harness    restrict to the named harness ids (comma separated)

CI=true or GITHUB_ACTIONS=true in the environment implies non-interactive installs (-Yes); -Upgrade/-Uninstall remain their own actions.
'@ | Write-Host
	exit 0
}
if (($env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') -and -not ($Upgrade -or $Uninstall -or $Check -or $List -or $Apps)) { $Yes = $true }
$NonInteractive = $Yes -or $Upgrade -or $Uninstall
# -File passes "a,b" as one argument (pwsh -Command is what splits commas), so split it here
if ($Harness) { $Harness = @($Harness | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
[object[]]$modes = @($Yes, $Upgrade, $Check, $List, $Apps, $Uninstall | Where-Object { $_ })
if ($modes.Count -gt 1) { throw 'only one action flag is allowed: -Yes, -Upgrade, -Check, -List, -Apps or -Uninstall' }
if ($PurgeData -and -not $Uninstall) { throw '-PurgeData requires -Uninstall' }
if ($DryRun -and -not $Uninstall) { throw '-DryRun requires -Uninstall' }

# --- platform ----------------------------------------------------------------

$Platform = if ($IsMacOS) { 'Darwin' } elseif ($IsLinux) { 'Linux' } elseif ($IsWindows) { 'Windows' } else { $null }
if (-not $Platform) { throw 'unsupported platform: install-harnesses.ps1 runs on macOS, Linux, and Windows' }

# The desktop installer URLs are arch-specific; the host's CPU decides which one the exe method downloads.
$ProcessArch = if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -match 'Arm64') { 'arm64' } else { 'x64' }

# npm may sit behind the user's node-env wrapper (a dorothy command that exposes a node.js environment): when plain npm is not on PATH, every npm invocation runs as "node-env -- npm ...". The array form splats into the & call operator.
$NpmCommand = if (Get-Command npm -ErrorAction Ignore) {
	@('npm')
} elseif (Get-Command node-env -ErrorAction Ignore) {
	@('node-env', '--', 'npm')
} else {
	$null
}

# Installers may place binaries in XDG_BIN_HOME (default ~/.local/bin) or the npm global prefix bin (behind node-env when plain npm is off PATH), which is fine — but those directories are not always on PATH in the current session, so the probe resolves all three and reports where the binary is.
$XdgBinHome = if ($env:XDG_BIN_HOME) { $env:XDG_BIN_HOME } else { Join-Path $HOME '.local/bin' }
$NpmGlobalBin = $null
if ($NpmCommand) {
	try {
		# the prefix query runs through the same routing as installs (node-env -- npm ...)
		$npmPrefix = [string](& $NpmCommand prefix -g | Select-Object -First 1)
		if ($npmPrefix) {
			$npmPrefix = $npmPrefix.Trim()
			$NpmGlobalBin = $IsWindows ? $npmPrefix : (Join-Path $npmPrefix 'bin')
		}
	} catch { $NpmGlobalBin = $null }
}

# --- registry ---------------------------------------------------------------- Probe: the binary agent-detect's invocations table probes with --version. Methods: the ordered install methods per platform (the policy above sets the order).

$Registry = @(
	[pscustomobject]@{ Id = 'cline'; Label = 'Cline CLI'; Probe = 'cline'; Methods = @{ Darwin = @('npm'); Linux = @('npm'); Windows = @('npm') } }
	[pscustomobject]@{ Id = 'kimi-code'; Label = 'Kimi Code'; Probe = 'kimi'; Methods = @{ Darwin = @('npm'); Linux = @('npm'); Windows = @('scoop', 'npm') } }
	[pscustomobject]@{ Id = 'mmx'; Label = 'MMX (MiniMax M3 CLI)'; Probe = 'mmx'; Methods = @{ Darwin = @('npm'); Linux = @('npm'); Windows = @('npm') } }
	[pscustomobject]@{ Id = 'pi'; Label = 'pi (π coding agent)'; Probe = 'pi'; Methods = @{ Darwin = @('npm'); Linux = @('npm'); Windows = @('scoop', 'npm') } }
	[pscustomobject]@{ Id = 'qwen'; Label = 'Qwen Code'; Probe = 'qwen'; Methods = @{ Darwin = @('brew', 'npm'); Linux = @('npm', 'brew'); Windows = @('npm') } }
	[pscustomobject]@{ Id = 'kilo'; Label = 'Kilo Code'; Probe = 'kilo'; Methods = @{ Darwin = @('brew', 'npm'); Linux = @('npm', 'brew'); Windows = @('npm') } }
	[pscustomobject]@{ Id = 'omp'; Label = 'oh-my-pi (omp)'; Probe = 'omp'; Methods = @{ Darwin = @('brew'); Linux = @('custom'); Windows = @('custom') } }
	# reasonix 2.x: the Homebrew cask is unreadable on Homebrew 7.0.11-148 (undefined local variable staged_path), so npm is the only scripted method
	[pscustomobject]@{ Id = 'reasonix'; Label = 'Reasonix'; Probe = 'reasonix'; Methods = @{ Darwin = @('npm'); Linux = @('npm'); Windows = @('scoop', 'npm') } }
	[pscustomobject]@{ Id = 'crush'; Label = 'Crush'; Probe = 'crush'; Methods = @{ Darwin = @('brew', 'npm'); Linux = @('npm', 'brew'); Windows = @('scoop', 'winget', 'npm') } }
	# OpenCode is v2-only. The scoop manifest now tracks v2 (opencode2 remains only as a compatibility shim), so Windows prefers scoop and falls back to npm.
	# macOS prefers npm: the Homebrew formula lags the npm release, and Homebrew no longer bottles Intel macOS (CI runs macos-15-intel).
	[pscustomobject]@{ Id = 'opencode'; Label = 'OpenCode'; Probe = 'opencode'; Methods = @{ Darwin = @('npm', 'brew'); Linux = @('npm', 'brew'); Windows = @('scoop', 'npm') } }
	# OpenCode desktop folds onto the `opencode` harness rule via its `opencode-desktop` variation, so this row is installation-only.
	# macOS uses the official cask, Windows the official NSIS installer only, and Linux the rolling AppImage URL via soar (bootstrapping
	# soar when absent) with the official RPM as fallback. Never add a Windows Scoop method: the desktop app self-updates outside
	# package managers into %LOCALAPPDATA%\Programs\ai.opencode.desktop, leaving a Scoop copy stale and duplicating the install.
	# The two Linux probes match that rule's desktop binary names.
	[pscustomobject]@{
		Id = 'opencode-desktop'
		Label = 'OpenCode desktop app'
		Probe = @('opencode-desktop-linux', 'ai.opencode')
		# Windows is the official per-user NSIS install (no Appx identity, no PATH shim), so its App value is a path.
		# Scoop keeps the desktop app under scoop\apps\opencode-desktop\current; both the Rune (opencode-desktop.exe) and legacy (OpenCode.exe) layouts exist.
		App = @{ Darwin = '/Applications/OpenCode.app'; Windows = @(
			"$env:LOCALAPPDATA\Programs\ai.opencode.desktop\opencode-desktop.exe",
			"$env:LOCALAPPDATA\Programs\ai.opencode.desktop\OpenCode.exe",
			"$HOME\scoop\apps\opencode-desktop\current\opencode-desktop.exe",
			"$HOME\scoop\apps\opencode-desktop\current\OpenCode.exe"
		) }
		Methods = @{ Darwin = @('brew'); Linux = @('soar', 'rpm'); Windows = @('exe') }
	}
	[pscustomobject]@{ Id = 'dsh'; Label = 'DeepSeek Harness — dsh (developer preview)'; Probe = 'dsh'; Methods = @{ Darwin = @('npm'); Linux = @('npm'); Windows = @('npm') } }
	[pscustomobject]@{ Id = 'codewhale'; Label = 'CodeWhale'; Probe = 'codewhale'; Methods = @{ Darwin = @('brew', 'npm'); Linux = @('brew', 'npm'); Windows = @('scoop', 'npm') } }
	[pscustomobject]@{ Id = 'minimax-code'; Label = 'MiniMax Code (mcode)'; Probe = 'mcode'; Methods = @{ Darwin = @('npm'); Linux = @('npm'); Windows = @('npm') } }
	[pscustomobject]@{ Id = 'vibe'; Label = 'Mistral Vibe'; Probe = 'vibe'; Methods = @{ Darwin = @('uv'); Linux = @('uv'); Windows = @('uv') } }
	[pscustomobject]@{ Id = 'freehand'; Label = 'Freehand'; Probe = 'freehand'; Methods = @{ Darwin = @('uv'); Linux = @('uv'); Windows = @('uv') } }
	# Cursor CLI (cursor-agent) is deprecated into the Grok Build TUI — its install row is removed, but the rule, index and desktop detection stay.
	# Cursor CLI is deprecated into the Grok Build TUI: install disabled, uninstall retained so the binary can still be removed.
	[pscustomobject]@{ Id = 'cursor'; Label = 'Cursor CLI (deprecated)'; Probe = 'cursor-agent'; UninstallOnly = $true; Methods = @{ Darwin = @('brew'); Linux = @('custom'); Windows = @('custom') } }
	[pscustomobject]@{ Id = 'copilot'; Label = 'GitHub Copilot CLI'; Probe = 'copilot'; Methods = @{ Darwin = @('brew'); Linux = @('npm'); Windows = @('scoop', 'npm') } }
	# Codex CLI is install-only until its rule lands (CONTRIBUTING pending list). Homebrew ships it as the `codex` cask, not a formula.
	# The desktop app is retired standalone and now ships in the ChatGPT app; the `chatgpt` row below is install-only with real app detection.
	# On Windows the CLI is scoop `codex` / winget `OpenAI.Codex`; the app is winget `OpenAI.ChatGPT` — do not swap the two package ids.
	[pscustomobject]@{ Id = 'codex'; Label = 'OpenAI Codex CLI'; Probe = 'codex'; Methods = @{ Darwin = @('brew', 'npm'); Linux = @('npm'); Windows = @('scoop', 'winget', 'npm') } }
	# ChatGPT desktop app (Codex now lives inside it): macOS cask, Windows MSIX, Linux preview. App = the real detection surface; Linux has a `chatgpt` binary, macOS/Windows do not.
	[pscustomobject]@{
		Id = 'chatgpt'
		Label = 'ChatGPT desktop app (Codex)'
		Probe = 'chatgpt'
		App = @{ Darwin = '/Applications/ChatGPT.app'; Windows = 'OpenAI.Codex'; Linux = 'chatgpt' }
		Methods = @{ Darwin = @('brew'); Linux = @('manual'); Windows = @('winget') }
	}
	[pscustomobject]@{ Id = 'hermes'; Label = 'Hermes (contributor scope)'; Probe = 'hermes'; Methods = @{ Darwin = @('custom'); Linux = @('custom'); Windows = @('custom') } }
	[pscustomobject]@{ Id = 'goose'; Label = 'Goose (contributor scope)'; Probe = 'goose'; Methods = @{ Darwin = @(); Linux = @(); Windows = @('scoop') } }
	[pscustomobject]@{ Id = 'autoclaw'; Label = 'AutoClaw (desktop app)'; Probe = 'autoclaw'; Methods = @{ Darwin = @('manual'); Linux = @('manual'); Windows = @('manual') } }
)

# Desktop apps are a second install surface, separate from the CLI probe: a harness can be installed as an app with no
# binary on PATH. macOS resolves them by bundle id first, then app-folder name, across every mounted volume's Applications
# folder (not just /Applications) so apps kept on a secondary drive still resolve. Bundle ids are optional - a name-only
# entry still detects an app whose identifier is unknown. Windows uses install paths and can run the app's uninstaller;
# installers stay in $Registry.
$DesktopApps = @(
	[pscustomobject]@{
		Id = 'cline-desktop'; HarnessId = 'cline'; Label = 'Cline desktop app'; BundleIds = @('bot.cline.app'); Names = @('Cline.app')
		WindowsPaths = @("$env:LOCALAPPDATA\Cline\cline-app.exe")
		WindowsInstallDirs = @("$env:LOCALAPPDATA\Cline")
		WindowsUninstall = @{ Path = "$env:LOCALAPPDATA\Cline\uninstall.exe"; Args = @('/S') }
		WindowsProcesses = @('cline-app', 'cline-cli')
	}
	[pscustomobject]@{
		Id = 'kilo-desktop'; HarnessId = 'kilo'; Label = 'Kilo desktop app'; BundleIds = @('ai.kilo.desktop'); Names = @('Kilo.app')
		WindowsPaths = @("$env:LOCALAPPDATA\KiloDesktop\kilo-desktop.exe")
		WindowsInstallDirs = @("$env:LOCALAPPDATA\KiloDesktop")
		WindowsUninstall = @{ Path = "$env:LOCALAPPDATA\KiloDesktop\Update.exe"; Args = @('--uninstall') }
		WindowsProcesses = @('kilo-desktop')
	}
	[pscustomobject]@{ Id = 'minimax-code-desktop'; HarnessId = 'minimax-code'; Label = 'MiniMax Code desktop app'; BundleIds = @('com.minimax.agent'); Names = @('MiniMax Code.app') }
	[pscustomobject]@{ Id = 'vibe-desktop'; HarnessId = 'vibe'; Label = 'Vibe desktop app'; BundleIds = @('ai.mistral.lechat.desktop'); Names = @('Vibe.app') }
	[pscustomobject]@{ Id = 'zcode'; HarnessId = 'zcode'; Label = 'ZCode desktop app'; BundleIds = @('dev.zcode.app'); Names = @('ZCode.app') }
	# Windows mixes install sources: the official direct installer/updater lives under LOCALAPPDATA\Programs\ai.opencode.desktop,
	# while Scoop keeps every version under scoop\apps\opencode-desktop\<version> (with `current` as a junction to the newest).
	# Rune ships opencode-desktop.exe; the legacy Electron desktop ships OpenCode.exe. List every matching version so duplicates are visible.
	[pscustomobject]@{
		Id = 'opencode-rune'; HarnessId = 'opencode'; Label = 'OpenCode (Rune) desktop app'; BundleIds = @('anomaly.opencode-rune'); Names = @('OpenCode (Rune).app')
		WindowsPaths = @(
			"$env:LOCALAPPDATA\Programs\ai.opencode.desktop\opencode-desktop.exe",
			"$HOME\scoop\apps\opencode-desktop\*\opencode-desktop.exe"
		)
	}
	[pscustomobject]@{
		Id = 'opencode-desktop'; HarnessId = 'opencode'; Label = 'OpenCode desktop app'; BundleIds = @('ai.opencode.desktop'); Names = @('OpenCode.app')
		WindowsPaths = @(
			"$env:LOCALAPPDATA\Programs\ai.opencode.desktop\OpenCode.exe",
			"$HOME\scoop\apps\opencode-desktop\*\OpenCode.exe"
		)
	}
	[pscustomobject]@{ Id = 'chatgpt'; HarnessId = 'codex'; Label = 'ChatGPT desktop app (Codex)'; BundleIds = @(); Names = @('ChatGPT.app') }
	[pscustomobject]@{ Id = 'cursor-desktop'; HarnessId = 'cursor'; Label = 'Cursor desktop app'; BundleIds = @(); Names = @('Cursor.app') }
	[pscustomobject]@{ Id = 'zed'; HarnessId = 'zed'; Label = 'Zed'; BundleIds = @('dev.zed.Zed'); Names = @('Zed.app') }
	[pscustomobject]@{ Id = 'github-copilot'; HarnessId = 'github-copilot'; Label = 'GitHub Copilot desktop app'; BundleIds = @(); Names = @('GitHub Copilot.app') }
	[pscustomobject]@{ Id = 'autoclaw'; HarnessId = 'autoclaw'; Label = 'AutoClaw desktop app'; BundleIds = @('com.zhipuai.autoclaw'); Names = @('AutoClaw.app') }
)

$NpmPackage = @{
	cline = 'cline'
	'kimi-code' = '@moonshot-ai/kimi-code'
	mmx = 'mmx-cli'
	pi = '@earendil-works/pi-coding-agent'
	qwen = '@qwen-code/qwen-code'
	kilo = '@kilocode/cli'
	omp = '@oh-my-pi/pi-coding-agent'
	reasonix = 'reasonix'
	crush = '@charmland/crush'
	opencode = '@opencode/cli'
	dsh = '@deepseek-ai/dsh'
	codewhale = 'codewhale'
	'minimax-code' = '@minimax-ai/code'
	codex = '@openai/codex'
	copilot = '@github/copilot'
}
# npm install/upgrade specs that must name a dist-tag: dsh publishes prereleases only, and npm resolves a bare name as "*",
# which semver excludes (ETARGET). Uninstall keeps the bare package name.
$NpmTag = @{
	dsh = '@latest'
}
$BrewPackage = @{
	qwen = 'qwen-code'
	kilo = 'Kilo-Org/tap/kilo'
	omp = 'can1357/tap/omp'
	crush = 'charmbracelet/tap/crush'
	opencode = 'opencode'
	'opencode-desktop' = 'opencode-desktop'
	codewhale = 'Hmbown/deepseek-tui/codewhale'
	copilot = 'copilot-cli'
	codex = 'codex'
	chatgpt = 'chatgpt'
	cursor = 'cursor-cli'
}
$BrewCask = @{
	copilot = $true
	codex = $true
	chatgpt = $true
	'opencode-desktop' = $true
	cursor = $true
}
# Extra npm args per package. npm 12 blocks dependency lifecycle scripts by default, so each harness's observed
# scripted dependencies get an explicit allow-list. npm reads --allow-scripts as an array: repeat the flag per package
# (the comma form is ignored by npm 12 and leaves the scripts blocked).
$NpmExtraArgs = @{
	cline        = @('--allow-scripts=cline', '--allow-scripts=protobufjs')
	'kimi-code'  = @('--allow-scripts=@moonshot-ai/kimi-code')
	pi           = @('--allow-scripts=protobufjs')
	qwen         = @('--allow-scripts=@qwen-code/audio-capture')
	kilo         = @('--allow-scripts=@kilocode/cli')
	crush        = @('--allow-scripts=@charmland/crush')
	opencode     = @('--allow-scripts=@opencode/cli')
	dsh          = @('--allow-scripts=@deepseek-ai/dsh-subprocess-local', '--allow-scripts=koffi', '--allow-scripts=node-pty', '--allow-scripts=protobufjs')
	'minimax-code' = @('--include=optional', '--allow-scripts=@minimax-ai/code', '--allow-scripts=better-sqlite3')
}

# Uninstall overrides: package-manager removals that need extra flags, or a harness-owned uninstaller.
$UninstallOverride = @{
	codex   = @{ Method = 'brew'; Args = @('uninstall', '--zap', '--cask', 'codex') }
	copilot = @{ Method = 'brew'; Args = @('uninstall', '--zap', '--cask', 'copilot-cli') }
	cursor  = @{ Method = 'brew'; Args = @('uninstall', '--zap', '--cask', 'cursor-cli') }
	claude  = @{ Method = 'brew'; Args = @('uninstall', '--zap', '--cask', 'claude-code') }
	harmes  = @{ Method = 'custom'; Bin = 'hermes'; Args = @('uninstall', '--full', '--yes') }
}
# Harness-owned purge steps run before the package manager removal.
$PreUninstall = @{
	codewhale = @{ Bin = 'codewhale'; Args = @('uninstall', '--purge-data', '--yes') }
}
# Config/cache/session data left behind by package uninstalls. Used only by -Uninstall -PurgeData.
# Paths cover each harness's HOME dot-dir plus its Windows AppData locations (browse and other installers
# detect harnesses from these directories, so leftovers keep configurators writing to uninstalled harnesses).
$HarnessDataPaths = @{
	cline        = @('~/.cline', '~/AppData/Local/bot.cline.app')
	'kimi-code'  = @('~/.kimi-code', '~/AppData/Local/kimi-code')
	mmx          = @('~/.mmx')
	pi           = @('~/.pi')
	qwen         = @('~/.qwen')
	kilo         = @('~/.local/share/kilo', '~/.config/kilo', '~/.cache/kilo', '~/.local/state/kilo', '~/.local/state/kilo-sandbox-policy', '~/AppData/Roaming/Kilo', '~/AppData/Roaming/Kilo Desktop')
	omp          = @('~/.omp')
	reasonix     = @('~/.reasonix', '~/Library/Caches/reasonix', '~/AppData/Roaming/reasonix', '~/AppData/Local/reasonix')
	crush        = @('~/.local/share/crush', '~/.config/crush', '~/.crush', '~/AppData/Local/crush')
	dsh          = @('~/.dsh')
	codewhale    = @('~/.codewhale')
	'minimax-code' = @('~/.minimax')
	vibe         = @('~/.vibe')
	freehand     = @('~/.freehand')
	copilot      = @('~/.copilot', '~/Library/Caches/copilot', '~/.config/gh-copilot', '~/.config/githubnext__github-copilot-cli.json', '~/AppData/Local/copilot')
	codex        = @('~/.codex')
	hermes       = @('~/.hermes')
	goose        = @('~/.config/goose', '~/.local/share/goose', '~/AppData/Roaming/Block/goose')
	cursor       = @('~/.cursor', '~/.config/cursor', '~/Library/Caches/cursor-compile-cache', '~/Library/Application Support/Cursor', '~/AppData/Roaming/Cursor', '~/AppData/Local/cursor-compile-cache', '~/scoop/persist/cursor-cli')
	claude       = @('~/.claude', '~/.claude.json', '~/Library/Application Support/Claude', '~/Library/Application Support/Claude-3p', '~/Library/Caches/com.anthropic.claudefordesktop')
	zcode        = @('~/.zcode', '~/AppData/Roaming/ZCode', '~/AppData/Local/@zcodedesktop-updater')
}
$ScoopPackage = @{
	pi = 'pi-coding-agent'
	omp = 'oh-my-pi'
	reasonix = 'reasonix'
	crush = 'crush'
	opencode = 'opencode'
	codewhale = 'codewhale'
	'kimi-code' = 'kimi-code'
	copilot = 'copilot-cli'
	codex = 'codex'
	goose = 'goose-cli'
}
$WingetPackage = @{
	crush = 'charmbracelet.crush'
	codex = 'OpenAI.Codex'
	chatgpt = 'OpenAI.ChatGPT'
}
$UvPackage = @{ vibe = 'mistral-vibe'; freehand = 'freehand-ai' }
# soar and flatpak ids stay empty until verified against the package indexes; the methods are wired so a verified id only needs one entry here.
$SoarPackage = @{}
$FlatpakPackage = @{}
# The desktop app publishes rolling "latest" installer URLs (the alias always serves the current release). soar records a direct
# URL as a local package with no update feed, so the app's own updater keeps the AppImage current in place; re-running the URL with
# --force is the scripted upgrade. The RPM/EXE URLs are the fallbacks for hosts where soar cannot be added.
$SoarUrl = @{ 'opencode-desktop' = 'https://opencode.ai/update/api/latest/desktop/opencode/opencode-desktop-linux-x86_64.AppImage' }
$RpmUrl = @{ 'opencode-desktop' = 'https://opencode.ai/update/api/latest/desktop/opencode/opencode-desktop-linux-x86_64.rpm' }
$ExeUrl = @{
	'opencode-desktop' = @{
		x64 = 'https://opencode.ai/update/api/latest/desktop/opencode/opencode-desktop-win-x64.exe'
		arm64 = 'https://opencode.ai/update/api/latest/desktop/opencode/opencode-desktop-win-arm64.exe'
	}
}
# Tools the script can add itself (user-space installers). A missing tool with an entry here is offered for installation;
# a declined or failed bootstrap falls through to the row's next method. Other tools (scoop/winget/flatpak) have no scripted
# bootstrap and stay unavailable when absent.
$ToolBootstrap = @{
	soar = 'curl -fsSL https://soar.qaidvoid.dev/install.sh | sh'
	brew = '/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
	uv = 'curl -LsSf https://astral.sh/uv/install.sh | sh'
}
# Windows has no unzip in Git Bash, so use the PowerShell installer there.
$ToolBootstrapWindows = @{
	uv = 'irm https://astral.sh/uv/install.ps1 | iex'
}

# the radio colors: install adds (gold), upgrade refreshes, uninstall removes
$ActionColors = @{
	install   = $PSStyle.Foreground.BrightYellow
	upgrade   = $PSStyle.Foreground.Green
	uninstall = $PSStyle.Foreground.Red
}

# --- helpers ------------------------------------------------------------------

function Write-Info { param([string]$Message) Write-Host "$($PSStyle.Foreground.BrightBlue)info $Message$($PSStyle.Reset)" }
function Write-Fail { param([string]$Message) Write-Host "$($PSStyle.Foreground.Red)fail $Message$($PSStyle.Reset)" }

function Get-NpmSpec {
	# install/upgrade need the dist-tag when a package publishes prereleases only; uninstall always uses the bare NpmPackage name.
	param([Parameter(Mandatory)] [string]$Id)
	if ($NpmTag.ContainsKey($Id)) { return "$($NpmPackage[$Id])$($NpmTag[$Id])" }
	return $NpmPackage[$Id]
}

function Resolve-HarnessBinary {
	# PATH first, then XDG_BIN_HOME, then the npm global prefix bin. Probe may be a list of names (the desktop app ships as
	# `opencode-desktop-linux` via soar and `ai.opencode` via rpm). Returns the binary's path, or $null.
	param([Parameter(Mandatory)] [string[]]$Probe)
	$onPath = Get-Command $Probe -ErrorAction Ignore | Select-Object -First 1
	if ($onPath) { return $onPath.Source }
	$names = if ($IsWindows) { @($Probe | ForEach-Object { $_; "$_.exe"; "$_.cmd" }) } else { @($Probe) }
	foreach ($dir in @($XdgBinHome, $NpmGlobalBin)) {
		if (-not $dir) { continue }
		foreach ($name in $names) {
			$candidate = Join-Path $dir $name
			if (Test-Path $candidate) { return $candidate }
		}
	}
	return $null
}

function Test-WindowsAppxPackage {
	# PowerShell 7 cannot load the Appx module on Windows 10 (0x80131539); Windows PowerShell 5.1 can.
	param([Parameter(Mandatory)] [string]$Name)
	try {
		return [bool](Get-AppxPackage -Name $Name -ErrorAction Stop)
	} catch {
		try {
			$count = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -Command "@(Get-AppxPackage -Name '$Name' -ErrorAction SilentlyContinue).Count" 2>$null
			return ("$count".Trim() -match '^[1-9]')
		} catch { return $false }
	}
}

function Get-WindowsAppxVersion {
	param([Parameter(Mandatory)] [string]$Name)
	try {
		$pkg = @(Get-AppxPackage -Name $Name -ErrorAction Stop) | Select-Object -First 1
		if ($pkg) { return [string]$pkg.Version }
	} catch {
		try {
			$v = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -Command "Get-AppxPackage -Name '$Name' | Select-Object -First 1 -ExpandProperty Version" 2>$null
			if ($v) { return ([string]$v).Trim() }
		} catch {}
	}
	return 'unknown'
}

# --- desktop app discovery ------------------------------------------------------------
# The install registry's App values are single paths; app detection here is broader: every mounted volume's
# Applications folder is scanned, and matches are made by bundle id (preferred) or app-folder name. The index
# is built once per run and reused by -Check, -Apps, and the registry's own app surface.

$script:MacAppIndex = $null

function Get-MacApplicationsRoots {
	$roots = @('/Applications', '/System/Applications', (Join-Path $HOME 'Applications'))
	if (Test-Path -LiteralPath '/Volumes') {
		$roots += @(Get-ChildItem -LiteralPath '/Volumes' -Directory -Force -ErrorAction Ignore |
			ForEach-Object { Join-Path $_.FullName 'Applications' })
	}
	return @($roots | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -Unique)
}

function Get-MacAppIndex {
	if ($null -ne $script:MacAppIndex) { return $script:MacAppIndex }
	$apps = [System.Collections.Generic.List[object]]::new()
	foreach ($root in Get-MacApplicationsRoots) {
		foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory -Filter '*.app' -Recurse -Depth 2 -ErrorAction Ignore)) {
			$plist = Join-Path $dir.FullName 'Contents/Info.plist'
			if (-not (Test-Path -LiteralPath $plist)) { continue }
			$bundleId = ''
			$version = 'unknown'
			try {
				$bundleId = [string](& /usr/bin/plutil -extract CFBundleIdentifier raw -o - $plist 2>$null | Select-Object -First 1)
				$foundVersion = [string](& /usr/bin/plutil -extract CFBundleShortVersionString raw -o - $plist 2>$null | Select-Object -First 1)
				if ($foundVersion.Trim()) { $version = $foundVersion.Trim() }
			} catch {}
			$apps.Add([pscustomobject]@{ Path = $dir.FullName; Name = $dir.Name; BundleId = $bundleId.Trim(); Version = $version })
		}
	}
	$script:MacAppIndex = @($apps)
	return $script:MacAppIndex
}

function Resolve-MacApp {
	# Match an app-folder name (from a registry App path) anywhere in the scanned roots.
	param([Parameter(Mandatory)] [string]$Name)
	return (Get-MacAppIndex | Where-Object { $_.Name -eq $Name } | Select-Object -First 1)
}

function Get-WindowsDesktopVersion {
	# Prefer the app's own CLI version file (2.6.6 for Rune, 2.4.1 for the legacy Electron desktop), then Scoop manifest,
	# then the uninstall registry's DisplayVersion (matches the user-visible release), then file metadata.
	param([Parameter(Mandatory)] [string]$Path)
	$dir = Split-Path -Parent $Path
	if ($dir) {
		foreach ($versionFile in @((Join-Path $dir 'opencode-cli.version'), (Join-Path (Join-Path $dir 'resources') 'opencode-cli.version'))) {
			if (Test-Path -LiteralPath $versionFile) {
				try {
					$text = ([string](Get-Content -LiteralPath $versionFile -Raw)).Trim()
					if ($text) { return $text }
				} catch {}
			}
		}
		$manifest = Join-Path $dir 'scoop-manifest.json'
		if (Test-Path -LiteralPath $manifest) {
			try {
				$version = [string](Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json).version
				if ($version.Trim()) { return $version.Trim() }
			} catch {}
		}
		$clean = $dir.TrimEnd('\')
		foreach ($root in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
			foreach ($item in @(Get-ItemProperty $root -ErrorAction Ignore)) {
				if (-not $item.PSObject.Properties['InstallLocation']) { continue }
				$location = [string]$item.InstallLocation
				if (-not $location) { continue }
				if ($location.Trim().Trim('"').TrimEnd('\') -ieq $clean -and $item.PSObject.Properties['DisplayVersion'] -and $item.DisplayVersion) {
					return ([string]$item.DisplayVersion).Trim()
				}
			}
		}
	}
	try {
		$vi = (Get-Item -LiteralPath $Path).VersionInfo
		if ($vi.ProductVersion) { return ([string]$vi.ProductVersion).Trim() }
		if ($vi.FileVersion) { return ([string]$vi.FileVersion).Trim() }
	} catch {}
	return 'unknown'
}

function Get-WindowsDesktopPaths {
	# Expand literal paths and Scoop version globs. Scoop's `current` entry is a junction to the newest version directory,
	# so skip it while version directories exist to avoid reporting the same executable twice.
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	if (-not $Entry.PSObject.Properties['WindowsPaths']) { return @() }
	$found = [System.Collections.Generic.List[string]]::new()
	$current = [System.Collections.Generic.List[string]]::new()
	foreach ($pattern in @($Entry.WindowsPaths)) {
		if (-not $pattern) { continue }
		$items = if ($pattern -match '[*?]') {
			@(Get-Item -Path $pattern -ErrorAction Ignore | Where-Object { $_ -is [System.IO.FileInfo] })
		} else {
			@(Get-Item -LiteralPath $pattern -ErrorAction Ignore | Where-Object { $_ -is [System.IO.FileInfo] })
		}
		foreach ($item in $items) {
			$full = $item.FullName
			$parent = Split-Path -Leaf (Split-Path -Parent $full)
			if ($parent -eq 'current') { $current.Add($full) } else { $found.Add($full) }
		}
	}
	if ($found.Count -eq 0) {
		foreach ($path in $current) { $found.Add($path) }
	}
	return @($found | Select-Object -Unique | Sort-Object)
}

function Resolve-WindowsDesktopApps {
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	$results = [System.Collections.Generic.List[object]]::new()
	foreach ($path in @(Get-WindowsDesktopPaths $Entry)) {
		$results.Add([pscustomobject]@{
			Path = $path
			Name = (Split-Path -Leaf $path)
			BundleId = ''
			Version = (Get-WindowsDesktopVersion -Path $path)
		})
	}
	return @($results)
}

function Resolve-WindowsDesktopApp {
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	$all = @(Resolve-WindowsDesktopApps $Entry)
	if ($all.Count -gt 0) { return $all[0] }
	return $null
}

function Resolve-DesktopApp {
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	if ($IsWindows) { return (Resolve-WindowsDesktopApp $Entry) }
	if (-not $IsMacOS) { return $null }
	$ids = @($Entry.BundleIds)
	$names = @($Entry.Names)
	foreach ($app in Get-MacAppIndex) {
		if ($ids -contains $app.BundleId -or $names -contains $app.Name) { return $app }
	}
	return $null
}

function Resolve-DesktopApps {
	# Plural resolver for reporting surfaces: Windows can hold several installed copies (direct + Scoop versions).
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	if ($IsWindows) { return @(Resolve-WindowsDesktopApps $Entry) }
	$found = Resolve-DesktopApp $Entry
	if ($found) { return @($found) }
	return @()
}


$script:MacCaskAppIndex = $null

function Get-MacCaskAppIndex {
	# Homebrew casks leave the staged .app in Caskroom even after linking it into /Applications, so the token and
	# installed version can be recovered without evaluating every cask definition (some third-party taps are invalid).
	if ($null -ne $script:MacCaskAppIndex) { return $script:MacCaskAppIndex }
	$index = @()
	$prefix = $null
	if (Get-Command brew -ErrorAction Ignore) {
		try { $prefix = [string](& brew --prefix 2>$null | Select-Object -First 1).Trim() } catch {}
	}
	$caskroom = if ($prefix) { Join-Path $prefix 'Caskroom' } else { $null }
	if ($caskroom -and (Test-Path -LiteralPath $caskroom)) {
		$index = @(Get-ChildItem -LiteralPath $caskroom -Directory -ErrorAction Ignore | ForEach-Object {
			$token = $_.Name
			foreach ($versionDir in @(Get-ChildItem -LiteralPath $_.FullName -Directory -ErrorAction Ignore)) {
				foreach ($app in @(Get-ChildItem -LiteralPath $versionDir.FullName -Directory -Filter '*.app' -ErrorAction Ignore)) {
					[pscustomobject]@{ Name = $app.Name; Token = $token; Version = $versionDir.Name }
				}
			}
		})
	}
	$script:MacCaskAppIndex = $index
	return $index
}

function Get-AppInstallSource {
	# Report how the app arrived: Homebrew cask, Mac App Store, or a manual/direct download.
	param(
		[Parameter(Mandatory)] [string]$AppPath,
		[string]$AppName
	)
	if ($IsMacOS) {
		$name = if ($AppName) { $AppName } else { Split-Path -Leaf $AppPath }
		$cask = Get-MacCaskAppIndex | Where-Object { $_.Name -eq $name } | Select-Object -First 1
		if ($cask) { return "Homebrew cask $($cask.Token) ($($cask.Version))" }
		if (Test-Path -LiteralPath (Join-Path $AppPath 'Contents/_MASReceipt/receipt')) { return 'Mac App Store' }
		return 'manual / direct download'
	}
	if ($IsWindows) {
		if ($AppPath -match '[\\/]scoop[\\/]apps[\\/]([^\\/]+)[\\/]') { return "Scoop package $($Matches[1])" }
		$dir = Split-Path -Parent $AppPath
		if ($dir) {
			$clean = $dir.TrimEnd('\')
			foreach ($root in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
				foreach ($item in @(Get-ItemProperty $root -ErrorAction Ignore)) {
					if (-not $item.PSObject.Properties['InstallLocation']) { continue }
					$location = [string]$item.InstallLocation
					if ($location.Trim().Trim('"').TrimEnd('\') -ieq $clean) { return 'official Windows installer' }
				}
			}
		}
		return 'manual installer / Microsoft Store'
	}
	return 'package manager or manual'
}

function Get-DesktopAppsSelection {
	if ($Harness) { return @($DesktopApps | Where-Object { $Harness -contains $_.Id -or $Harness -contains $_.HarnessId }) }
	return $DesktopApps
}

function Test-AppInstalled {
	# Desktop apps have no CLI probe on every platform; each entry's App map names the real detection surface.
	# On Windows the value is either an Appx package name or a filesystem path (the official NSIS installers).
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	if (-not $Entry.PSObject.Properties['App']) { return $false }
	$app = $Entry.App[$Platform]
	if (-not $app) { return $false }
	if ($IsMacOS) {
		if (Test-Path -LiteralPath $app) { return $true }
		return ($null -ne (Resolve-MacApp -Name (Split-Path -Leaf $app)))
	}
	if ($IsWindows) {
		foreach ($candidate in @($app)) {
			if (-not $candidate) { continue }
			if ($candidate -match '[\\/]' -or $candidate -like '*.exe') {
				if (Test-Path -LiteralPath $candidate) { return $true }
			} elseif (Test-WindowsAppxPackage -Name $candidate) {
				return $true
			}
		}
		return $false
	}
	if ($IsLinux) { return [bool](Get-Command $app -ErrorAction Ignore) }
	return $false
}

function Get-AppVersion {
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	if (-not $Entry.PSObject.Properties['App']) { return 'unknown' }
	$app = $Entry.App[$Platform]
	if (-not $app) { return 'unknown' }
	if ($IsMacOS) {
		$path = $app
		if (-not (Test-Path -LiteralPath $path)) {
			$found = Resolve-MacApp -Name (Split-Path -Leaf $app)
			if (-not $found) { return 'unknown' }
			$path = $found.Path
		}
		try {
			$v = @(& /usr/bin/plutil -extract CFBundleShortVersionString raw -o - (Join-Path $path 'Contents/Info.plist') 2>$null) | Select-Object -First 1
			if ($LASTEXITCODE -eq 0 -and $v) { return ([string]$v).Trim() }
		} catch { return 'unknown' }
		return 'unknown'
	}
	if ($IsWindows) {
		foreach ($candidate in @($app)) {
			if (-not $candidate) { continue }
			if ($candidate -match '[\\/]' -or $candidate -like '*.exe') {
				if (Test-Path -LiteralPath $candidate) { return (Get-WindowsDesktopVersion -Path $candidate) }
			} else {
				if (Test-WindowsAppxPackage -Name $candidate) { return (Get-WindowsAppxVersion -Name $candidate) }
			}
		}
		return 'unknown'
	}
	if ($IsLinux) {
		try {
			if (Get-Command dpkg-query -ErrorAction Ignore) {
				$v = @(& dpkg-query -W -f='${Version}' $app 2>$null) | Select-Object -First 1
				if ($LASTEXITCODE -eq 0 -and $v) { return ([string]$v).Trim() }
			}
			if (Get-Command rpm -ErrorAction Ignore) {
				$v = @(& rpm -q --qf '%{VERSION}' $app 2>$null) | Select-Object -First 1
				if ($LASTEXITCODE -eq 0 -and $v) { return ([string]$v).Trim() }
			}
			if (Get-Command pacman -ErrorAction Ignore) {
				$line = @(& pacman -Q $app 2>$null) | Select-Object -First 1
				if ($LASTEXITCODE -eq 0 -and $line) { return (([string]$line) -replace "^$([regex]::Escape($app))\s+", '').Trim() }
			}
		} catch { return 'unknown' }
		return 'unknown'
	}
	return 'unknown'
}

function Get-DesktopAppUninstall {
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	if ($IsWindows -and $Entry.PSObject.Properties['WindowsUninstall']) {
		$spec = $Entry.WindowsUninstall
		return [pscustomobject]@{ Path = [string]$spec.Path; Args = @($spec.Args) }
	}
	return $null
}

function Stop-DesktopAppProcesses {
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	if (-not $IsWindows -or -not $Entry.PSObject.Properties['WindowsProcesses']) { return }
	foreach ($name in @($Entry.WindowsProcesses)) {
		Get-Process -Name $name -ErrorAction Ignore | Stop-Process -Force -ErrorAction Ignore
	}
}

function Remove-DesktopAppRemnants {
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	if (-not $IsWindows -or -not $Entry.PSObject.Properties['WindowsInstallDirs']) { return }
	foreach ($dir in @($Entry.WindowsInstallDirs)) {
		if (-not $dir) { continue }
		for ($attempt = 0; $attempt -lt 4; $attempt++) {
			if (-not (Test-Path -LiteralPath $dir)) { break }
			try {
				Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop
				Write-Info "[cleanup]   removed $dir"
				break
			} catch {
				if ($attempt -eq 3) { Write-Info "[cleanup]   leftover $dir - $($_.Exception.Message)" }
				else { Start-Sleep -Milliseconds 400 }
			}
		}
	}
}

function Invoke-DesktopAppUninstall {
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	$spec = Get-DesktopAppUninstall $Entry
	if (-not $spec) { return 'manual' }
	$label = if ($spec.Args.Count -gt 0) { "$($spec.Path) $($spec.Args -join ' ')" } else { $spec.Path }
	Write-Host ('[uninstall]   {0} via app: {1}' -f $Entry.Id, $label)
	if ($DryRun) {
		Write-Info "[dry-run] $label"
		return $true
	}
	Stop-DesktopAppProcesses $Entry
	if (-not (Test-Path -LiteralPath $spec.Path)) {
		Write-Fail "[fail]      $($Entry.Id) - uninstaller not found: $($spec.Path)"
		return $false
	}
	try {
		$startArgs = @{ FilePath = $spec.Path; Wait = $true; PassThru = $true }
		if ($spec.Args.Count -gt 0) { $startArgs.ArgumentList = @($spec.Args) }
		$process = Start-Process @startArgs
		if ($process.ExitCode -ne 0) { return $false }
		Remove-DesktopAppRemnants $Entry
		return $true
	} catch {
		Write-Fail "[fail]      $($Entry.Id) - uninstall failed: $($_.Exception.Message)"
		return $false
	}
}

function Test-HarnessInstalled {
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	# an app surface wins where one exists; the probe list is the fallback for platforms without an app entry (and for the
	# two desktop install shapes on Linux, where a stray same-named CLI still has to be one of the declared probe names)
	if ($Entry.PSObject.Properties['App'] -and (Test-AppInstalled $Entry)) { return $true }
	return ($null -ne (Resolve-HarnessBinary $Entry.Probe))
}

function Get-HarnessVersion {
	param([Parameter(Mandatory)] [string[]]$Probe, [pscustomobject]$Entry)
	if ($Entry -and (Test-AppInstalled $Entry)) { return (Get-AppVersion $Entry) }
	$bin = Resolve-HarnessBinary $Probe
	if (-not $bin) { return 'unknown' }
	try { return (@(& $bin --version 2>&1) | Select-Object -First 1) } catch { return 'unknown' }
}

function Get-RpmManager {
	# dnf/yum/zypper resolve a URL and dependencies; bare rpm needs a downloaded file, so it is the last resort.
	foreach ($pm in @('dnf', 'zypper', 'yum')) {
		if (Get-Command $pm -ErrorAction Ignore) { return $pm }
	}
	return 'rpm'
}

function Get-RpmSudo {
	# package managers need root; sudo is unnecessary when the daemon already runs as uid 0
	$uid = @(& id -u 2>$null) | Select-Object -First 1
	if ("$uid" -eq '0') { return @() }
	if (Get-Command sudo -ErrorAction Ignore) { return @('sudo') }
	return @()
}

function Invoke-Elevated {
	param([Parameter(Mandatory)] [string[]]$Command)
	$sudo = @(Get-RpmSudo)   # wrap: an empty array return unrolls to $null, which has no .Count under StrictMode
	if ($sudo.Count -gt 0) { & sudo @Command } else { & $Command[0] @($Command[1..($Command.Count - 1)]) }
	return ($LASTEXITCODE -eq 0)
}

function Test-ToolPresent {
	param([Parameter(Mandatory)] [string]$Method)
	switch ($Method) {
		npm { return ($null -ne $NpmCommand) }
		brew { return [bool](Get-Command brew -ErrorAction Ignore) }
		scoop { return [bool](Get-Command scoop -ErrorAction Ignore) }
		winget { return [bool](Get-Command winget -ErrorAction Ignore) }
		uv { return [bool](Get-Command uv -ErrorAction Ignore) }
		soar { return [bool](Get-Command soar -ErrorAction Ignore) }
		flatpak { return [bool](Get-Command flatpak -ErrorAction Ignore) }
		default { return $true }   # custom, manual, rpm, exe
	}
}

function Test-MethodAvailable {
	param([Parameter(Mandatory)] [string]$Id, [Parameter(Mandatory)] [string]$Method)
	# a tool with a bootstrap entry is offered even when absent: Invoke-Entry prompts before adding it
	if (-not (Test-ToolPresent $Method) -and -not $ToolBootstrap.ContainsKey($Method)) { return $false }
	switch ($Method) {
		npm { return ($null -ne $NpmCommand) }
		brew { return [bool](Get-Command brew -ErrorAction Ignore) -or $ToolBootstrap.ContainsKey('brew') }
		scoop { return [bool](Get-Command scoop -ErrorAction Ignore) }
		winget { return [bool](Get-Command winget -ErrorAction Ignore) }
		uv { return [bool](Get-Command uv -ErrorAction Ignore) -or $ToolBootstrap.ContainsKey('uv') }
		soar { return ($SoarPackage.ContainsKey($Id) -or $SoarUrl.ContainsKey($Id)) -and ([bool](Get-Command soar -ErrorAction Ignore) -or $ToolBootstrap.ContainsKey('soar')) }
		rpm { return ($IsLinux -and $RpmUrl.ContainsKey($Id) -and [bool](Get-Command dnf,zypper,yum,rpm -ErrorAction Ignore)) }
		exe { return ($IsWindows -and $ExeUrl.ContainsKey($Id)) }
		flatpak { return $FlatpakPackage.ContainsKey($Id) -and [bool](Get-Command flatpak -ErrorAction Ignore) }
		default { return $true }   # custom, manual
	}
}

function Request-ToolBootstrap {
	# Interactive runs ask first; -Yes/CI bootstraps without a prompt (there is no runner to ask).
	param([Parameter(Mandatory)] [string]$Method)
	$command = if ($IsWindows -and $ToolBootstrapWindows.ContainsKey($Method)) { $ToolBootstrapWindows[$Method] } else { $ToolBootstrap[$Method] }
	if ($NonInteractive) { Write-Info "bootstrapping $Method (non-interactive): $command"; return $true }
	if ([Console]::IsInputRedirected) {
		Write-Info "$Method is missing and stdin is not interactive — skipping its install"
		return $false
	}
	Write-Host "$Method is not on PATH. Install it now?"
	Write-Host "  $command"
	$answer = (Read-Host '  [y/N]').Trim().ToLower()
	return ($answer -eq 'y' -or $answer -eq 'yes')
}

function Invoke-ToolBootstrap {
	param([Parameter(Mandatory)] [string]$Method)
	try {
		if ($IsWindows -and $ToolBootstrapWindows.ContainsKey($Method)) {
			& powershell -NoProfile -ExecutionPolicy Bypass -Command $ToolBootstrapWindows[$Method]
		} else {
			& bash -c $ToolBootstrap[$Method]
		}
		if ($LASTEXITCODE -ne 0) { return $false }
		# user-space installers land in these dirs; the current session's PATH does not include them until refreshed
		$bins = @($XdgBinHome, (Join-Path $HOME '.local/share/soar/bin'), '/home/linuxbrew/.linuxbrew/bin', '/opt/homebrew/bin', '/usr/local/bin')
		$env:PATH = (@($env:PATH) + $bins) -join [IO.Path]::PathSeparator
		return (Test-ToolPresent $Method)
	} catch {
		return $false
	}
}

function Get-MethodCommand {
	param(
		[Parameter(Mandatory)] [string]$Id,
		[Parameter(Mandatory)] [string]$Method,
		[ValidateSet('install', 'upgrade', 'uninstall')] [string]$Action = 'install'
	)
	$npmExtra = if ($NpmExtraArgs.ContainsKey($Id)) { ' ' + ($NpmExtraArgs[$Id] -join ' ') } else { '' }
	$npmSpec = Get-NpmSpec $Id
	$brewCask = if ($BrewCask.ContainsKey($Id)) { '--cask ' } else { '' }
	switch ("$Method/$Action") {
		'npm/install' { return "$($NpmCommand -join ' ') i -g $npmSpec$npmExtra" }
		'npm/upgrade' { return "$($NpmCommand -join ' ') update -g $($NpmPackage[$Id])$npmExtra" }
		'npm/uninstall' { return "$($NpmCommand -join ' ') rm -g $($NpmPackage[$Id])" }
		'brew/install' { return "brew install $brewCask$($BrewPackage[$Id])" }
		'brew/upgrade' { return "brew upgrade $brewCask$($BrewPackage[$Id])" }
		'brew/uninstall' {
			if ($UninstallOverride.ContainsKey($Id) -and $UninstallOverride[$Id].Method -eq 'brew') { return ('brew ' + ($UninstallOverride[$Id].Args -join ' ')) }
			return "brew uninstall $brewCask$($BrewPackage[$Id])"
		}
		'scoop/install' { return "scoop install $($ScoopPackage[$Id])" }
		'scoop/upgrade' { return "scoop update $($ScoopPackage[$Id])" }
		'scoop/uninstall' { return "scoop uninstall $($ScoopPackage[$Id])" }
		'winget/install' { return "winget install --id $($WingetPackage[$Id]) --exact --accept-package-agreements --accept-source-agreements --disable-interactivity" }
		'winget/upgrade' { return "winget upgrade --id $($WingetPackage[$Id]) --exact --accept-package-agreements --accept-source-agreements --disable-interactivity" }
		'winget/uninstall' { return "winget uninstall --id $($WingetPackage[$Id]) --exact --disable-interactivity" }
		'uv/install' { return "uv tool install $($UvPackage[$Id])" }
		'uv/upgrade' { return "uv tool upgrade $($UvPackage[$Id])" }
		'uv/uninstall' { return "uv tool uninstall $($UvPackage[$Id])" }
		'soar/install' {
			if ($SoarUrl.ContainsKey($Id)) { return "soar install $($SoarUrl[$Id])" }
			return "soar install $($SoarPackage[$Id])"
		}
		'soar/upgrade' {
			if ($SoarUrl.ContainsKey($Id)) { return "soar install $($SoarUrl[$Id]) --force" }
			return 'soar update'
		}
		'soar/uninstall' {
			if ($SoarUrl.ContainsKey($Id)) { return 'soar remove -y opencode-desktop-linux' }
			return "soar remove $($SoarPackage[$Id])"
		}
		'rpm/install' {
			$pm = Get-RpmManager
			$sudo = if (@(Get-RpmSudo).Count -gt 0) { 'sudo ' } else { '' }
			$verb = switch ($pm) { dnf { 'install -y' } yum { 'install -y' } zypper { '--non-interactive install' } default { '-Uvh --nodeps (downloaded locally)' } }
			return "$sudo$pm $verb $($RpmUrl[$Id])"
		}
		'rpm/upgrade' { return (Get-MethodCommand -Id $Id -Method 'rpm' -Action 'install') }
		'rpm/uninstall' {
			$pm = Get-RpmManager
			$sudo = if (@(Get-RpmSudo).Count -gt 0) { 'sudo ' } else { '' }
			$verb = switch ($pm) { dnf { 'remove -y' } yum { 'remove -y' } zypper { '--non-interactive remove' } default { '-e' } }
			return "$sudo$pm $verb opencode"
		}
		'exe/install' { return "download $($ExeUrl[$Id][$ProcessArch]) and run it silently with /S (per-user NSIS install)" }
		'exe/upgrade' { return "re-download $($ExeUrl[$Id][$ProcessArch]) and run it silently with /S" }
		'exe/uninstall' { return 'manual — uninstall OpenCode from Settings → Apps' }
		'flatpak/install' { return "flatpak install -y $($FlatpakPackage[$Id])" }
		'flatpak/upgrade' { return "flatpak update -y $($FlatpakPackage[$Id])" }
		'flatpak/uninstall' { return "flatpak uninstall -y $($FlatpakPackage[$Id])" }
		default {
			# custom and manual: rerunning the installer is the upgrade; uninstall is manual
			if ($Method -eq 'custom' -and $Action -eq 'uninstall') {
				if ($UninstallOverride.ContainsKey($Id) -and $UninstallOverride[$Id].Method -eq 'custom') {
					return ($UninstallOverride[$Id].Bin + ' ' + ($UninstallOverride[$Id].Args -join ' '))
				}
				if ($Id -eq 'omp') {
					if ($IsWindows) { return '& ([scriptblock]::Create((irm https://omp.sh/install.ps1))) -Uninstall' }
					return 'curl -fsSL https://omp.sh/install | sh -s -- --uninstall'
				}
				return 'manual — remove the harness with its own uninstaller'
			}
			switch ("$Platform/$Id") {
				'Darwin/hermes' { return 'curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash' }
				'Linux/hermes' { return 'curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash' }
				'Windows/hermes' { return 'curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash  (needs a POSIX shell: Git Bash or WSL)' }
				'Darwin/omp' { return 'curl -fsSL https://omp.sh/install | sh' }
				'Linux/omp' { return 'curl -fsSL https://omp.sh/install | sh' }
				'Windows/omp' { return 'irm https://omp.sh/install.ps1 | iex' }
				'Linux/chatgpt' {
					if ($Action -eq 'uninstall') { return 'manual — remove the distro package: apt remove chatgpt, dnf remove chatgpt, or pacman -R chatgpt' }
					return 'manual — install the ChatGPT desktop app preview: https://developers.openai.com/codex/linux/linux-app (.deb / .rpm / Arch script)'
				}
				default {
					switch ($Id) {
						autoclaw { return 'download the desktop installer from https://autoclaw.z.ai' }
					}
				}
			}
		}
	}
}

function Invoke-Method {
	# Returns $true (done), 'manual' (needs a human step — printed), or $false (failed).
	param(
		[Parameter(Mandatory)] [string]$Id,
		[Parameter(Mandatory)] [string]$Method,
		[ValidateSet('install', 'upgrade', 'uninstall')] [string]$Action = 'install'
	)
	if ($Action -eq 'uninstall' -and $PreUninstall.ContainsKey($Id)) {
		$p = $PreUninstall[$Id]
		if ($DryRun) {
			Write-Info "[dry-run] $($p.Bin) $($p.Args -join ' ')"
		} elseif (Get-Command $p.Bin -ErrorAction Ignore) {
			& $p.Bin @($p.Args)
			if ($LASTEXITCODE -ne 0) { Write-Info "[info] $($Id) own purge declined; the package removal continues" }
		}
	}
	if ($Action -eq 'uninstall' -and $Method -eq 'custom' -and $UninstallOverride.ContainsKey($Id) -and $UninstallOverride[$Id].Method -eq 'custom') {
		$o = $UninstallOverride[$Id]
		if ($DryRun) { Write-Info "[dry-run] $($o.Bin) $($o.Args -join ' ')"; return $true }
		& $o.Bin @($o.Args)
		return ($LASTEXITCODE -eq 0)
	}
	if ($Action -eq 'uninstall' -and $Method -eq 'custom' -and $Id -eq 'omp') {
		if ($DryRun) { Write-Info "[dry-run] $(Get-MethodCommand -Id $Id -Method $Method -Action $Action)"; return $true }
		if ($IsWindows) {
			& pwsh -NoProfile -Command '& ([scriptblock]::Create((Invoke-RestMethod https://omp.sh/install.ps1))) -Uninstall'
		} else {
			& bash -c 'curl -fsSL https://omp.sh/install | sh -s -- --uninstall'
		}
		return ($LASTEXITCODE -eq 0)
	}
	switch ("$Method/$Action") {
		'npm/install' {
			[string[]]$extra = @()
			if ($NpmExtraArgs.ContainsKey($Id)) { $extra = [string[]]@($NpmExtraArgs[$Id]) }
			& $NpmCommand i -g (Get-NpmSpec $Id) @extra
			return ($LASTEXITCODE -eq 0)
		}
		'npm/upgrade' {
			[string[]]$extra = @()
			if ($NpmExtraArgs.ContainsKey($Id)) { $extra = [string[]]@($NpmExtraArgs[$Id]) }
			& $NpmCommand update -g $NpmPackage[$Id] @extra
			return ($LASTEXITCODE -eq 0)
		}
		'npm/uninstall' { if ($DryRun) { Write-Info "[dry-run] $($NpmCommand -join ' ') rm -g $($NpmPackage[$Id])"; return $true }; & $NpmCommand rm -g $NpmPackage[$Id]; return ($LASTEXITCODE -eq 0) }
		'brew/install' {
			if ($BrewCask.ContainsKey($Id)) { brew install --cask $BrewPackage[$Id] } else { brew install $BrewPackage[$Id] }
			return ($LASTEXITCODE -eq 0)
		}
		'brew/upgrade' {
			if ($BrewCask.ContainsKey($Id)) { brew upgrade --cask $BrewPackage[$Id] } else { brew upgrade $BrewPackage[$Id] }
			return ($LASTEXITCODE -eq 0)
		}
		'brew/uninstall' {
			if ($UninstallOverride.ContainsKey($Id) -and $UninstallOverride[$Id].Method -eq 'brew') {
				if ($DryRun) { Write-Info "[dry-run] brew $( $UninstallOverride[$Id].Args -join ' ' )"; return $true }
				& brew @($UninstallOverride[$Id].Args)
				return ($LASTEXITCODE -eq 0)
			}
			if ($DryRun) { Write-Info "[dry-run] brew uninstall $(if ($BrewCask.ContainsKey($Id)) { '--cask ' } else { '' })$($BrewPackage[$Id])"; return $true }
			if ($BrewCask.ContainsKey($Id)) { brew uninstall --cask $BrewPackage[$Id] } else { brew uninstall $BrewPackage[$Id] }
			return ($LASTEXITCODE -eq 0)
		}
		'scoop/install' { scoop install $ScoopPackage[$Id]; return ($LASTEXITCODE -eq 0) }
		'scoop/upgrade' { scoop update $ScoopPackage[$Id]; return ($LASTEXITCODE -eq 0) }
		'scoop/uninstall' { if ($DryRun) { Write-Info "[dry-run] scoop uninstall $($ScoopPackage[$Id])"; return $true }; scoop uninstall $ScoopPackage[$Id]; return ($LASTEXITCODE -eq 0) }
		'winget/install' { winget install --id $WingetPackage[$Id] --exact --accept-package-agreements --accept-source-agreements --disable-interactivity; return ($LASTEXITCODE -eq 0) }
		'winget/upgrade' {
			$output = (& winget upgrade --id $WingetPackage[$Id] --exact --accept-package-agreements --accept-source-agreements --disable-interactivity 2>&1 | Out-String)
			$code = $LASTEXITCODE
			if ($output.Trim()) { Write-Host $output.TrimEnd() }
			if ($code -eq 0) { return $true }
			if ($output -match 'No applicable upgrade|No available upgrade|No newer package|already installed|No installed package') { return $true }
			return $false
		}
		'winget/uninstall' { if ($DryRun) { Write-Info "[dry-run] winget uninstall --id $($WingetPackage[$Id])"; return $true }; winget uninstall --id $WingetPackage[$Id] --exact --disable-interactivity; return ($LASTEXITCODE -eq 0) }
		'uv/install' { uv tool install $UvPackage[$Id]; return ($LASTEXITCODE -eq 0) }
		'uv/upgrade' { uv tool upgrade $UvPackage[$Id]; return ($LASTEXITCODE -eq 0) }
		'uv/uninstall' { if ($DryRun) { Write-Info "[dry-run] uv tool uninstall $($UvPackage[$Id])"; return $true }; uv tool uninstall $UvPackage[$Id]; return ($LASTEXITCODE -eq 0) }
		'soar/install' {
			if ($SoarUrl.ContainsKey($Id)) { soar install $SoarUrl[$Id]; return ($LASTEXITCODE -eq 0) }
			soar install $SoarPackage[$Id]; return ($LASTEXITCODE -eq 0)
		}
		'soar/upgrade' {
			# a direct URL is a rolling alias with no update feed in soar, so re-install from the alias with --force
			if ($SoarUrl.ContainsKey($Id)) { soar install $SoarUrl[$Id] --force; return ($LASTEXITCODE -eq 0) }
			soar update; return ($LASTEXITCODE -eq 0)
		}
		'soar/uninstall' {
			if ($SoarUrl.ContainsKey($Id)) { soar remove -y opencode-desktop-linux; return ($LASTEXITCODE -eq 0) }
			soar remove $SoarPackage[$Id]; return ($LASTEXITCODE -eq 0)
		}
		'rpm/install' {
			$pm = Get-RpmManager
			$url = $RpmUrl[$Id]
			if ($pm -eq 'rpm') {
				# bare rpm cannot install from a URL; download to a temp file first
				try {
					$file = Join-Path ([IO.Path]::GetTempPath()) 'opencode-desktop.rpm'
					Invoke-WebRequest -Uri $url -OutFile $file
					return (Invoke-Elevated @('rpm', '-Uvh', '--nodeps', '--replacepkgs', $file))
				} catch { return $false }
			}
			$verb = if ($pm -eq 'zypper') { @('--non-interactive', 'install') } else { @('install', '-y') }
			return (Invoke-Elevated (@($pm) + $verb + @($url)))
		}
		'rpm/upgrade' { return (Invoke-Method -Id $Id -Method 'rpm' -Action 'install') }
		'rpm/uninstall' {
			$pm = Get-RpmManager
			if ($pm -eq 'rpm') { return (Invoke-Elevated @('rpm', '-e', 'opencode')) }
			if ($pm -eq 'zypper') { return (Invoke-Elevated @('zypper', '--non-interactive', 'remove', 'opencode')) }
			return (Invoke-Elevated @($pm, 'remove', '-y', 'opencode'))
		}
		'exe/install' {
			try {
				$url = $ExeUrl[$Id][$ProcessArch]
				$file = Join-Path $env:TEMP 'opencode-desktop-installer.exe'
				Invoke-WebRequest -Uri $url -OutFile $file
				Start-Process -FilePath $file -ArgumentList '/S' -Wait
				return $true
			} catch { return $false }
		}
		'exe/upgrade' { return (Invoke-Method -Id $Id -Method 'exe' -Action 'install') }
		'exe/uninstall' {
			Write-Info "manual step: $(Get-MethodCommand -Id $Id -Method $Method -Action $Action)"
			return 'manual'
		}
		'flatpak/install' { flatpak install -y $FlatpakPackage[$Id]; return ($LASTEXITCODE -eq 0) }
		'flatpak/upgrade' { flatpak update -y $FlatpakPackage[$Id]; return ($LASTEXITCODE -eq 0) }
		'flatpak/uninstall' { flatpak uninstall -y $FlatpakPackage[$Id]; return ($LASTEXITCODE -eq 0) }
		default {
			if ($Action -eq 'uninstall') {
				# custom/manual harnesses have no scriptable uninstall
				Write-Info "manual step: $(Get-MethodCommand -Id $Id -Method $Method -Action $Action)"
				return 'manual'
			}
			switch ("$Platform/$Id") {
				'Darwin/hermes' { & bash -c 'curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash'; return ($LASTEXITCODE -eq 0) }
				'Linux/hermes' { & bash -c 'curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash'; return ($LASTEXITCODE -eq 0) }
				'Windows/hermes' { Write-Info "manual step: $(Get-MethodCommand -Id $Id -Method $Method -Action $Action)"; return 'manual' }
				'Darwin/omp' { & bash -c 'curl -fsSL https://omp.sh/install | sh'; return ($LASTEXITCODE -eq 0) }
				'Linux/omp' { & bash -c 'curl -fsSL https://omp.sh/install | sh'; return ($LASTEXITCODE -eq 0) }
				'Windows/omp' { & pwsh -NoProfile -Command '& ([scriptblock]::Create((Invoke-RestMethod https://omp.sh/install.ps1))) -Binary'; return ($LASTEXITCODE -eq 0) }
				'Linux/chatgpt' { Write-Info "manual step: $(Get-MethodCommand -Id $Id -Method $Method -Action $Action)"; return 'manual' }
				default {
					switch ($Id) {
						autoclaw { Write-Info "manual step: $(Get-MethodCommand -Id $Id -Method $Method -Action $Action)"; return 'manual' }
					}
				}
			}
		}
	}
	return $false
}

function Get-InstallPathDirs {
	$dirs = @(
		$XdgBinHome
		(Join-Path $HOME '.local/bin')
		(Join-Path $HOME '.local/share/soar/bin')
		'/home/linuxbrew/.linuxbrew/bin'
		'/opt/homebrew/bin'
		'/usr/local/bin'
	)
	if ($NpmGlobalBin) { $dirs += $NpmGlobalBin }
	if ($IsWindows) {
		$dirs += @((Join-Path $HOME 'scoop/shims'), (Join-Path $HOME '.bun/bin'))
		if ($env:LOCALAPPDATA) { $dirs += @((Join-Path $env:LOCALAPPDATA 'omp'), (Join-Path $env:LOCALAPPDATA 'Microsoft/WinGet/Links')) }
	} else {
		$dirs += @((Join-Path $HOME '.bun/bin'))
	}
	return , @($dirs | Where-Object { $_ } | Select-Object -Unique)
}

function Sync-InstallPaths {
	# Make freshly installed tool dirs visible to the current step and persist them to later GitHub Actions steps
	# through $GITHUB_PATH (the runner does not refresh a new step's PATH from registry changes).
	$parts = @($env:PATH -split [regex]::Escape([string][IO.Path]::PathSeparator) | Where-Object { $_ })
	foreach ($dir in (Get-InstallPathDirs)) {
		if (-not (Test-Path -LiteralPath $dir)) { continue }
		if ($parts -notcontains $dir) {
			$parts = @($dir) + $parts
			$env:PATH = $parts -join [IO.Path]::PathSeparator
		}
		if ($env:GITHUB_PATH) {
			try {
				$existing = if (Test-Path -LiteralPath $env:GITHUB_PATH) { @(Get-Content -LiteralPath $env:GITHUB_PATH) } else { @() }
				if ($existing -notcontains $dir) { Add-Content -LiteralPath $env:GITHUB_PATH -Value $dir }
			} catch { }
		}
	}
}

function Invoke-Entry {
	param(
		[Parameter(Mandatory)] [pscustomobject]$Entry,
		[Parameter(Mandatory)] [string[]]$Methods,
		[ValidateSet('install', 'upgrade', 'uninstall')] [string]$Action = 'install'
	)
	foreach ($method in $Methods) {
		# a missing tool with a bootstrap entry is offered to the runner; a declined or failed add falls through to the next method
		if ((-not (Test-ToolPresent $method)) -and $ToolBootstrap.ContainsKey($method)) {
			if (-not (Request-ToolBootstrap $method)) {
				Write-Info "[try next]  $($Entry.Id) — $method was not added; trying the next method"
				continue
			}
			if (-not (Invoke-ToolBootstrap $method)) {
				Write-Fail "[try next]  $($Entry.Id) — could not add $method; trying the next method"
				continue
			}
		}
		Write-Host ('[{0}]   {1} via {2}: {3}' -f $Action, $Entry.Id, $method, (Get-MethodCommand -Id $Entry.Id -Method $method -Action $Action))
		$result = Invoke-Method -Id $Entry.Id -Method $method -Action $Action
		Sync-InstallPaths
		# "$result" forces string comparison: a $true result -eq 'manual' would coerce the string to bool and mislabel every successful run as a manual step
		if ("$result" -eq 'manual') {
			Write-Info "[manual]    $($Entry.Id) — needs a manual step (printed above); not counted as a failure"
		} elseif (-not $result) {
			Write-Fail "[fail]      $($Entry.Id) — the ${Action} command exited nonzero"
			$script:failures++
		} elseif ($Action -eq 'uninstall') {
			Write-Info "[ok]        $($Entry.Id) - uninstalled"
		} elseif (Test-AppInstalled $Entry) {
			Write-Info "[ok]        $($Entry.Id) — $(Get-HarnessVersion -Probe $Entry.Probe -Entry $Entry)"
		} elseif (Get-Command $Entry.Probe -ErrorAction Ignore) {
			Write-Info "[ok]        $($Entry.Id) — $(Get-HarnessVersion -Probe $Entry.Probe -Entry $Entry)"
		} else {
			$resolved = Resolve-HarnessBinary $Entry.Probe
			Write-Info "[ok]        $($Entry.Id) — installed at $resolved, which is not on PATH yet (add it to PATH, or run it through node-env)"
		}
		return
	}
	Write-Info "[skip]      $($Entry.Id) — no method could run (tool missing, or its install declined/failed)"
}

function Get-AvailableMethod {
	param([Parameter(Mandatory)] [pscustomobject]$Entry)
	# the comma stops PowerShell unrolling a single-element array into a scalar - every caller reads .Count under StrictMode, where a scalar has no Count
	return , @($Entry.Methods[$Platform] | Where-Object { Test-MethodAvailable $Entry.Id $_ })
}

# --- selection ------------------------------------------------------------------

$VisibleRegistry = if ($Uninstall) { $Registry } else { @($Registry | Where-Object { -not $_.PSObject.Properties['UninstallOnly'] }) }
$Selected = if ($Harness) {
	$knownIds = @(@($Registry.Id) + @($DesktopApps.Id) + @($DesktopApps.HarnessId))
	$unknown = @($Harness | Where-Object { $knownIds -notcontains $_ })
	if ($unknown.Count -gt 0) { throw "unknown harness id(s): $($unknown -join ', ') (see -List)" }
	@($VisibleRegistry | Where-Object { $Harness -contains $_.Id })
} else {
	$VisibleRegistry
}

function Get-DataPathsFor {
	param([Parameter(Mandatory)] [string]$Id)
	$paths = @()
	if ($HarnessDataPaths.ContainsKey($Id)) { $paths += @($HarnessDataPaths[$Id]) }
	if ($IsWindows -and $ScoopPackage.ContainsKey($Id)) { $paths += @("~/scoop/persist/$($ScoopPackage[$Id])") }
	if ($Id -eq 'crush') {
		foreach ($root in @((Join-Path $HOME 'Projects'), $PWD.Path)) {
			if (Test-Path -LiteralPath $root) {
				$paths += @(Get-ChildItem -LiteralPath $root -Directory -Recurse -Depth 4 -Filter '.crush' -ErrorAction Ignore | ForEach-Object { $_.FullName })
			}
		}
	}
	return , @($paths | Select-Object -Unique)
}

function Invoke-DataPurge {
	param([Parameter(Mandatory)] [string]$Id)
	foreach ($p in (Get-DataPathsFor -Id $Id)) {
		$full = if ($p.StartsWith('~/')) { Join-Path $HOME $p.Substring(2) } else { $p }
		if (-not (Test-Path -LiteralPath $full)) { continue }
		if ($DryRun) { Write-Info "[dry-run] remove data: $full"; continue }
		try {
			Remove-Item -LiteralPath $full -Recurse -Force
			Write-Info "[data] removed $full"
		} catch {
			Write-Fail "[data] failed: $full - $($_.Exception.Message)"
		}
	}
}

# --- -List -----------------------------------------------------------------------

if ($List) {
	foreach ($entry in $Registry) {
		$app = if ($entry.PSObject.Properties['App']) { $entry.App[$Platform] } else { $null }
		$probe = if ($app) {
			if ($app -is [array]) { (@($app) | ForEach-Object { Split-Path -Leaf $_ }) -join ',' } else { Split-Path -Leaf $app }
		} else { ($entry.Probe -join ',') }
		$note = if ($entry.PSObject.Properties['UninstallOnly']) { ' (uninstall-only)' } else { '' }
		'{0,-12} {1,-14} {2}{3}' -f $entry.Id, $probe, ($entry.Methods[$Platform] -join ','), $note
	}
	if ($IsMacOS -or $IsWindows) {
		Write-Host ''
		if ($IsMacOS) {
			Write-Host 'desktop apps (matched by bundle id or app name in every mounted volume):'
			foreach ($entry in Get-DesktopAppsSelection) {
				$patterns = @(@($entry.BundleIds) + @($entry.Names)) | Where-Object { $_ }
				'{0,-20} {1,-28} {2}' -f $entry.Id, $entry.Label, ($patterns -join ',')
			}
		} else {
			Write-Host 'desktop apps (matched by Windows install path):'
			foreach ($entry in Get-DesktopAppsSelection) {
				if (-not $entry.PSObject.Properties['WindowsPaths']) { continue }
				'{0,-20} {1,-28} {2}' -f $entry.Id, $entry.Label, (@($entry.WindowsPaths) -join ', ')
			}
		}
	}
	exit 0
}

# --- -Apps ---------------------------------------------------------------------

if ($Apps) {
	if (-not ($IsMacOS -or $IsWindows)) { Write-Info 'desktop app detection is implemented on macOS and Windows; -Check still reports CLI harnesses here' }
	$detected = 0
	$casks = 0
	$duplicates = 0
	foreach ($entry in Get-DesktopAppsSelection) {
		$foundApps = @(Resolve-DesktopApps $entry)
		foreach ($found in $foundApps) {
			$detected++
			$source = Get-AppInstallSource -AppPath $found.Path -AppName $found.Name
			if ($source -like 'Homebrew cask*') { $casks++ }
			Write-Host ('[ok]       {0,-20} {1,-28} {2} ({3}; {4})' -f $entry.Id, $entry.Label, $found.Path, $found.Version, $source)
		}
		if ($foundApps.Count -gt 1) {
			$duplicates++
			Write-Host ('[warn]     {0,-20} {1,-28} {2} installed copies - keep one canonical install' -f $entry.Id, $entry.Label, $foundApps.Count)
		}
	}
	Write-Host "$detected desktop app(s) detected ($casks via Homebrew cask, $($detected - $casks) by other means)"
	if ($duplicates -gt 0) { Write-Host "[warn] $duplicates desktop app(s) have multiple installed copies" }
	exit 0
}

# --- -Check ----------------------------------------------------------------------

if ($Check) {
	$installed = 0
	$missing = 0
	$duplicates = 0
	$reported = [System.Collections.Generic.HashSet[string]]::new()
	foreach ($entry in $Selected) {
		if (Test-HarnessInstalled $entry) {
			$installed++
			[void]$reported.Add($entry.Id)
			if (Test-AppInstalled $entry) {
				Write-Host ('[ok]       {0,-10} {1} ({2})' -f $entry.Id, $entry.Label, (Get-HarnessVersion -Probe $entry.Probe -Entry $entry))
			} elseif (Get-Command $entry.Probe -ErrorAction Ignore) {
				Write-Host ('[ok]       {0,-10} {1} ({2})' -f $entry.Id, $entry.Label, (Get-HarnessVersion -Probe $entry.Probe -Entry $entry))
			} else {
				$resolved = Resolve-HarnessBinary $entry.Probe
				Write-Host ('[ok]       {0,-10} {1} (at {2} — add it to PATH, or run it through node-env)' -f $entry.Id, $entry.Label, $resolved)
			}
		} else {
			# A CLI can be absent while its desktop app is installed - count that as installed, and list every matching install.
			$appMatches = @()
			if ($IsMacOS -or $IsWindows) {
				foreach ($candidate in @($DesktopApps | Where-Object { $_.Id -eq $entry.Id -or $_.HarnessId -eq $entry.Id })) {
					foreach ($candidateFound in @(Resolve-DesktopApps $candidate)) {
						$appMatches += [pscustomobject]@{ Entry = $candidate; Found = $candidateFound }
					}
				}
			}
			if ($appMatches.Count -gt 0) {
				$installed++
				foreach ($match in $appMatches) {
					[void]$reported.Add($match.Entry.Id)
					Write-Host ('[ok]       {0,-10} {1} (app: {2}, {3}; {4})' -f $entry.Id, $entry.Label, $match.Found.Path, $match.Found.Version, (Get-AppInstallSource -AppPath $match.Found.Path -AppName $match.Found.Name))
				}
			} else {
				$missing++
				Write-Host ('[missing]  {0,-10} {1}' -f $entry.Id, $entry.Label)
			}
		}
	}
	if ($IsMacOS -or $IsWindows) {
		foreach ($entry in Get-DesktopAppsSelection) {
			$foundApps = @(Resolve-DesktopApps $entry)
			if ($foundApps.Count -eq 0) { continue }
			if ($reported.Contains($entry.Id)) {
				# The registry row already summarized one install; still list every copy when duplicates exist (direct + Scoop versions).
				if ($foundApps.Count -le 1) { continue }
			} else {
				$installed++
				[void]$reported.Add($entry.Id)
			}
			foreach ($found in $foundApps) {
				Write-Host ('[ok]       {0,-20} {1,-28} {2} ({3}; {4})' -f $entry.Id, $entry.Label, $found.Path, $found.Version, (Get-AppInstallSource -AppPath $found.Path -AppName $found.Name))
			}
			if ($foundApps.Count -gt 1) {
				$duplicates++
				Write-Host ('[warn]     {0,-20} {1,-28} {2} installed copies - keep one canonical install' -f $entry.Id, $entry.Label, $foundApps.Count)
			}
		}
	}
	Write-Host "$installed installed, $missing missing (CLI probes and desktop apps)"
	if ($duplicates -gt 0) { Write-Host "[warn] $duplicates desktop app(s) have multiple installed copies" }
	exit 0
}

# --- -Upgrade --------------------------------------------------------------------

if ($Uninstall) {
	$failures = 0
	$selectedRegistryIds = [System.Collections.Generic.HashSet[string]]::new()
	foreach ($entry in $Selected) {
		[void]$selectedRegistryIds.Add($entry.Id)
		if (-not (Test-HarnessInstalled $entry)) {
			Write-Info "[skip]      $($entry.Id) - not installed"
			continue
		}
		$override = if ($UninstallOverride.ContainsKey($entry.Id)) { $UninstallOverride[$entry.Id] } else { $null }
		if ($override -and -not (Test-ToolPresent $override.Method)) { $override = $null }
		$method = if ($override) { $override.Method } else { @($entry.Methods[$Platform])[0] }
		if (-not (Test-ToolPresent $method)) {
			Write-Info "[skip]      $($entry.Id) - uninstall tool missing: $method"
			continue
		}
		Invoke-Entry -Entry $entry -Methods @($method) -Action uninstall
	}
	if ($IsMacOS -or $IsWindows) {
		foreach ($app in Get-DesktopAppsSelection) {
			if ($selectedRegistryIds.Contains($app.Id)) { continue }
			$found = Resolve-DesktopApp $app
			if (-not $found) {
				if ($Harness -and ($Harness -contains $app.Id)) { Write-Info "[skip]      $($app.Id) - not installed" }
				continue
			}
			# Only Windows desktop apps have scripted uninstall metadata in this pass.
			if (-not (Get-DesktopAppUninstall $app)) {
				if ($Harness -and ($Harness -contains $app.Id)) { Write-Info "[manual]    $($app.Id) - needs a manual step" }
				continue
			}
			$result = Invoke-DesktopAppUninstall -Entry $app
			if ("$result" -eq 'manual') {
				Write-Info "[manual]    $($app.Id) - needs a manual step"
			} elseif (-not $result) {
				$failures++
			} else {
				Write-Info "[ok]        $($app.Id) - uninstalled"
			}
		}
	}
	if ($PurgeData) {
		$purgeIds = [System.Collections.Generic.HashSet[string]]::new()
		foreach ($entry in $Selected) { [void]$purgeIds.Add($entry.Id) }
		if ($IsMacOS -or $IsWindows) {
			foreach ($app in Get-DesktopAppsSelection) { [void]$purgeIds.Add($app.HarnessId) }
		}
		foreach ($id in $purgeIds) { Invoke-DataPurge -Id $id }
	}
	Write-Host "uninstall complete$(if ($PurgeData) { ' with data purge' } else { '' })$(if ($DryRun) { ' (dry run)' } else { '' })"
	if ($failures -gt 0) {
		Write-Fail "$failures uninstall command(s) failed"
		exit 1
	}
	exit 0
}

if ($Upgrade) {
	$upgraded = 0
	$skipped = 0
	$failures = 0
	foreach ($entry in $Selected) {
		if (-not (Test-HarnessInstalled $entry)) {
			Write-Info ("[skip]      {0} — not installed" -f $entry.Id)
			$skipped++
			continue
		}
		$methods = Get-AvailableMethod $entry
		if ($methods.Count -eq 0) {
			$planned = @($entry.Methods[$Platform])
			if ($planned.Count -eq 0) {
				Write-Info ("[skip]      {0} — no upgrade method on {1}" -f $entry.Id, $Platform)
			} else {
				Write-Info ("[skip]      {0} — method tools missing on this host: {1}" -f $entry.Id, ($planned -join ' '))
			}
			$skipped++
			continue
		}
		$beforeFailures = $failures
		Invoke-Entry -Entry $entry -Methods $methods -Action upgrade
		if ($failures -eq $beforeFailures) { $upgraded++ }
	}
	Write-Host "$upgraded upgraded, $skipped skipped"
	if ($failures -gt 0) {
		Write-Fail "$failures upgrade command(s) failed"
		exit 1
	}
	exit 0
}

# --- the shared menu, with a plain-prompt fallback -------------------------------- The installer must also run where the shared menu cannot be resolved, so the fallback keeps a numbered Read-Host flow alive.

$menuLoaded = $false
if (-not $Yes) {
	$menuPath = $null
	foreach ($candidate in @(
		$env:BEVRY_SKILLS_MENU,
		(Join-Path $PSScriptRoot '../../skills/scripts/menu.ps1'),
		(Join-Path $PSScriptRoot '../skills/scripts/menu.ps1')
	)) {
		if ($candidate -and (Test-Path $candidate)) { $menuPath = $candidate; break }
	}
	if (-not $menuPath) {
		$menuCacheDir = if ($IsWindows) { Join-Path $env:LOCALAPPDATA 'bevry-vibes/skills/scripts' } else { Join-Path $HOME '.cache/bevry-vibes/skills/scripts' }
		$menuCache = Join-Path $menuCacheDir 'menu.ps1'
		if (-not (Test-Path $menuCache)) {
			try {
				New-Item -ItemType Directory -Force -Path $menuCacheDir | Out-Null
				Invoke-WebRequest 'https://raw.githubusercontent.com/bevry-vibes/skills/main/scripts/menu.ps1' -OutFile $menuCache
			} catch {
				Write-Info "the shared menu is unavailable ($($_.Exception.Message)); the numbered-prompt fallback is used instead."
			}
		}
		if (Test-Path $menuCache) { $menuPath = $menuCache }
	}
	if ($menuPath) {
		. $menuPath
		if (Get-Command Read-MultiChoice -ErrorAction Ignore) { $menuLoaded = $true }
	}
	if (-not $menuLoaded -and [Console]::IsInputRedirected) { throw 'stdin is not interactive — pass -Yes for the non-interactive flow.' }
}

# --- install ------------------------------------------------------------------------

$failures = 0

if ($Yes) {
	foreach ($entry in $Selected) {
		if (Test-HarnessInstalled $entry) {
			Write-Host ('[installed] {0} — {1}' -f $entry.Id, (Get-HarnessVersion -Probe $entry.Probe -Entry $entry))
			continue
		}
		$methods = Get-AvailableMethod $entry
		if ($methods.Count -eq 0) {
			$planned = @($entry.Methods[$Platform])
			if ($planned.Count -eq 0) {
				Write-Info ("[skip]      {0} — no install method on {1}" -f $entry.Id, $Platform)
			} else {
				Write-Info ("[skip]      {0} — method tools missing on this host: {1}" -f $entry.Id, ($planned -join ' '))
			}
			continue
		}
		Invoke-Entry -Entry $entry -Methods $methods -Action install
	}
} elseif ($menuLoaded) {
	$menuOptions = for ($i = 0; $i -lt $Selected.Count; $i++) {
		$entry = $Selected[$i]
		$installed = Test-HarnessInstalled $entry
		$methods = Get-AvailableMethod $entry
		if ($installed -and $methods.Count -gt 0) {
			# installed rows stay active: the radios select upgrade or uninstall
			$label = "$($PSStyle.Foreground.Cyan)$($entry.Label)$($PSStyle.Reset)$($PSStyle.Dim) — installed$($PSStyle.Reset)"
			$actions = @('upgrade', 'uninstall')
			$detail = @("upgrade via $($methods[0]): $(Get-MethodCommand -Id $entry.Id -Method $methods[0] -Action upgrade)")
			$unavailable = $false
		} elseif ($installed) {
			$label = "$($PSStyle.Dim)$($entry.Label) — installed (no available method)$($PSStyle.Reset)"
			$actions = @()
			$detail = @()
			$unavailable = $true
		} elseif ($methods.Count -gt 0) {
			$label = "$($PSStyle.Foreground.Green)$($entry.Label)$($PSStyle.Reset)"
			$actions = @('install')
			$detail = @($methods | ForEach-Object { Get-MethodCommand -Id $entry.Id -Method $_ -Action install })
			$unavailable = $false
		} else {
			$label = "$($PSStyle.Dim)$($entry.Label) — no available method$($PSStyle.Reset)"
			$actions = @()
			$detail = @()
			$unavailable = $true
		}
		[pscustomobject]@{
			Index        = $i
			Label        = $label
			Detail       = $detail
			Unavailable  = $unavailable
			Actions      = $actions
			ActionColors = $ActionColors
		}
	}
	$installSummary = {
		# Runs inside the shared menu (dynamic scoping): read only fields the selection items carry.
		param($Chosen)
		$parts = @($Chosen | Where-Object { $_.PSObject.Properties['Action'] } | ForEach-Object { $_.Action })
		"$($Chosen.Count) selected$(if ($parts.Count -gt 0) { ': ' + ($parts -join ', ') } else { '' })"
	}
	$chosen = Read-MultiChoice -Options $menuOptions -Title 'Select harnesses and actions' -FooterSummary $installSummary
	if ($null -eq $chosen) {
		Write-Info 'cancelled.'
	} else {
		foreach ($picked in $chosen) {
			# every installer row carries Actions, so every pick is a wrapper
			if (-not ($picked.PSObject.Properties['Action'])) { continue }
			$entry = $Selected[$picked.Index]
			$action = $picked.Action
			$methods = Get-AvailableMethod $entry
			$rows = @($methods | ForEach-Object { "$_ — $(Get-MethodCommand -Id $entry.Id -Method $_ -Action $action)" }) + @("skip this $action")
			$index = Read-MenuChoice -Rows $rows -Initial 0
			if ($index -lt 0 -or $index -ge $methods.Count) { continue }
			Invoke-Entry -Entry $entry -Methods @($methods[$index..($methods.Count - 1)]) -Action $action
		}
	}
} else {
	# numbered-prompt fallback (the shared menu did not resolve; install only — the menu flow adds upgrade and uninstall)
	foreach ($entry in $Selected) {
		if (Test-HarnessInstalled $entry) {
			Write-Host ('[installed] {0} — {1} (the menu flow offers upgrade and uninstall)' -f $entry.Id, (Get-HarnessVersion -Probe $entry.Probe -Entry $entry))
			continue
		}
		$methods = Get-AvailableMethod $entry
		if ($methods.Count -eq 0) {
			$planned = @($entry.Methods[$Platform])
			if ($planned.Count -eq 0) {
				Write-Info ("[skip]      {0} — no install method on {1}" -f $entry.Id, $Platform)
			} else {
				Write-Info ("[skip]      {0} — method tools missing on this host: {1}" -f $entry.Id, ($planned -join ' '))
			}
			continue
		}
		Write-Host ''
		Write-Host "$($entry.Id) — $($entry.Label)"
		for ($m = 0; $m -lt $methods.Count; $m++) {
			Write-Host ('  {0}) {1}' -f ($m + 1), (Get-MethodCommand $entry.Id $methods[$m]))
		}
		Write-Host '  s) skip this harness'
		$answer = (Read-Host '?').Trim()
		if ($answer -eq 's' -or $answer -eq 'S' -or $answer -eq '') { continue }
		$pick = 0
		if (-not [int]::TryParse($answer, [ref]$pick) -or $pick -lt 1 -or $pick -gt $methods.Count) {
			Write-Info 'not a choice — skipped'
			continue
		}
		Invoke-Entry -Entry $entry -Methods @($methods[($pick - 1)..($methods.Count - 1)]) -Action install
	}
}

if ($failures -gt 0) {
	Write-Fail "$failures install command(s) failed"
	exit 1
}
exit 0
