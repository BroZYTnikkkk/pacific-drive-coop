# Step 1: host (client1) opens the garage as a listen server, player 2 (client2) joins. Optional chaos relays in front
# of the host's UE port and our channel port. Leaves both games running with -Keep (for probing with dev/dev.ps1).
#   powershell -File run_pair.ps1 -Name exp300 [-Profile lan|bad_wifi|...] [-Seconds 60] [-TraceSpawns "Car,Manager"]
#                                 [-TraceCalls ""] [-Block on|off] [-Test walk|car|door] [-God] [-Keep]
#                                 [-Transport direct|mock|steam] [-RemoteClient] [-SteamApp 480]
# -Invite (mock): player 2 waits for an invite, the host invites it when its lobby opens. -LaunchInvite (mock): player 2
# has no role in session.txt and is started as Steam starts a game for an accepted invite ("+connect_lobby <id>").
# -Auto (mock): both copies choose their role in the game (role = auto): the host's copy starts the game from the
# menu by itself (autoStart, like a player pressing Continue) and invites player 2, whose copy takes the invite in
# the menu.
# -RemoteClient: player 2 is another PC (tests/step6/laptop_client.ps1 there): only the host is started and judged
# here. -SteamApp: the app id the host copy runs as (480 = Spacewar, for a second Steam account that does not own
# the game), put back at the end.
# -Transport mock: both copies go through the Steam bridge's mock (lobby as files, datagrams over localhost UDP);
# the chaos relay then sits between the two bridges.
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
    [string]$HostTraceCalls = "",
    [string]$Transport = "direct",
    [switch]$RemoteClient,
    [switch]$Invite,
    [switch]$LaunchInvite,
    [switch]$Auto,
    [string]$SteamApp = "",
    [int]$CarDrive = 40,
    [switch]$Keep,
    [switch]$God,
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
# a crash reporter left by one of the test copies keeps UE4SS.dll locked: close it (only those of our copies)
Get-Process CrashReportClient -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$Root\client*" } | ForEach-Object {
    Say "closing crash reporter of a test copy (pid $($_.Id)): a game crashed in an earlier run"
    Stop-Process -Id $_.Id -Force -Confirm:$false
    Start-Sleep 2
}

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
    # -God: the dev mod keeps each player's health full (tests that are not about health: a zone hazard near the
    # test spot killed a player and the death ended the run, exp369/372)
    $devTxt = Join-Path $mods "PDCoopDev\dev.txt"
    if ($God) { WriteNoBom $devTxt "god`n" } else { Remove-Item $devTxt -ErrorAction SilentlyContinue }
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
$hostMock, $clientMockHost = 47001, "127.0.0.1:47001"
$mockDir = Join-Path $out "mocksteam"
if ($Transport -eq "mock") {
    if (Test-Path $mockDir) { Remove-Item -Recurse -Force $mockDir -Confirm:$false }
    New-Item -ItemType Directory -Force $mockDir | Out-Null
}
if ($Profile -ne "" -and $Transport -eq "mock") {
    $info = Join-Path $out "relay-mock.json"
    Remove-Item $info -ErrorAction SilentlyContinue
    $relays += Start-Process python -ArgumentList "-I", "`"$chaos`"", "relay", "--target", "127.0.0.1:$hostMock", "--profile", $Profile, "--info-file", "`"$info`"" -NoNewWindow -PassThru
    $deadline = (Get-Date).AddSeconds(15)
    while (-not (Test-Path $info) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
    Start-Sleep -Milliseconds 300
    $ri = Get-Content -Raw $info | ConvertFrom-Json
    $clientMockHost = "127.0.0.1:$($ri.listen)"; $ueRpc = $ri.rpc
}
elseif ($Profile -ne "") {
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
$hostExtra, $clientExtra = "", ""
if ($Transport -eq "mock") {
    $hostExtra = "transport = mock`nuePort = $uePort`nmock = slot=1 port=$hostMock dir=$mockDir`n"
    $clientExtra = "transport = mock`njoin = auto`nmock = slot=2 port=47002 host=$clientMockHost dir=$mockDir`n"
    if ($Invite -or $Auto) {
        $hostExtra += "autoInvite = 900000002`n"
        $clientExtra = $clientExtra -replace "join = auto", "join = invite"
    }
}
elseif ($Transport -eq "steam") {
    # real Steam on one PC: one account cannot talk to itself, so this only checks the host side (session, lobby)
    $hostExtra = "transport = steam`nuePort = $uePort`n"
    $clientExtra = "transport = steam`njoin = auto`n"
}
$hostRole = if ($Auto) { "auto" } else { "host" }
if ($Auto) { $hostExtra += "autoStart = on`n" }
WriteNoBom (Join-Path (Bin "client1") "ue4ss\Mods\PDCoopNet\session.txt") "role = $hostRole`nmap = $Map`nchanPort = $chanPort`ntest = $Test`ntraceCalls = $HostTraceCalls`ncarDrive = $CarDrive`n$hostExtra"
$client2Role = if ($LaunchInvite) { "off" } elseif ($Auto) { "auto" } else { "client" }
WriteNoBom (Join-Path (Bin "client2") "ue4ss\Mods\PDCoopNet\session.txt") "role = $client2Role`naddress = 127.0.0.1:$clientUe`nchanHost = 127.0.0.1`nchanPort = $clientChan`ntraceSpawns = $TraceSpawns`ntraceCalls = $TraceCalls`nblock = $Block`ntest = $Test`ncarDrive = $CarDrive`n$clientExtra"
Say "name=$Name profile='$Profile' transport=$Transport ue=$clientUe chan=$clientChan mockHost=$clientMockHost traceSpawns='$TraceSpawns' traceCalls='$TraceCalls' block=$Block"

# Low graphics for the test copies (the owner's PC runs two games at once): every scalability group at Low,
# render scale 50 %, 30 fps cap, no vsync. Written before each start: the game rewrites this file on exit.
function SetLowGraphics($copy) {
    $ini = Join-Path $Root "$copy\PenDriverPro\Saved\Config\WindowsNoEditor\GameUserSettings.ini"
    if (-not (Test-Path $ini)) { return }
    $want = [ordered]@{
        "sg.ResolutionQuality" = "50.000000"; "sg.ViewDistanceQuality" = "0"; "sg.AntiAliasingQuality" = "0"
        "sg.ShadowQuality" = "0"; "sg.PostProcessQuality" = "0"; "sg.TextureQuality" = "0"; "sg.EffectsQuality" = "0"
        "sg.FoliageQuality" = "0"; "sg.ShadingQuality" = "0"; "FrameRateLimit" = "30.000000"; "bUseVSync" = "False"
    }
    $lines = [System.Collections.Generic.List[string]](Get-Content $ini)
    foreach ($k in $want.Keys) {
        $i = -1
        for ($j = 0; $j -lt $lines.Count; $j++) { if ($lines[$j] -match "^$([regex]::Escape($k))=") { $i = $j; break } }
        if ($i -ge 0) { $lines[$i] = "$k=$($want[$k])" }
        else {
            $sec = -1
            for ($j = 0; $j -lt $lines.Count; $j++) { if ($lines[$j] -match '^\[ScalabilityGroups\]' -and $k -like "sg.*") { $sec = $j } elseif ($lines[$j] -match '^\[/Script/PenDriverPro.DrivingGameUserSettings\]' -and $k -notlike "sg.*") { $sec = $j } }
            if ($sec -ge 0) { $lines.Insert($sec + 1, "$k=$($want[$k])") }
        }
    }
    WriteNoBom $ini (($lines -join "`r`n") + "`r`n")
}
SetLowGraphics "client1"; SetLowGraphics "client2"
$appFile = Join-Path (Bin "client1") "steam_appid.txt"
$appBefore = Get-Content $appFile -Raw
if ($SteamApp) { WriteNoBom $appFile $SteamApp }
$copies = if ($RemoteClient) { @("client1") } else { @("client1", "client2") }

$gameArgs = @("-NotInstalled", "-windowed", "-ResX=960", "-ResY=540", "-log", "-dx11")
$exe1 = Join-Path (Bin "client1") "PenDriverPro-Win64-Shipping.exe"
$exe2 = Join-Path (Bin "client2") "PenDriverPro-Win64-Shipping.exe"
$startedAt = Get-Date
try {
    Start-Process $exe1 -ArgumentList ($gameArgs + "-WinX=0", "-WinY=40") -WorkingDirectory (Bin "client1") | Out-Null
    Say "host started"
    $world = ($Map -split "/")[-1]
    $s = WaitStatus "client1" "PDC2\|host\|$world\|server=true" 300
    Say "host: $s"
    if ($s -notmatch "server=true") { throw "host did not reach a listen $world" }
    if ($RemoteClient) {
        Say "waiting for player 2 from the other PC (up to 15 min)"
        $deadline = (Get-Date).AddMinutes(15)
        while ((Get-Date) -lt $deadline -and -not (Select-String -Path (LogOf "client1") -Pattern "CHAN peer \d+ connected" -Quiet)) { Start-Sleep 3 }
        Say "player 2: $((Select-String -Path (LogOf 'client1') -Pattern 'STEAM player .* connected' | Select-Object -Last 1).Line)"
    }
    else {
        # the mock host's lobby id: universe 1, type chat, lobby flag, account 900000001
        $launch = if ($LaunchInvite) { @("+connect_lobby", "109775241817155841") } else { @() }
        Start-Process $exe2 -ArgumentList ($gameArgs + "-WinX=960", "-WinY=40" + $launch) -WorkingDirectory (Bin "client2") | Out-Null
        Say "player 2 started"
        $s = WaitStatus "client2" "PDC2\|client\|$world\|" 300
        Say "player 2: $s"
    }
    if ($Test -eq "walk") {
        foreach ($copy in "client1", "client2") {
            $shots = Join-Path $Root "$copy\PenDriverPro\Saved\Screenshots\WindowsNoEditor"
            # only older runs' shots: this run's note / menu-hint shots are already there (exp498 lost them)
            if (Test-Path $shots) { Get-ChildItem $shots -Filter *.png | Where-Object { $_.LastWriteTime -lt $startedAt } | Remove-Item -Confirm:$false }
        }
        $deadline = (Get-Date).AddSeconds(180)
        while ((Get-Date) -lt $deadline) {
            $d1 = (Test-Path (LogOf "client1")) -and (Select-String -Path (LogOf "client1") -Pattern "WALKDONE" -Quiet)
            $d2 = $RemoteClient -or ((Test-Path (LogOf "client2")) -and (Select-String -Path (LogOf "client2") -Pattern "WALKDONE" -Quiet))
            if ($d1 -and $d2) { break }
            Start-Sleep 2
        }
        Start-Sleep 3
        $pass = $true
        foreach ($copy in $copies) {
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
    elseif ($Test) {
        # other tests: wait for <TEST>DONE on both sides, print their <TEST>CHECK lines
        $tag = $Test.ToUpper()
        $deadline = (Get-Date).AddSeconds(200 + $CarDrive)
        while ((Get-Date) -lt $deadline) {
            $d1 = Select-String -Path (LogOf "client1") -Pattern "$($tag)DONE" -Quiet
            $d2 = $RemoteClient -or (Select-String -Path (LogOf "client2") -Pattern "$($tag)DONE" -Quiet)
            if ($d1 -and $d2) { break }
            Start-Sleep 2
        }
        foreach ($copy in $copies) {
            foreach ($line in @(Select-String -Path (LogOf $copy) -Pattern "[A-Z]+CHECK\|")) {
                Say "$copy $([regex]::Match($line.Line, '[A-Z]+CHECK\|.*').Value)"
            }
            $shots = Join-Path $Root "$copy\PenDriverPro\Saved\Screenshots\WindowsNoEditor"
            if (Test-Path $shots) { Get-ChildItem $shots -Filter *.png | Where-Object { $_.LastWriteTime -gt $startedAt } | ForEach-Object { Copy-Item $_.FullName (Join-Path $out "$copy-$($_.Name)") } }
        }
        if ($Test -eq "car") {
            # step 2 exit: player 2's copy of the car without jumps and where the host's is at the end, every get out /
            # sit down cycle right on both sides, the passenger stays on the seat while riding
            $pass = $true
            $c2 = Select-String -Path (LogOf "client2") -Pattern "CARCHECK\|client\|" | Select-Object -Last 1
            if ($c2) {
                $jumps = [int][regex]::Match($c2.Line, "jumps=(\d+)").Groups[1].Value
                $err = [double][regex]::Match($c2.Line, "posError=([0-9.-]+)").Groups[1].Value
                $seat = [double][regex]::Match($c2.Line, "seatErr=([0-9.-]+)").Groups[1].Value
                if ($jumps -gt 3 -or $err -lt 0 -or $err -ge 50 -or $seat -ge 200) { $pass = $false }
                Say "player 2's car: jumps $jumps, end position error $err uu, passenger off the seat at most $seat uu"
            } else { $pass = $false }
            foreach ($copy in "client1", "client2") {
                $sc = Select-String -Path (LogOf $copy) -Pattern "SEATCHECK\|" | Select-Object -Last 1
                if (-not $sc -or $sc.Line -notmatch "out=10\|in=10\|bad=0") { $pass = $false }
            }
            Say ("RESULT " + $(if ($pass) { "PASS" } else { "FAIL" }))
        }
        else {
            # tests that judge themselves: a CHECK line from both sides, each with bad=0
            $pass = $true
            foreach ($copy in $copies) {
                $cl = Select-String -Path (LogOf $copy) -Pattern "$($tag)CHECK\|" | Select-Object -Last 1
                if (-not $cl -or $cl.Line -notmatch "\|bad=0(\||$)") { $pass = $false }
            }
            Say ("RESULT " + $(if ($pass) { "PASS" } else { "FAIL" }))
        }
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
    if ($SteamApp) { WriteNoBom $appFile $appBefore }
    foreach ($copy in $copies) { if (Test-Path (LogOf $copy)) { Copy-Item (LogOf $copy) (Join-Path $out "$copy-UE4SS.log") -Force } }
}
