# Step 1: host (client1) opens the garage as a listen server, player 2 (client2) joins. Optional chaos relays in front
# of the host's UE port and our channel port. Leaves both games running with -Keep (for probing with dev/dev.ps1).
#   powershell -File run_pair.ps1 -Name exp300 [-Profile lan|bad_wifi|...] [-Seconds 60] [-TraceSpawns "Car,Manager"]
#                                 [-TraceCalls ""] [-Block on|off] [-Test walk] [-Keep]
# -Test walk: the step 1 exit test (walktest.lua): PASS when both sides see the other move and the other's body ends
# within 50 uu of where that player says it is; screenshots copied into the result folder.
param(
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$Profile = "",
    [int]$Seconds = 60,
    [string]$TraceSpawns = "",
    [string]$TraceCalls = "",
    [string]$Block = "on",
    [string]$Map = "/Game/Maps/RunProto/RB_Garage",
    [string]$Test = "",
    [switch]$Keep,
    [string]$Root = "C:\PDCoop"
)
$ErrorActionPreference = "Stop"
$repo = Split-Path (Split-Path $PSScriptRoot)
$build = Join-Path $repo "cpp\build_Game__Shipping__Win64"
$chaos = Join-Path $Root "coop-anything\tools\chaos\chaos.py"
$out = Join-Path $Root "results\$Name"
New-Item -ItemType Directory -Force $out | Out-Null
function Say($s) { $line = "$(Get-Date -Format HH:mm:ss) $s"; Write-Output $line; Add-Content -Encoding utf8 (Join-Path $out "run.txt") $line }
function WriteNoBom($path, $text) { [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $false)) }
function Bin($copy) { Join-Path $Root "$copy\PenDriverPro\Binaries\Win64" }
function LogOf($copy) { Join-Path (Bin $copy) "ue4ss\UE4SS.log" }
function LastStatus($copy) {
    $l = LogOf $copy
    if (-not (Test-Path $l)) { return "" }
    $m = Select-String -Path $l -Pattern "PDC2\|" | Select-Object -Last 1
    if ($m) { return $m.Line } else { return "" }
}
function WaitStatus($copy, $pattern, $seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) { $s = LastStatus $copy; if ($s -match $pattern) { return $s }; Start-Sleep 2 }
    return LastStatus $copy
}

if (Get-Process PenDriverPro-Win64-Shipping -ErrorAction SilentlyContinue) { throw "a game copy is already running" }

# deploy to both copies: same UE4SS build, PDCoopCore, PDCoopNet v2, PDCoopDev
foreach ($copy in "client1", "client2") {
    $ue4ss = Join-Path (Bin $copy) "ue4ss"
    $mods = Join-Path $ue4ss "Mods"
    Copy-Item (Join-Path $build "Game__Shipping__Win64\bin\UE4SS.dll") (Join-Path $ue4ss "UE4SS.dll") -Force
    New-Item -ItemType Directory -Force (Join-Path $mods "PDCoopCore\dlls") | Out-Null
    Copy-Item (Join-Path $build "PDCoopCore\PDCoopCore.dll") (Join-Path $mods "PDCoopCore\dlls\main.dll") -Force
    $net = Join-Path $mods "PDCoopNet"
    if (Test-Path (Join-Path $net "Scripts")) { Remove-Item -Recurse -Force (Join-Path $net "Scripts") -Confirm:$false }
    New-Item -ItemType Directory -Force (Join-Path $net "Scripts") | Out-Null
    Copy-Item (Join-Path $repo "mod\PDCoopNet\Scripts\*.lua") (Join-Path $net "Scripts") -Force
    $dev = Join-Path $mods "PDCoopDev\Scripts"
    New-Item -ItemType Directory -Force $dev | Out-Null
    Copy-Item (Join-Path $repo "dev\PDCoopDev\Scripts\main.lua") $dev -Force
    Remove-Item (Join-Path $mods "PDCoopDev\cmd.txt"), (Join-Path $mods "PDCoopDev\out.txt") -ErrorAction SilentlyContinue
    $txt = @(Get-Content (Join-Path $mods "mods.txt") | Where-Object { $_ -notmatch "^\s*(PDCoopNet|PDCoopDev|PDCoopTransportTest)\s*:" })
    $k = [Array]::FindIndex([string[]]$txt, [Predicate[string]] { param($l) $l -match "^\s*Keybinds\s*:" })
    $txt = @($txt[0..($k - 1)]) + "PDCoopNet : 1" + "PDCoopDev : 1" + @($txt[$k..($txt.Count - 1)])
    Set-Content -Encoding ascii (Join-Path $mods "mods.txt") $txt
    Remove-Item (LogOf $copy) -ErrorAction SilentlyContinue
}

