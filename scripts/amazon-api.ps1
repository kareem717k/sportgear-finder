<#
.SYNOPSIS
    Checks every Amazon product on the site through Amazon's Creators API, and
    searches for replacement products.

.DESCRIPTION
    Replaces the browser-pane sweep. Since 2026-11-28 amazon.com serves an
    "Access restricted ... unauthorized AI agent" page to automated browsing,
    so availability, buy box, USD price, parent ASIN and image now come from
    the official API instead of scraped product pages.

    Credentials are NOT stored in this repo. The script reads them from
    $env:USERPROFILE\.sgf\creators-api.json (created by Kareem from
    Associates Central > Tools > Creators API):
        { "credentialId": "...", "secret": "...", "version": "3.1" }

    Check mode collects ASINs from both live sources (HTML pages and
    data/products.json), asks GetItems about them 10 at a time (one request
    per second, the starting rate limit), and writes a CSV report.

    Classes:
        OK            buy-box offer, availability IN_STOCK
        OUT_OF_STOCK  buy-box offer, availability OUT_OF_STOCK
        OTHER_<type>  buy-box offer with some other availability type
        NO_BUYBOX     offers exist but none wins the buy box
        NO_OFFER      item exists but has no offers at all
        NOT_RETURNED  API returned an error for the ASIN (code in 'error')

.EXAMPLE
    .\scripts\amazon-api.ps1 -Check
    .\scripts\amazon-api.ps1 -Asins B07BCBLLGG,B00C55VIYK
    .\scripts\amazon-api.ps1 -Search "mexican hand wraps 180 inch" -MaxPrice 30
