# Step 3: how much of the host's world player 2 has. Runs a pair (tests/step1/run_pair.ps1 -Keep), waits, takes a dev
# `snapshot` of every actor on both sides (50 uu grid) and compares them class by class with dev/snapdiff.ps1
# ("extra": player 2's actors with no host actor of the class in the same or a neighbour cell; "missing": the other
# way). Closes the games afterwards.
#   powershell -File tests/step3/world_diff.ps1 -Name exp346 [-Profile bad_wifi] [-Wait 30] [-Map ...] [-Keep]
param(
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$Profile = "",
    [int]$Wait = 30,
    [string]$Map = "/Game/Maps/Wilderness/Forest/Wilderness_Forest_01",
    [string]$TraceSpawns = "",
    [string]$TraceCalls = "",
    [switch]$Keep,
    [string]$Root = "C:\PDCoop"
)
$ErrorActionPreference = "Stop"
$repo = Split-Path (Split-Path $PSScriptRoot)
$out = Join-Path $Root "results\$Name"
$args1 = @("-NoProfile", "-File", (Join-Path $repo "tests\step1\run_pair.ps1"), "-Name", $Name, "-Seconds", "10", "-Map", $Map, "-Keep")
if ($Profile) { $args1 += @("-Profile", $Profile) }
if ($TraceSpawns) { $args1 += @("-TraceSpawns", $TraceSpawns) }
if ($TraceCalls) { $args1 += @("-TraceCalls", $TraceCalls) }
& powershell @args1 | Select-Object -Last 1
Start-Sleep $Wait
$dev = Join-Path $repo "dev\dev.ps1"
& powershell -NoProfile -File $dev "snapshot h 50" | Out-Null
& powershell -NoProfile -File $dev -Client client2 "snapshot c 50" | Out-Null
Copy-Item (Join-Path $Root "client1\PenDriverPro\Binaries\Win64\ue4ss\Mods\PDCoopDev\snap_h.txt") (Join-Path $out "snap_host.txt")
Copy-Item (Join-Path $Root "client2\PenDriverPro\Binaries\Win64\ue4ss\Mods\PDCoopDev\snap_c.txt") (Join-Path $out "snap_client.txt")
& powershell -NoProfile -File (Join-Path $repo "dev\snapdiff.ps1") (Join-Path $out "snap_host.txt") (Join-Path $out "snap_client.txt") -Top 20 -Csv (Join-Path $out "diff.csv") |
    Tee-Object -FilePath (Join-Path $out "diff.txt") | Out-String -Width 200
# a look at the same abandoned car from both sides: the host puts both characters 700 uu from the car nearest to it,
# each side turns its camera to the car and takes a screenshot
$place = 'local K=require("UEHelpers").GetKismetMathLibrary() local me=pawn() local ml=me:K2_GetActorLocation() local best,bd=nil,1e18 for _,c in ipairs(FindAllOf("BP_Template_CivCar_01_C") or {}) do local l=c:K2_GetActorLocation() local d=(l.X-ml.X)^2+(l.Y-ml.Y)^2 if d<bd then best,bd=c,d end end if not best then return "no car" end local l=best:K2_GetActorLocation() local i=0 for _,ch in ipairs(FindAllOf("PDP_MainCharacter_C") or {}) do i=i+1 ch:K2_TeleportTo({X=l.X+700,Y=l.Y+(i-1)*150,Z=l.Z+150},{Pitch=0,Yaw=180,Roll=0}) end return string.format("%.0f %.0f %.0f",l.X,l.Y,l.Z)'
$carAt = (& $dev "lua $place") -join ""
Write-Output "look at: $carAt"
if ($carAt -match "^(-?\d+) (-?\d+) (-?\d+)$") {
    Start-Sleep 4
    $look = "lua local K=require('UEHelpers').GetKismetMathLibrary() local pc=pc() local cam=pc.PlayerCameraManager:GetCameraLocation() pc:SetControlRotation(K:FindLookAtRotation(cam,{X=$($Matches[1]),Y=$($Matches[2]),Z=$($Matches[3])})) return 'ok'"
    foreach ($c in "client1", "client2") { & $dev -Client $c $look | Out-Null }
    Start-Sleep 2
    foreach ($c in "client1", "client2") { & $dev -Client $c "shot" | Out-Null }
    Start-Sleep 4
    foreach ($c in "client1", "client2") {
        $dir = Join-Path $Root "$c\PenDriverPro\Saved\Screenshots\WindowsNoEditor"
        $f = Get-ChildItem $dir -Filter *.png -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
        if ($f) { Copy-Item $f.FullName (Join-Path $out "$c-car.png") }
    }
}
# the games keep their logs open for writing: read with sharing
function CopyShared($from, $to) {
    $src = [IO.File]::Open($from, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { $dst = [IO.File]::Create($to); try { $src.CopyTo($dst) } finally { $dst.Close() } } finally { $src.Close() }
}
foreach ($copy in "client1", "client2") {
    CopyShared (Join-Path $Root "$copy\PenDriverPro\Binaries\Win64\ue4ss\UE4SS.log") (Join-Path $out "$copy-UE4SS.log")
}
if (-not $Keep) {
    Get-Process PenDriverPro-Win64-Shipping -ErrorAction SilentlyContinue | Stop-Process -Confirm:$false
    Get-CimInstance Win32_Process -Filter "Name='python.exe'" | Where-Object { $_.CommandLine -match 'chaos.py' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Confirm:$false }
}
