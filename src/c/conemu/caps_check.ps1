param(
    [string]$Caps = '',
    [string]$Jar = '',
    [string]$Jdk = '',
    [string]$Scratch = '',
    [switch]$SkipJar
)

$ErrorActionPreference = 'Stop'
$src  = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $src))
$rc   = 0

if (-not $Caps)    { $Caps = $env:DBCLI_CAPS }
$explicitCaps = [bool]$Caps
if ($explicitCaps) {
    $capsFiles = @($Caps)
} else {
    $capsFiles = @(
        (Join-Path $src 'terminfo\windows-conemu.caps'),
        (Join-Path $src 'terminfo\windows-render.caps')
    )
}
if (-not $Jar)     { $Jar = $env:DBCLI_JLINE_JAR }
if (-not $Jar)     { $Jar = Join-Path $root 'lib\JLine3.jar' }
if (-not $Scratch) { $Scratch = Join-Path $root 'cache\caps-check' }

foreach ($capsFile in $capsFiles) {
    if (-not (Test-Path $capsFile)) {
        Write-Host "no caps file at $capsFile (candidates: -Caps, DBCLI_CAPS, $(Join-Path $src 'terminfo\windows-conemu.caps'), $(Join-Path $src 'terminfo\windows-render.caps'))"
        exit 1
    }
}
if (-not $SkipJar -and -not (Test-Path $Jar)) {
    Write-Host "no jline jar at $Jar (candidates: -Jar, DBCLI_JLINE_JAR, $(Join-Path $root 'lib\JLine3.jar')); pass -SkipJar to audit the tree's copy alone"
    exit 1
}

$javac = $java = $null
foreach ($cand in @($Jdk, $env:JAVA_HOME, 'D:\jdkx86', 'D:\jdkx64')) {
    if ($cand -and (Test-Path (Join-Path $cand 'bin\javac.exe'))) {
        $javac = Join-Path $cand 'bin\javac.exe'; $java = Join-Path $cand 'bin\java.exe'; break
    }
}
if (-not $javac) {
    $onPath = Get-Command javac.exe -ErrorAction SilentlyContinue
    if ($onPath) { $javac = $onPath.Source; $java = (Get-Command java.exe).Source }
    else { Write-Host 'no javac: pass -Jdk <dir with bin\javac.exe>, set JAVA_HOME, or put it on PATH'; exit 1 }
}
Write-Host "caps file(s): $($capsFiles -join ', ')"
Write-Host "javac:     $javac"

New-Item -ItemType Directory -Force -Path $Scratch | Out-Null
$out = Join-Path $Scratch 'out'
New-Item -ItemType Directory -Force -Path $out | Out-Null
Remove-Item -Recurse -Force -ErrorAction SilentlyContinue (Join-Path $out 'CapsDump.class')

& $javac -g -nowarn -encoding UTF-8 -cp $Jar -d $out (Join-Path $src 'CapsDump.java') 2>&1 |
    ForEach-Object { Write-Host "$_" }
if ($LASTEXITCODE -ne 0) { Write-Host 'CAPSDUMP: does not compile'; exit 1 }

function Invoke-Caps([string]$label, [string]$file) {
    Write-Host "--- $label"
    $lines = & $java -cp "$Jar;$out" CapsDump $file 2>&1
    $code = $LASTEXITCODE
    $lines | ForEach-Object { Write-Host "$_" }
    if (-not ($lines | Select-String -SimpleMatch 'CAPS CHECK: ok')) { $code = 1 }
    return $code
}

foreach ($capsFile in $capsFiles) {
    $capsLeaf = Split-Path -Leaf $capsFile
    Write-Host "=== $capsLeaf"
    $rc1 = Invoke-Caps "the tree: $capsLeaf" $capsFile
    if ($rc1 -ne 0) { Write-Host "CAPS CHECK ($capsLeaf, tree mirror): FAILED"; $rc = 1 }

    if (-not $SkipJar) {
        $tmp = Join-Path $Scratch ("jar-caps-{0}.caps" -f $capsLeaf)
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [System.IO.Compression.ZipFile]::OpenRead($Jar)
        try {
            $expected = "org/jline/utils/$capsLeaf"
            $entry = $zip.Entries | Where-Object { $_.FullName -eq $expected } | Select-Object -First 1
            if (-not $entry) { Write-Host "no $capsLeaf inside $Jar (expected $expected)"; $rc = 1 }
            else {
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $tmp, $true)
                $a = [System.IO.File]::ReadAllBytes($capsFile); $b = [System.IO.File]::ReadAllBytes($tmp)
                $ha = (Get-FileHash -Algorithm MD5 -Path $capsFile).Hash
                $hb = (Get-FileHash -Algorithm MD5 -Path $tmp).Hash
                Write-Host "--- the jar's copy of $capsLeaf ($($b.Length) bytes md5=$hb): $($entry.FullName)"
                Write-Host "    the tree's copy of $capsLeaf ($($a.Length) bytes md5=$ha)"
                if ($ha -ne $hb) {
                    Write-Host 'DRIFT: the shipped entry and the audited entry are different files -- the jar was not'
                    Write-Host '       rebuilt from this tree (or this tree was edited and the jar was not). That is'
                    Write-Host '       the condition this second run exists to catch.'
                    $rc = 1
                }
                $rc2 = Invoke-Caps "the jar: $capsLeaf" $tmp
                if ($rc2 -ne 0) { Write-Host "CAPS CHECK ($capsLeaf, jar copy): FAILED"; $rc = 1 }
            }
        } finally { $zip.Dispose() }
    }
}

if ($rc -eq 0) { Write-Host 'CAPS CHECK: ok' } else { Write-Host 'CAPS CHECK: FAILED' }
exit $rc
