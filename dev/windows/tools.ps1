# Install what the GitHub windows-2025 runner provides and the workflow assumes.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force C:\agent, C:\tools | Out-Null

if (-not (Test-Path C:\ProgramData\chocolatey\bin\choco.exe)) {
    Invoke-Expression ((New-Object Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
}
# The workflow installs packages without -y, as GitHub runners confirm by default
& C:\ProgramData\chocolatey\bin\choco.exe feature enable -n allowGlobalConfirmation
& C:\ProgramData\chocolatey\bin\choco.exe install git gzip nsis -y --no-progress
if ($LASTEXITCODE -ne 0) { throw "Chocolatey failed with exit code $LASTEXITCODE" }

# WiX 3 creates the MSI
if (-not (Test-Path C:\wix\bin\candle.exe)) {
    Invoke-WebRequest -UseBasicParsing -OutFile C:\tools\wix.zip https://github.com/wixtoolset/wix3/releases/download/wix3141rtm/wix314-binaries.zip
    Expand-Archive C:\tools\wix.zip -DestinationPath C:\wix\bin -Force
}

$vswhere = 'C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe'
$msvc = 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64'
if (-not ((Test-Path $vswhere) -and (& $vswhere -products * -requires $msvc -property installationPath))) {
    Write-Host 'Installing Visual Studio Build Tools 2026'
    Invoke-WebRequest -UseBasicParsing -OutFile C:\tools\vs_buildtools.exe https://aka.ms/vs/18/stable/vs_buildtools.exe
    $setup = Start-Process C:\tools\vs_buildtools.exe -Wait -PassThru -ArgumentList '--quiet', '--wait', '--norestart', '--nocache',
        '--add', 'Microsoft.VisualStudio.Workload.VCTools', '--includeRecommended'
    # 3010 means success with a restart pending
    if ($setup.ExitCode -notin 0, 3010) { throw "Visual Studio setup failed with exit code $($setup.ExitCode)" }
}

if (-not (Test-Path C:\vcpkg\vcpkg.exe)) {
    # A run that failed half way leaves an incomplete clone
    if (Test-Path C:\vcpkg) { Remove-Item -Recurse -Force C:\vcpkg }
    & 'C:\Program Files\Git\cmd\git.exe' clone -q https://github.com/microsoft/vcpkg C:\vcpkg
    if ($LASTEXITCODE -ne 0) { throw 'Cloning vcpkg failed' }
    cmd /c 'C:\vcpkg\bootstrap-vcpkg.bat -disableMetrics'
    if ($LASTEXITCODE -ne 0) { throw 'Bootstrapping vcpkg failed' }
}
