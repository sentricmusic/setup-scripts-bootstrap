#!/usr/bin/env pwsh
<#
.SYNOPSIS
    One-command bootstrap for Sentric development environment.

.DESCRIPTION
    This script can be run from anywhere and will set up the Sentric development
    environment with the following structure:

    <base>/
    ├── .gitconfig              ← Git config (created later by multi-account setup)
    ├── .gitconfig-work         ← Work account settings
    ├── .gitconfig-personal     ← Personal account settings
    ├── sentric/                ← Sentric organization repos
    │   └── ...                 ← Other repos (cloned later via workspace tools)
    ├── workspace/              ← Main workspace tools (cloned by this script)
    │   └── projects/           ← Symlinks to sentric/* (created by workspace tools)
    └── personal/               ← Personal repos (optional, created later)

    The script will:
    1. Prompt for the base directory location
    2. Install GitHub CLI (if needed)
    3. Authenticate with GitHub (if needed)
    4. Create the sentric/ folder structure
    5. Clone the workspace repository
    6. Install Node.js LTS (via fnm) and the .NET 11 SDK (Windows, via winget)
    7. Output the command to run the full setup

    On Windows it allows scripts for this session (Process scope) and, if scripts are
    blocked, sets the current user's execution policy to RemoteSigned so setup.ps1,
    npm and the PowerShell profile work in new windows. Group Policy is respected.

.PARAMETER BasePath
    The base directory (parent of sentric/).
    If not provided, prompts the user interactively.

.PARAMETER SkipRuntimes
    Skip installing fnm/Node.js and the .NET SDK.

.EXAMPLE
    # Run from PowerShell (will prompt for location):
    ./bootstrap.ps1

.EXAMPLE
    # Specify the base path:
     ./bootstrap.ps1 -BasePath "C:\dev"
      # Creates: C:\dev\workspace, C:\dev\sentric

.EXAMPLE
    # One-liner from PowerShell (downloads and runs):
    irm https://raw.githubusercontent.com/sentricmusic/setup-scripts-bootstrap/main/bootstrap.ps1 | iex
#>

param(
    [string]$BasePath,
    [switch]$SkipRuntimes
)

$ErrorActionPreference = "Stop"

# Configuration
$OrgName = "sentricmusic"
$RepoName = "workspace"
$DotNetMajor = "11"
$DotNetWingetId = "Microsoft.DotNet.SDK.$DotNetMajor"

function Write-Banner {
    Write-Host ""
    Write-Host "+======================================================+" -ForegroundColor Cyan
    Write-Host "|        Sentric Development Environment Setup         |" -ForegroundColor Cyan
    Write-Host "+======================================================+" -ForegroundColor Cyan
    Write-Host ""
}

function Write-Structure {
    param([string]$BaseDir)
    Write-Host ""
    Write-Host "  Directory structure to be created:" -ForegroundColor White
    Write-Host ""
    Write-Host "    $BaseDir/" -ForegroundColor Gray
    Write-Host "    +-- sentric/                     " -ForegroundColor Green -NoNewline
    Write-Host "<- Sentric repos (cloned later)" -ForegroundColor DarkGray
    Write-Host "    +-- workspace/                   " -ForegroundColor Green -NoNewline
    Write-Host "<- Workspace tools" -ForegroundColor DarkGray
    Write-Host "    |   +-- projects/                " -ForegroundColor Green -NoNewline
    Write-Host "<- Symlinks to sentric/*" -ForegroundColor DarkGray
    Write-Host "    +-- personal/                    " -ForegroundColor Yellow -NoNewline
    Write-Host "<- Personal repos (optional)" -ForegroundColor DarkGray
      Write-Host ""
}

function Write-Status {
    param([string]$Message, [string]$Color = "Cyan")
    Write-Host "-> $Message" -ForegroundColor $Color
}

function Write-Success {
    param([string]$Message)
    Write-Host "[OK] $Message" -ForegroundColor Green
}

function Write-Warning {
    param([string]$Message)
    Write-Host "[!] $Message" -ForegroundColor Yellow
}

function Write-ErrorMsg {
    param([string]$Message)
    Write-Host "[X] $Message" -ForegroundColor Red
}

function Test-CommandExists {
    param([string]$Command)
    $null -ne (Get-Command $Command -ErrorAction SilentlyContinue)
}

function Test-IsWindows {
    $IsWindows -or $env:OS -eq "Windows_NT"
}

function Enable-Scripts {
    if (-not (Test-IsWindows)) { return }

    # This session: lets the bootstrap run the workspace's setup.ps1 straight away.
    try {
        Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction Stop
    }
    catch {
        Write-Warning "Could not relax the execution policy for this session: $($_.Exception.Message)"
    }

    # New windows: Windows' default (Restricted) blocks npm.ps1, setup.ps1 and the
    # PowerShell profile that hooks in fnm. RemoteSigned for the current user is
    # Microsoft's recommended developer setting: local scripts run, downloaded
    # scripts must be signed. Needs no admin rights.
    if (Test-ProfilesCanLoad) { return }
    try {
        Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned -Force -ErrorAction Stop
    }
    catch {
        # Group Policy wins over CurrentUser; Set-ExecutionPolicy reports that as an error.
    }
    if (Test-ProfilesCanLoad) {
        Write-Success "Set PowerShell execution policy to RemoteSigned for your user"
    }
    else {
        Write-Warning "Your execution policy is managed by Group Policy, so scripts stay blocked in new windows. Ask IT if npm or setup.ps1 will not run."
    }
}

function Update-SessionPath {
    $machinePath = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
    $userPath = [System.Environment]::GetEnvironmentVariable("Path", "User")
    $env:Path = $machinePath + ";" + $userPath
}

function Add-UserPathEntry {
    param([string]$Dir)
    $userPath = [System.Environment]::GetEnvironmentVariable("Path", "User")
    $entries = @($userPath -split ";" | Where-Object { $_ })
    if ($entries -notcontains $Dir) {
        [System.Environment]::SetEnvironmentVariable("Path", (($entries + $Dir) -join ";"), "User")
    }
    if (($env:Path -split ";") -notcontains $Dir) {
        $env:Path = "$Dir;$env:Path"
    }
}

function Install-WingetPackage {
    param([string]$Id)
    winget install --id $Id --exact --silent --accept-package-agreements --accept-source-agreements
    Update-SessionPath
}

function Test-ProfilesCanLoad {
    # The policy a new window starts with: the first one set outside this process.
    # Undefined everywhere means Restricted on Windows client editions.
    $persistent = Get-ExecutionPolicy -List |
        Where-Object { $_.Scope -ne "Process" -and $_.ExecutionPolicy -ne "Undefined" } |
        Select-Object -First 1
    $policy = if ($persistent) { "$($persistent.ExecutionPolicy)" } else { "Restricted" }
    $policy -in @("RemoteSigned", "Unrestricted", "Bypass")
}

function Add-FnmToPowerShellProfiles {
    # A profile written under Restricted/AllSigned fails to load and shows an error in
    # every new window, so only add the hook where it will actually run. node still
    # works without it through the default alias on the user PATH.
    if (-not (Test-ProfilesCanLoad)) {
        Write-Warning "PowerShell profiles are blocked by your execution policy, so fnm's auto-switching (--use-on-cd) was not added."
        return
    }

    # Covers both Windows PowerShell 5.1 and PowerShell 7 (all hosts, current user).
    $docs = [System.Environment]::GetFolderPath("MyDocuments")
    $profiles = @(
        (Join-Path $docs "WindowsPowerShell\profile.ps1"),
        (Join-Path $docs "PowerShell\profile.ps1")
    )
    $marker = "# fnm (added by Sentric bootstrap)"
    $block = @(
        "",
        $marker,
        "if (Get-Command fnm -ErrorAction SilentlyContinue) { fnm env --use-on-cd --shell powershell | Out-String | Invoke-Expression }"
    ) -join [Environment]::NewLine

    foreach ($profilePath in $profiles) {
        if ((Test-Path $profilePath) -and (Select-String -Path $profilePath -Pattern "fnm env" -SimpleMatch -Quiet)) {
            continue
        }
        New-Item -ItemType Directory -Path (Split-Path $profilePath) -Force | Out-Null
        Add-Content -Path $profilePath -Value $block -Encoding utf8
        Write-Success "Added fnm to $profilePath"
    }
}

function Install-NodeViaFnm {
    Write-Status "Checking for fnm (Node version manager)..."
    if (Test-CommandExists "fnm") {
        Write-Success "fnm is installed"
    }
    else {
        Install-WingetPackage -Id "Schniz.fnm"
        if (-not (Test-CommandExists "fnm")) {
            Write-Warning "fnm did not install. Install it later with: winget install Schniz.fnm"
            return
        }
        Write-Success "fnm installed"
    }

    # Resolve LTS to a concrete version: `fnm default lts-latest` fails in fnm 1.39
    # ("Can't find requested version"), so install and default by version number.
    Write-Status "Installing Node.js LTS via fnm..."
    $ltsVersion = (@(fnm ls-remote --lts --latest) | Select-Object -Last 1) -replace '\s.*$', ''
    if (-not $ltsVersion) {
        Write-Warning "Could not look up the latest Node.js LTS. Try again later with: fnm install --lts"
        return
    }
    fnm install $ltsVersion
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "fnm could not install Node.js $ltsVersion. Try again later with: fnm install --lts"
        return
    }
    fnm default $ltsVersion

    # fnm's default alias holds node.exe. Putting it on the user PATH makes node and
    # npm available in every new terminal, even where the profile hook is not loaded.
    $fnmDir = (fnm env --json | Out-String | ConvertFrom-Json).FNM_DIR
    if ($fnmDir) {
        Add-UserPathEntry -Dir (Join-Path $fnmDir "aliases\default")
    }
    Add-FnmToPowerShellProfiles

    if (Test-CommandExists "node") {
        Write-Success "Node.js $(node --version) is ready"
    }
    else {
        Write-Warning "Node.js was installed but is not on PATH yet. Open a new terminal."
    }
}

function Install-DotNetSdk {
    Write-Status "Checking for .NET $DotNetMajor SDK..."
    if ((Test-CommandExists "dotnet") -and (@(dotnet --list-sdks) -match "^$DotNetMajor\.")) {
        Write-Success ".NET $DotNetMajor SDK is installed"
        return
    }

    Install-WingetPackage -Id $DotNetWingetId
    if ((Test-CommandExists "dotnet") -and (@(dotnet --list-sdks) -match "^$DotNetMajor\.")) {
        Write-Success ".NET $DotNetMajor SDK installed"
    }
    else {
        Write-Warning ".NET $DotNetMajor SDK did not install. Install it later with: winget install $DotNetWingetId"
    }
}

function Install-Runtimes {
    # winget, fnm and dotnet write progress to stderr. Under "Stop", Windows PowerShell
    # 5.1 turns that into a terminating error, so let native output through here.
    $ErrorActionPreference = "Continue"

    if (-not (Test-IsWindows)) {
        Write-Warning "Skipping Node.js and .NET: on macOS/Linux use bootstrap.sh, which installs them."
        return
    }
    if (-not (Test-CommandExists "winget")) {
        Write-Warning "winget is not available, so Node.js and .NET were not installed."
        return
    }

    # A failed runtime install should not undo a successful bootstrap.
    foreach ($step in @("Install-NodeViaFnm", "Install-DotNetSdk")) {
        try {
            & $step
        }
        catch {
            Write-Warning "$step failed: $($_.Exception.Message)"
        }
        Write-Host ""
    }
}

function Install-GitHubCLI {
    Write-Status "Installing GitHub CLI..."

    if (Test-IsWindows) {
        if (Test-CommandExists "winget") {
            winget install GitHub.cli --accept-package-agreements --accept-source-agreements
            Update-SessionPath
        }
        else {
            Write-ErrorMsg "winget is not available. Please install GitHub CLI manually from https://cli.github.com/"
            exit 1
        }
    }
    else {
        # macOS/Linux
        if (Test-CommandExists "brew") {
            brew install gh
        }
        else {
            Write-ErrorMsg "Homebrew is not available. Please install GitHub CLI manually from https://cli.github.com/"
            exit 1
        }
    }
}

function Test-GitHubAuth {
    try {
        $null = gh auth status 2>&1
        return $LASTEXITCODE -eq 0
    }
    catch {
        return $false
    }
}

function Main {
    Write-Banner
    Enable-Scripts

    # Determine base path options
    $option1 = "C:\code"
    if ($IsWindows -or $env:OS -eq "Windows_NT") {
        $option2 = Join-Path $env:USERPROFILE "code"
    }
    else {
        $option1 = Join-Path $HOME "code"
        $option2 = "/opt/code"
    }
    $option3 = Get-Location

    if (-not $BasePath) {
        Write-Host "  Where would you like to set up your Sentric development environment?" -ForegroundColor White
        Write-Host ""
        Write-Host "  Suggested locations:" -ForegroundColor Gray
        Write-Host "    [1] $option1" -ForegroundColor White
        Write-Host "    [2] $option2" -ForegroundColor White
        Write-Host "    [3] $option3 (Current Directory)" -ForegroundColor White
        Write-Host ""
        Write-Host "  This will create: [your choice]/sentric/" -ForegroundColor DarkGray
        Write-Host ""

        $inputPath = Read-Host "  Enter 1, 2, 3, or a custom path (default: 1)"

        if ([string]::IsNullOrWhiteSpace($inputPath) -or $inputPath -eq "1") {
            $BasePath = $option1
        }
        elseif ($inputPath -eq "2") {
            $BasePath = $option2
        }
        elseif ($inputPath -eq "3") {
            $BasePath = $option3
        }
        else {
            $BasePath = $inputPath.Trim()
        }
    }

    # Expand any ~ or environment variables
    $BasePath = [System.Environment]::ExpandEnvironmentVariables($BasePath)
    if ($BasePath.StartsWith("~")) {
        $BasePath = $BasePath.Replace("~", $HOME)
    }

     # Define paths
      $sentricPath = Join-Path $BasePath "sentric"
      $workspacePath = Join-Path $BasePath "workspace"

    # Show what will be created
    Write-Structure -BaseDir $BasePath

     # Confirm before proceeding (only if repository doesn't exist yet)
     if (-not (Test-Path (Join-Path $workspacePath ".git"))) {
        $confirm = Read-Host "  Proceed with this location? (Y/n)"
        if ($confirm -eq "n" -or $confirm -eq "N") {
            Write-Host ""
            Write-Warning "Setup cancelled. Run again to choose a different location."
            exit 0
        }
    }

    Write-Host ""

    # Step 1: Check for GitHub CLI
    Write-Status "Checking for GitHub CLI..."
    if (Test-CommandExists "gh") {
        Write-Success "GitHub CLI is installed"
    }
    else {
        Write-Warning "GitHub CLI is not installed"
        Install-GitHubCLI

        if (Test-CommandExists "gh") {
            Write-Success "GitHub CLI installed successfully"
        }
        else {
            Write-ErrorMsg "Failed to install GitHub CLI. Please install manually from https://cli.github.com/"
            exit 1
        }
    }

    # Step 2: Check GitHub authentication
    Write-Host ""
    Write-Status "Checking GitHub authentication..."
    if (Test-GitHubAuth) {
        Write-Success "Already authenticated with GitHub"
    }
    else {
        Write-Warning "Not authenticated with GitHub"
        Write-Host ""
        Write-Host "  Please authenticate with your GitHub account." -ForegroundColor Yellow
        Write-Host "  GitHub.com, SSH, and browser login will be preselected." -ForegroundColor Yellow
        Write-Host "  GitHub CLI will still guide SSH key selection or generation if needed." -ForegroundColor Yellow
        Write-Host ""

        gh auth login --hostname github.com --git-protocol ssh --web

        if (Test-GitHubAuth) {
            Write-Success "Successfully authenticated with GitHub"
        }
        else {
            Write-ErrorMsg "GitHub authentication failed. Please try again."
            exit 1
        }
    }

    # Step 3: Create directory structure
    Write-Host ""
    Write-Status "Creating directory structure..."

    if (-not (Test-Path $sentricPath)) {
        New-Item -ItemType Directory -Path $sentricPath -Force | Out-Null
        Write-Success "Created: $sentricPath"
    }
    else {
        Write-Success "Exists: $sentricPath"
    }

     # Step 4: Clone workspace repository
     Write-Host ""
     if (Test-Path (Join-Path $workspacePath ".git")) {
         Write-Success "Workspace repository already exists at: $workspacePath"
         
         Push-Location $workspacePath
        # git writes progress to stderr; under "Stop" that would abort the update.
        $ErrorActionPreference = "Continue"
        try {
            $currentBranch = git rev-parse --abbrev-ref HEAD 2>$null
            
            if ($currentBranch -eq "main") {
                git fetch origin main 2>&1 | Out-Null
                $isAncestor = git merge-base --is-ancestor HEAD origin/main 2>$null
                
                if ($LASTEXITCODE -eq 0) {
                    Write-Status "Fast-forwarding main branch..."
                    git merge --ff-only origin/main 2>&1 | Out-Null
                    
                    if ($LASTEXITCODE -eq 0) {
                        Write-Success "Repository updated successfully"
                    }
                    else {
                        Write-Warning "Cannot fast-forward (you may have local changes)"
                    }
                }
                else {
                    Write-Warning "Branch is not on main or cannot fast-forward, skipping update"
                }
            }
            else {
                Write-Warning "Not on main branch ($currentBranch), skipping update"
            }
         }
         catch {
             Write-Warning "Could not update workspace repository"
         }
        finally {
            Pop-Location
            $ErrorActionPreference = "Stop"
        }
    }
     else {
         Write-Status "Cloning workspace repository..."
         gh repo clone "$OrgName/$RepoName" $workspacePath

         if ($LASTEXITCODE -eq 0) {
             Write-Success "Workspace repository cloned"
         }
         else {
             Write-ErrorMsg "Failed to clone workspace repository. Check your GitHub access."
             exit 1
         }
     }

    # Step 5: Language runtimes
    Write-Host ""
    if ($SkipRuntimes) {
        Write-Warning "Skipping Node.js and .NET (-SkipRuntimes)"
    }
    else {
        Install-Runtimes
    }

    # Done - show next steps
    Write-Host ""
    Write-Host "+======================================================+" -ForegroundColor Green
    Write-Host "|                    Bootstrap Complete                |" -ForegroundColor Green
    Write-Host "+======================================================+" -ForegroundColor Green
    Write-Host ""
    Write-Host "  Your Sentric environment is set up at:" -ForegroundColor White
    Write-Host "    $sentricPath" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  Available setup steps:" -ForegroundColor White
    Write-Host ""
    Push-Location $workspacePath
    try {
        & ".\setup.ps1" --list
    }
    finally {
        Pop-Location
    }
    Write-Host ""
    Write-Host "  Next, copy and run this (works in this window or a new one):" -ForegroundColor White
    Write-Host ""
    if (Test-IsWindows) {
        # The Process-scope policy only lasts for this window, so include it in the line.
        Write-Host "    Set-ExecutionPolicy -Scope Process Bypass -Force; cd `"$workspacePath`"; .\setup.ps1" -ForegroundColor Yellow
    }
    else {
        Write-Host "    cd `"$workspacePath`"; ./setup.ps1" -ForegroundColor Yellow
    }
    Write-Host ""
    Write-Host "  Terminals that were already open will not see node or dotnet until you reopen them." -ForegroundColor DarkGray
    Write-Host ""
}

Main
