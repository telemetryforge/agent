# Copy the checkout to a local disk: building in the shared folder is slow, and
# setup-code.sh edits files. Objects from the previous build are kept.

# These are links whose target is the text of a C include. Git for Windows checks
# them out as files with that text, so create the same files here.
$includeLinks = 'C:\src\source\tests\runtime\in_dummy.c', 'C:\src\source\tests\runtime\in_random.c',
    'C:\agent\source\tests\runtime\in_dummy.c', 'C:\agent\source\tests\runtime\in_random.c'
robocopy C:\src C:\agent /MIR /XD C:\src\.git C:\src\source\build C:\agent\source\build C:\src\dev\windows\out C:\src\dev\windows\.vagrant /XF .git @includeLinks /NFL /NDL /NP /R:2 /W:2
if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE" }
$global:LASTEXITCODE = 0
$includeLinks -like 'C:\agent\*' | ForEach-Object { Set-Content -Path $_ -Value '#include "in_simple_systems.c"' }
New-Item -ItemType Directory -Force C:\agent\source\build | Out-Null
Set-Location C:\agent
& 'C:\Program Files\Git\bin\bash.exe' ./scripts/setup-code.sh
if ($LASTEXITCODE -ne 0) { throw "setup-code.sh failed with exit code $LASTEXITCODE" }
