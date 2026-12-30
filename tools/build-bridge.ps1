# Builds bridge/SurrounSyncBridge.cs into mod/SurrounSync/bridge (uses the csc.exe that ships with Windows).
param([string]$Out = '')
$ErrorActionPreference = 'Stop'
$Repo = Split-Path $PSScriptRoot -Parent
$Csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not $Out) { $Out = Join-Path $Repo 'mod\SurrounSync\bridge' }
$Game = 'C:\Program Files (x86)\Steam\steamapps\common\SurrounDead'
New-Item -ItemType Directory -Force $Out | Out-Null
$ReportTarget = & (Join-Path $PSScriptRoot 'report-target.ps1') | Select-Object -Last 1
# The exe's file details (name, maker, version): a program without any is one more thing antivirus counts against it
$Version = ([regex]::Match((Get-Content (Join-Path $Repo 'mod\SurrounSync\Scripts\mirror\version.lua') -Raw), 'VERSION\s*=\s*"([0-9.]+)"')).Groups[1].Value
if (-not $Version) { throw "No VERSION in version.lua" }
$Info = Join-Path $env:TEMP 'SurrounSyncBridge-AssemblyInfo.cs'
Set-Content $Info -Encoding ascii -Value @(
    'using System.Reflection;'
    '[assembly: AssemblyTitle("SurrounSync connector")]'
    '[assembly: AssemblyDescription("Connects SurrounDead players for the SurrounSync co-op mod (Steam networking and voice)")]'
    '[assembly: AssemblyProduct("SurrounSync")]'
    '[assembly: AssemblyCompany("Jayden Munroe")]'
    '[assembly: AssemblyCopyright("Copyright (c) 2026 Jayden Munroe")]'
    "[assembly: AssemblyVersion(`"$Version.0`")]"
    "[assembly: AssemblyFileVersion(`"$Version.0`")]"
    "[assembly: AssemblyInformationalVersion(`"$Version`")]")
& $Csc /nologo /optimize+ /platform:x64 /target:exe "/out:$(Join-Path $Out 'SurrounSyncBridge.exe')" `
    /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll /r:Microsoft.VisualBasic.dll /r:System.Web.Extensions.dll `
    (Join-Path $Repo 'bridge\SurrounSyncBridge.cs') (Join-Path $Repo 'bridge\Common.cs') (Join-Path $Repo 'bridge\Diagnose.cs') `
    (Join-Path $Repo 'bridge\Realms.cs') (Join-Path $Repo 'bridge\MemLink.cs') $ReportTarget $Info
if ($LASTEXITCODE -ne 0) { throw "csc failed" }
Copy-Item (Join-Path $Game 'Engine\Binaries\ThirdParty\Steamworks\Steamv157\Win64\steam_api64.dll') $Out -Force
Set-Content (Join-Path $Out 'steam_appid.txt') '1645820' -Encoding ascii -NoNewline
Write-Host "Built $Out\SurrounSyncBridge.exe"
