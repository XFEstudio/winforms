param(
    [Parameter(Mandatory)][ValidateSet('x86', 'x64')][string]$Architecture,
    [Parameter(Mandatory)][ValidateSet('Debug', 'Release')][string]$Configuration,
    [Parameter(Mandatory)][ValidateRange(1, 100)][int]$Rounds
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Set-Location -LiteralPath $env:GITHUB_WORKSPACE
$out = Join-Path $env:GITHUB_WORKSPACE 'html-results'
New-Item -ItemType Directory -Path $out -Force | Out-Null
$manifest = Get-Content -LiteralPath '.validation/html.json' -Raw | ConvertFrom-Json
$testClass = 'System.Windows.Forms.Tests.HtmlWindowTests'
$testProject = 'src/test/unit/System.Windows.Forms/System.Windows.Forms.Tests.csproj'
$env:DOTNET_ROOT = Join-Path $env:GITHUB_WORKSPACE '.dotnet'
$env:DOTNET_ROOT_X64 = $env:DOTNET_ROOT
$env:DOTNET_ROOT_X86 = Join-Path $env:DOTNET_ROOT 'x86'

function Assert-NativeSuccess([string]$operation) {
    if ($LASTEXITCODE -ne 0) { throw "$operation failed with exit $LASTEXITCODE." }
}

function Assert-Blob([string]$path, [string]$expected) {
    $hash = git hash-object --no-filters -- $path
    Assert-NativeSuccess "Hash $path"
    if ($hash -cne $expected) { throw "Checkout differs for $path." }
}

function Build-Project([string]$phase, [string]$project) {
    & .\build.cmd -ci -projects $project -configuration $Configuration "/p:TargetArchitecture=$Architecture" "/bl:html-results/$phase.binlog" 2>&1 |
        Tee-Object -FilePath (Join-Path $out "$phase-build.log") |
        Out-Host
    Assert-NativeSuccess "Build $phase"
}

function Get-TestExecutable {
    $build = @(Get-ChildItem -LiteralPath 'artifacts/bin/System.Windows.Forms.Tests' -Recurse -File -Filter 'System.Windows.Forms.Tests.exe' |
        Where-Object { $_.FullName -match "[\\/]${Configuration}[\\/]" })
    if ($build.Count -ne 1) { throw "Expected one Designer test apphost, found $($build.Count): $($build.FullName)." }

    $stream = [IO.File]::OpenRead($build[0].FullName)
    $binary = [IO.BinaryReader]::new($stream)
    try {
        $stream.Position = 0x3C
        $stream.Position = $binary.ReadInt32() + 4
        $machine = $binary.ReadUInt16()
        $expected = if ($Architecture -eq 'x86') { 0x014c } else { 0x8664 }
        if ($machine -ne $expected) { throw "Incorrect apphost PE machine 0x$($machine.ToString('x4')) for $Architecture." }
    }
    finally {
        $binary.Dispose()
    }

    return $build[0].FullName
}

function Read-TestRound([string]$name, [string[]]$filters) {
    $directory = Join-Path $out $name
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $arguments = @('--parallel', 'none', '--results-directory', $directory, '--report-trx', '--report-trx-filename', 'test.trx') + $filters
    $log = Join-Path $directory 'console.log'
    & $script:testExe @arguments 2>&1 | Tee-Object -FilePath $log | Out-Null
    $exit = $LASTEXITCODE
    $report = Join-Path $directory 'test.trx'
    if (-not (Test-Path -LiteralPath $report)) {
        Get-Content -LiteralPath $log -Tail 40 | Out-Host
        throw "$name did not create a TRX (exit $exit)."
    }

    [xml]$trx = Get-Content -LiteralPath $report -Raw
    $results = @($trx.SelectNodes("//*[local-name()='UnitTestResult']"))
    $passed = @($results | Where-Object outcome -eq 'Passed')
    $failed = @($results | Where-Object outcome -eq 'Failed')
    $skipped = $results.Count - $passed.Count - $failed.Count
    $record = [pscustomobject]@{
        name=$name; exit=$exit; total=$results.Count; passed=$passed.Count; failed=$failed.Count; skipped=$skipped
        names=@($results | ForEach-Object testName)
        errors=@($failed | ForEach-Object { [pscustomobject]@{test=$_.testName;message=[string]$_.Output.ErrorInfo.Message;stack=[string]$_.Output.ErrorInfo.StackTrace} })
        retries = [bool](Select-String -LiteralPath $log -SimpleMatch 'will automatically retry' -Quiet)
    }
    $record | ConvertTo-Json -Depth 6 -Compress | Add-Content -LiteralPath (Join-Path $out 'rounds.jsonl')
    Write-Host "$name : $($record.passed) passed, $($record.failed) failed, $($record.skipped) skipped, exit $exit"
    $global:LASTEXITCODE = 0
    return $record
}

$process = Get-Process -Id $PID
Write-Host "Windows build $([Environment]::OSVersion.Version.Build), session $($process.SessionId), $Architecture $Configuration"
git checkout --detach $manifest.candidate
Assert-NativeSuccess 'Checkout candidate'
foreach ($file in $manifest.files) { Assert-Blob $file.path $file.blob }
$target = "$testClass.HtmlWindow_Lifetime_NavigationWithoutUnloadHandler_PrunesSubscriptions"
$production = @($manifest.files | Where-Object role -eq 'source')
Build-Project 'unsupported-types' 'src/test/unit/.NET*/UnsupportedTypes/UnsupportedTypes.csproj'
Build-Project 'interop-assets' 'src/BuildAssist/BuildAssist.msbuildproj'

git restore "--source=$($manifest.base)" -- @($manifest.files.path)
Assert-NativeSuccess 'Restore baseline'
foreach ($f in $manifest.files) { Assert-Blob $f.path $f.baseBlob }
$testPath=($manifest.files | Where-Object path -like '*HtmlWindowTests.Lifetime.cs').path
$before=[IO.File]::ReadAllText($testPath)
$anchor='            AxHost.ConnectionPointCookie cookie = windowShim.TestAccessor.Dynamic._cookie;'
$diag=@'
            if (windowShim is null)
            {
                Dictionary<HtmlWindow, HtmlWindow.HtmlWindowShim>? owners = manager.TestAccessor.Dynamic._htmlWindowShims;
                var current = document.Window;
                var associated = shim?.AssociatedWindow;
                string data = owners is null ? "no dictionary" : string.Join(", ", owners.Keys.Select(key => $"keyHash={key.GetHashCode()} equal={key == window} equalsCurrent={key == current}"));
                Assert.Fail($"Missing observer, navigation={navigation} element={elementEvents} attached={attachedEvents} first={windowFirst}, ownerCount={owners?.Count}, windowHash={window.GetHashCode()} currentHash={current?.GetHashCode()} associatedNull={associated is null} shimNull={shim is null} equalCurrent={window == current} windowDisposed={window.NativeHtmlWindow.IsDisposed}; {data}");
            }

'@
if($before.IndexOf($anchor) -lt 0){ throw 'Missing diagnostic anchor' }
[IO.File]::WriteAllText($testPath, $before.Replace($anchor,$diag+[char]10+$anchor),[Text.UTF8Encoding]::new($true))
Build-Project 'baseline' $testProject
$script:testExe=Get-TestExecutable
$observed=0
foreach($round in 1..12){
    $r=Read-TestRound "baseline-$round" @('--filter-method',$target)
    if ($r.total -ne 8 -or $r.skipped -or $r.retries -or ($r.exit -ne 0 -and $r.exit -ne 2)){ throw 'Unexpected baseline execution.' }
    foreach ($e in $r.errors) {
        Write-Host $e.message
        if ($e.message -notmatch 'Missing observer') {
            $r|ConvertTo-Json -Depth 6|Out-Host
            throw 'Unexpected baseline failure.'
        }
    }
    $observed+=$r.failed
}
git restore "--source=$($manifest.candidate)" -- @($manifest.files.path)
Assert-NativeSuccess 'Restore exact candidate'
foreach ($f in $manifest.files) { Assert-Blob $f.path $f.blob }
if (@(git diff --name-only HEAD).Count) { throw 'Unexpected source changes.' }
Build-Project 'candidate' $testProject
$script:testExe=Get-TestExecutable
$passed=0
foreach ($round in 1..$Rounds) {
    $r=Read-TestRound "candidate-$round" @('--filter-method',"$testClass.HtmlWindow_Lifetime_*")
    if ($r.exit -ne 0 -or $r.total -ne 22 -or $r.passed -ne 22 -or $r.retries -or @($r.names|Where-Object { $_ -match 'NavigationWithoutUnloadHandler_PrunesSubscriptions' }).Count -ne 8) {
        $r|ConvertTo-Json -Depth 6|Out-Host
        throw 'The exact candidate did not pass all lifetime cases on the first attempt.'
    }
    $passed+=$r.passed
}
$related=Read-TestRound 'related' @('--filter-class',$testClass,'System.Windows.Forms.Tests.HtmlShimTests')
if ($related.exit -ne 0 -or $related.total -lt 30 -or $related.retries -or $related.skipped) {
    $related|ConvertTo-Json -Depth 6|Out-Host
    throw 'Unexpected related suite result.'
}
[ordered]@{candidate=$manifest.candidate;arch=$Architecture;configuration=$Configuration;baselineRounds=12;baselineFailures=$observed;candidateRounds=$Rounds;candidateLifetimePasses=$passed;targetPasses=8*$Rounds;relatedPasses=$related.passed;retries=0;skipped=0}|ConvertTo-Json -Compress|Tee-Object -FilePath (Join-Path $out 'summary.json')|Out-Host
$global:LASTEXITCODE=0

