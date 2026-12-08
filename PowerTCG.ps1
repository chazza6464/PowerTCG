#Requires -Version 5.1
<#
.SYNOPSIS
    Pokemon TCG idle pack simulator (PowerShell only) using the TCGdex API (https://tcgdex.dev).

.DESCRIPTION
    Earn packs, open them, and build your collection.

    Ways to earn packs
      - Idle timer : 1 pack every -PackIntervalMinutes (default 30), banked up to 20.
                     Keeps counting while the script is closed and catches up on launch.
      - Pomodoro   : finish a 25-minute focus session for 5 packs (on by default).
      - Tasks      : Complete-Task logs a timestamped task and awards 1 pack (off by default).
      - Recycling  : spare cards are worth points by rarity; 60 points buys 1 pack.

    Card data is cached in ~/.ptcg-sim. Your save is ~/.ptcg-sim/state.json.

.EXAMPLE
    .\pokemon-pack-sim.ps1

.EXAMPLE
    # Award a pack from another script, a scheduled task, a hook, etc. (task rewards must be enabled)
    .\pokemon-pack-sim.ps1 -CompleteTask "Published KBA article"

.EXAMPLE
    # Load the functions into your session so you can just type: Complete-Task "Closed ticket 1234"
    . .\pokemon-pack-sim.ps1 -LoadOnly
#>
[CmdletBinding()]
param(
    [string]$Set = 'base1',
    [string]$Language = 'en',
    [ValidateRange(1, 1440)][int]$PackIntervalMinutes = 30,
    [string]$CompleteTask,     # log a task, award one pack, and exit
    [switch]$LoadOnly,         # define functions only (use with dot-sourcing)
    [switch]$Fast,             # skip the dramatic reveal delay (ignored in single-pack mode)
    [switch]$NoClear           # don't clear the screen between menus
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
$BankCap          = 20    # idle timer stops adding packs once the bank holds this many
$PomodoroMinutes  = 25
$PomodoroReward   = 5     # packs for a finished focus session
$TaskReward       = 1     # packs per Complete-Task
$PackCostPoints   = 60    # recycle points needed per pack
# Points a spare (duplicate) card is worth when recycled. A pack is worth ~31 points
# on average, so recycling can never return as many packs as it costs to open.
$DupeValue        = @{ Energy = 1; Common = 1; Uncommon = 3; RareNonHolo = 10; RareHolo = 25 }

$script:ApiRoot   = "https://api.tcgdex.net/v2/$Language"
$script:DataDir   = Join-Path $HOME '.ptcg-sim'
$script:StatePath = Join-Path $script:DataDir 'state.json'
$script:SetCache  = @{}
$script:SetWasSpecified = $PSBoundParameters.ContainsKey('Set')
if (-not (Test-Path $script:DataDir)) { New-Item -ItemType Directory -Path $script:DataDir | Out-Null }

# ---------------------------------------------------------------------------
# Pack structure / odds model
# ---------------------------------------------------------------------------
# A Base Set booster holds 11 cards: 1 rare-slot card, 3 uncommons, 6 commons
# and 1 basic energy. The rare slot is a holo rare roughly 1 pack in 3 and a
# non-holo rare otherwise. Cards within a tier are equally likely and a card
# does not repeat inside a single pack. TCGdex does not publish pull rates, so
# these are the community-documented approximations. Other sets use the same
# template, which is only an approximation for them.
$script:HoloChance = 1.0 / 3.0

function Get-PackProfile {
    param($SetData)
    $energy = $SetData.Pools.Energy.Count
    [pscustomobject]@{
        Rare     = 1
        Uncommon = 3
        Common   = if ($energy -gt 0) { 6 } else { 7 }
        Energy   = if ($energy -gt 0) { 1 } else { 0 }
    }
}

# ---------------------------------------------------------------------------
# API helpers
# ---------------------------------------------------------------------------
function Invoke-Api {
    param([Parameter(Mandatory)][string]$Path)
    $uri = "$script:ApiRoot/$Path"
    for ($try = 1; $try -le 3; $try++) {
        try {
            return Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 30
        } catch {
            $msg = $_.Exception.Message
            if ($msg -match '404') { throw }
            if ($try -eq 3) { throw }
            Start-Sleep -Milliseconds (500 * $try)
        }
    }
}

function Get-Tier {
    param($Card)
    if ($Card.Category -eq 'Energy') { return 'Energy' }
    if ($Card.Rarity -eq 'Common')   { return 'Common' }
    if ($Card.Rarity -eq 'Uncommon') { return 'Uncommon' }
    return 'Rare'
}

function Get-SetData {
    param([Parameter(Mandatory)][string]$SetId)

    if ($script:SetCache.ContainsKey($SetId)) { return $script:SetCache[$SetId] }

    $cachePath = Join-Path $script:DataDir "set-$Language-$SetId.json"
    $name = $SetId
    $cards = $null

    if (Test-Path $cachePath) {
        try {
            $raw = Get-Content $cachePath -Raw | ConvertFrom-Json
            $name = [string]$raw.Name
            $cards = @($raw.Cards)
        } catch { $cards = $null }
    }

    if (-not $cards -or $cards.Count -eq 0) {
        Write-Host "Downloading card data for '$SetId' from TCGdex (first time only)..." -ForegroundColor DarkGray
        $setInfo = Invoke-Api "sets/$SetId"
        $name = [string]$setInfo.name
        $brief = @($setInfo.cards)
        $list = New-Object System.Collections.Generic.List[object]
        $i = 0
        foreach ($b in $brief) {
            $i++
            Write-Progress -Activity "Fetching $name" -Status "$($b.name) ($i / $($brief.Count))" -PercentComplete (($i / $brief.Count) * 100)
            $c = Invoke-Api "cards/$($b.id)"
            $holo = $false
            if ($c.rarity -match 'Holo') { $holo = $true }
            elseif ($c.variants -and $c.variants.holo -eq $true -and $c.variants.normal -ne $true) { $holo = $true }
            $list.Add([pscustomobject]@{
                Id       = [string]$c.id
                LocalId  = [string]$c.localId
                Name     = [string]$c.name
                Category = [string]$c.category
                Rarity   = if ($c.rarity) { [string]$c.rarity } else { 'None' }
                Holo     = $holo
            })
        }
        Write-Progress -Activity "Fetching $name" -Completed
        $cards = $list.ToArray()
        [pscustomobject]@{ Name = $name; Cards = $cards } |
            ConvertTo-Json -Depth 5 | Set-Content -Path $cachePath -Encoding UTF8
    }

    $sorted = @($cards | Sort-Object @{ Expression = { if ($_.LocalId -match '^\d+$') { [int]$_.LocalId } else { 99999 } } }, LocalId)
    foreach ($c in $sorted) {
        $c | Add-Member -NotePropertyName Tier -NotePropertyValue (Get-Tier $c) -Force
    }

    $rares = @($sorted | Where-Object { $_.Tier -eq 'Rare' })
    $pools = @{
        Common   = @($sorted | Where-Object { $_.Tier -eq 'Common' })
        Uncommon = @($sorted | Where-Object { $_.Tier -eq 'Uncommon' })
        HoloRare = @($rares  | Where-Object { $_.Holo })
        Rare     = @($rares  | Where-Object { -not $_.Holo })
        Energy   = @($sorted | Where-Object { $_.Tier -eq 'Energy' })
    }

    $data = [pscustomobject]@{ Id = $SetId; Name = $name; Cards = $sorted; Pools = $pools }
    $script:SetCache[$SetId] = $data
    return $data
}

# ---------------------------------------------------------------------------
# Time helpers
# ---------------------------------------------------------------------------
function Get-NowEpoch { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

function Format-Span {
    param([double]$Seconds)
    if ($Seconds -lt 0) { $Seconds = 0 }
    $span = [TimeSpan]::FromSeconds([Math]::Ceiling($Seconds))
    $h = [int][Math]::Floor($span.TotalHours)
    if ($h -gt 0) { return ('{0}:{1:00}:{2:00}' -f $h, $span.Minutes, $span.Seconds) }
    return ('{0:00}:{1:00}' -f $span.Minutes, $span.Seconds)
}

function Format-Epoch {
    param([long]$Epoch)
    return [DateTimeOffset]::FromUnixTimeSeconds($Epoch).LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss')
}

function Clear-Screen {
    if ($NoClear) { return }
    try { Clear-Host } catch { }
}

function Wait-Key {
    [void](Read-Host 'Press Enter to continue')
}

# ---------------------------------------------------------------------------
# State (collection, bank, settings) persistence
# ---------------------------------------------------------------------------
function Import-SimState {
    $s = @{
        CurrentSet         = $Set
        PacksOpened        = @{}
        Cards              = @{}
        Bank               = 1                 # a starter pack for a brand-new save
        LastAccrual        = (Get-NowEpoch)    # idle timer reference point (unix seconds, UTC)
        TaskRewardsEnabled = $false
        PomodoroEnabled    = $true
        RecyclePoints      = 0
        SinglePackMode     = $false
        TaskLog            = @()
    }
    if (Test-Path $script:StatePath) {
        try {
            $raw = Get-Content $script:StatePath -Raw | ConvertFrom-Json
            if ($raw.CurrentSet) { $s.CurrentSet = [string]$raw.CurrentSet }
            if ($raw.PacksOpened) { foreach ($p in $raw.PacksOpened.PSObject.Properties) { $s.PacksOpened[$p.Name] = [int]$p.Value } }
            if ($raw.Cards)       { foreach ($p in $raw.Cards.PSObject.Properties)       { $s.Cards[$p.Name]       = [int]$p.Value } }
            if ($null -ne $raw.Bank)               { $s.Bank = [int]$raw.Bank }
            if ($null -ne $raw.LastAccrual)        { $s.LastAccrual = [long]$raw.LastAccrual }
            if ($null -ne $raw.TaskRewardsEnabled) { $s.TaskRewardsEnabled = [bool]$raw.TaskRewardsEnabled }
            if ($null -ne $raw.PomodoroEnabled)    { $s.PomodoroEnabled = [bool]$raw.PomodoroEnabled }
            if ($null -ne $raw.RecyclePoints)      { $s.RecyclePoints = [int]$raw.RecyclePoints }
            if ($null -ne $raw.SinglePackMode)     { $s.SinglePackMode = [bool]$raw.SinglePackMode }
            if ($raw.TaskLog) {
                foreach ($e in @($raw.TaskLog)) {
                    $s.TaskLog += [pscustomobject]@{ Time = [long]$e.Time; Description = [string]$e.Description }
                }
            }
        } catch {
            Write-Warning "Could not read saved state ($($_.Exception.Message)). Starting fresh."
        }
    }
    return $s
}

function Save-SimState {
    $out = [ordered]@{
        CurrentSet         = $script:State.CurrentSet
        PacksOpened        = $script:State.PacksOpened
        Cards              = $script:State.Cards
        Bank               = $script:State.Bank
        LastAccrual        = $script:State.LastAccrual
        TaskRewardsEnabled = $script:State.TaskRewardsEnabled
        PomodoroEnabled    = $script:State.PomodoroEnabled
        RecyclePoints      = $script:State.RecyclePoints
        SinglePackMode     = $script:State.SinglePackMode
        TaskLog            = @($script:State.TaskLog)
    }
    $out | ConvertTo-Json -Depth 5 | Set-Content -Path $script:StatePath -Encoding UTF8
}

# Re-read the save from disk (so tasks logged from another window are never overwritten)
# and bring the idle bank up to date.
function Sync-State {
    $script:State = Import-SimState
    Update-Bank
}

# ---------------------------------------------------------------------------
# Pack bank: idle timer with offline catch-up
# ---------------------------------------------------------------------------
# Every PackIntervalMinutes adds one pack to the bank, up to $BankCap. Progress is
# computed from the saved timestamp, so time spent with the script closed counts.
# While the bank is full the idle timer is paused (the clock restarts the moment
# you spend a pack). Packs from Pomodoro, tasks and recycling can push the bank
# above the cap; the cap only limits idle accrual.
function Update-Bank {
    $s = $script:State
    $now = Get-NowEpoch
    $interval = $PackIntervalMinutes * 60

    if ($s.Bank -ge $BankCap) {
        $s.LastAccrual = $now        # paused while full (in memory; saved with the next change)
        return
    }
    if ($s.LastAccrual -gt $now) { $s.LastAccrual = $now; Save-SimState }   # system clock moved backwards

    $earned = [int][Math]::Floor(($now - $s.LastAccrual) / $interval)
    if ($earned -gt 0) {
        $grant = [Math]::Min($earned, $BankCap - $s.Bank)
        $s.Bank = $s.Bank + $grant
        if ($grant -lt $earned) { $s.LastAccrual = $now }                        # hit the cap: stop the clock
        else { $s.LastAccrual = $s.LastAccrual + ($grant * $interval) }          # keep leftover progress
        Save-SimState
    }
}

function Remove-PacksFromBank {
    param([int]$Count)
    $wasFull = $script:State.Bank -ge $BankCap
    $script:State.Bank = $script:State.Bank - $Count
    if ($wasFull -and $script:State.Bank -lt $BankCap) { $script:State.LastAccrual = Get-NowEpoch }
}

function Grant-Pack {
    [CmdletBinding()]
    param([int]$Count = 1)
    Sync-State
    $script:State.Bank = $script:State.Bank + $Count
    Save-SimState
}

function Show-BankStatus {
    $bank = $script:State.Bank
    if ($bank -ge $BankCap) {
        Write-Host ("  Packs in bank: {0}   (idle timer paused: bank full at {1})" -f $bank, $BankCap) -ForegroundColor Green
    } else {
        $remaining = ($PackIntervalMinutes * 60) - ((Get-NowEpoch) - $script:State.LastAccrual)
        Write-Host ("  Packs in bank: {0}/{1}   next idle pack in {2}" -f $bank, $BankCap, (Format-Span $remaining)) -ForegroundColor Green
    }
}

# ---------------------------------------------------------------------------
# Task rewards
# ---------------------------------------------------------------------------
function Complete-Task {
    [CmdletBinding()]
    param([Parameter(Position = 0)][string]$Description = '')

    Sync-State
    if (-not $script:State.TaskRewardsEnabled) {
        Write-Host 'Task rewards are disabled. Turn them on under Settings in the main menu.' -ForegroundColor Yellow
        return
    }
    if ([string]::IsNullOrWhiteSpace($Description)) { $Description = '(no description)' }
    $entry = [pscustomobject]@{ Time = (Get-NowEpoch); Description = $Description.Trim() }
    $script:State.TaskLog = @($script:State.TaskLog) + $entry
    $script:State.Bank = $script:State.Bank + $TaskReward
    Save-SimState
    Write-Host ("Task logged at {0}: {1}" -f (Format-Epoch $entry.Time), $entry.Description) -ForegroundColor Green
    Write-Host ("+{0} pack. Bank: {1}" -f $TaskReward, $script:State.Bank) -ForegroundColor Cyan
}

function Show-TaskLog {
    $log = @($script:State.TaskLog)
    Write-Host ''
    Write-Host '=== Task log ===' -ForegroundColor White
    if ($log.Count -eq 0) { Write-Host '  (no tasks logged yet)' -ForegroundColor DarkGray; return }
    Write-Host ("  {0} task(s) completed in total. Showing the latest 25:" -f $log.Count)
    foreach ($e in ($log | Select-Object -Last 25)) {
        Write-Host ("  {0}  {1}" -f (Format-Epoch $e.Time), $e.Description)
    }
}

# ---------------------------------------------------------------------------
# Pomodoro
# ---------------------------------------------------------------------------
function Send-Beep {
    try { [Console]::Beep(880, 250); [Console]::Beep(1175, 400) } catch { Write-Host "`a" -NoNewline }
}

function Start-Pomodoro {
    Sync-State
    if (-not $script:State.PomodoroEnabled) {
        Write-Host 'Pomodoro mode is disabled. Turn it on under Settings in the main menu.' -ForegroundColor Yellow
        return
    }

    Write-Host ''
    Write-Host ("Starting a {0}-minute focus session. Finish it for +{1} packs." -f $PomodoroMinutes, $PomodoroReward) -ForegroundColor White
    Write-Host 'Press Q to abandon (no reward). Ctrl+C also cancels.' -ForegroundColor DarkGray

    $end = [DateTime]::UtcNow.AddMinutes($PomodoroMinutes)
    $canPoll = $true
    $abandoned = $false

    while (-not $abandoned) {
        $remaining = ($end - [DateTime]::UtcNow).TotalSeconds
        if ($remaining -le 0) { break }
        Write-Host ("`r  Focus time remaining: {0}   " -f (Format-Span $remaining)) -NoNewline -ForegroundColor Cyan
        if ($canPoll) {
            try {
                while ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq 'Q') {
                        Write-Host ''
                        Write-Host '  Abandon this session? You will not get the reward. (Y/N) ' -NoNewline -ForegroundColor Yellow
                        $k2 = [Console]::ReadKey($true)
                        Write-Host ''
                        if ($k2.Key -eq 'Y') { $abandoned = $true; break }
                    }
                }
            } catch { $canPoll = $false }   # host without key polling (e.g. ISE): use Ctrl+C to cancel
        }
        Start-Sleep -Milliseconds 500
    }

    Write-Host ''
    if ($abandoned) {
        Write-Host 'Session abandoned. No reward this time.' -ForegroundColor Yellow
        return
    }
    Grant-Pack -Count $PomodoroReward
    Send-Beep
    Write-Host ("Focus session complete! +{0} packs. Bank: {1}" -f $PomodoroReward, $script:State.Bank) -ForegroundColor Green
}

# ---------------------------------------------------------------------------
# Display helpers
# ---------------------------------------------------------------------------
function Get-CardColor {
    param($Card)
    if ($Card.Tier -eq 'Rare' -and $Card.Holo) { return 'Magenta' }
    switch ($Card.Tier) {
        'Rare'     { return 'Yellow' }
        'Uncommon' { return 'Cyan' }
        'Energy'   { return 'Green' }
        default    { return 'Gray' }
    }
}

function Get-CardLabel {
    param($Card)
    if ($Card.Tier -eq 'Rare' -and $Card.Holo) { return 'Rare Holo' }
    return $Card.Rarity
}

function Write-CardLine {
    param($Card, [string]$Suffix = '', [string]$SuffixColor = 'White')
    $line = '{0,4}  {1,-26} {2,-10}' -f $Card.LocalId, $Card.Name, (Get-CardLabel $Card)
    Write-Host $line -ForegroundColor (Get-CardColor $Card) -NoNewline
    if ($Suffix) { Write-Host " $Suffix" -ForegroundColor $SuffixColor } else { Write-Host '' }
}

function Format-OneIn {
    param([double]$P)
    if ($P -le 0) { return 'n/a' }
    return ('{0:P2}  (1 in {1:N1} packs)' -f $P, (1.0 / $P))
}

# ---------------------------------------------------------------------------
# Pack generation
# ---------------------------------------------------------------------------
function Select-Cards {
    param($Pool, [int]$Count)
    $items = @($Pool)
    if ($items.Count -eq 0 -or $Count -le 0) { return @() }
    $n = [Math]::Min($Count, $items.Count)
    return @(Get-Random -InputObject $items -Count $n)
}

function New-Pack {
    param($SetData)
    $packProfile = Get-PackProfile $SetData
    $pools = $SetData.Pools

    $pack = New-Object System.Collections.Generic.List[object]
    foreach ($c in (Select-Cards $pools.Common   $packProfile.Common))   { $pack.Add($c) }
    foreach ($c in (Select-Cards $pools.Energy   $packProfile.Energy))   { $pack.Add($c) }
    foreach ($c in (Select-Cards $pools.Uncommon $packProfile.Uncommon)) { $pack.Add($c) }

    # Rare slot
    $hasHolo = $pools.HoloRare.Count -gt 0
    $hasRare = $pools.Rare.Count -gt 0
    $rareCard = $null
    if ($hasHolo -and $hasRare) {
        if ((Get-Random -Minimum 0.0 -Maximum 1.0) -lt $script:HoloChance) { $rareCard = Get-Random -InputObject $pools.HoloRare }
        else { $rareCard = Get-Random -InputObject $pools.Rare }
    } elseif ($hasHolo) { $rareCard = Get-Random -InputObject $pools.HoloRare }
    elseif ($hasRare)   { $rareCard = Get-Random -InputObject $pools.Rare }
    elseif ($pools.Uncommon.Count -gt 0) { $rareCard = Get-Random -InputObject $pools.Uncommon }
    if ($rareCard) { $pack.Add($rareCard) }

    return $pack.ToArray()
}

function Add-ToCollection {
    param($Card)
    $id = $Card.Id
    $isNew = -not ($script:State.Cards.ContainsKey($id) -and $script:State.Cards[$id] -gt 0)
    if ($script:State.Cards.ContainsKey($id)) { $script:State.Cards[$id] = $script:State.Cards[$id] + 1 }
    else { $script:State.Cards[$id] = 1 }
    return $isNew
}

function Invoke-OpenPacks {
    param($SetData)

    if ($script:State.Bank -lt 1) {
        $remaining = ($PackIntervalMinutes * 60) - ((Get-NowEpoch) - $script:State.LastAccrual)
        Write-Host ("No packs in the bank. Next idle pack in {0}." -f (Format-Span $remaining)) -ForegroundColor Yellow
        Write-Host 'Tip: a Pomodoro session, a completed task or recycling duplicates will get you packs sooner.' -ForegroundColor DarkGray
        return
    }

    $count = 1
    if (-not $script:State.SinglePackMode) {
        $max = [Math]::Min(50, $script:State.Bank)
        $answer = Read-Host "How many packs to open? (1-$max, default 1)"
        if ($answer -match '^\d+$') { $count = [int]$answer }
    }

    # Re-read the save in case packs were added or spent elsewhere while we waited
    Sync-State
    $count = [Math]::Max(1, [Math]::Min($count, [Math]::Min(50, $script:State.Bank)))
    if ($script:State.SinglePackMode) { $count = 1 }
    if ($script:State.Bank -lt 1) { Write-Host 'No packs available.' -ForegroundColor Yellow; return }

    Remove-PacksFromBank $count

    $newTotal = 0
    $holoTotal = 0
    for ($p = 1; $p -le $count; $p++) {
        $pack = New-Pack $SetData
        if (-not $script:State.PacksOpened.ContainsKey($SetData.Id)) { $script:State.PacksOpened[$SetData.Id] = 0 }
        $script:State.PacksOpened[$SetData.Id] = $script:State.PacksOpened[$SetData.Id] + 1

        Write-Host ''
        Write-Host ("=== Pack {0} of {1} - {2} ===" -f $p, $count, $SetData.Name) -ForegroundColor White
        foreach ($card in $pack) {
            $isNew = Add-ToCollection $card
            if ($isNew) { $newTotal++ }
            if ($card.Tier -eq 'Rare' -and $card.Holo) { $holoTotal++ }

            $isRareSlot = ($card.Tier -eq 'Rare')
            if ($count -eq 1 -or $isRareSlot -or $isNew) {
                if ($isNew) { Write-CardLine $card '** NEW **' 'Green' } else { Write-CardLine $card }
                if (($script:State.SinglePackMode -or -not $Fast) -and $count -eq 1) {
                    Start-Sleep -Milliseconds $(if ($isRareSlot) { 0 } else { 250 })
                }
            }
        }
        if ($count -gt 1) {
            Write-Host ("  ({0} cards; only rares and new cards shown)" -f $pack.Count) -ForegroundColor DarkGray
        }
    }
    Save-SimState

    Write-Host ''
    $owned = @($SetData.Cards | Where-Object { $script:State.Cards.ContainsKey($_.Id) -and $script:State.Cards[$_.Id] -gt 0 }).Count
    Write-Host ("Opened {0} pack(s): {1} new card(s), {2} holo(s). Set completion: {3}/{4} ({5:P1}). Packs left: {6}" -f `
        $count, $newTotal, $holoTotal, $owned, $SetData.Cards.Count, ($owned / [Math]::Max(1, $SetData.Cards.Count)), $script:State.Bank) -ForegroundColor Cyan
}

# ---------------------------------------------------------------------------
# Duplicate recycling
# ---------------------------------------------------------------------------
function Get-OwnedCount {
    param($Card)
    if ($script:State.Cards.ContainsKey($Card.Id)) { return [int]$script:State.Cards[$Card.Id] }
    return 0
}

function Get-DupeInventory {
    param($SetData)
    $order = @('Energy', 'Common', 'Uncommon', 'RareNonHolo', 'RareHolo')
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($c in $SetData.Cards) {
        $extra = (Get-OwnedCount $c) - 1
        if ($extra -le 0) { continue }
        $bucket = $c.Tier
        if ($c.Tier -eq 'Rare') { $bucket = if ($c.Holo) { 'RareHolo' } else { 'RareNonHolo' } }
        $entries.Add([pscustomobject]@{
            Card   = $c
            Extra  = $extra
            Bucket = $bucket
            Points = [int]$DupeValue[$bucket]
            Rank   = [array]::IndexOf($order, $bucket)
        })
    }
    return @($entries | Sort-Object Rank, @{ Expression = 'Extra'; Descending = $true })
}

function Get-EligibleDupes {
    param($Inventory, [bool]$IncludeRares)
    return @($Inventory | Where-Object { $IncludeRares -or ($_.Bucket -ne 'RareNonHolo' -and $_.Bucket -ne 'RareHolo') })
}

function Invoke-Recycle {
    param($SetData)

    $inv = Get-DupeInventory $SetData
    $balance = [int]$script:State.RecyclePoints

    Write-Host ''
    Write-Host "=== Recycle duplicates: $($SetData.Name) ===" -ForegroundColor White
    Write-Host ("A pack costs {0} points. Spare cards are worth: energy/common {1}, uncommon {2}, rare {3}, holo {4}." -f `
        $PackCostPoints, $DupeValue.Common, $DupeValue.Uncommon, $DupeValue.RareNonHolo, $DupeValue.RareHolo)
    Write-Host 'One copy of every card is always kept. Cheapest spares are used first; leftover points carry over.'
    Write-Host ("Point balance: {0}" -f $balance) -ForegroundColor Cyan

    $hasRareDupes = $false
    foreach ($b in 'Energy', 'Common', 'Uncommon', 'RareNonHolo', 'RareHolo') {
        $n = 0
        foreach ($e in @($inv | Where-Object { $_.Bucket -eq $b })) { $n += $e.Extra }
        if ($n -gt 0) {
            Write-Host ("  {0,-12} {1,3} spare = {2,4} points" -f $b, $n, ($n * $DupeValue[$b])) -ForegroundColor DarkGray
            if ($b -like 'Rare*') { $hasRareDupes = $true }
        }
    }

    $includeRares = $false
    if ($hasRareDupes) {
        $withRares = Read-Host 'Include spare rares and holos? (y/N)'
        $includeRares = $withRares -match '^(y|yes)$'
    }

    $eligible = Get-EligibleDupes $inv $includeRares
    $spare = 0
    foreach ($e in $eligible) { $spare += ($e.Extra * $e.Points) }
    $maxPacks = [int][Math]::Floor([double]($balance + $spare) / $PackCostPoints)

    if ($maxPacks -lt 1) {
        Write-Host ("You have {0} point(s) available ({1} banked + {2} from eligible spares); a pack costs {3}." -f `
            ($balance + $spare), $balance, $spare, $PackCostPoints) -ForegroundColor Yellow
        return
    }

    $answer = Read-Host ("{0} point(s) available = up to {1} pack(s). How many packs to buy? (default {1})" -f ($balance + $spare), $maxPacks)
    $packs = $maxPacks
    if ($answer -match '^\d+$') { $packs = [Math]::Min([int]$answer, $maxPacks) }
    if ($packs -lt 1) { Write-Host 'Cancelled.'; return }

    # Re-read the save, then recompute against the fresh data before spending anything
    Sync-State
    $inv = Get-DupeInventory $SetData
    $balance = [int]$script:State.RecyclePoints
    $eligible = Get-EligibleDupes $inv $includeRares
    $spare = 0
    foreach ($e in $eligible) { $spare += ($e.Extra * $e.Points) }
    $packs = [Math]::Min($packs, [int][Math]::Floor([double]($balance + $spare) / $PackCostPoints))
    if ($packs -lt 1) { Write-Host 'Not enough points any more.' -ForegroundColor Yellow; return }

    # Spend the cheapest spares until the cost is covered
    $needed = ($packs * $PackCostPoints) - $balance
    $cardsSpent = 0
    $gained = 0
    foreach ($e in $eligible) {
        if ($needed -le 0) { break }
        $take = [Math]::Min($e.Extra, [int][Math]::Ceiling([double]$needed / $e.Points))
        $script:State.Cards[$e.Card.Id] = $script:State.Cards[$e.Card.Id] - $take
        $needed -= ($take * $e.Points)
        $gained += ($take * $e.Points)
        $cardsSpent += $take
    }

    $script:State.RecyclePoints = $balance + $gained - ($packs * $PackCostPoints)
    $script:State.Bank = $script:State.Bank + $packs
    Save-SimState
    Write-Host ("Recycled {0} spare card(s) for {1} point(s) and bought {2} pack(s). Leftover points: {3}. Bank: {4}" -f `
        $cardsSpent, $gained, $packs, $script:State.RecyclePoints, $script:State.Bank) -ForegroundColor Green
}

# ---------------------------------------------------------------------------
# Collection view
# ---------------------------------------------------------------------------
function Show-Collection {
    param($SetData)

    while ($true) {
        Clear-Screen
        $cards = $SetData.Cards
        $ownedCards = @($cards | Where-Object { (Get-OwnedCount $_) -gt 0 })
        $copies = 0
        foreach ($c in $cards) { $copies += (Get-OwnedCount $c) }
        $packs = 0
        if ($script:State.PacksOpened.ContainsKey($SetData.Id)) { $packs = $script:State.PacksOpened[$SetData.Id] }

        Write-Host ''
        Write-Host "=== Collection: $($SetData.Name) [$($SetData.Id)] ===" -ForegroundColor White
        Write-Host ("Packs opened: {0}   Total cards: {1}   Unique: {2}/{3} ({4:P1})" -f `
            $packs, $copies, $ownedCards.Count, $cards.Count, ($ownedCards.Count / [Math]::Max(1, $cards.Count)))

        foreach ($tier in 'Common', 'Uncommon', 'Rare', 'Energy') {
            $inTier = @($cards | Where-Object { $_.Tier -eq $tier })
            if ($inTier.Count -eq 0) { continue }
            $have = @($inTier | Where-Object { (Get-OwnedCount $_) -gt 0 }).Count
            Write-Host ("  {0,-9} {1,3}/{2,-3}" -f $tier, $have, $inTier.Count) -ForegroundColor DarkGray
        }

        Write-Host ''
        Write-Host '  1) All cards     2) Owned only     3) Missing only'
        Write-Host '  4) Duplicates    5) By rarity tier 0) Back'
        $choice = Read-Host 'View'
        $subset = $null
        switch ($choice) {
            '1' { $subset = $cards }
            '2' { $subset = @($cards | Where-Object { (Get-OwnedCount $_) -gt 0 }) }
            '3' { $subset = @($cards | Where-Object { (Get-OwnedCount $_) -eq 0 }) }
            '4' { $subset = @($cards | Where-Object { (Get-OwnedCount $_) -gt 1 }) }
            '5' {
                $t = Read-Host 'Tier (Common / Uncommon / Rare / Holo / Energy)'
                if ($t -match '^holo') { $subset = @($cards | Where-Object { $_.Tier -eq 'Rare' -and $_.Holo }) }
                elseif ($t) { $subset = @($cards | Where-Object { $_.Tier -like "$t*" }) }
            }
            '0' { return }
            ''  { return }
            default { Write-Host 'Unknown option.' -ForegroundColor Red; Wait-Key }
        }

        if ($null -ne $subset) {
            Clear-Screen
            Write-Host "=== $($SetData.Name): collection view ===" -ForegroundColor White
            if (@($subset).Count -eq 0) { Write-Host '  (nothing to show)' -ForegroundColor DarkGray }
            foreach ($c in $subset) {
                $n = Get-OwnedCount $c
                if ($n -gt 0) { Write-CardLine $c ("x$n") 'White' }
                else          { Write-CardLine $c '-- missing' 'DarkGray' }
            }
            Write-Host ''
            Wait-Key
        }
    }
}

# ---------------------------------------------------------------------------
# Odds view
# ---------------------------------------------------------------------------
function Show-Odds {
    param($SetData)
    $packProfile = Get-PackProfile $SetData
    $pools = $SetData.Pools
    $hc = $script:HoloChance

    $size = $packProfile.Rare + $packProfile.Uncommon + $packProfile.Common + $packProfile.Energy
    Write-Host ''
    Write-Host "=== Pull odds: $($SetData.Name) [$($SetData.Id)] ===" -ForegroundColor White
    Write-Host ("Pack: {0} cards = {1} rare slot, {2} uncommon, {3} common, {4} energy" -f $size, $packProfile.Rare, $packProfile.Uncommon, $packProfile.Common, $packProfile.Energy)
    Write-Host ("Rare slot: {0:P1} holo rare, {1:P1} non-holo rare. Cards in a tier are equally likely; no repeats within one pack." -f $hc, (1 - $hc))
    if ($SetData.Id -ne 'base1') {
        Write-Host 'Note: this set uses the Base Set pack template, which is only an approximation for it.' -ForegroundColor Yellow
    }
    Write-Host ''

    # Per-card chance of appearing in a given pack
    $rows = @(
        @{ Label = 'Holo rare'; Pool = $pools.HoloRare; P = { param($n) if ($pools.Rare.Count -gt 0) { $hc / $n } else { 1.0 / $n } } }
        @{ Label = 'Rare';      Pool = $pools.Rare;     P = { param($n) if ($pools.HoloRare.Count -gt 0) { (1 - $hc) / $n } else { 1.0 / $n } } }
        @{ Label = 'Uncommon';  Pool = $pools.Uncommon; P = { param($n) [Math]::Min($packProfile.Uncommon, $n) / $n } }
        @{ Label = 'Common';    Pool = $pools.Common;   P = { param($n) [Math]::Min($packProfile.Common, $n) / $n } }
        @{ Label = 'Energy';    Pool = $pools.Energy;   P = { param($n) [Math]::Min($packProfile.Energy, $n) / $n } }
    )

    Write-Host ('{0,-11} {1,6}   {2}' -f 'Tier', 'Cards', 'Odds of a specific card in one pack') -ForegroundColor White
    foreach ($r in $rows) {
        $n = @($r.Pool).Count
        if ($n -eq 0) { continue }
        $p = & $r.P $n
        Write-Host ('{0,-11} {1,6}   {2}' -f $r.Label, $n, (Format-OneIn $p))
    }

    $anyHolo = if ($pools.HoloRare.Count -gt 0 -and $pools.Rare.Count -gt 0) { $hc } elseif ($pools.HoloRare.Count -gt 0) { 1.0 } else { 0.0 }
    Write-Host ''
    Write-Host ("Chance of at least one holo in a pack: {0:P1}" -f $anyHolo) -ForegroundColor Cyan

    $list = Read-Host 'List every card with its odds? (y/N)'
    if ($list -match '^(y|yes)$') {
        Write-Host ''
        foreach ($card in $SetData.Cards) {
            if ($card.Tier -eq 'Rare' -and $card.Holo) { $row = $rows[0] }
            elseif ($card.Tier -eq 'Rare')             { $row = $rows[1] }
            elseif ($card.Tier -eq 'Uncommon')         { $row = $rows[2] }
            elseif ($card.Tier -eq 'Common')           { $row = $rows[3] }
            else                                       { $row = $rows[4] }
            $n = @($row.Pool).Count
            $p = & $row.P $n
            Write-CardLine $card (Format-OneIn $p) 'DarkGray'
        }
    }
}

# ---------------------------------------------------------------------------
# Set selection
# ---------------------------------------------------------------------------
function Select-Set {
    $term = Read-Host "Enter a set ID (e.g. base1), a name to search (e.g. jungle), or L to list all"
    if ([string]::IsNullOrWhiteSpace($term)) { return $null }
    $term = $term.Trim()

    try { $resp = Invoke-Api 'sets' } catch {
        Write-Host "Could not reach TCGdex: $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }

    # Flatten the response (Windows PowerShell can hand back a JSON array as one nested object)
    $flat = New-Object System.Collections.Generic.List[object]
    foreach ($item in @($resp)) {
        if ($item -is [System.Array]) { foreach ($inner in $item) { $flat.Add($inner) } } else { $flat.Add($item) }
    }
    $all = @($flat | Where-Object { $_.id })

    if ($term -match '^[lL]$') { $found = $all }
    else {
        $exact = @($all | Where-Object { $_.id -eq $term })
        if ($exact.Count -eq 1) { return [string]$exact[0].id }
        $found = @($all | Where-Object { $_.id -like "*$term*" -or $_.name -like "*$term*" })
    }

    if ($found.Count -eq 0) { Write-Host 'No sets found.' -ForegroundColor Red; return $null }
    if ($found.Count -eq 1) { return [string]$found[0].id }

    $pageSize = 20
    $pages = [int][Math]::Ceiling([double]$found.Count / $pageSize)
    $page = 0
    while ($true) {
        Clear-Screen
        Write-Host ("=== Choose a set: {0} found (page {1} of {2}) ===" -f $found.Count, ($page + 1), $pages) -ForegroundColor White
        $first = $page * $pageSize
        $last = [Math]::Min($found.Count, $first + $pageSize) - 1
        for ($i = $first; $i -le $last; $i++) {
            $m = $found[$i]
            $total = if ($m.cardCount) { $m.cardCount.total } else { '?' }
            Write-Host ('{0,4}) {1,-14} {2}  ({3} cards)' -f ($i + 1), $m.id, $m.name, $total)
        }
        Write-Host ''
        $hint = 'Pick a number'
        if ($pages -gt 1) { $hint += ', N = next page, P = previous page' }
        $pick = Read-Host ($hint + ', Enter = cancel')
        if ([string]::IsNullOrWhiteSpace($pick)) { return $null }
        if ($pick -match '^[nN]$') { if ($page -lt $pages - 1) { $page++ }; continue }
        if ($pick -match '^[pP]$') { if ($page -gt 0) { $page-- }; continue }
        if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $found.Count) {
            return [string]$found[[int]$pick - 1].id
        }
    }
}

function Switch-Set {
    $id = Select-Set
    if (-not $id) { return $false }
    try {
        $null = Get-SetData $id
        Sync-State
        $script:State.CurrentSet = $id
        Save-SimState
        return $true
    } catch {
        Write-Host "Couldn't load set '$id': $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
function Show-Settings {
    while ($true) {
        Clear-Screen
        Sync-State
        $t = if ($script:State.TaskRewardsEnabled) { 'ON ' } else { 'OFF' }
        $p = if ($script:State.PomodoroEnabled)    { 'ON ' } else { 'OFF' }
        $sp = if ($script:State.SinglePackMode)    { 'ON ' } else { 'OFF' }
        Write-Host ''
        Write-Host '=== Settings ===' -ForegroundColor White
        Write-Host ("  1) Task rewards  [{0}]  (Complete-Task = +{1} pack, logged with a timestamp)" -f $t, $TaskReward)
        Write-Host ("  2) Pomodoro mode [{0}]  ({1} min focus session = +{2} packs)" -f $p, $PomodoroMinutes, $PomodoroReward)
        Write-Host "  3) Single-pack mode [$sp]  (open one pack at a time, always with the full reveal; -Fast is ignored)"
        Write-Host '  4) View task log'
        Write-Host '  0) Back'
        $c = Read-Host 'Choose'
        switch ($c) {
            '1' { $script:State.TaskRewardsEnabled = -not $script:State.TaskRewardsEnabled; Save-SimState }
            '2' { $script:State.PomodoroEnabled = -not $script:State.PomodoroEnabled; Save-SimState }
            '3' { $script:State.SinglePackMode = -not $script:State.SinglePackMode; Save-SimState }
            '4' { Clear-Screen; Show-TaskLog; Write-Host ''; Wait-Key }
            '0' { return }
            ''  { return }
            default { Write-Host 'Unknown option.' -ForegroundColor Red; Wait-Key }
        }
    }
}

# ---------------------------------------------------------------------------
# Startup
# ---------------------------------------------------------------------------
$script:State = Import-SimState
$bankBefore = $script:State.Bank
Update-Bank
$offlineGain = $script:State.Bank - $bankBefore
if ($script:SetWasSpecified) { $script:State.CurrentSet = $Set }
Save-SimState

if ($LoadOnly) {
    Write-Host 'Functions loaded: Complete-Task, Grant-Pack, Start-Pomodoro. Run the script without -LoadOnly for the menu.' -ForegroundColor DarkGray
    return
}

if ($PSBoundParameters.ContainsKey('CompleteTask')) {
    Complete-Task $CompleteTask
    return
}

try {
    $current = Get-SetData $script:State.CurrentSet
} catch {
    Write-Host "Could not load set '$($script:State.CurrentSet)': $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'Check your internet connection (https://api.tcgdex.net) and try again.'
    return
}

$script:Notice = $null
if ($offlineGain -gt 0) {
    $script:Notice = ("Welcome back! You earned {0} pack(s) while you were away." -f $offlineGain)
}

# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------
while ($true) {
    Sync-State
    $current = Get-SetData $script:State.CurrentSet
    $pomLabel  = if ($script:State.PomodoroEnabled)    { "$PomodoroMinutes min -> +$PomodoroReward packs" } else { 'OFF' }
    $taskLabel = if ($script:State.TaskRewardsEnabled) { "+$TaskReward pack" } else { 'OFF' }
    $openLabel = if ($script:State.SinglePackMode) { 'Open a pack' } else { 'Open pack(s)' }

    Clear-Screen
    Write-Host '==============================================' -ForegroundColor Yellow
    Write-Host "  POKEMON TCG IDLE PACK SIMULATOR" -ForegroundColor Yellow
    Write-Host "  Current set: $($current.Name) [$($current.Id)]" -ForegroundColor Yellow
    Write-Host '==============================================' -ForegroundColor Yellow
    if ($script:Notice) {
        Write-Host ("  " + $script:Notice) -ForegroundColor Cyan
        $script:Notice = $null
    }
    Show-BankStatus
    Write-Host ''
    Write-Host "  1) $openLabel"
    Write-Host '  2) View my collection'
    Write-Host '  3) View pull odds'
    Write-Host '  4) Change card set'
    Write-Host "  5) Start Pomodoro  [$pomLabel]"
    Write-Host "  6) Complete a task [$taskLabel]"
    Write-Host "  7) Recycle duplicates [$($script:State.RecyclePoints)/$PackCostPoints points]"
    Write-Host '  8) Settings / task log'
    Write-Host '  9) Reset collection for this set'
    Write-Host '  0) Quit'
    Write-Host ''
    $choice = Read-Host 'Choose'

    if ($choice -match '^(0|q)$') { Save-SimState; return }

    Sync-State   # pick up anything changed elsewhere while the menu was waiting
    Clear-Screen
    $pause = $true

    switch ($choice) {
        '1' { Invoke-OpenPacks $current }
        '2' { Show-Collection $current; $pause = $false }
        '3' { Show-Odds $current }
        '4' {
            if (Switch-Set) {
                $script:Notice = "Switched to set '$($script:State.CurrentSet)'."
                $pause = $false
            }
        }
        '5' { Start-Pomodoro }
        '6' {
            if (-not $script:State.TaskRewardsEnabled) {
                $en = Read-Host 'Task rewards are off. Turn them on now? (y/N)'
                if ($en -match '^(y|yes)$') { $script:State.TaskRewardsEnabled = $true; Save-SimState }
            }
            if ($script:State.TaskRewardsEnabled) {
                $desc = Read-Host 'What did you complete?'
                Complete-Task $desc
            }
        }
        '7' { Invoke-Recycle $current }
        '8' { Show-Settings; $pause = $false }
        '9' {
            $confirm = Read-Host "Type RESET to delete your $($current.Name) collection"
            if ($confirm -ceq 'RESET') {
                foreach ($c in $current.Cards) { [void]$script:State.Cards.Remove($c.Id) }
                $script:State.PacksOpened[$current.Id] = 0
                Save-SimState
                Write-Host 'Collection cleared.' -ForegroundColor Yellow
            }
        }
        default { Write-Host 'Unknown option.' -ForegroundColor Red }
    }

    if ($pause) { Write-Host ''; Wait-Key }
}
