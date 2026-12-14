# Step 0 in-game test: one game copy runs PDCoopTransportTest (Lua -> PDC -> PDCoopCore -> ENet), netbench plays the
# other side, the coop-anything chaos relay sits between them. Result: <Out>\<Role>-<Profile>\summary.json
#   powershell -File run_ingame.ps1 [-Copy client1] [-Role client|host] [-Profile bad_wifi] [-Rate 10000]
param(
    [string]$Copy = "client1",
    [ValidateSet("client", "host")][string]$Role = "client",
    [string]$Profile = "bad_wifi",
    [int]$Rate = 10000,
    [string]$Root = "C:\PDCoop",
    [string]$Out = "C:\PDCoop\results\v2-step0\ingame"
)
$ErrorActionPreference = "Stop"
$repo = Split-Path (Split-Path $PSScriptRoot)
$build = Join-Path $repo "cpp\build_Game__Shipping__Win64"
$netbench = Join-Path $build "netbench.exe"
$chaos = Join-Path $Root "coop-anything\tools\chaos\chaos.py"
$bin = Join-Path $Root "$Copy\PenDriverPro\Binaries\Win64"
$ue4ss = Join-Path $bin "ue4ss"
$mods = Join-Path $ue4ss "Mods"
$run = Join-Path $Out "$Role-$Profile"
New-Item -ItemType Directory -Force $run | Out-Null
Get-ChildItem $run | Remove-Item -Force -Confirm:$false
function Say($s) { $line = "$(Get-Date -Format HH:mm:ss) $s"; Write-Output $line; Add-Content -Encoding utf8 (Join-Path $run "run.txt") $line }
function FreeUdpPort { $u = New-Object Net.Sockets.UdpClient(0); $p = $u.Client.LocalEndPoint.Port; $u.Close(); $p }
function WriteNoBom($path, $text) { [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $false)) }

if (Get-Process PenDriverPro-Win64-Shipping -ErrorAction SilentlyContinue) { throw "a game copy is already running" }

# 1. deploy this build: UE4SS.dll and PDCoopCore from the same build tree (same ABI)
Copy-Item (Join-Path $build "Game__Shipping__Win64\bin\UE4SS.dll") (Join-Path $ue4ss "UE4SS.dll") -Force
New-Item -ItemType Directory -Force (Join-Path $mods "PDCoopCore\dlls") | Out-Null
Copy-Item (Join-Path $build "PDCoopCore\PDCoopCore.dll") (Join-Path $mods "PDCoopCore\dlls\main.dll") -Force
$testMod = Join-Path $mods "PDCoopTransportTest"
New-Item -ItemType Directory -Force (Join-Path $testMod "Scripts") | Out-Null
Copy-Item (Join-Path $PSScriptRoot "PDCoopTransportTest\Scripts\main.lua") (Join-Path $testMod "Scripts\main.lua") -Force
$txt = @(Get-Content (Join-Path $mods "mods.txt") | Where-Object { $_ -notmatch "^\s*PDCoopTransportTest\s*:" })
$k = [Array]::FindIndex([string[]]$txt, [Predicate[string]] { param($l) $l -match "^\s*Keybinds\s*:" })
if ($k -lt 0) { $txt += "PDCoopTransportTest : 1" } else { $txt = @($txt[0..($k - 1)]) + "PDCoopTransportTest : 1" + @($txt[$k..($txt.Count - 1)]) }
Set-Content -Encoding ascii (Join-Path $mods "mods.txt") $txt