# relays (one for the UE connection, one for our channel) when a profile is given
$uePort, $chanPort = 7777, 7778
$relays = @()
$clientUe, $clientChan = $uePort, $chanPort
if ($Profile -ne "") {
    foreach ($pair in @(@("ue", $uePort), @("chan", $chanPort))) {
        $info = Join-Path $out "relay-$($pair[0]).json"
        Remove-Item $info -ErrorAction SilentlyContinue
        $relays += Start-Process python -ArgumentList "-I", "`"$chaos`"", "relay", "--target", "127.0.0.1:$($pair[1])", "--profile", $Profile, "--info-file", "`"$info`"" -NoNewWindow -PassThru
        $deadline = (Get-Date).AddSeconds(15)
        while (-not (Test-Path $info) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
        Start-Sleep -Milliseconds 300
        $ri = Get-Content -Raw $info | ConvertFrom-Json
        if ($pair[0] -eq "ue") { $clientUe = $ri.listen; $ueRpc = $ri.rpc } else { $clientChan = $ri.listen; $chanRpc = $ri.rpc }
    }
}
WriteNoBom (Join-Path (Bin "client1") "ue4ss\Mods\PDCoopNet\session.txt") "role = host`nmap = $Map`nchanPort = $chanPort`ntest = $Test`n"
WriteNoBom (Join-Path (Bin "client2") "ue4ss\Mods\PDCoopNet\session.txt") "role = client`naddress = 127.0.0.1:$clientUe`nchanHost = 127.0.0.1`nchanPort = $clientChan`ntraceSpawns = $TraceSpawns`ntraceCalls = $TraceCalls`nblock = $Block`ntest = $Test`n"
Say "name=$Name profile='$Profile' ue=$clientUe chan=$clientChan traceSpawns='$TraceSpawns' traceCalls='$TraceCalls' block=$Block"

$gameArgs = @("-NotInstalled", "-windowed", "-ResX=960", "-ResY=540", "-log", "-dx11")
$exe1 = Join-Path (Bin "client1") "PenDriverPro-Win64-Shipping.exe"
$exe2 = Join-Path (Bin "client2") "PenDriverPro-Win64-Shipping.exe"
try {
    Start-Process $exe1 -ArgumentList ($gameArgs + "-WinX=0", "-WinY=40") -WorkingDirectory (Bin "client1") | Out-Null
    Say "host started"
    $s = WaitStatus "client1" "PDC2\|host\|RB_Garage\|server=true" 300
    Say "host: $s"
    if ($s -notmatch "server=true") { throw "host did not reach a listen garage" }
    Start-Process $exe2 -ArgumentList ($gameArgs + "-WinX=960", "-WinY=40") -WorkingDirectory (Bin "client2") | Out-Null
    Say "player 2 started"
    $s = WaitStatus "client2" "PDC2\|client\|RB_Garage\|" 300
    Say "player 2: $s"
    if ($Test -eq "walk") {
        foreach ($copy in "client1", "client2") {
            $shots = Join-Path $Root "$copy\PenDriverPro\Saved\Screenshots\WindowsNoEditor"
            if (Test-Path $shots) { Get-ChildItem $shots -Filter *.png | Remove-Item -Confirm:$false }
        }
        $deadline = (Get-Date).AddSeconds(180)
        while ((Get-Date) -lt $deadline) {
            $d1 = (Test-Path (LogOf "client1")) -and (Select-String -Path (LogOf "client1") -Pattern "WALKDONE" -Quiet)
            $d2 = (Test-Path (LogOf "client2")) -and (Select-String -Path (LogOf "client2") -Pattern "WALKDONE" -Quiet)
            if ($d1 -and $d2) { break }
            Start-Sleep 2
        }
        Start-Sleep 3
        $pass = $true
        foreach ($copy in "client1", "client2") {
            $line = Select-String -Path (LogOf $copy) -Pattern "WALKCHECK\|" | Select-Object -Last 1
            if (-not $line) { $pass = $false; Say "$copy WALKCHECK missing"; continue }
            $m = [regex]::Match($line.Line, "otherMoved=([0-9.-]+)\|posError=([0-9.-]+)")
            $moved, $err = [double]$m.Groups[1].Value, [double]$m.Groups[2].Value
            $ok = $moved -gt 200 -and $err -ge 0 -and $err -lt 50
            if (-not $ok) { $pass = $false }
            Say "$copy other moved $moved uu, position error $err uu: $(if ($ok) { 'ok' } else { 'BAD' })"
            $shots = Join-Path $Root "$copy\PenDriverPro\Saved\Screenshots\WindowsNoEditor"
            if (Test-Path $shots) { Get-ChildItem $shots -Filter *.png | ForEach-Object { Copy-Item $_.FullName (Join-Path $out "$copy-$($_.Name)") } }
        }
        Say ("RESULT " + $(if ($pass) { "PASS" } else { "FAIL" }))
    }
    else { Start-Sleep $Seconds }
    Say "host: $(LastStatus 'client1')"
    Say "player 2: $(LastStatus 'client2')"
}
finally {
    if (-not $Keep) {
        Get-Process PenDriverPro-Win64-Shipping -ErrorAction SilentlyContinue | Stop-Process -Confirm:$false
        foreach ($r in $relays) { if (-not $r.HasExited) { Stop-Process -Id $r.Id -Confirm:$false } }
        Start-Sleep 2
    }
    foreach ($copy in "client1", "client2") { if (Test-Path (LogOf $copy)) { Copy-Item (LogOf $copy) (Join-Path $out "$copy-UE4SS.log") -Force } }
}
