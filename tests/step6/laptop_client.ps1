# Step 6, the second PC: player 2 joins the host through Steam (no IP, no port). Put this script into the root of
# the game copy on the second PC (next to PenDriverPro.exe), sign in to Steam there with the second account (a friend
# of the host's account), then run:
#   powershell -ExecutionPolicy Bypass -File laptop_client.ps1 -Name exp500 [-Test walk] [-App 480] [-Minutes 10] [-Join <id>]
# The host PC runs: run_pair.ps1 -Name exp500 -Transport steam -RemoteClient -SteamApp 480 -Test walk
# What it does: the copy runs as app 480 (Spacewar: any Steam account may run it; the host runs as 480 too), joins
# the first friend hosting a co-op lobby, runs the same test as the host, and when it is done (or after -Minutes)
# closes the game and puts its logs and screenshots into results\<Name> next to this script, to bring back.
param(
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$Test = "walk",
    [string]$App = "480",
    [int]$Minutes = 10,
    [int]$CarDrive = 40,
    [string]$Transport = "steam",   # mock: a rehearsal on the host PC (with -Mock "slot=2 port=47002 host=... dir=...")
    [string]$Mock = "",
    [string]$Join = "auto"          # auto: the first friend hosting; or the host's Steam id (76561...) to join it directly
)
$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
$bin = Join-Path $root "PenDriverPro\Binaries\Win64"
$exe = Join-Path $bin "PenDriverPro-Win64-Shipping.exe"
if (-not (Test-Path $exe)) { throw "put this script into the game copy's root folder (no $exe)" }
$mods = Join-Path $bin "ue4ss\Mods"
$log = Join-Path $bin "ue4ss\UE4SS.log"
$out = Join-Path $root "results\$Name"
New-Item -ItemType Directory -Force $out | Out-Null
function Say($s) { $line = "$(Get-Date -Format HH:mm:ss) $s"; Write-Output $line; Add-Content -Encoding utf8 (Join-Path $out "run.txt") $line }
function WriteNoBom($path, $text) { [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $false)) }

if ($Transport -eq "steam" -and -not (Get-Process steam -ErrorAction SilentlyContinue)) { throw "Steam is not running: start it and sign in with the second account" }
if (Get-Process PenDriverPro-Win64-Shipping -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$root\*" }) { throw "this game copy is already running: close it first" }

WriteNoBom (Join-Path $bin "steam_appid.txt") $App
WriteNoBom (Join-Path $mods "PDCoopNet\session.txt") "role = client`ntransport = $Transport`njoin = $Join`nmock = $Mock`ntest = $Test`ncarDrive = $CarDrive`n"
$devTxt = Join-Path $mods "PDCoopDev\dev.txt"
if (Test-Path (Join-Path $mods "PDCoopDev")) { WriteNoBom $devTxt "god`n" }

# low graphics: the second PC is weak (render scale 50 %, 30 fps, everything Low)
$ini = Join-Path $root "PenDriverPro\Saved\Config\WindowsNoEditor\GameUserSettings.ini"
if (Test-Path $ini) {
    $want = [ordered]@{ "sg.ResolutionQuality" = "50.000000"; "sg.ViewDistanceQuality" = "0"; "sg.AntiAliasingQuality" = "0"
        "sg.ShadowQuality" = "0"; "sg.PostProcessQuality" = "0"; "sg.TextureQuality" = "0"; "sg.EffectsQuality" = "0"
        "sg.FoliageQuality" = "0"; "sg.ShadingQuality" = "0"; "FrameRateLimit" = "30.000000"; "bUseVSync" = "False" }
    $lines = [System.Collections.Generic.List[string]](Get-Content $ini)
    foreach ($k in $want.Keys) {
        $i = -1
        for ($j = 0; $j -lt $lines.Count; $j++) { if ($lines[$j] -match "^$([regex]::Escape($k))=") { $i = $j; break } }
        if ($i -ge 0) { $lines[$i] = "$k=$($want[$k])" }
    }
    WriteNoBom $ini (($lines -join "`r`n") + "`r`n")
}

Remove-Item $log -ErrorAction SilentlyContinue
$shots = Join-Path $root "PenDriverPro\Saved\Screenshots\WindowsNoEditor"
$started = Get-Date
$p = Start-Process $exe -ArgumentList "-NotInstalled", "-windowed", "-ResX=960", "-ResY=540", "-log", "-dx11" -WorkingDirectory $bin -PassThru
Say "game started as app $App, test '$Test': it finds the host's lobby by itself"
$tag = $Test.ToUpper()
$deadline = $started.AddMinutes($Minutes)
$doneAt = $null
$lastState = ""
while ((Get-Date) -lt $deadline -and -not $p.HasExited) {
    Start-Sleep 3
    if (-not (Test-Path $log)) { continue }
    $st = Select-String -Path $log -Pattern "STEAM state|STEAM in lobby|STEAM friend|the game talks to the bridge" | Select-Object -Last 1
    if ($st -and $st.Line -ne $lastState) { $lastState = $st.Line; Say ($st.Line -replace '^.*\] ', '') }
    if ($Test -and -not $doneAt -and (Select-String -Path $log -Pattern "$($tag)DONE" -Quiet)) { $doneAt = Get-Date; Say "test done" }
    if ($doneAt -and ((Get-Date) - $doneAt).TotalSeconds -gt 10) { break }
}
if (-not $p.HasExited) { Stop-Process -Id $p.Id -Confirm:$false; Start-Sleep 2 }
Copy-Item $log (Join-Path $out "client2-UE4SS.log") -ErrorAction SilentlyContinue
Copy-Item (Join-Path $root "PenDriverPro\Saved\Logs\PenDriverPro.log") (Join-Path $out "client2-PenDriverPro.log") -ErrorAction SilentlyContinue
if (Test-Path $shots) { Get-ChildItem $shots -Filter *.png | Where-Object { $_.LastWriteTime -gt $started } | ForEach-Object { Copy-Item $_.FullName (Join-Path $out "client2-$($_.Name)") } }
foreach ($l in @(Select-String -Path (Join-Path $out "client2-UE4SS.log") -Pattern "STEAM friends:|STEAM invite|STEAM in lobby" -ErrorAction SilentlyContinue | Select-Object -First 4) + @(Select-String -Path (Join-Path $out "client2-UE4SS.log") -Pattern "[A-Z]+CHECK\||STEAMSTAT" -ErrorAction SilentlyContinue | Select-Object -Last 2)) { Say ($l.Line -replace '^.*\] ', '') }
Say "logs and screenshots: $out"