#>
[CmdletBinding(DefaultParameterSetName = 'Check')]
param(
    [Parameter(ParameterSetName = 'Check')][switch]$Check,
    [Parameter(ParameterSetName = 'Asins')][string[]]$Asins,
    [Parameter(ParameterSetName = 'Search')][string]$Search,
    [Parameter(ParameterSetName = 'Search')][int]$MinPrice = 0,
    [Parameter(ParameterSetName = 'Search')][int]$MaxPrice = 0,
    [string]$Out = '',
    [string]$CredFile = "$env:USERPROFILE\.sgf\creators-api.json",
    [string]$PartnerTag = 'sportgearfind-20',
    # The docs write the host as "creatorsapi.amazon" (.amazon is Amazon's own TLD).
    [string]$ApiHost = 'https://creatorsapi.amazon'
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$root = Split-Path $PSScriptRoot -Parent

$tokenUrls = @{ '3.1' = 'https://api.amazon.com/auth/o2/token'
                '3.2' = 'https://api.amazon.co.uk/auth/o2/token'
                '3.3' = 'https://api.amazon.co.jp/auth/o2/token' }
$resources = @('itemInfo.title', 'parentASIN', 'images.primary.large',
               'offersV2.listings.availability', 'offersV2.listings.isBuyBoxWinner',
               'offersV2.listings.price', 'offersV2.listings.condition')

if (-not (Test-Path $CredFile)) { throw "No credentials file at $CredFile - see the header of this script." }
$cred = Get-Content -Raw -Encoding UTF8 $CredFile | ConvertFrom-Json
if (-not $cred.credentialId -or -not $cred.secret) { throw "$CredFile is missing credentialId or secret." }
$version = if ($cred.version) { [string]$cred.version } else { '3.1' }

$script:token = $null; $script:tokenExpires = [datetime]::MinValue
$script:lastCall = [datetime]::MinValue

function Get-Token {
    if ($script:token -and [datetime]::UtcNow -lt $script:tokenExpires) { return $script:token }
    $body = @{ grant_type = 'client_credentials'; client_id = $cred.credentialId
               client_secret = $cred.secret; scope = 'creatorsapi::default' } | ConvertTo-Json
    $r = Invoke-RestMethod -Method Post -Uri $tokenUrls[$version] -ContentType 'application/json' -Body $body
    $script:token = $r.access_token
    $script:tokenExpires = [datetime]::UtcNow.AddSeconds([int]$r.expires_in - 120)
    return $script:token
}

function Invoke-Api([string]$op, [hashtable]$payload) {
    $payload.partnerTag = $PartnerTag
    $payload.marketplace = 'www.amazon.com'
    $payload.languagesOfPreference = @('en_US')
    $payload.resources = $resources
    $json = $payload | ConvertTo-Json -Depth 6
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        # Starting limit is 1 TPS; stay just under it.
        $wait = 1100 - ([datetime]::UtcNow - $script:lastCall).TotalMilliseconds
        if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]$wait) }
        $script:lastCall = [datetime]::UtcNow
        $headers = @{ Authorization = "Bearer $(Get-Token)"; 'x-marketplace' = 'www.amazon.com' }
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes($json)
            return Invoke-RestMethod -Method Post -Uri "$ApiHost/catalog/v1/$op" -Headers $headers `
                -ContentType 'application/json; charset=utf-8' -Body $bytes
        } catch {
            $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
            $detail = $_.ErrorDetails.Message
            if ($status -eq 429) { Start-Sleep -Seconds ([math]::Pow(2, $attempt + 1)); continue }
            if ($status -eq 401) { $script:token = $null; continue }
            throw "$op failed: HTTP $status $detail"
        }
    }
    throw "$op failed: still throttled (HTTP 429) after 5 attempts. Access may be revoked - the account loses Creators API access after 30 days without a qualifying sale."
}

# The docs show both itemResults and itemsResult; accept either.
function Get-ResultItems($r) {
    foreach ($k in 'itemResults', 'itemsResult', 'searchResult') {
        if ($r.$k -and $r.$k.items) { return @($r.$k.items) }
    }
    return @()
}

# Price shape is not pinned down in the docs; take the first amount/displayAmount found.
function Get-Price($price) {
    if (-not $price) { return @('', '') }
    $amount = ''; $display = ''
    $stack = New-Object System.Collections.Stack; $stack.Push($price)
    while ($stack.Count) {
        $o = $stack.Pop()
        foreach ($p in $o.PSObject.Properties) {
            if ($p.Name -eq 'amount' -and -not $amount) { $amount = [string]$p.Value }
            elseif ($p.Name -eq 'displayAmount' -and -not $display) { $display = [string]$p.Value }
            elseif ($p.Value -is [pscustomobject]) { $stack.Push($p.Value) }
        }
    }
    return @($amount, $display)
}

function ConvertTo-Row($item) {
    $listings = @($item.offersV2.listings | Where-Object { $_ })
    $win = $listings | Where-Object { $_.isBuyBoxWinner } | Select-Object -First 1
    $avail = if ($win) { [string]$win.availability.type } else { '' }
    $class = if (-not $listings.Count) { 'NO_OFFER' }
             elseif (-not $win) { 'NO_BUYBOX' }
             elseif ($avail -eq 'IN_STOCK') { 'OK' }
             elseif ($avail -eq 'OUT_OF_STOCK') { 'OUT_OF_STOCK' }
             else { "OTHER_$avail" }
    $amount, $display = Get-Price $win.price
    $img = [string]$item.images.primary.large.url
    [pscustomobject]@{
        asin = $item.asin; class = $class; availability = $avail
        usdPrice = $amount; priceDisplay = $display
        parentASIN = [string]$item.parentASIN
        isParent = ($item.parentASIN -eq $item.asin -or -not $item.parentASIN)
        title = [string]$item.itemInfo.title.displayValue
        image = $img -replace '\._SL\d+_\.', '._AC_SL300_.'
        error = ''
    }
}

function Get-SiteAsins {
    $rx = [regex]'amazon\.com/(?:[^/"]+/)?dp/([A-Z0-9]{10})'
    $map = [ordered]@{}
    $add = {
        param($asin, $where)
        if (-not $map.Contains($asin)) { $map[$asin] = New-Object System.Collections.Generic.List[string] }
        if (-not $map[$asin].Contains($where)) { $map[$asin].Add($where) }
    }
    Get-ChildItem $root -Recurse -Filter *.html | Where-Object { $_.FullName -notmatch '\\(\.git|node_modules)\\' } | ForEach-Object {
        $rel = $_.FullName.Substring($root.Length + 1)
        $html = Get-Content -Raw -Encoding UTF8 $_.FullName
        foreach ($m in $rx.Matches($html)) { & $add $m.Groups[1].Value $rel }
    }
    $json = Get-Content -Raw -Encoding UTF8 "$root\data\products.json" | ConvertFrom-Json
    $prods = if ($json.products) { $json.products } else { $json }
    foreach ($p in $prods) {
        foreach ($m in $rx.Matches([string]$p.affiliateLink)) { & $add $m.Groups[1].Value "data/products.json#$($p.id)" }
    }
    return $map
}

if ($PSCmdlet.ParameterSetName -eq 'Search') {
    $payload = @{ keywords = $Search; searchIndex = 'All'; itemCount = 10 }
    if ($MinPrice) { $payload.minPrice = $MinPrice * 100 }
    if ($MaxPrice) { $payload.maxPrice = $MaxPrice * 100 }
    $r = Invoke-Api 'searchItems' $payload
    Get-ResultItems $r | ForEach-Object { ConvertTo-Row $_ } |
        Format-Table asin, class, usdPrice, isParent, parentASIN, title -AutoSize -Wrap
    return
}

$where = @{}
if ($PSCmdlet.ParameterSetName -eq 'Asins') {
    $list = @($Asins | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
} else {
    $site = Get-SiteAsins
    $list = @($site.Keys)
    foreach ($k in $list) { $where[$k] = $site[$k] -join ';' }
}
Write-Host "Checking $($list.Count) ASINs in $([math]::Ceiling($list.Count / 10)) requests..."

$rows = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt $list.Count; $i += 10) {
    $batch = $list[$i..([math]::Min($i + 9, $list.Count - 1))]
    $r = Invoke-Api 'getItems' @{ itemIds = $batch; itemIdType = 'ASIN' }
    $seen = @{}
    foreach ($item in Get-ResultItems $r) { $rows.Add((ConvertTo-Row $item)); $seen[$item.asin] = 1 }
    foreach ($a in $batch | Where-Object { -not $seen[$_] }) {
        $err = @($r.errors) | Where-Object { $_.message -match $a } | Select-Object -First 1
        $rows.Add([pscustomobject]@{ asin = $a; class = 'NOT_RETURNED'; availability = ''; usdPrice = ''
            priceDisplay = ''; parentASIN = ''; isParent = ''; title = ''; image = ''
            error = if ($err) { "$($err.code): $($err.message)" } else { 'missing from response' } })
    }
    Write-Progress -Activity 'GetItems' -PercentComplete (100 * ($i + 10) / $list.Count)
}
foreach ($row in $rows) { $row | Add-Member files ([string]$where[$row.asin]) }

if (-not $Out) { $Out = "$(Split-Path $root -Parent)\reports\api-check-$(Get-Date -Format yyyy-MM-dd).csv" }
New-Item -ItemType Directory -Force (Split-Path $Out) | Out-Null
$rows | Export-Csv -NoTypeInformation -Encoding UTF8 $Out
$rows | Group-Object class | Sort-Object Count -Descending | Format-Table Name, Count -AutoSize
Write-Host "Report: $Out"
