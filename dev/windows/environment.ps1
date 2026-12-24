# Use a fixed PATH, as the workflow does, then add the x64 MSVC environment.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$env:WIX = 'C:\wix\'
$env:PATH = 'C:\WinFlexBison;C:\ProgramData\chocolatey\bin;C:\Program Files\Git\cmd;C:\Windows\system32;C:\Windows;' +
    'C:\Windows\System32\WindowsPowerShell\v1.0;C:\wix\bin;C:\Program Files\CMake\bin;C:\vcpkg'

$vswhere = 'C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vs) { throw 'MSVC not found: run "vagrant provision --provision-with tools"' }
$vcvars = cmd /c "`"$vs\VC\Auxiliary\Build\vcvarsall.bat`" x64 >nul && set"
if ($LASTEXITCODE -ne 0) { throw "vcvarsall.bat failed with exit code $LASTEXITCODE" }
$vcvars | ForEach-Object {
    $name, $value = $_ -split '=', 2
    if ($name -and $value) { Set-Item -Path "env:$name" -Value $value }
}
# Build Tools include their own CMake: keep the version the workflow installs first
$env:PATH = "C:\Program Files\CMake\bin;$env:PATH"
$env:VCPKG_ROOT = 'C:\vcpkg'
# Where the workflow's "Get dependencies" step appends to PATH
$env:GITHUB_PATH = 'C:\tools\github_path.txt'