# 2. network: the game side and the netbench side, the relay in front of whoever hosts
$resultFile = Join-Path $run "game-result.json"
$relayInfo = Join-Path $run "relay-info.json"
$hostPort = FreeUdpPort
$load = @("10000", "1000", "1000", "$Rate")
$nbOut = Join-Path $run "netbench.json"
$nb = $null
if ($Role -eq "client") {
    $nb = Start-Process $netbench -ArgumentList (@("host", "$hostPort") + $load) -NoNewWindow -PassThru -RedirectStandardOutput $nbOut
}
$relay = Start-Process python -ArgumentList "-I", "`"$chaos`"", "relay", "--target", "127.0.0.1:$hostPort", "--profile", $Profile, "--info-file", "`"$relayInfo`"", "--log", "`"$(Join-Path $run 'packets.jsonl')`"" -NoNewWindow -PassThru
$deadline = (Get-Date).AddSeconds(15)
while (-not (Test-Path $relayInfo) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
Start-Sleep -Milliseconds 300
$ri = Get-Content -Raw $relayInfo | ConvertFrom-Json
$cfgPort = if ($Role -eq "client") { $ri.listen } else { $hostPort }
$cfg = "return { role = `"$Role`", address = `"127.0.0.1`", port = $cfgPort, result = [[$resultFile]], reliable = 10000, latest = 1000, unreliable = 1000, rate = $Rate }`n"
WriteNoBom (Join-Path $testMod "Scripts\config.lua") $cfg
Say "role=$Role profile=$Profile rate=$Rate hostPort=$hostPort relayListen=$($ri.listen)"

# 3. the game
$log = Join-Path $ue4ss "UE4SS.log"
Remove-Item $log -ErrorAction SilentlyContinue
$exe = Join-Path $bin "PenDriverPro-Win64-Shipping.exe"
$started = Get-Date
Start-Process $exe -ArgumentList "-NotInstalled", "-windowed", "-ResX=960", "-ResY=540", "-log", "-dx11" -WorkingDirectory $bin | Out-Null
Say "game started"
try {
    if ($Role -eq "host") {
        # start netbench once the game listens
        $deadline = (Get-Date).AddSeconds(240)
        while ((Get-Date) -lt $deadline) {
            if ((Test-Path $log) -and (Select-String -Path $log -Pattern "PDCoopTransportTest\] PDC " -Quiet)) { break }
            Start-Sleep 1
        }
        Start-Sleep 1
        $nb = Start-Process $netbench -ArgumentList (@("client", "127.0.0.1", "$($ri.listen)") + $load) -NoNewWindow -PassThru -RedirectStandardOutput $nbOut
        Say "netbench client started"
    }
    $deadline = (Get-Date).AddSeconds(480)
    while (-not (Test-Path $resultFile) -and (Get-Date) -lt $deadline) { Start-Sleep 1 }
    Say "game result after $([int]((Get-Date) - $started).TotalSeconds) s: $(Test-Path $resultFile)"
    if ($nb) { $nb.WaitForExit(60000) | Out-Null }
    $stats = & python -I $chaos call --rpc-port $ri.rpc stats
    WriteNoBom (Join-Path $run "relay.json") (($stats | Out-String))
}
finally {
    Get-Process PenDriverPro-Win64-Shipping -ErrorAction SilentlyContinue | Stop-Process -Confirm:$false
    if ($relay -and -not $relay.HasExited) { Stop-Process -Id $relay.Id -Confirm:$false }
    if ($nb -and -not $nb.HasExited) { Stop-Process -Id $nb.Id -Confirm:$false }
}
Start-Sleep 2
# take the test mod out of the load order again, so a normal launch of this copy does not run it
Set-Content -Encoding ascii (Join-Path $mods "mods.txt") @(Get-Content (Join-Path $mods "mods.txt") | Where-Object { $_ -notmatch "^\s*PDCoopTransportTest\s*:" })
if (Test-Path $log) { Select-String -Path $log -Pattern "PDCoop|UE4SS - v|error" | ForEach-Object { $_.Line } | Set-Content -Encoding utf8 (Join-Path $run "ue4ss-pdcoop.txt") }
$game = if (Test-Path $resultFile) { Get-Content -Raw $resultFile | ConvertFrom-Json } else { $null }
$other = if (Test-Path $nbOut) { Get-Content $nbOut | Where-Object { $_ -match "^\{" } | Select-Object -Last 1 | ConvertFrom-Json } else { $null }
$ok = [bool]($game -and $game.ok -and $other -and $other.ok)
$summary = [ordered]@{ ok = $ok; role = $Role; profile = $Profile; rate = $Rate; game = $game; netbench = $other }
WriteNoBom (Join-Path $run "summary.json") ($summary | ConvertTo-Json -Depth 6)
Say ("RESULT " + $(if ($ok) { "PASS" } else { "FAIL" }) + " game reliable $($game.reliable.got) outOfOrder $($game.reliable.outOfOrder) latest stale $($game.latest.stale) last $($game.latest.last) rtt $($game.rtt) | netbench reliable $($other.reliable.got) outOfOrder $($other.reliable.outOfOrder) last $($other.latest.last)")
if (-not $ok) { exit 1 }
