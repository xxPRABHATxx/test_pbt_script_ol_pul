@echo off
setlocal EnableExtensions
title SiteHub
set "SH_FILE=%~f0"
set "SH_ARGS=%*"
powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "$t=[IO.File]::ReadAllText($env:SH_FILE); $i=$t.IndexOf('#PS'+'START'); Invoke-Expression $t.Substring($i)"
if errorlevel 1 (
  echo.
  echo SiteHub stopped with an error. Details: %%LOCALAPPDATA%%\SiteHub\cache\error.log
  pause >nul
)
endlocal
exit /b 0
#PSSTART
# ====================================================================
#  SITE HUB v2 - category-wise website launcher
#  live lists + daily auto-update + automatic discovery of new sites
#  Everything from here down is PowerShell (built into Windows), started
#  by the .bat lines above. Downloaded data is only ever read as text.
#  Run "SiteHub.bat update" for a silent refresh, "SiteHub.bat selftest"
#  for a quick diagnostic.
# ====================================================================
$ProgressPreference = 'SilentlyContinue'
$oldEnc = $null
try { $oldEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
try { $Host.UI.RawUI.WindowTitle = 'SiteHub' } catch {}

# ---------------- settings (edit freely) ----------------
$TtlHours          = 24     # a category's live list is re-pulled when older than this
$MaxLive           = 250    # max live links kept per category
$PageSize          = 16     # rows per screen
$AutoUpdateOnStart = $true  # on launch, refresh lists you already use if they are stale
$DiscoverEveryDays = 7      # how often to look for brand-new "awesome" lists on GitHub
$NewDays           = 3      # links first seen within this many days are flagged NEW
$ShArgs            = [string]$env:SH_ARGS

$Inv       = [Globalization.CultureInfo]::InvariantCulture
$Today     = (Get-Date).ToString('yyyy-MM-dd', $Inv)
$NewCutoff = (Get-Date).AddDays(-$NewDays).ToString('yyyy-MM-dd', $Inv)
$global:Quiet      = $false
$global:AgeOk      = $false
$global:Act        = ''
$global:Fails      = 0
$global:TaskOn     = $false
$global:NoKeys     = $false
$global:Flash      = ''
$global:LastSearch = [datetime]'2000-01-01'

# ---------------- folders: %LOCALAPPDATA%\SiteHub ----------------
$Root      = Join-Path $env:LOCALAPPDATA 'SiteHub'
$CacheDir  = Join-Path $Root 'cache'
$CustomDir = Join-Path $Root 'custom'
foreach ($d in @($Root, $CacheDir, $CustomDir)) {
    if (-not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Path $d -Force) }
}

$readmeText = @'
SiteHub - your own links and live sources
-----------------------------------------
YOUR OWN LINKS (shown at the top of a category)
  Create a text file named after the category key, one link per line:
      Name|https://example.com
  Examples:  custom\ai.txt   custom\hack.txt   custom\adult.txt
  Faster: press A inside a category and paste links, one per line (name optional).
  Folders: put a header line [Folder > Subfolder] above the links that belong in it
  ([/] = top level). Folders open by number inside the category, 0 goes back up.
  Import: press I inside a category and drag in a bookmarks file (.json .md .html .db).

CATEGORY KEYS
  ai study dev opps hack privacy tor pro fin news gov sci health harm
  ent music game social shop travel design tools sports faith kids adult

YOUR OWN LIVE SOURCES (pulled on every refresh)
  Create custom\sources.txt, one line per source:  key|source
      ai|owner/repo                        a GitHub repo's README
      dev|https://example.com/list.md      any web page, markdown file or JSON feed
      ai|hn:show:agents                    new "Show HN" launches whose title has "agents"
      dev|gh:new:cli                       new popular GitHub repos with topic "cli"
      dev|gh:find:rust                     find new "awesome" lists about rust (weekly)
  Links are read from [text](url) markdown, <a href> HTML and common JSON feeds.
  Lines starting with # are ignored.

WHERE THINGS ARE STORED (press F in the main menu to open this folder)
  cache\<key>.txt        refreshed lists, one file per category (name, url, date first seen; tab-separated)
  cache\update.log       one line per refresh run
  cache\error.log        details if something went wrong
  custom\                your own links and sources

OPTIONAL: set a GITHUB_TOKEN environment variable (no scopes needed) to raise
GitHub's rate limits. Daily auto-update: press D in the main menu.
'@
try { Set-Content -LiteralPath (Join-Path $CustomDir 'README.txt') -Value $readmeText -Encoding ASCII } catch {}

# ---------------- link filters ----------------
$MdLink   = [regex]'(?<!!)\[([^\]\r\n]{2,120})\]\((https?://(?:[^()\s]|\([^()\s]*\))+)(?:\s+"[^"]*")?\)'
$HtmlLink = [regex]'(?is)<a\s[^>]*?href\s*=\s*["'']?(https?://[^"''\s>]+)[^>]*>(.*?)</a>'
$BadUrl   = [regex]'(?i)(api\.github\.com|shields\.io|badge|travis-ci|circleci|awesome\.re|creativecommons\.org|opensource\.org/licen|/intent/|//img\.|imgur\.com|\.(svg|png|jpe?g|gif|webp|ico)(\?|$)|github\.com/[^/]+/?$|ko-fi\.com|patreon\.com|buymeacoffee\.com|paypal\.me|liberapay\.com|opencollective\.com)'
$BadName  = [regex]'(?i)^(licen[sc]e|contribut\w*|code of conduct|table of contents|contents|toc|back to top|top|donate|sponsors?|issues?|pull requests?|star|fork|watch|here|link|links|source|website|site|demo|home|homepage|github|twitter|facebook|readme|cc0|awesome|\d+)$'
$AdultRx  = [regex]'(?i)(porn|xxx|nsfw|hentai|erotic|onlyfans|nude|undress|escort|camgirl|fetish|\bsex\b)'
$BadTopic = [regex]'(?i)(keygen|warez|nulled|\bcrack(ed)?\b|torrent|ransomware|infostealer|botnet|\bddos\b|doxx|carding|dark ?market|hidden ?wiki|deepnude|nudify|malware[- ]?dev|c2[- ]?framework)'
$DevJobRx = [regex]'(?i)(developer|engineer|software|program|coder|backend|back-end|front.?end|full.?stack|devops|\bsre\b|data|machine learning|\bml\b|\bai\b|security|cloud|platform|mobile|\bios\b|android|\bqa\b|python|java|golang|rust|react|node|hiring|hired|freelanc)'

# ---------------- base helpers ----------------
function Get-HostName([string]$u) {
    try { return ([uri]$u).Host } catch { return $u }
}

function Get-NormUrl([string]$u) {
    $x = $u.Trim().ToLowerInvariant()
    $x = $x -replace '^https?://(www\.)?', ''
    $x = $x -replace '#.*$', ''
    return $x.TrimEnd('/')
}

function Format-Name([string]$s) {
    $s = [Net.WebUtility]::HtmlDecode($s)
    $s = [regex]::Replace($s, '<[^>]+>', '')
    $s = $s -replace '[\uD800-\uDFFF\u2190-\u2BFF\uFE0F\u200D]', ''
    $s = $s -replace '[*`|\r\n\t]', ' '
    $s = $s -replace '\s+', ' '
    $s = $s.Trim(' -:.'.ToCharArray())
    if ($s.Length -gt 60) { $s = $s.Substring(0, 57) + '...' }
    return $s
}

function Test-Blocked([string]$s, [bool]$filterAdult) {
    if ($BadTopic.IsMatch($s)) { return $true }
    if ($filterAdult -and $AdultRx.IsMatch($s)) { return $true }
    return $false
}

function New-Ctx([string]$cat) {
    return @{ List = (New-Object System.Collections.ArrayList); Seen = @{}; Cat = $cat }
}

function Add-Link($ctx, [string]$name, [string]$url, [string]$src, [string]$seen = '', [string]$sub = '') {
    $url = $url.Trim()
    if ($url -notmatch '^https?://[^\s]+$') { return }
    $k = Get-NormUrl $url
    if ($ctx.Seen.ContainsKey($k)) { return }
    $ctx.Seen[$k] = $true
    $site = Get-HostName $url
    if ([string]::IsNullOrWhiteSpace($name)) { $name = $site }
    $isNew = ($seen -ne '') -and ([string]::CompareOrdinal($seen, $NewCutoff) -ge 0)
    [void]$ctx.List.Add([pscustomobject]@{ Name = $name; Url = $url; Site = $site; Src = $src; Cat = $ctx.Cat; Seen = $seen; IsNew = $isNew; Sub = $sub })
}

function Add-Pairs($ctx, [string[]]$lines, [string]$src) {
    $sub = ''
    foreach ($ln in $lines) {
        if ([string]::IsNullOrWhiteSpace($ln)) { continue }
        $t = $ln.Trim()
        if ($t.StartsWith('#')) { continue }
        if ($t -match '^\[(.+)\]$') {
            $parts = @($Matches[1] -split '>' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne '/' })
            $sub = $parts -join '>'
            continue
        }
        $i = $t.IndexOf('|')
        if ($i -lt 1) { continue }
        $n = $t.Substring(0, $i).Trim()
        $u = $t.Substring($i + 1).Trim()
        Add-Link $ctx $n $u $src '' $sub
    }
}

# ---------------- parsing: JSON feeds, markdown, HTML ----------------
function Get-Prop($o, [string[]]$names) {
    foreach ($nm in $names) {
        $v = $null
        if ($o -is [System.Collections.IDictionary]) {
            if ($o.Contains($nm)) { $v = $o[$nm] }
        } else {
            $p = $o.PSObject.Properties[$nm]
            if ($null -ne $p) { $v = $p.Value }
        }
        if ($v -is [string] -and $v.Trim() -ne '') { return $v }
    }
    return $null
}

function Get-Children($o) {
    if ($o -is [System.Collections.IDictionary]) { return @($o.Values) }
    return @($o.PSObject.Properties | ForEach-Object { $_.Value })
}

function ConvertFrom-JsonSafe([string]$text) {
    try { return ($text | ConvertFrom-Json) } catch {}
    try {
        Add-Type -AssemblyName System.Web.Extensions
        $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $ser.MaxJsonLength = [int]::MaxValue
        $ser.RecursionLimit = 200
        return $ser.DeserializeObject($text)
    } catch { return $null }
}

# Walks any JSON and collects objects that have a title-ish and a url-ish field.
# Works for Hacker News (Algolia), GitHub search, Remotive, RemoteOK, Arbeitnow, ...
function Add-FromJson($ctx, [string]$text, [int]$limit, [bool]$filterAdult, $nameRx, [bool]$hnItem) {
    $data = ConvertFrom-JsonSafe $text
    if ($null -eq $data) { return 0 }
    $n = 0
    $steps = 0
    $stack = New-Object System.Collections.Stack
    $stack.Push($data)
    while ($stack.Count -gt 0 -and $n -lt $limit -and $steps -lt 30000) {
        $steps++
        $o = $stack.Pop()
        if ($null -eq $o -or $o -is [string] -or $o -is [ValueType]) { continue }
        if ($o -is [System.Collections.IList]) {
            for ($i = $o.Count - 1; $i -ge 0; $i--) { $stack.Push($o[$i]) }
            continue
        }
        $title = Get-Prop $o @('title', 'position', 'jobTitle', 'job_title', 'story_title', 'full_name', 'name')
        $url   = Get-Prop $o @('html_url', 'job_url', 'jobUrl', 'url', 'link', 'apply_url')
        if (-not $url -and $hnItem) {
            $oid = Get-Prop $o @('objectID')
            if ($oid) { $url = 'https://news.ycombinator.com/item?id=' + $oid }
        }
        if ($title -and $url -and $url -match '^https?://') {
            $nm = $title
            $company = Get-Prop $o @('company', 'company_name', 'companyName')
            if ($company) {
                $nm = $title + ' @ ' + $company
            } elseif ($title -match '^[\w.-]+/[\w.-]+$') {
                $desc = Get-Prop $o @('description')
                if ($desc) { $nm = $title + ' - ' + $desc }
            }
            $nm = $nm -replace '^Show HN:\s*', ''
            $nm = Format-Name $nm
            $okItem = ($nm.Length -ge 2) -and (-not $BadUrl.IsMatch($url)) -and (-not (Test-Blocked ($nm + ' ' + $url) $filterAdult))
            if ($okItem -and $null -ne $nameRx -and -not $nameRx.IsMatch($nm)) { $okItem = $false }
            if ($okItem) {
                $before = $ctx.List.Count
                Add-Link $ctx $nm $url 'live'
                if ($ctx.List.Count -gt $before) { $n++ }
            }
        }
        foreach ($child in @(Get-Children $o)) {
            if ($null -ne $child -and -not ($child -is [string]) -and -not ($child -is [ValueType])) { $stack.Push($child) }
        }
    }
    return $n
}

function Add-FromText($ctx, [string]$text, [int]$limit, [bool]$filterAdult, $nameRx, [bool]$hnItem) {
    $trim = $text.TrimStart()
    if ($trim.StartsWith('{') -or $trim.StartsWith('[')) {
        $jn = Add-FromJson $ctx $text $limit $filterAdult $nameRx $hnItem
        if ($jn -gt 0) { return $jn }
    }
    $found = New-Object System.Collections.ArrayList
    foreach ($m in $MdLink.Matches($text))   { [void]$found.Add(@($m.Groups[1].Value, $m.Groups[2].Value)) }
    foreach ($m in $HtmlLink.Matches($text)) { [void]$found.Add(@($m.Groups[2].Value, $m.Groups[1].Value)) }
    $n = 0
    $perHost = @{}
    foreach ($pair in $found) {
        if ($n -ge $limit) { break }
        $name = Format-Name ([string]$pair[0])
        $url  = ([string]$pair[1]).TrimEnd('.', ',', ';', ':', '!')
        if ($name.Length -lt 2) { continue }
        if ($BadName.IsMatch($name)) { continue }
        if ($BadUrl.IsMatch($url)) { continue }
        if (Test-Blocked ($name + ' ' + $url) $filterAdult) { continue }
        $isOnion = ($url -match '(?i)\.onion')
        $hn = Get-HostName $url
        if ($isOnion -and $perHost.ContainsKey($hn) -and $perHost[$hn] -ge 2) { continue }
        $before = $ctx.List.Count
        Add-Link $ctx $name $url 'live'
        if ($ctx.List.Count -gt $before) {
            $n++
            if ($isOnion) { if ($perHost.ContainsKey($hn)) { $perHost[$hn]++ } else { $perHost[$hn] = 1 } }
        }
    }
    return $n
}

# ---------------- network layer ----------------
function Wait-Search {
    $gap = 6.5
    if ($env:GITHUB_TOKEN) { $gap = 2.2 }
    $el = ((Get-Date) - $global:LastSearch).TotalSeconds
    if ($el -lt $gap) { Start-Sleep -Milliseconds ([int](($gap - $el) * 1000)) }
    $global:LastSearch = Get-Date
}

function Invoke-Text([string]$url, [hashtable]$headers) {
    if ($url -match '^https://api\.github\.com/search/') { Wait-Search }
    $r = Invoke-WebRequest -Uri $url -Headers $headers -UserAgent 'SiteHub/2.0' -UseBasicParsing -TimeoutSec 20
    $c = $r.Content
    if ($c -is [byte[]]) { $c = [Text.Encoding]::UTF8.GetString($c) }
    return [string]$c
}

function Get-EpochDaysAgo([int]$d) {
    $secs = ((Get-Date).ToUniversalTime() - [datetime]'1970-01-01').TotalSeconds
    return [int64]([math]::Floor($secs)) - ([int64]$d * 86400)
}

# Source syntax:  owner/repo | https://url | hn:show:<words> | hn:hiring | gh:new:<topic>
function Resolve-Source([string]$src) {
    $s = $src.Trim()
    if ($s -match '^hn:show:(.+)$') {
        $kw = $Matches[1].Trim()
        $t  = Get-EpochDaysAgo 14
        $u  = 'https://hn.algolia.com/api/v1/search_by_date?tags=show_hn&restrictSearchableAttributes=title&query=' + [uri]::EscapeDataString($kw) + '&numericFilters=created_at_i%3E' + $t + ',points%3E8&hitsPerPage=40'
        return @{ Kind = 'api'; Url = $u; Label = ('Show HN: ' + $kw); Hn = $false }
    }
    if ($s -eq 'hn:hiring') {
        return @{ Kind = 'api'; Url = 'https://hn.algolia.com/api/v1/search_by_date?tags=story,author_whoishiring&hitsPerPage=6'; Label = 'HN: Who is hiring?'; Hn = $true }
    }
    if ($s -match '^gh:new:(.+)$') {
        $tp = $Matches[1].Trim()
        $d  = (Get-Date).AddDays(-30).ToString('yyyy-MM-dd', $Inv)
        $u  = 'https://api.github.com/search/repositories?q=topic%3A' + [uri]::EscapeDataString($tp) + '+created%3A%3E' + $d + '+stars%3A%3E30&sort=stars&order=desc&per_page=30'
        return @{ Kind = 'api'; Url = $u; Label = ('New on GitHub: ' + $tp); Hn = $false }
    }
    if ($s -match '^https?://') { return @{ Kind = 'url'; Url = $s; Label = (Get-HostName $s); Hn = $false } }
    if ($s -match '^[\w.-]+/[\w.-]+$') { return @{ Kind = 'gh'; Url = $s; Label = $s; Hn = $false } }
    return $null
}

function Get-Remote($r) {
    if ($r.Kind -eq 'gh') {
        $src = $r.Url
        $h = @{ 'Accept' = 'application/vnd.github.raw+json' }
        if ($env:GITHUB_TOKEN) { $h['Authorization'] = 'Bearer ' + $env:GITHUB_TOKEN }
        try {
            $t = Invoke-Text ('https://api.github.com/repos/' + $src + '/readme') $h
            if ($t.TrimStart().StartsWith('{') -and $t -match '"encoding"\s*:\s*"base64"') {
                $j = $t | ConvertFrom-Json
                $t = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(([string]$j.content -replace '\s', '')))
            }
            return $t
        } catch {
            if ($null -eq $_.Exception.Response) { throw 'network' }
        }
        foreach ($f in @('README.md', 'readme.md', 'Readme.md')) {
            try { return (Invoke-Text ('https://raw.githubusercontent.com/' + $src + '/HEAD/' + $f) @{}) } catch {}
        }
        throw 'fetch failed'
    }
    $h = @{}
    if ($r.Url -match '^https://api\.github\.com/') {
        $h['Accept'] = 'application/vnd.github+json'
        if ($env:GITHUB_TOKEN) { $h['Authorization'] = 'Bearer ' + $env:GITHUB_TOKEN }
    }
    try {
        return (Invoke-Text $r.Url $h)
    } catch {
        if ($null -eq $_.Exception.Response) { throw 'network' }
        throw 'fetch failed'
    }
}

# ---------------- sources, discovery, cache ----------------
function Get-Sources($cat) {
    $s = New-Object System.Collections.ArrayList
    foreach ($x in @($cat.Sources)) { if ($x) { [void]$s.Add($x) } }
    $f = Join-Path $CustomDir 'sources.txt'
    if (Test-Path -LiteralPath $f) {
        foreach ($ln in @(Get-Content -LiteralPath $f)) {
            $t = ([string]$ln).Trim()
            if ($t -eq '' -or $t.StartsWith('#')) { continue }
            $i = $t.IndexOf('|')
            if ($i -gt 0) {
                $k = $t.Substring(0, $i).Trim()
                $v = $t.Substring($i + 1).Trim()
                if ($k -eq $cat.Key -and $v) { [void]$s.Add($v) }
            }
        }
    }
    return @($s)
}

# Automatic discovery: searches GitHub for popular, maintained "awesome" lists on a topic
# that are not already in the category's sources. Result is remembered for a week.
function Find-AwesomeLists([string]$key, [string]$kw, $known) {
    $slug = $kw -replace '[^a-zA-Z0-9]', '_'
    $df = Join-Path $CacheDir ($key + '.disc.' + $slug + '.txt')
    if (Test-Path -LiteralPath $df) {
        $days = ((Get-Date) - (Get-Item -LiteralPath $df).LastWriteTime).TotalDays
        if ($days -lt $DiscoverEveryDays) {
            return @(Get-Content -LiteralPath $df | Where-Object { $_ -and -not $_.StartsWith('#') })
        }
    }
    $found = New-Object System.Collections.ArrayList
    try {
        $q   = 'awesome ' + $kw + ' in:name,description stars:>300'
        $url = 'https://api.github.com/search/repositories?q=' + [uri]::EscapeDataString($q) + '&sort=stars&order=desc&per_page=15'
        $h   = @{ 'Accept' = 'application/vnd.github+json' }
        if ($env:GITHUB_TOKEN) { $h['Authorization'] = 'Bearer ' + $env:GITHUB_TOKEN }
        $j = ConvertFrom-JsonSafe (Invoke-Text $url $h)
        foreach ($it in @($j.items)) {
            if ($found.Count -ge 3) { break }
            $fn = [string]$it.full_name
            if ($fn -notmatch '(?i)awesome') { continue }
            if ($it.archived -eq $true) { continue }
            $pushed = $null
            try { $pushed = [datetime]$it.pushed_at } catch {}
            if ($null -ne $pushed -and $pushed -lt (Get-Date).AddDays(-540)) { continue }
            if ($known -contains $fn.ToLowerInvariant()) { continue }
            $blob = $fn + ' ' + [string]$it.description + ' ' + (@($it.topics) -join ' ')
            if (Test-Blocked $blob $true) { continue }
            [void]$found.Add($fn)
        }
    } catch {}
    try {
        $lines = @('#none')
        if ($found.Count -gt 0) { $lines = @($found) }
        Set-Content -LiteralPath $df -Value $lines -Encoding ASCII
    } catch {}
    return @($found)
}

# cache line format:  Name <TAB> Url <TAB> first-seen-date   (old "Name|Url" lines still load)
function Read-Cache([string]$path) {
    $items = New-Object System.Collections.ArrayList
    foreach ($ln in @(Get-Content -LiteralPath $path -Encoding UTF8)) {
        $t = [string]$ln
        if ($t.Trim() -eq '') { continue }
        $name = ''
        $url  = ''
        $seen = '2000-01-01'
        if ($t.Contains("`t")) {
            $p = $t.Split("`t")
            $name = $p[0]
            $url  = $p[1]
            if ($p.Count -gt 2 -and $p[2]) { $seen = $p[2] }
        } else {
            $i = $t.IndexOf('|')
            if ($i -lt 1) { continue }
            $name = $t.Substring(0, $i)
            $url  = $t.Substring($i + 1)
        }
        [void]$items.Add([pscustomobject]@{ Name = $name; Url = $url; Seen = $seen })
    }
    return $items
}

function Write-Cache([string]$path, $items) {
    $lines = @(foreach ($it in $items) { $it.Name + "`t" + $it.Url + "`t" + $it.Seen })
    if ($lines.Count -gt 0) { Set-Content -LiteralPath $path -Value $lines -Encoding UTF8 }
}

function Say([string]$t) {
    if (-not $global:Quiet) { Write-Host $t -ForegroundColor DarkGray }
}

# Pulls every source of a category live; expands "gh:find:" entries into discovered repos.
function Invoke-Pull($cat, $sources, [bool]$filterAdult) {
    $acc   = New-Ctx $cat.Key
    $known = @($sources | Where-Object { $_ -match '^[\w.-]+/[\w.-]+$' } | ForEach-Object { $_.ToLowerInvariant() })
    $eff   = New-Object System.Collections.ArrayList
    foreach ($s in $sources) {
        if ($s -match '^gh:find:(.+)$') {
            $kw = $Matches[1].Trim()
            Say ('   looking for new lists about: ' + $kw)
            foreach ($rp in @(Find-AwesomeLists $cat.Key $kw $known)) { [void]$eff.Add($rp) }
        } else {
            [void]$eff.Add($s)
        }
    }
    $per = [int][math]::Max(20.0, [math]::Ceiling([double]$MaxLive / [math]::Max(1, $eff.Count)))
    $ok  = 0
    foreach ($s in $eff) {
        $r = Resolve-Source $s
        if ($null -eq $r) { continue }
        Say ('   pulling ' + $r.Label + ' ...')
        try {
            $txt = Get-Remote $r
            $n = Add-FromText $acc $txt $per $filterAdult $cat.JobRx $r.Hn
            if ($n -gt 0) { $ok++ }
        } catch {
            if ($_.Exception.Message -eq 'network') { break }
        }
    }
    return @{ Items = @($acc.List); Ok = $ok; Total = $eff.Count }
}

# mode: 'auto' = fresh cache else pull live | 'force' = always pull live | 'cache' = never touch the network
# Order shown: your own links, NEW live links, built-in picks, the rest of the live links.
function Get-CategoryLinks($cat, [string]$mode) {
    $filterAdult = ($cat.Key -ne 'adult')
    $status = 'Built-in list'
    $live   = @()

    $sources = @(Get-Sources $cat)
    if ($sources.Count -gt 0) {
        $cp  = Join-Path $CacheDir ($cat.Key + '.txt')
        $age = $null
        $old = @()
        if (Test-Path -LiteralPath $cp) {
            $age = ((Get-Date) - (Get-Item -LiteralPath $cp).LastWriteTime).TotalHours
            $old = @(Read-Cache $cp)
        }
        $fresh  = ($null -ne $age) -and ($age -lt $TtlHours)
        $liveOk = $false

        if ($mode -ne 'cache' -and -not ($mode -eq 'auto' -and $fresh)) {
            $pulled = Invoke-Pull $cat $sources $filterAdult
            if ($pulled.Items.Count -gt 0) {
                $oldMap = @{}
                foreach ($o in $old) { $oldMap[(Get-NormUrl $o.Url)] = $o.Seen }
                $stamped = New-Object System.Collections.ArrayList
                foreach ($it in $pulled.Items) {
                    $k = Get-NormUrl $it.Url
                    if ($oldMap.ContainsKey($k)) {
                        $seen = $oldMap[$k]
                    } elseif ($old.Count -gt 0) {
                        $seen = $Today
                    } else {
                        $seen = '2000-01-01'
                    }
                    [void]$stamped.Add([pscustomobject]@{ Name = $it.Name; Url = $it.Url; Seen = $seen })
                }
                Write-Cache $cp $stamped
                $live   = @($stamped)
                $liveOk = $true
                $status = ('Live - pulled just now from {0} of {1} source(s)' -f $pulled.Ok, $pulled.Total)
            }
        }
        if (-not $liveOk) {
            if ($null -ne $age) {
                $live = $old
                $ageTxt = '{0:N1}' -f $age
                if ($fresh -or $mode -eq 'cache') { $status = 'Cache - ' + $ageTxt + ' h old' } else { $status = 'Offline - showing older cache (' + $ageTxt + ' h old)' }
            } elseif ($mode -eq 'cache') {
                $status = 'Built-in list (open this category once to pull live links)'
            } else {
                $status = 'Offline - built-in list only'
            }
        }
    }

    $ctx = New-Ctx $cat.Key
    foreach ($cf in @((Join-Path $CustomDir ($cat.Key + '.txt')), (Join-Path $CustomDir ($cat.Key + '.import.txt')))) {
        if (Test-Path -LiteralPath $cf) { Add-Pairs $ctx @(Get-Content -LiteralPath $cf) 'custom' }
    }
    $nCustom = $ctx.List.Count
    $seedCtx = New-Ctx $cat.Key
    Add-Pairs $seedCtx $cat.Seed 'seed'
    foreach ($it in $live) {
        if ($seedCtx.Seen.ContainsKey((Get-NormUrl $it.Url))) { continue }
        if ([string]::CompareOrdinal([string]$it.Seen, $NewCutoff) -ge 0) { Add-Link $ctx $it.Name $it.Url 'live' $it.Seen }
    }
    Add-Pairs $ctx $cat.Seed 'seed'
    foreach ($it in $live) { Add-Link $ctx $it.Name $it.Url 'live' $it.Seen }

    $nNew = @($ctx.List | Where-Object { $_.IsNew }).Count
    if ($nNew -gt 0) { $status = $status + '  |  ' + $nNew + ' NEW' }
    if ($nCustom -gt 0) { $status = $status + '  |  ' + $nCustom + ' of your own' }
    return [pscustomobject]@{ Links = @($ctx.List); Status = $status }
}

# ---------------- opening links ----------------
function Find-TorBrowser {
    $cands = New-Object System.Collections.ArrayList
    $desk = [Environment]::GetFolderPath('Desktop')
    if ($desk) { [void]$cands.Add((Join-Path $desk 'Tor Browser\Browser\firefox.exe')) }
    foreach ($b in @($env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($b) {
            [void]$cands.Add((Join-Path $b 'Tor Browser\Browser\firefox.exe'))
            [void]$cands.Add((Join-Path $b 'Downloads\Tor Browser\Browser\firefox.exe'))
        }
    }
    foreach ($p in $cands) { if (Test-Path -LiteralPath $p) { return $p } }
    return $null
}

# returns '' on success, otherwise a short message
function Open-Link([string]$url) {
    if ($url -notmatch '^https?://') { return 'Blocked: not an http(s) link.' }
    try {
        if ($url -match '(?i)\.onion([/:?#]|$)') {
            $tor = Find-TorBrowser
            if ($tor) { Start-Process -FilePath $tor -ArgumentList ('"' + $url + '"'); return '' }
            try { Set-Clipboard -Value $url } catch {}
            return 'Tor Browser not found - link copied to clipboard. Get it at torproject.org/download'
        }
        Start-Process -FilePath $url
        return ''
    } catch {
        return ('Could not open link: ' + $_.Exception.Message)
    }
}

function ConvertFrom-Selection([string]$s, [int]$max) {
    $idx = New-Object System.Collections.ArrayList
    foreach ($tok in ($s -split '[,\s]+')) {
        if ($tok -eq '') { continue }
        if ($tok -match '^(\d{1,5})-(\d{1,5})$') {
            $a = [int]$Matches[1]
            $b = [int]$Matches[2]
            if ($a -gt $b) { $tmp = $a; $a = $b; $b = $tmp }
            if ($a -lt 1) { $a = 1 }
            if ($b -gt $max) { $b = $max }
            for ($k = $a; $k -le $b; $k++) { [void]$idx.Add($k) }
        } elseif ($tok -match '^\d{1,5}$') {
            $k = [int]$tok
            if ($k -ge 1 -and $k -le $max) { [void]$idx.Add($k) }
        } else {
            return @()
        }
    }
    return $idx
}

# ---------------- categories ----------------
# New-Cat key title gate sources seed [jobRegex]
#   gate: ''  = open | '18' = adult-only confirmation | 'tor' = onion links (needs Tor Browser)
#   sources: owner/repo | https://url | hn:show:<words> | hn:hiring | gh:new:<topic> | gh:find:<words>
#   seed: built-in Name|URL lines (always available, also works offline)
function New-Cat {
    param([string]$Key, [string]$Title, [string]$Gate, [string[]]$Sources, [string[]]$Seed, $JobRx = $null)
    [pscustomobject]@{ Key = $Key; Title = $Title; Gate = $Gate; Sources = $Sources; Seed = $Seed; JobRx = $JobRx }
}

$Cats = @()

$Cats += New-Cat 'ai' 'AI & Machine Learning' '' @('mahseema/awesome-ai-tools', 'steven2358/awesome-generative-ai', 'academic/awesome-datascience', 'hn:show:AI', 'gh:new:llm', 'gh:find:ai tools') @(
    'ChatGPT|https://chatgpt.com',
    'Claude|https://claude.ai',
    'Google Gemini|https://gemini.google.com',
    'Microsoft Copilot|https://copilot.microsoft.com',
    'Perplexity|https://www.perplexity.ai',
    'Mistral Le Chat|https://chat.mistral.ai',
    'DeepSeek|https://chat.deepseek.com',
    'Grok|https://grok.com',
    'Meta AI|https://www.meta.ai',
    'Poe|https://poe.com',
    'NotebookLM|https://notebooklm.google.com',
    'Hugging Face|https://huggingface.co',
    'Hugging Chat|https://huggingface.co/chat',
    'Hugging Face Papers|https://huggingface.co/papers',
    'Kaggle|https://www.kaggle.com',
    'Google AI Studio|https://aistudio.google.com',
    'OpenAI|https://openai.com',
    'Anthropic|https://www.anthropic.com',
    'OpenRouter|https://openrouter.ai',
    'Together AI|https://www.together.ai',
    'Groq|https://groq.com',
    'Cohere|https://cohere.com',
    'Replicate|https://replicate.com',
    'Ollama (run models locally)|https://ollama.com',
    'LM Studio|https://lmstudio.ai',
    'LMArena (model leaderboard)|https://lmarena.ai',
    'Artificial Analysis (benchmarks)|https://artificialanalysis.ai',
    'LangChain|https://www.langchain.com',
    'LlamaIndex|https://www.llamaindex.ai',
    'Weights & Biases|https://wandb.ai',
    'Midjourney|https://www.midjourney.com',
    'Ideogram (AI images)|https://ideogram.ai',
    'Runway (AI video)|https://runwayml.com',
    'Suno (AI music)|https://suno.com',
    'ElevenLabs (AI voice)|https://elevenlabs.io',
    'Cursor (AI code editor)|https://cursor.com',
    'GitHub Copilot|https://github.com/features/copilot',
    'fast.ai|https://www.fast.ai',
    'DeepLearning.AI|https://www.deeplearning.ai',
    'arXiv cs.AI (new papers)|https://arxiv.org/list/cs.AI/recent',
    'There is An AI For That|https://theresanaiforthat.com',
    'Futurepedia (AI tool directory)|https://www.futurepedia.io'
)

$Cats += New-Cat 'study' 'Study & Education' '' @('ossu/computer-science', 'prakhar1989/awesome-courses', 'gh:find:free courses') @(
    'Khan Academy|https://www.khanacademy.org',
    'Coursera|https://www.coursera.org',
    'edX|https://www.edx.org',
    'MIT OpenCourseWare|https://ocw.mit.edu',
    'Stanford Online|https://online.stanford.edu',
    'Harvard Online Learning|https://pll.harvard.edu',
    'OpenStax (free textbooks)|https://openstax.org',
    'Wikipedia|https://www.wikipedia.org',
    'Google Scholar|https://scholar.google.com',
    'Project Gutenberg|https://www.gutenberg.org',
    'Open Library|https://openlibrary.org',
    'Internet Archive|https://archive.org',
    'Duolingo|https://www.duolingo.com',
    'Quizlet|https://quizlet.com',
    'Brilliant|https://brilliant.org',
    '3Blue1Brown|https://www.3blue1brown.com',
    'Crash Course|https://thecrashcourse.com',
    'Wolfram Alpha|https://www.wolframalpha.com',
    'Desmos|https://www.desmos.com',
    'freeCodeCamp|https://www.freecodecamp.org',
    'Udemy|https://www.udemy.com',
    'W3Schools|https://www.w3schools.com',
    'GeeksforGeeks|https://www.geeksforgeeks.org',
    'Hugging Face Learn (free AI courses)|https://huggingface.co/learn',
    'Google ML Crash Course|https://developers.google.com/machine-learning/crash-course',
    'Karpathy: Zero to Hero (neural nets)|https://karpathy.ai/zero-to-hero.html',
    'Stanford CS231n (deep learning)|https://cs231n.stanford.edu',
    'Elicit (AI research assistant)|https://elicit.com',
    'Consensus (AI paper search)|https://consensus.app',
    'NotebookLM (study your own sources)|https://notebooklm.google.com',
    'Khanmigo (AI tutor)|https://www.khanmigo.ai'
)

$Cats += New-Cat 'dev' 'Programming & Dev' '' @('sindresorhus/awesome', 'hn:show:developer', 'hn:show:open source', 'gh:new:developer-tools', 'gh:find:developer tools') @(
    'GitHub|https://github.com',
    'GitLab|https://gitlab.com',
    'Stack Overflow|https://stackoverflow.com',
    'MDN Web Docs|https://developer.mozilla.org',
    'DevDocs|https://devdocs.io',
    'Hacker News|https://news.ycombinator.com',
    'dev.to|https://dev.to',
    'roadmap.sh|https://roadmap.sh',
    'LeetCode|https://leetcode.com',
    'HackerRank|https://www.hackerrank.com',
    'Codeforces|https://codeforces.com',
    'CodePen|https://codepen.io',
    'Replit|https://replit.com',
    'Microsoft Learn|https://learn.microsoft.com',
    'Python docs|https://docs.python.org/3/',
    'Go|https://go.dev',
    'Rust|https://www.rust-lang.org',
    'npm|https://www.npmjs.com',
    'PyPI|https://pypi.org',
    'Docker Hub|https://hub.docker.com',
    'Regex101|https://regex101.com',
    'Can I use|https://caniuse.com',
    'explainshell|https://explainshell.com',
    'VS Code|https://code.visualstudio.com',
    'GitHub Copilot|https://github.com/features/copilot',
    'Cursor (AI code editor)|https://cursor.com',
    'Windsurf (AI code editor)|https://windsurf.com',
    'Claude API and Claude Code docs|https://docs.claude.com',
    'OpenAI Platform docs|https://platform.openai.com/docs',
    'Google AI for Developers|https://ai.google.dev',
    'Model Context Protocol|https://modelcontextprotocol.io',
    'v0 (AI UI generator)|https://v0.dev',
    'Bolt.new|https://bolt.new',
    'Lovable|https://lovable.dev',
    'Aider (AI pair programming)|https://aider.chat',
    'Continue (open-source AI assistant)|https://www.continue.dev',
    'Phind (AI search for devs)|https://www.phind.com',
    'Vercel AI SDK|https://ai-sdk.dev'
)

$Cats += New-Cat 'opps' 'Dev Opportunities & Jobs' '' @('hn:hiring', 'https://remotive.com/api/remote-jobs?category=software-dev&limit=40', 'https://remoteok.com/api?tags=dev', 'https://www.arbeitnow.com/api/job-board-api', 'tramcar/awesome-job-boards', 'lukasz-madon/awesome-remote-job', 'MunGell/awesome-for-beginners', 'djadmin/awesome-bug-bounty') @(
    'Hacker News: Who is hiring? (all threads)|https://news.ycombinator.com/submitted?id=whoishiring',
    'Hacker News Jobs|https://news.ycombinator.com/jobs',
    'hnhiring (search HN hiring threads)|https://hnhiring.com',
    'Work at a Startup (Y Combinator)|https://www.workatastartup.com',
    'Wellfound (startup jobs)|https://wellfound.com',
    'Levels.fyi jobs|https://www.levels.fyi/jobs',
    'LinkedIn Jobs|https://www.linkedin.com/jobs/',
    'Indeed|https://www.indeed.com',
    'Dice (tech jobs)|https://www.dice.com',
    'Remote OK|https://remoteok.com',
    'We Work Remotely|https://weworkremotely.com',
    'Remotive|https://remotive.com',
    'Himalayas (remote jobs)|https://himalayas.app',
    'Working Nomads|https://www.workingnomads.com',
    'Arc (remote dev jobs)|https://arc.dev',
    'AI Jobs board|https://aijobs.net',
    '80,000 Hours job board|https://jobs.80000hours.org',
    'Anthropic careers|https://www.anthropic.com/careers',
    'OpenAI careers|https://openai.com/careers/',
    'Google DeepMind careers|https://deepmind.google/about/careers/',
    'Hugging Face jobs|https://apply.workable.com/huggingface/',
    'Upwork|https://www.upwork.com',
    'Toptal|https://www.toptal.com',
    'Gun.io|https://www.gun.io',
    'Lemon.io|https://lemon.io',
    'Contra|https://contra.com',
    'Braintrust|https://www.usebraintrust.com',
    'Freelancer|https://www.freelancer.com',
    'Fiverr|https://www.fiverr.com',
    'HackerOne bug bounty programs|https://www.hackerone.com/bug-bounty-programs',
    'Bugcrowd bug bounty list|https://www.bugcrowd.com/bug-bounty-list/',
    'Intigriti|https://www.intigriti.com',
    'YesWeHack|https://www.yeswehack.com',
    'Immunefi (web3 bug bounties)|https://immunefi.com',
    'Code4rena (audit contests)|https://code4rena.com',
    'Algora (open-source bounties)|https://algora.io',
    'IssueHunt|https://issuehunt.io',
    'Gitcoin|https://www.gitcoin.co',
    'Kaggle competitions|https://www.kaggle.com/competitions',
    'DrivenData|https://www.drivendata.org',
    'AIcrowd|https://www.aicrowd.com',
    'Topcoder|https://www.topcoder.com',
    'Devpost hackathons|https://devpost.com/hackathons',
    'MLH (Major League Hacking)|https://mlh.io',
    'ETHGlobal|https://ethglobal.com',
    'Confs.tech (conference calendar)|https://confs.tech',
    'PaperCall (call for papers)|https://www.papercall.io',
    'Sessionize (call for speakers)|https://sessionize.com',
    'dev.events|https://dev.events',
    'Google Summer of Code|https://summerofcode.withgoogle.com',
    'Outreachy (paid internships)|https://www.outreachy.org',
    'LFX Mentorship|https://lfx.linuxfoundation.org/tools/mentorship/',
    'MLH Fellowship|https://fellowship.mlh.io',
    'Hacktoberfest|https://hacktoberfest.com',
    'Good First Issue|https://goodfirstissue.dev',
    'Up For Grabs|https://up-for-grabs.net',
    'First Timers Only|https://www.firsttimersonly.com',
    'CodeTriage|https://www.codetriage.com',
    'GitHub Sponsors|https://github.com/sponsors',
    'Open Collective|https://opencollective.com',
    'Sovereign Tech Agency|https://www.sovereign.tech',
    'NLnet grants|https://nlnet.nl',
    'GitHub Accelerator|https://accelerator.github.com',
    'Y Combinator (apply)|https://www.ycombinator.com/apply',
    'Indie Hackers|https://www.indiehackers.com',
    'Product Hunt|https://www.producthunt.com',
    'Show HN (new launches)|https://news.ycombinator.com/shownew',
    'Exercism (practice + mentoring)|https://exercism.org',
    'Codementor|https://www.codementor.io'
) $DevJobRx

$Cats += New-Cat 'hack' 'Hacking & Cybersecurity' '' @('Hack-with-Github/Awesome-Hacking', 'enaqx/awesome-pentest', 'hn:show:security', 'gh:find:ctf', 'gh:find:bug bounty') @(
    'OWASP|https://owasp.org',
    'OWASP Top 10|https://owasp.org/www-project-top-ten/',
    'PortSwigger Web Security Academy|https://portswigger.net/web-security',
    'Hack The Box|https://www.hackthebox.com',
    'TryHackMe|https://tryhackme.com',
    'PentesterLab|https://pentesterlab.com',
    'OverTheWire wargames|https://overthewire.org/wargames/',
    'picoCTF|https://picoctf.org',
    'CTFtime|https://ctftime.org',
    'VulnHub|https://www.vulnhub.com',
    'CryptoHack|https://cryptohack.org',
    'HackerOne|https://www.hackerone.com',
    'Bugcrowd|https://www.bugcrowd.com',
    'Exploit-DB|https://www.exploit-db.com',
    'NVD (CVE database)|https://nvd.nist.gov',
    'CVE Program|https://www.cve.org',
    'MITRE ATT&CK|https://attack.mitre.org',
    'GTFOBins|https://gtfobins.github.io',
    'CyberChef|https://gchq.github.io/CyberChef/',
    'Kali Linux|https://www.kali.org',
    'Nmap|https://nmap.org',
    'Wireshark|https://www.wireshark.org',
    'Metasploit|https://www.metasploit.com',
    'Burp Suite|https://portswigger.net/burp',
    'Shodan|https://www.shodan.io',
    'VirusTotal|https://www.virustotal.com',
    'Have I Been Pwned|https://haveibeenpwned.com',
    'Krebs on Security|https://krebsonsecurity.com',
    'The Hacker News|https://thehackernews.com',
    'SANS Reading Room|https://www.sans.org/white-papers/',
    'OWASP Top 10 for LLM Applications|https://genai.owasp.org/llm-top-10/',
    'MITRE ATLAS (attacks on AI systems)|https://atlas.mitre.org',
    'Gandalf (prompt-injection game)|https://gandalf.lakera.ai',
    'HackAPrompt|https://www.hackaprompt.com',
    'NVIDIA garak (LLM vulnerability scanner)|https://github.com/NVIDIA/garak',
    'Microsoft PyRIT (AI red teaming)|https://github.com/Azure/PyRIT',
    'AI Village (DEF CON)|https://aivillage.org',
    'Embrace The Red (AI security research)|https://embracethered.com',
    'Simon Willison on prompt injection|https://simonwillison.net/series/prompt-injection/'
)

$Cats += New-Cat 'privacy' 'Privacy & Anti-Censorship' '' @('pluja/awesome-privacy', 'hn:show:privacy', 'gh:find:privacy') @(
    'Tor Project|https://www.torproject.org',
    'Tails (amnesic OS)|https://tails.net',
    'Signal|https://signal.org',
    'Proton|https://proton.me',
    'Mullvad VPN|https://mullvad.net',
    'Psiphon|https://psiphon.ca',
    'Lantern|https://getlantern.org',
    'EFF Surveillance Self-Defense|https://ssd.eff.org',
    'Privacy Guides|https://www.privacyguides.org',
    'Cover Your Tracks (EFF)|https://coveryourtracks.eff.org',
    'BrowserLeaks|https://browserleaks.com',
    'DuckDuckGo|https://duckduckgo.com',
    'Brave|https://brave.com',
    'Firefox|https://www.mozilla.org/firefox/',
    'Bitwarden|https://bitwarden.com',
    'Freedom of the Press Foundation|https://freedom.press',
    'SecureDrop directory|https://securedrop.org/directory/',
    'Access Now Helpline|https://www.accessnow.org/help/',
    'DuckDuckGo AI Chat|https://duckduckgo.com/aichat',
    'Proton Lumo (private AI assistant)|https://lumo.proton.me',
    'Brave Leo (AI assistant)|https://brave.com/leo/',
    'Jan (offline AI assistant)|https://jan.ai',
    'GPT4All (private local AI)|https://www.nomic.ai/gpt4all',
    'Ollama (run models locally)|https://ollama.com',
    'LM Studio|https://lmstudio.ai'
)

$Cats += New-Cat 'tor' 'Dark Web (Tor / onion)' 'tor' @('alecmuffett/real-world-onion-sites') @(
    'Tor Browser (download)|https://www.torproject.org/download/',
    'Tor Project onion services|https://onion.torproject.org',
    'Check if you are using Tor|https://check.torproject.org',
    'Ahmia (onion search engine)|https://ahmia.fi',
    'Real-World Onion Sites (list)|https://github.com/alecmuffett/real-world-onion-sites',
    'SecureDrop directory|https://securedrop.org/directory/',
    'Tails (amnesic OS)|https://tails.net',
    'Whonix|https://www.whonix.org',
    'Tor Metrics|https://metrics.torproject.org'
)

$Cats += New-Cat 'pro' 'Professional & Careers' '' @('poteto/hiring-without-whiteboards', 'gh:find:career') @(
    'LinkedIn|https://www.linkedin.com',
    'Indeed|https://www.indeed.com',
    'Glassdoor|https://www.glassdoor.com',
    'Wellfound (startup jobs)|https://wellfound.com',
    'We Work Remotely|https://weworkremotely.com',
    'Remote OK|https://remoteok.com',
    'Upwork|https://www.upwork.com',
    'Fiverr|https://www.fiverr.com',
    'Freelancer|https://www.freelancer.com',
    'Levels.fyi|https://www.levels.fyi',
    'Crunchbase|https://www.crunchbase.com',
    'Harvard Business Review|https://hbr.org',
    'Notion|https://www.notion.so',
    'Slack|https://slack.com',
    'Zoom|https://zoom.us',
    'Google Workspace|https://workspace.google.com',
    'Microsoft 365|https://www.microsoft365.com',
    'Trello|https://trello.com',
    'Canva|https://www.canva.com',
    'Microsoft 365 Copilot|https://www.microsoft.com/microsoft-365/copilot',
    'Notion AI|https://www.notion.com/product/ai',
    'Gamma (AI presentations)|https://gamma.app',
    'Otter.ai (AI meeting notes)|https://otter.ai',
    'Grammarly|https://www.grammarly.com',
    'Teal (AI resume builder)|https://www.tealhq.com',
    'Kickresume|https://www.kickresume.com',
    'Perplexity (company research)|https://www.perplexity.ai'
)

$Cats += New-Cat 'fin' 'Finance, Business & Crypto' '' @() @(
    'Bloomberg|https://www.bloomberg.com',
    'Yahoo Finance|https://finance.yahoo.com',
    'Investing.com|https://www.investing.com',
    'TradingView|https://www.tradingview.com',
    'MarketWatch|https://www.marketwatch.com',
    'Morningstar|https://www.morningstar.com',
    'Investopedia|https://www.investopedia.com',
    'SEC EDGAR filings|https://www.sec.gov/edgar',
    'IMF|https://www.imf.org',
    'World Bank|https://www.worldbank.org',
    'XE (currency)|https://www.xe.com',
    'Wise|https://wise.com',
    'PayPal|https://www.paypal.com',
    'CoinMarketCap|https://coinmarketcap.com',
    'CoinGecko|https://www.coingecko.com',
    'Binance|https://www.binance.com',
    'Coinbase|https://www.coinbase.com',
    'Etherscan|https://etherscan.io',
    'Blockchain explorer|https://www.blockchain.com/explorer',
    'Perplexity Finance|https://www.perplexity.ai/finance',
    'AlphaSense (AI market intelligence)|https://www.alpha-sense.com',
    'FinGPT (open-source financial LLM)|https://github.com/AI4Finance-Foundation/FinGPT'
)

$Cats += New-Cat 'news' 'News & Fact-Checking' '' @() @(
    'BBC News|https://www.bbc.com/news',
    'Reuters|https://www.reuters.com',
    'Associated Press|https://apnews.com',
    'Al Jazeera|https://www.aljazeera.com',
    'The Guardian|https://www.theguardian.com',
    'NPR|https://www.npr.org',
    'DW (Deutsche Welle)|https://www.dw.com',
    'The New York Times|https://www.nytimes.com',
    'The Washington Post|https://www.washingtonpost.com',
    'CNN|https://www.cnn.com',
    'The Economist|https://www.economist.com',
    'Google News|https://news.google.com',
    'Ground News|https://ground.news',
    'Wikipedia current events|https://en.wikipedia.org/wiki/Portal:Current_events',
    'Our World in Data|https://ourworldindata.org',
    'Snopes|https://www.snopes.com',
    'FactCheck.org|https://www.factcheck.org',
    'Reddit r/worldnews|https://www.reddit.com/r/worldnews/',
    'The Batch (DeepLearning.AI)|https://www.deeplearning.ai/the-batch/',
    'Import AI|https://importai.substack.com',
    'AI News (smol.ai)|https://news.smol.ai',
    'TechCrunch: AI|https://techcrunch.com/category/artificial-intelligence/',
    'MIT Technology Review: AI|https://www.technologyreview.com/topic/artificial-intelligence/',
    'The Verge: AI|https://www.theverge.com/ai-artificial-intelligence',
    'VentureBeat: AI|https://venturebeat.com/category/ai/',
    'AI Incident Database|https://incidentdatabase.ai'
)

$Cats += New-Cat 'gov' 'Law, Politics & Government' '' @() @(
    'Congress.gov|https://www.congress.gov',
    'GovTrack|https://www.govtrack.us',
    'Ballotpedia|https://ballotpedia.org',
    'USA.gov|https://www.usa.gov',
    'GOV.UK|https://www.gov.uk',
    'EUR-Lex (EU law)|https://eur-lex.europa.eu',
    'United Nations|https://www.un.org',
    'Cornell Legal Information Institute|https://www.law.cornell.edu',
    'Justia|https://www.justia.com',
    'Pew Research Center|https://www.pewresearch.org',
    'Freedom House|https://freedomhouse.org',
    'Amnesty International|https://www.amnesty.org',
    'Human Rights Watch|https://www.hrw.org',
    'EFF|https://www.eff.org',
    'EU AI Act|https://artificialintelligenceact.eu',
    'NIST AI Risk Management Framework|https://www.nist.gov/itl/ai-risk-management-framework',
    'OECD.AI Policy Observatory|https://oecd.ai',
    'Stanford AI Index|https://hai.stanford.edu/ai-index',
    'UK AI Security Institute|https://www.aisi.gov.uk'
)

$Cats += New-Cat 'sci' 'Science & Research' '' @() @(
    'arXiv|https://arxiv.org',
    'bioRxiv|https://www.biorxiv.org',
    'PubMed|https://pubmed.ncbi.nlm.nih.gov',
    'Semantic Scholar|https://www.semanticscholar.org',
    'Google Scholar|https://scholar.google.com',
    'Google Dataset Search|https://datasetsearch.research.google.com',
    'Zenodo|https://zenodo.org',
    'Nature|https://www.nature.com',
    'Science|https://www.science.org',
    'Quanta Magazine|https://www.quantamagazine.org',
    'Scientific American|https://www.scientificamerican.com',
    'NASA|https://www.nasa.gov',
    'ESA|https://www.esa.int',
    'CERN|https://home.cern',
    'Wolfram MathWorld|https://mathworld.wolfram.com',
    'PhET Simulations|https://phet.colorado.edu',
    'Elicit (AI research assistant)|https://elicit.com',
    'Consensus (AI paper search)|https://consensus.app',
    'AlphaFold Protein Structure Database|https://alphafold.ebi.ac.uk',
    'Google DeepMind|https://deepmind.google',
    'Connected Papers|https://www.connectedpapers.com',
    'ResearchRabbit|https://www.researchrabbit.ai',
    'arXiv cs.LG (machine learning)|https://arxiv.org/list/cs.LG/recent'
)

$Cats += New-Cat 'health' 'Health & Wellness' '' @() @(
    'WHO|https://www.who.int',
    'CDC|https://www.cdc.gov',
    'NIH|https://www.nih.gov',
    'MedlinePlus|https://medlineplus.gov',
    'Mayo Clinic|https://www.mayoclinic.org',
    'Cleveland Clinic|https://my.clevelandclinic.org',
    'NHS|https://www.nhs.uk',
    'Cochrane|https://www.cochrane.org',
    'Examine.com|https://examine.com',
    'Drugs.com|https://www.drugs.com',
    'Healthline|https://www.healthline.com',
    'WebMD|https://www.webmd.com',
    'Headspace|https://www.headspace.com',
    'Calm|https://www.calm.com',
    '7 Cups (free emotional support)|https://www.7cups.com',
    'Find a Helpline (crisis lines worldwide)|https://findahelpline.com',
    'Ada (AI symptom checker)|https://ada.com',
    'OpenEvidence (medical literature AI)|https://www.openevidence.com',
    'Wysa (AI mental-health companion)|https://www.wysa.com'
)

$Cats += New-Cat 'harm' 'Harm Reduction & Drug Info' '18' @() @(
    'DanceSafe|https://dancesafe.org',
    'TripSit|https://tripsit.me',
    'PsychonautWiki|https://psychonautwiki.org',
    'Erowid|https://www.erowid.org',
    'Drug interaction checker (Drugs.com)|https://www.drugs.com/drug_interactions.html',
    'National Harm Reduction Coalition|https://harmreduction.org',
    'Never Use Alone (hotline)|https://neverusealone.com',
    'SAMHSA Find Help|https://www.samhsa.gov/find-help',
    'Talk to FRANK (UK)|https://www.talktofrank.com',
    'Find a Helpline|https://findahelpline.com'
)

$Cats += New-Cat 'ent' 'Entertainment & Streaming' '' @() @(
    'YouTube|https://www.youtube.com',
    'Netflix|https://www.netflix.com',
    'Prime Video|https://www.primevideo.com',
    'Disney+|https://www.disneyplus.com',
    'Tubi (free)|https://tubitv.com',
    'Pluto TV (free)|https://pluto.tv',
    'Twitch|https://www.twitch.tv',
    'Vimeo|https://vimeo.com',
    'TED|https://www.ted.com',
    'Crunchyroll|https://www.crunchyroll.com',
    'IMDb|https://www.imdb.com',
    'Rotten Tomatoes|https://www.rottentomatoes.com',
    'Letterboxd|https://letterboxd.com',
    'JustWatch (where to stream)|https://www.justwatch.com',
    'Internet Archive movies|https://archive.org/details/movies',
    'Goodreads|https://www.goodreads.com',
    'WEBTOON|https://www.webtoons.com',
    'Suno (AI music)|https://suno.com',
    'Udio (AI music)|https://www.udio.com',
    'Runway (AI video)|https://runwayml.com',
    'Pika (AI video)|https://pika.art',
    'Luma Dream Machine|https://lumalabs.ai',
    'Sora|https://sora.com',
    'Kling AI|https://klingai.com',
    'AI Dungeon (AI text adventures)|https://aidungeon.com'
)

$Cats += New-Cat 'music' 'Music & Audio' '' @() @(
    'Spotify|https://open.spotify.com',
    'YouTube Music|https://music.youtube.com',
    'Apple Music|https://music.apple.com',
    'SoundCloud|https://soundcloud.com',
    'Bandcamp|https://bandcamp.com',
    'Audius|https://audius.co',
    'Last.fm|https://www.last.fm',
    'Genius (lyrics)|https://genius.com',
    'MusicBrainz|https://musicbrainz.org',
    'Radio Garden|https://radio.garden',
    'Free Music Archive|https://freemusicarchive.org',
    'Jamendo|https://www.jamendo.com',
    'Internet Archive audio|https://archive.org/details/audio',
    'MuseScore|https://musescore.com',
    'Apple Podcasts|https://podcasts.apple.com',
    'Suno (AI music)|https://suno.com',
    'Udio (AI music)|https://www.udio.com',
    'ElevenLabs (AI voice)|https://elevenlabs.io',
    'Moises (AI stem splitter)|https://moises.ai',
    'LANDR (AI mastering)|https://www.landr.com',
    'Mubert (AI music)|https://mubert.com',
    'Soundraw (AI music)|https://soundraw.io',
    'AIVA (AI composer)|https://www.aiva.ai',
    'Magenta (Google music AI)|https://magenta.withgoogle.com',
    'Stable Audio|https://stableaudio.com'
)

$Cats += New-Cat 'game' 'Gaming' '' @('leereilly/games', 'hn:show:game') @(
    'Steam|https://store.steampowered.com',
    'Epic Games Store|https://store.epicgames.com',
    'GOG|https://www.gog.com',
    'itch.io|https://itch.io',
    'IGN|https://www.ign.com',
    'Metacritic|https://www.metacritic.com',
    'PCGamingWiki|https://www.pcgamingwiki.com',
    'HowLongToBeat|https://howlongtobeat.com',
    'SteamDB|https://steamdb.info',
    'Speedrun.com|https://www.speedrun.com',
    'Chess.com|https://www.chess.com',
    'Lichess|https://lichess.org',
    'Newgrounds|https://www.newgrounds.com',
    'Poki (browser games)|https://poki.com',
    'Roblox|https://www.roblox.com',
    'Minecraft|https://www.minecraft.net',
    'Discord|https://discord.com',
    'AI Dungeon (AI text adventures)|https://aidungeon.com',
    'Inworld (AI characters)|https://inworld.ai',
    'Convai (AI NPCs)|https://convai.com',
    'Scenario (AI game assets)|https://www.scenario.com',
    'Stockfish chess engine|https://stockfishchess.org',
    'Leela Chess Zero|https://lczero.org',
    'Quick, Draw! (Google AI game)|https://quickdraw.withgoogle.com',
    'Akinator|https://en.akinator.com',
    'Gandalf (prompt-injection game)|https://gandalf.lakera.ai'
)

$Cats += New-Cat 'social' 'Social & Communities' '' @() @(
    'Reddit|https://www.reddit.com',
    'X (Twitter)|https://x.com',
    'Facebook|https://www.facebook.com',
    'Instagram|https://www.instagram.com',
    'Threads|https://www.threads.net',
    'Bluesky|https://bsky.app',
    'Mastodon|https://joinmastodon.org',
    'Lemmy|https://join-lemmy.org',
    'Discord|https://discord.com',
    'Telegram Web|https://web.telegram.org',
    'WhatsApp Web|https://web.whatsapp.com',
    'Quora|https://www.quora.com',
    'Medium|https://medium.com',
    'Substack|https://substack.com',
    'Pinterest|https://www.pinterest.com',
    'Tumblr|https://www.tumblr.com',
    'Stack Exchange|https://stackexchange.com',
    'Meetup|https://www.meetup.com',
    'r/LocalLLaMA|https://www.reddit.com/r/LocalLLaMA/',
    'r/MachineLearning|https://www.reddit.com/r/MachineLearning/',
    'r/ChatGPT|https://www.reddit.com/r/ChatGPT/',
    'LessWrong|https://www.lesswrong.com',
    'Alignment Forum|https://www.alignmentforum.org',
    'Latent Space (AI engineers community)|https://www.latent.space',
    'Hugging Face forum|https://discuss.huggingface.co'
)

$Cats += New-Cat 'shop' 'Shopping & Deals' '' @() @(
    'Amazon|https://www.amazon.com',
    'eBay|https://www.ebay.com',
    'AliExpress|https://www.aliexpress.com',
    'Etsy|https://www.etsy.com',
    'Walmart|https://www.walmart.com',
    'Best Buy|https://www.bestbuy.com',
    'Newegg|https://www.newegg.com',
    'B&H Photo|https://www.bhphotovideo.com',
    'Google Shopping|https://shopping.google.com',
    'Slickdeals|https://slickdeals.net',
    'CamelCamelCamel (price history)|https://camelcamelcamel.com',
    'PCPartPicker|https://pcpartpicker.com',
    'ChatGPT (product research)|https://chatgpt.com',
    'Perplexity (compare products)|https://www.perplexity.ai'
)

$Cats += New-Cat 'travel' 'Travel & Maps' '' @() @(
    'Google Maps|https://maps.google.com',
    'OpenStreetMap|https://www.openstreetmap.org',
    'Google Flights|https://www.google.com/travel/flights',
    'Skyscanner|https://www.skyscanner.com',
    'Kayak|https://www.kayak.com',
    'Booking.com|https://www.booking.com',
    'Airbnb|https://www.airbnb.com',
    'Hostelworld|https://www.hostelworld.com',
    'Tripadvisor|https://www.tripadvisor.com',
    'Wikivoyage|https://www.wikivoyage.org',
    'Rome2Rio|https://www.rome2rio.com',
    'Lonely Planet|https://www.lonelyplanet.com',
    'Atlas Obscura|https://www.atlasobscura.com',
    'FlightAware|https://www.flightaware.com',
    'Windy (weather map)|https://www.windy.com',
    'timeanddate|https://www.timeanddate.com',
    'Layla (AI trip planner)|https://layla.ai',
    'Mindtrip (AI trip planner)|https://mindtrip.ai',
    'Wanderlog|https://wanderlog.com',
    'Roam Around (AI itineraries)|https://www.roamaround.io'
)

$Cats += New-Cat 'design' 'Design & Creative' '' @('gztchan/awesome-design', 'hn:show:design', 'gh:find:design resources') @(
    'Figma|https://www.figma.com',
    'Canva|https://www.canva.com',
    'Photopea (free image editor)|https://www.photopea.com',
    'Excalidraw|https://excalidraw.com',
    'Penpot|https://penpot.app',
    'Blender|https://www.blender.org',
    'Dribbble|https://dribbble.com',
    'Behance|https://www.behance.net',
    'ArtStation|https://www.artstation.com',
    'Awwwards|https://www.awwwards.com',
    'Unsplash|https://unsplash.com',
    'Pexels|https://www.pexels.com',
    'Pixabay|https://pixabay.com',
    'Google Fonts|https://fonts.google.com',
    'Coolors|https://coolors.co',
    'Adobe Color|https://color.adobe.com',
    'LottieFiles|https://lottiefiles.com',
    'Adobe Firefly|https://firefly.adobe.com',
    'Figma AI|https://www.figma.com/ai/',
    'Ideogram (AI images)|https://ideogram.ai',
    'Leonardo.Ai|https://leonardo.ai',
    'Recraft|https://www.recraft.ai',
    'Krea|https://www.krea.ai',
    'Google Stitch (AI UI design)|https://stitch.withgoogle.com',
    'Uizard|https://uizard.io',
    'Looka (AI logos)|https://looka.com',
    'Khroma (AI color palettes)|https://www.khroma.co',
    'v0 (AI UI generator)|https://v0.dev'
)

$Cats += New-Cat 'tools' 'Free Tools & Utilities' '' @('ripienaar/free-for-dev', 'hn:show:free', 'gh:find:free tools') @(
    'VirusTotal|https://www.virustotal.com',
    'Speedtest|https://www.speedtest.net',
    'Fast.com|https://fast.com',
    'Down For Everyone Or Just Me|https://downforeveryoneorjustme.com',
    'Wayback Machine|https://web.archive.org',
    'iLovePDF|https://www.ilovepdf.com',
    'Smallpdf|https://smallpdf.com',
    'TinyPNG|https://tinypng.com',
    'Squoosh (image compressor)|https://squoosh.app',
    'CloudConvert|https://cloudconvert.com',
    'DeepL Translate|https://www.deepl.com/translator',
    'Google Translate|https://translate.google.com',
    'Diffchecker|https://www.diffchecker.com',
    'WeTransfer|https://wetransfer.com',
    'Ninite (bulk app installer)|https://ninite.com',
    'Rufus (bootable USB)|https://rufus.ie',
    'Sysinternals|https://learn.microsoft.com/sysinternals/',
    'Hugging Face Spaces (free AI apps)|https://huggingface.co/spaces',
    'ChatPDF|https://www.chatpdf.com',
    'Upscayl (AI image upscaler)|https://upscayl.org',
    'remove.bg|https://www.remove.bg',
    'OpenAI Whisper (speech to text)|https://github.com/openai/whisper',
    'Otter.ai (AI transcription)|https://otter.ai',
    'Perplexity|https://www.perplexity.ai'
)

$Cats += New-Cat 'sports' 'Sports & Fitness' '' @() @(
    'ESPN|https://www.espn.com',
    'BBC Sport|https://www.bbc.com/sport',
    'ESPNcricinfo|https://www.espncricinfo.com',
    'Cricbuzz|https://www.cricbuzz.com',
    'FIFA|https://www.fifa.com',
    'UEFA|https://www.uefa.com',
    'NBA|https://www.nba.com',
    'Formula 1|https://www.formula1.com',
    'Olympics|https://olympics.com',
    'Sofascore|https://www.sofascore.com',
    'Transfermarkt|https://www.transfermarkt.com',
    'Flashscore|https://www.flashscore.com',
    'Strava|https://www.strava.com',
    'DAREBEE (free workouts)|https://darebee.com',
    'Fitbod (AI workout planner)|https://fitbod.me',
    'Freeletics (AI coach)|https://www.freeletics.com',
    'The Analyst by Opta (AI predictions)|https://theanalyst.com'
)

$Cats += New-Cat 'faith' 'Religion & Philosophy' '' @() @(
    'Stanford Encyclopedia of Philosophy|https://plato.stanford.edu',
    'Internet Encyclopedia of Philosophy|https://iep.utm.edu',
    'Bible Gateway|https://www.biblegateway.com',
    'Quran.com|https://quran.com',
    'Sefaria (Jewish texts)|https://www.sefaria.org',
    'Access to Insight (Buddhism)|https://www.accesstoinsight.org',
    'Sacred Texts Archive|https://sacred-texts.com',
    'Bhagavad Gita|https://www.holy-bhagavad-gita.org',
    'Pew Research: Religion|https://www.pewresearch.org/religion/',
    'Stanford HAI (AI and society)|https://hai.stanford.edu',
    'Ethics of AI (Stanford Encyclopedia)|https://plato.stanford.edu/entries/ethics-ai/',
    'Rome Call for AI Ethics|https://www.romecall.org',
    'Future of Life Institute|https://futureoflife.org',
    'Center for AI Safety|https://safe.ai'
)

$Cats += New-Cat 'kids' 'Kids & Family' '' @() @(
    'PBS Kids|https://pbskids.org',
    'Scratch (learn coding)|https://scratch.mit.edu',
    'Code.org|https://code.org',
    'National Geographic Kids|https://kids.nationalgeographic.com',
    'Khan Academy Kids|https://learn.khanacademykids.org',
    'BrainPOP|https://www.brainpop.com',
    'Starfall|https://www.starfall.com',
    'Funbrain|https://www.funbrain.com',
    'Common Sense Media (for parents)|https://www.commonsensemedia.org',
    'Teachable Machine (Google)|https://teachablemachine.withgoogle.com',
    'Quick, Draw!|https://quickdraw.withgoogle.com',
    'AI for Oceans (Code.org)|https://code.org/oceans',
    'Day of AI (MIT)|https://www.dayofai.org',
    'Machine Learning for Kids|https://machinelearningforkids.co.uk',
    'Experiments with Google|https://experiments.withgoogle.com'
)

$Cats += New-Cat 'adult' 'Adult (18+)' '18' @() @(
    'Planned Parenthood (sexual health)|https://www.plannedparenthood.org',
    'Scarleteen (sex education)|https://www.scarleteen.com',
    'The Kinsey Institute|https://kinseyinstitute.org',
    'WHO: sexual health|https://www.who.int/health-topics/sexual-health',
    'NHS: sexual health|https://www.nhs.uk/live-well/sexual-health/',
    'American Sexual Health Association|https://www.ashasexualhealth.org'
)

# ---------------- screens ----------------
function Show-Header([string]$title, [string]$sub) {
    Clear-Host
    Write-Host ''
    Write-Host '  ==============================================================' -ForegroundColor DarkCyan
    Write-Host ('   SITE HUB  >  ' + $title) -ForegroundColor Cyan
    Write-Host '  ==============================================================' -ForegroundColor DarkCyan
    if ($sub) { Write-Host ('   ' + $sub) -ForegroundColor DarkGray }
}

# ---------------- bookmark import (.json .md .html .db) ----------------
# Reads a bookmarks file on YOUR PC (browser export as HTML or JSON, a SQLite .db, or a Markdown outline with
# # headings = folders and "- [title](url)" lines) and writes custom\<key>.import.txt,
# keeping the folder structure. For the adult category it skips folders and links that point
# to leaked/non-consensual material, fakes, animal/shock content, age-ambiguous themes,
# piracy and nudifier tools. A list of skipped folders is saved next to the import.
$ImportSkipFolder = [regex]'(?i)(leak|fakes?\b|animal|shock|age-?gap|young adult|torrent)'
$ImportSkipLink   = [regex]'(?i)(undress|nudif|deepfake|deepnude|fake ?nudes?|leaked|upskirt|voyeur|hidden ?cam|spy ?cam|keygen|warez|nulled|\bcrack(ed)?\b|torrent)'
$MdItem           = [regex]'^\s*[-*+]\s+\[(.*)\]\((https?://\S+?)\)\s*$'

function Get-Raw($o, [string]$name) {
    if ($o -is [System.Collections.IDictionary]) {
        if ($o.Contains($name)) { return $o[$name] }
        return $null
    }
    $p = $o.PSObject.Properties[$name]
    if ($null -ne $p) { return $p.Value }
    return $null
}

function Format-FolderName([string]$s) {
    $s = $s -replace '[>\[\]|]', ' '
    $s = $s -replace '\s+', ' '
    $s = $s.Trim()
    if ($s -eq '') { $s = 'Folder' }
    if ($s.Length -gt 60) { $s = $s.Substring(0, 57) + '...' }
    return $s
}

function Walk-BookmarkNode($node, [string[]]$trail, $out) {
    foreach ($c in @(Get-Raw $node 'children')) {
        if ($null -eq $c -or $c -is [string] -or $c -is [ValueType]) { continue }
        $kids = Get-Raw $c 'children'
        $url  = Get-Prop $c @('url')
        if ($null -ne $kids -and -not $url) {
            $fname = Get-Prop $c @('name', 'title')
            if (-not $fname) { $fname = 'Folder' }
            Walk-BookmarkNode $c ($trail + (Format-FolderName $fname)) $out
        } elseif ($url -and $url -match '^https?://') {
            $t = Get-Prop $c @('title', 'name')
            [void]$out.Add(@{ Path = ($trail -join '>'); Name = [string]$t; Url = $url })
        }
    }
}

function Read-MdBookmarks([string]$path, $out) {
    $trail = New-Object System.Collections.ArrayList
    foreach ($ln in [IO.File]::ReadAllLines($path)) {
        if ($ln -match '^(#{1,6})\s+(.+?)\s*$') {
            $lvl = $Matches[1].Length
            $txt = $Matches[2] -replace '\s*\(\d+\)\s*$', ''
            if ($lvl -eq 1) { continue }
            $depth = $lvl - 2
            while ($trail.Count -gt $depth) { $trail.RemoveAt($trail.Count - 1) }
            while ($trail.Count -lt $depth) { [void]$trail.Add('Folder') }
            [void]$trail.Add((Format-FolderName $txt))
            continue
        }
        $m = $MdItem.Match($ln)
        if ($m.Success) { [void]$out.Add(@{ Path = ($trail -join '>'); Name = ($m.Groups[1].Value -replace '\\(.)', '$1'); Url = $m.Groups[2].Value }) }
    }
}

# Netscape bookmark HTML (Chrome / Edge / Firefox "Export bookmarks")
$HtmlTok = [regex]'(?is)<DT>\s*<H3[^>]*>(.*?)</H3>|<DL[^>]*>|</DL>|<DT>\s*<A\s[^>]*?HREF\s*=\s*"([^"]*)"[^>]*>(.*?)</A>'

function Read-HtmlBookmarks([string]$path, $out) {
    $doc     = [IO.File]::ReadAllText($path)
    $trail   = New-Object System.Collections.ArrayList
    $pending = $null
    foreach ($m in $HtmlTok.Matches($doc)) {
        if ($m.Groups[1].Success) {
            $raw = [Net.WebUtility]::HtmlDecode([regex]::Replace($m.Groups[1].Value, '<[^>]+>', ''))
            $pending = Format-FolderName ($raw -replace '\s*\(\d+\)\s*$', '')
        } elseif ($m.Groups[2].Success) {
            $href  = [Net.WebUtility]::HtmlDecode($m.Groups[2].Value)
            $title = [Net.WebUtility]::HtmlDecode([regex]::Replace($m.Groups[3].Value, '<[^>]+>', ''))
            if ($href -match '^https?://') {
                [void]$out.Add(@{ Path = (@($trail | Where-Object { $_ }) -join '>'); Name = [string]$title; Url = $href })
            }
        } elseif ($m.Value -match '^</DL') {
            if ($trail.Count -gt 0) { $trail.RemoveAt($trail.Count - 1) }
        } else {
            [void]$trail.Add($pending)
            $pending = $null
        }
    }
}

# Tiny read-only SQLite reader. Uses winsqlite3.dll, the SQLite that is part of Windows 10/11.
$SqliteCs = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class SiteHubSqlite {
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int nByte, out IntPtr stmt, IntPtr tail);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_step(IntPtr stmt);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_column_count(IntPtr stmt);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr sqlite3_column_text(IntPtr stmt, int col);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_column_bytes(IntPtr stmt, int col);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_finalize(IntPtr stmt);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_close(IntPtr db);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr sqlite3_errmsg(IntPtr db);

    static byte[] Z(string s) { return Encoding.UTF8.GetBytes(s + "\0"); }

    public static List<string[]> Query(string path, string sql) {
        IntPtr db;
        int rc = sqlite3_open_v2(Z(path), out db, 1, IntPtr.Zero);
        if (rc != 0) {
            string why = (db == IntPtr.Zero) ? "code " + rc : Marshal.PtrToStringAnsi(sqlite3_errmsg(db));
            if (db != IntPtr.Zero) sqlite3_close(db);
            throw new Exception("Cannot open database: " + why);
        }
        try {
            IntPtr st;
            rc = sqlite3_prepare_v2(db, Z(sql), -1, out st, IntPtr.Zero);
            if (rc != 0) throw new Exception("SQLite: " + Marshal.PtrToStringAnsi(sqlite3_errmsg(db)));
            try {
                List<string[]> rows = new List<string[]>();
                int n = sqlite3_column_count(st);
                while (sqlite3_step(st) == 100) {
                    string[] row = new string[n];
                    for (int i = 0; i < n; i++) {
                        IntPtr p = sqlite3_column_text(st, i);
                        int len = sqlite3_column_bytes(st, i);
                        if (p == IntPtr.Zero || len <= 0) { row[i] = ""; continue; }
                        byte[] buf = new byte[len];
                        Marshal.Copy(p, buf, 0, len);
                        row[i] = Encoding.UTF8.GetString(buf);
                    }
                    rows.Add(row);
                }
                return rows;
            } finally {
                sqlite3_finalize(st);
            }
        } finally {
            sqlite3_close(db);
        }
    }
}
'@

function Read-SqliteBookmarks([string]$path, $out) {
    if (-not (Test-Path -LiteralPath (Join-Path $env:windir 'System32\winsqlite3.dll'))) {
        throw 'This PC has no winsqlite3.dll (needs Windows 10 or later). Use the .html, .md or .json export instead.'
    }
    if (-not ('SiteHubSqlite' -as [type])) { Add-Type -TypeDefinition $SqliteCs -Language CSharp }
    $tables = @([SiteHubSqlite]::Query($path, "SELECT name FROM sqlite_master WHERE type='table'") | ForEach-Object { $_[0] })
    if (($tables -notcontains 'bookmarks') -or ($tables -notcontains 'folders')) {
        throw 'Unsupported database layout (needs tables "folders" and "bookmarks"). Use the .html, .md or .json export instead.'
    }
    $rows = [SiteHubSqlite]::Query($path, 'SELECT f.path, b.title, b.url FROM bookmarks b JOIN folders f ON f.id = b.folder_id ORDER BY f.id, b.position')
    foreach ($r in $rows) {
        $segs = @($r[0] -split ' > ' | ForEach-Object { Format-FolderName $_ })
        [void]$out.Add(@{ Path = ($segs -join '>'); Name = [string]$r[1]; Url = [string]$r[2] })
    }
}

function Import-Bookmarks([string]$src, [string]$key) {
    $entries = New-Object System.Collections.ArrayList
    $ext = [IO.Path]::GetExtension($src).ToLowerInvariant()
    if ($ext -eq '.json') {
        $data = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($src))
        if ($null -eq $data) { throw 'Could not read that JSON file.' }
        if ($data -is [System.Collections.IList]) { $data = [pscustomobject]@{ children = $data } }
        $roots = Get-Raw $data 'roots'
        if ($null -ne $roots) {
            foreach ($rv in @(Get-Children $roots)) {
                if ($null -ne $rv -and -not ($rv -is [string]) -and -not ($rv -is [ValueType])) { Walk-BookmarkNode $rv @() $entries }
            }
        } else {
            Walk-BookmarkNode $data @() $entries
        }
    } elseif ($ext -eq '.md' -or $ext -eq '.markdown' -or $ext -eq '.txt') {
        Read-MdBookmarks $src $entries
    } elseif ($ext -eq '.html' -or $ext -eq '.htm') {
        Read-HtmlBookmarks $src $entries
    } elseif ($ext -eq '.db' -or $ext -eq '.sqlite' -or $ext -eq '.sqlite3') {
        Read-SqliteBookmarks $src $entries
    } else {
        throw 'Use a .json, .md, .html or .db bookmarks file.'
    }

    $strict = ($key -eq 'adult')
    $groups = [ordered]@{}
    $seen   = @{}
    $skipF  = @{}
    $skipL  = 0
    $kept   = 0
    foreach ($e in $entries) {
        $path = [string]$e.Path
        if ($strict -and $ImportSkipFolder.IsMatch($path)) { $skipF[$path] = $true; continue }
        $url  = ([string]$e.Url).Trim()
        $name = Format-Name ([string]$e.Name)
        $text = $name + ' ' + $url
        if ($strict) { $bad = $ImportSkipLink.IsMatch($text) } else { $bad = Test-Blocked $text $true }
        if ($bad) { $skipL++; continue }
        $k = Get-NormUrl $url
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        if ($name -eq '') { $name = Get-HostName $url }
        if (-not $groups.Contains($path)) { $groups[$path] = New-Object System.Collections.ArrayList }
        [void]$groups[$path].Add($name + '|' + $url)
        $kept++
    }
    if ($kept -eq 0) { throw 'No importable links found in that file.' }

    $lines = New-Object System.Collections.ArrayList
    foreach ($g in $groups.Keys) {
        if ($g -eq '') { [void]$lines.Add('[/]') } else { [void]$lines.Add('[' + ($g -replace '>', ' > ') + ']') }
        foreach ($x in $groups[$g]) { [void]$lines.Add($x) }
    }
    Set-Content -LiteralPath (Join-Path $CustomDir ($key + '.import.txt')) -Value @($lines) -Encoding UTF8

    $logFile = Join-Path $CustomDir ($key + '.import.skipped.txt')
    if ($skipF.Count -gt 0) {
        $log = @(foreach ($f in $skipF.Keys) { 'folder skipped: ' + ($f -replace '>', ' > ') })
        Set-Content -LiteralPath $logFile -Value $log -Encoding UTF8
    } else {
        Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    }
    return @{ Kept = $kept; Folders = $groups.Count; SkippedFolders = $skipF.Count; SkippedLinks = $skipL; Strict = $strict }
}

# Press I inside a category: drag a bookmarks file into the window, press Enter.
function Import-BookmarksPrompt([string]$key) {
    Write-Host ''
    Write-Host '   Import a bookmarks file (.json, .md, .html or .db) into this category.' -ForegroundColor Gray
    Write-Host '   Drag the file into this window (or paste its path), then press Enter.' -ForegroundColor Gray
    $p = ([string](Read-Host '   File')).Trim().Trim('"').Trim("'")
    if ($p -eq '') { return @{ Ok = $false; Msg = 'Import cancelled.' } }
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ Ok = $false; Msg = ('File not found: ' + $p) } }
    try {
        $r = Import-Bookmarks $p $key
    } catch {
        return @{ Ok = $false; Msg = ('Import failed: ' + $_.Exception.Message) }
    }
    $m = ('Imported {0} links in {1} folders.' -f $r.Kept, $r.Folders)
    if ($r.SkippedFolders -gt 0 -or $r.SkippedLinks -gt 0) {
        if ($r.Strict) {
            $m = $m + (' Left out {0} folder(s) and {1} link(s): leaks, fakes, animal/shock, age-gap, piracy, nudifier tools.' -f $r.SkippedFolders, $r.SkippedLinks)
        } else {
            $m = $m + (' Left out {0} link(s) that matched the content filter.' -f $r.SkippedLinks)
        }
    }
    return @{ Ok = $true; Msg = $m }
}

# Press A inside a category: paste links (one per line, "Name|https://x" or just "x.com"),
# empty line to finish. They are saved to custom\<key>.txt and show at the top of the category.
function Add-CustomLinks([string]$key, [string]$path = '') {
    Write-Host ''
    Write-Host '   Paste links, one per line:   https://site.com   or   Name|https://site.com' -ForegroundColor Gray
    Write-Host '   Press Enter on an empty line when done.' -ForegroundColor Gray
    $file  = Join-Path $CustomDir ($key + '.txt')
    $added = 0
    $wroteHeader = $false
    while ($true) {
        $ln = ([string](Read-Host '   +')).Trim()
        if ($ln -eq '') { break }
        $name = ''
        $url  = $ln
        $i = $ln.IndexOf('|')
        if ($i -gt 0) {
            $name = $ln.Substring(0, $i).Trim()
            $url  = $ln.Substring($i + 1).Trim()
        }
        if ($url -notmatch '^https?://') { $url = 'https://' + $url }
        if ($url -notmatch '^https?://[^\s|]+\.[^\s|]+$') {
            Write-Host '     skipped (not a valid address)' -ForegroundColor DarkYellow
            continue
        }
        if ($name -eq '') { $name = (Get-HostName $url) -replace '^www\.', '' }
        $name = $name -replace '[|\r\n\t]', ' '
        if (-not $wroteHeader) {
            $hd = '[/]'
            if ($path -ne '') { $hd = '[' + ($path -replace '>', ' > ') + ']' }
            Add-Content -LiteralPath $file -Value $hd -Encoding UTF8
            $wroteHeader = $true
        }
        Add-Content -LiteralPath $file -Value ($name + '|' + $url) -Encoding UTF8
        $added++
    }
    return $added
}

# Reads one command. Arrow keys change pages instantly (Left/Right, PgUp/PgDn, Home/End);
# anything else is typed text, submitted with Enter (Backspace edits, Esc clears).
# If the console cannot deliver key presses it falls back to Read-Host (then n / p page).
function Read-Command([string]$prompt) {
    Write-Host $prompt -NoNewline
    if ($global:NoKeys) { return @{ Kind = 'text'; Text = [string](Read-Host) } }
    $buf = ''
    while ($true) {
        $k = $null
        try {
            $k = [Console]::ReadKey($true)
        } catch {
            $global:NoKeys = $true
            return @{ Kind = 'text'; Text = [string](Read-Host) }
        }
        $key = $k.Key
        if ($key -eq [ConsoleKey]::Enter) { Write-Host ''; return @{ Kind = 'text'; Text = $buf } }
        if ($key -eq [ConsoleKey]::LeftArrow -or $key -eq [ConsoleKey]::PageUp)    { return @{ Kind = 'prev'; Text = '' } }
        if ($key -eq [ConsoleKey]::RightArrow -or $key -eq [ConsoleKey]::PageDown) { return @{ Kind = 'next'; Text = '' } }
        if ($key -eq [ConsoleKey]::Home) { return @{ Kind = 'first'; Text = '' } }
        if ($key -eq [ConsoleKey]::End)  { return @{ Kind = 'last'; Text = '' } }
        if ($key -eq [ConsoleKey]::Escape) {
            if ($buf.Length -gt 0) { Write-Host (("`b `b") * $buf.Length) -NoNewline; $buf = '' }
            continue
        }
        if ($key -eq [ConsoleKey]::Backspace) {
            if ($buf.Length -gt 0) { $buf = $buf.Substring(0, $buf.Length - 1); Write-Host "`b `b" -NoNewline }
            continue
        }
        $code = [int][char]$k.KeyChar
        if ($code -ge 32 -and $code -ne 127) { $buf += [string]$k.KeyChar; Write-Host ([string]$k.KeyChar) -NoNewline }
    }
}

# Subfolders: items carry a Sub path like "Tubes>Amateur". Returns the folders directly below
# $path (with link counts) and the links that sit exactly at $path.
function Get-FolderView($all, [string]$path) {
    $prefix = ''
    if ($path -ne '') { $prefix = $path + '>' }
    $here   = New-Object System.Collections.ArrayList
    $order  = New-Object System.Collections.ArrayList
    $counts = @{}
    foreach ($it in $all) {
        $sp = [string]$it.Sub
        if ($sp -eq $path) { [void]$here.Add($it); continue }
        if ($sp -eq '') { continue }
        if ($prefix -ne '' -and -not $sp.StartsWith($prefix, [StringComparison]::Ordinal)) { continue }
        $first = $sp.Substring($prefix.Length).Split('>')[0]
        if (-not $counts.ContainsKey($first)) { $counts[$first] = 0; [void]$order.Add($first) }
        $counts[$first]++
    }
    $folders = New-Object System.Collections.ArrayList
    foreach ($f in $order) {
        $child = $f
        if ($path -ne '') { $child = $path + '>' + $f }
        [void]$folders.Add([pscustomobject]@{ IsFolder = $true; Name = $f; Path = $child; Count = $counts[$f]; Url = ''; Site = ''; Cat = ''; Sub = $path; IsNew = $false })
    }
    return @{ Folders = @($folders); Here = @($here) }
}

function Show-List([string]$title, $links, [string]$status, [bool]$canRefresh, [bool]$showCat, [string]$hint, [string]$addKey = '', [bool]$useFolders = $false) {
    $all    = @($links)
    $page   = 0
    $filter = ''
    $path   = ''
    $msg    = ''
    if ($global:Flash) { $msg = $global:Flash; $global:Flash = '' }
    $useF = $false
    if ($useFolders -and @($all | Where-Object { $_.Sub }).Count -gt 0) { $useF = $true }
    while ($true) {
        $nFold = 0
        if ($filter -ne '') {
            $view = @($all | Where-Object { ($_.Name + ' ' + $_.Url + ' ' + $_.Sub).IndexOf($filter, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
        } elseif ($useF) {
            $fv = Get-FolderView $all $path
            $view = @()
            $view += $fv.Folders
            $view += $fv.Here
            $nFold = @($fv.Folders).Count
        } else {
            $view = $all
        }
        $total = $view.Count
        $pages = [int][math]::Max(1.0, [math]::Ceiling([double]$total / $PageSize))
        if ($page -ge $pages) { $page = $pages - 1 }
        if ($page -lt 0) { $page = 0 }

        $crumb = $title
        if ($path -ne '') { $crumb = $title + '  >  ' + ($path -replace '>', '  >  ') }
        $sub = $status
        if ($filter -ne '') { $sub = $sub + '   |   filter: ' + $filter }
        Show-Header $crumb $sub
        if ($hint) { Write-Host ('   ' + $hint) -ForegroundColor Yellow }
        Write-Host ''

        $start = $page * $PageSize
        $end   = [math]::Min($start + $PageSize, $total) - 1
        for ($i = $start; $i -le $end; $i++) {
            $l = $view[$i]
            if ($l.IsFolder) {
                $fn = '[+] ' + [string]$l.Name
                if ($fn.Length -gt 40) { $fn = $fn.Substring(0, 37) + '...' }
                Write-Host ('  {0,3}. ' -f ($i + 1)) -NoNewline -ForegroundColor Yellow
                Write-Host ('{0,-41}' -f $fn) -NoNewline -ForegroundColor Cyan
                Write-Host ('(' + $l.Count + ' links)') -ForegroundColor DarkGray
                continue
            }
            $nm = [string]$l.Name
            if ($showCat) { $nm = '[' + $l.Cat + '] ' + $nm }
            if ($nm.Length -gt 40) { $nm = $nm.Substring(0, 37) + '...' }
            $st = [string]$l.Site
            if ($st.Length -gt 26) { $st = $st.Substring(0, 23) + '...' }
            Write-Host ('  {0,3}. ' -f ($i + 1)) -NoNewline -ForegroundColor Yellow
            Write-Host ('{0,-41}' -f $nm) -NoNewline -ForegroundColor White
            Write-Host $st -NoNewline -ForegroundColor DarkGray
            if ($l.IsNew) { Write-Host '  NEW' -ForegroundColor Green } else { Write-Host '' }
        }
        if ($total -eq 0) { Write-Host '   (nothing to show)' -ForegroundColor DarkGray }
        Write-Host ''
        $cnt = [string]$total + ' links'
        if ($nFold -gt 0) { $cnt = [string]$nFold + ' folders, ' + [string]($total - $nFold) + ' links' }
        $pg = ('Page {0}/{1}' -f ($page + 1), $pages)
        if (-not $global:NoKeys) { $pg = '<- ' + $pg + ' ->' }
        Write-Host ('   ' + $pg + '   -   ' + $cnt) -ForegroundColor DarkCyan
        $openHint = '3 = open'
        if ($useF) { $openHint = '3 = open/enter' }
        $navHint = 'Left / Right arrow = change page'
        if ($global:NoKeys) { $navHint = 'n / p = next / prev page' }
        Write-Host ('   ' + $openHint + '   2,5,9 / 4-8 = several   ' + $navHint) -ForegroundColor Gray
        $line2 = '   word = filter   / = clear filter   0 = back'
        if ($canRefresh) { $line2 = $line2 + '   r = refresh' }
        Write-Host $line2 -ForegroundColor Gray
        if ($addKey -ne '') { Write-Host '   a = add links   i = import a bookmarks file (.json .md .html .db)' -ForegroundColor Gray }
        if ($msg) { Write-Host ('   ' + $msg) -ForegroundColor Green; $msg = '' }

        $cmd = Read-Command '  > '
        if ($cmd.Kind -eq 'next')  { if ($page -lt $pages - 1) { $page++ } else { $page = 0 }; continue }
        if ($cmd.Kind -eq 'prev')  { if ($page -gt 0) { $page-- } else { $page = $pages - 1 }; continue }
        if ($cmd.Kind -eq 'first') { $page = 0; continue }
        if ($cmd.Kind -eq 'last')  { $page = $pages - 1; continue }
        $in = ([string]$cmd.Text).Trim()
        if ($in -eq '' -or ($global:NoKeys -and $in -match '^(n|next)$')) { if ($page -lt $pages - 1) { $page++ } else { $page = 0 }; continue }
        if ($global:NoKeys -and $in -match '^(p|prev)$') { if ($page -gt 0) { $page-- } else { $page = $pages - 1 }; continue }
        if ($in -match '^(b|back|q|quit|0)$') {
            if ($filter -ne '') { $filter = ''; $page = 0; continue }
            if ($useF -and $path -ne '') {
                $cut = $path.LastIndexOf('>')
                if ($cut -ge 0) { $path = $path.Substring(0, $cut) } else { $path = '' }
                $page = 0
                continue
            }
            return
        }
        if ($in -match '^(r|refresh)$') {
            if ($canRefresh) { $global:Act = 'refresh'; return }
            $msg = 'Refresh works inside a category.'
            continue
        }
        if ($addKey -ne '' -and $in -match '^(a|add)$') {
            $added = Add-CustomLinks $addKey $path
            if ($added -gt 0) { $global:Flash = ('Added ' + $added + ' link(s).'); $global:Act = 'reload'; return }
            $msg = 'Nothing added.'
            continue
        }
        if ($addKey -ne '' -and $in -match '^(i|import)$') {
            $r = Import-BookmarksPrompt $addKey
            if ($r.Ok) { $global:Flash = $r.Msg; $global:Act = 'reload'; return }
            $msg = $r.Msg
            continue
        }
        if ($in.StartsWith('/')) { $filter = $in.Substring(1).Trim(); $page = 0; continue }

        $sel = @(ConvertFrom-Selection $in $total)
        if ($sel.Count -eq 0) {
            if ($in -match '^[\d,\s-]+$') { $msg = 'That number is out of range.' } else { $filter = $in; $page = 0 }
            continue
        }
        $firstItem = $view[$sel[0] - 1]
        if ($firstItem.IsFolder) { $path = [string]$firstItem.Path; $page = 0; continue }

        $opened   = 0
        $names    = @()
        $problems = @()
        $count    = [math]::Min($sel.Count, 10)
        for ($j = 0; $j -lt $count; $j++) {
            $target = $view[$sel[$j] - 1]
            if ($target.IsFolder) { continue }
            $res = Open-Link $target.Url
            if ($res) { $problems += $res } else { $opened++; $names += $target.Name }
            if ($count -gt 1) { Start-Sleep -Milliseconds 400 }
        }
        $msg = 'Opened ' + $opened + ' link(s)'
        if ($names.Count -gt 0) { $msg = $msg + ': ' + (($names | Select-Object -First 3) -join ', ') }
        if ($sel.Count -gt 10) { $msg = $msg + '  (10 at a time max)' }
        if ($problems.Count -gt 0) { $msg = $msg + '   ' + ($problems -join '  |  ') }
    }
}

function Open-Category($cat) {
    if ($cat.Gate -eq '18' -and -not $global:AgeOk) {
        Show-Header $cat.Title ''
        Write-Host ''
        Write-Host '   This category is for adults only (18+).' -ForegroundColor Yellow
        $a = (Read-Host '   Are you at least 18, or of legal age where you live? [y/N]').Trim()
        if ($a -notmatch '^(y|yes)$') { return }
        $global:AgeOk = $true
    }
    $mode = 'auto'
    while ($true) {
        $global:Quiet = $false
        Show-Header $cat.Title 'Loading...'
        $res = $null
        try {
            $res = Get-CategoryLinks $cat $mode
        } catch {
            Write-ErrorLog $_
            Write-Host ('   Could not load this category: ' + $_.Exception.Message) -ForegroundColor Red
            [void](Read-Host '   Press Enter to go back')
            return
        }
        $hint = ''
        if ($cat.Gate -eq 'tor')  { $hint = '.onion links open only in Tor Browser (found automatically if installed).' }
        if ($cat.Key -eq 'adult') { $hint = 'Folders open by number. A = add links, I = import a bookmarks file.' }
        $global:Act = ''
        Show-List $cat.Title $res.Links $res.Status $true $false $hint $cat.Key $true
        if ($global:Act -eq 'refresh') { $mode = 'force'; continue }
        if ($global:Act -eq 'reload')  { $mode = 'auto'; continue }
        return
    }
}

function Search-All([string]$q) {
    $hits = New-Object System.Collections.ArrayList
    foreach ($c in $Cats) {
        if ($c.Gate -eq '18' -and -not $global:AgeOk) { continue }
        $res = Get-CategoryLinks $c 'cache'
        foreach ($l in $res.Links) {
            $hay = $l.Name + ' ' + $l.Url + ' ' + $c.Title + ' ' + $l.Sub
            if ($hay.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0) { [void]$hits.Add($l) }
        }
    }
    return $hits
}

function Show-New {
    $items = New-Object System.Collections.ArrayList
    foreach ($c in $Cats) {
        if ($c.Gate -eq '18' -and -not $global:AgeOk) { continue }
        $res = Get-CategoryLinks $c 'cache'
        foreach ($l in $res.Links) { if ($l.IsNew) { [void]$items.Add($l) } }
    }
    $hint = ''
    if ($items.Count -eq 0) { $hint = 'Nothing new yet. Lists refresh daily - press R on the main menu to refresh now.' }
    Show-List ('What is new (last ' + $NewDays + ' days)') @($items) 'New links the daily update found, across every category.' $false $true $hint
}

# ---------------- updating, scheduling, main menu ----------------
function Write-ErrorLog($err) {
    try { Add-Content -LiteralPath (Join-Path $CacheDir 'error.log') -Value ((Get-Date).ToString('s') + '  ' + ($err | Out-String)) } catch {}
}

function Get-LastUpdate {
    $f = Join-Path $CacheDir '_last-update.txt'
    if (Test-Path -LiteralPath $f) { return [string](Get-Content -LiteralPath $f -TotalCount 1) }
    return 'never (press R)'
}

# mode 'auto' = only stale lists | 'force' = everything. onlyCached = skip categories you never opened.
function Update-All([string]$mode, [bool]$quiet, [bool]$onlyCached) {
    $global:Quiet = $quiet
    $todo = New-Object System.Collections.ArrayList
    foreach ($c in $Cats) {
        if ($c.Gate -eq '18' -and -not $global:AgeOk) { continue }
        if (@(Get-Sources $c).Count -eq 0) { continue }
        if ($onlyCached) {
            $cp = Join-Path $CacheDir ($c.Key + '.txt')
            if (-not (Test-Path -LiteralPath $cp)) { continue }
            if (((Get-Date) - (Get-Item -LiteralPath $cp).LastWriteTime).TotalHours -lt $TtlHours) { continue }
        }
        [void]$todo.Add($c)
    }
    if ($todo.Count -eq 0) { $global:Quiet = $false; return $null }

    if (-not $quiet) {
        Show-Header 'Updating lists' 'Pulling live sources and looking for new sites (Ctrl+C to stop)...'
        Write-Host ''
    }
    $i = 0
    $totalNew = 0
    foreach ($c in $todo) {
        $i++
        if (-not $quiet) { Write-Host ('  [{0}/{1}] {2}' -f $i, $todo.Count, $c.Title) -ForegroundColor Cyan }
        try {
            $res = Get-CategoryLinks $c $mode
            $nn = @($res.Links | Where-Object { $_.IsNew }).Count
            $totalNew += $nn
            if (-not $quiet) { Write-Host ('      ' + $res.Links.Count + ' links - ' + $res.Status) -ForegroundColor Green }
        } catch {
            Write-ErrorLog $_
            if (-not $quiet) { Write-Host ('      failed: ' + $_.Exception.Message) -ForegroundColor Red }
        }
    }
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm', $Inv)
    try {
        Set-Content -LiteralPath (Join-Path $CacheDir '_last-update.txt') -Value $stamp -Encoding ASCII
        Add-Content -LiteralPath (Join-Path $CacheDir 'update.log') -Value ($stamp + '  refreshed ' + $todo.Count + ' list(s), ' + $totalNew + ' new link(s)')
    } catch {}
    $global:Quiet = $false
    if (-not $quiet -and -not $onlyCached) { Write-Host ''; [void](Read-Host '  Done. Press Enter') }
    return @{ Cats = $todo.Count; New = $totalNew }
}

function Clear-Cache {
    Get-ChildItem -LiteralPath $CacheDir -Filter '*.txt' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
}

function Test-DailyTask {
    try { return ($null -ne (Get-ScheduledTask -TaskName 'SiteHub Daily Update' -ErrorAction Stop)) } catch { return $false }
}

# Creates (or removes) a Windows scheduled task that runs "SiteHub.bat update" every day.
function Set-DailyTask {
    Show-Header 'Daily auto-update' ''
    Write-Host ''
    if (Test-DailyTask) {
        $a = (Read-Host '   Daily update is ON. Turn it OFF? [y/N]').Trim()
        if ($a -match '^(y|yes)$') {
            try {
                Unregister-ScheduledTask -TaskName 'SiteHub Daily Update' -Confirm:$false -ErrorAction Stop
                return 'Daily auto-update turned off.'
            } catch { return ('Could not remove the task: ' + $_.Exception.Message) }
        }
        return ''
    }
    Write-Host '   This creates a Windows scheduled task that refreshes every list once a day.' -ForegroundColor Gray
    Write-Host '   It runs minimized and catches up if the PC was off at that time.' -ForegroundColor Gray
    $t = (Read-Host '   Time of day, 24h format [09:00]').Trim()
    if ($t -eq '') { $t = '09:00' }
    $at = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($t, 'H:mm', $Inv, [Globalization.DateTimeStyles]::None, [ref]$at)) {
        return 'Time not understood - use HH:mm, for example 09:00.'
    }
    try {
        $arg = '/c start "" /min "' + $env:SH_FILE + '" update'
        $act = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument $arg
        $trg = New-ScheduledTaskTrigger -Daily -At ([datetime]::Today.Add($at.TimeOfDay))
        $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        [void](Register-ScheduledTask -TaskName 'SiteHub Daily Update' -Action $act -Trigger $trg -Settings $set -Description 'Refreshes the SiteHub website lists' -Force -ErrorAction Stop)
        return ('Daily auto-update ON - runs every day at ' + $at.ToString('HH:mm', $Inv) + '.')
    } catch {
        return ('Could not create the task (try running SiteHub as administrator): ' + $_.Exception.Message)
    }
}

function Show-Main {
    $msg = ''
    $global:TaskOn = Test-DailyTask
    if ($AutoUpdateOnStart) {
        $u = Update-All 'auto' $false $true
        if ($u -and $u.Cats -gt 0) {
            $msg = ('Daily update: {0} list(s) refreshed, {1} new link(s). Press N to see them.' -f $u.Cats, $u.New)
        }
    }
    while ($true) {
        $tk = 'OFF (press D)'
        if ($global:TaskOn) { $tk = 'ON' }
        Show-Header 'Categories' ('Last update: ' + (Get-LastUpdate) + '   |   daily auto-update: ' + $tk)
        Write-Host ''
        $half = [int][math]::Ceiling([double]$Cats.Count / 2)
        for ($r = 0; $r -lt $half; $r++) {
            foreach ($idx in @($r, ($r + $half))) {
                if ($idx -ge $Cats.Count) { continue }
                $c = $Cats[$idx]
                $tag = ''
                if ($c.Gate -eq '18')  { $tag = ' [18+]' }
                if ($c.Gate -eq 'tor') { $tag = ' [Tor]' }
                Write-Host ('  {0,2}. ' -f ($idx + 1)) -NoNewline -ForegroundColor Yellow
                Write-Host ('{0,-33}' -f ($c.Title + $tag)) -NoNewline -ForegroundColor White
            }
            Write-Host ''
        }
        Write-Host ''
        Write-Host '   number = open category   S = search   N = what is new   R = refresh all' -ForegroundColor Gray
        Write-Host '   C = clear cache   D = daily auto-update   F = data folder   0 = exit' -ForegroundColor Gray
        Write-Host ('   Saved lists: ' + $CacheDir) -ForegroundColor DarkGray
        if ($msg) { Write-Host ('   ' + $msg) -ForegroundColor Green; $msg = '' }

        $in = (Read-Host '  Choose').Trim()
        if ($in -eq '') { continue }
        if ($in -match '^(q|quit|exit|0)$') { return }
        if ($in -match '^\d{1,3}$') {
            $n = [int]$in
            if ($n -ge 1 -and $n -le $Cats.Count) { $cat = $Cats[$n - 1]; Open-Category $cat } else { $msg = 'No such category number.' }
            continue
        }
        if ($in -match '^(s|search)(\s+.+)?$') {
            $q = ($in -replace '^(s|search)\s*', '').Trim()
            if ($q -eq '') { $q = (Read-Host '  Search for').Trim() }
            if ($q -ne '') {
                $hits = @(Search-All $q)
                Show-List ('Search: ' + $q) $hits 'Searches built-in + cached links (open a category or press R to cache more).' $false $true ''
            }
            continue
        }
        if ($in -match '^(n|new)$') { Show-New; continue }
        if ($in -match '^(r|refresh)$') { [void](Update-All 'force' $false $false); continue }
        if ($in -match '^(c|clear)$') { Clear-Cache; $msg = 'Cache cleared.'; continue }
        if ($in -match '^(d|daily)$') { $msg = Set-DailyTask; $global:TaskOn = Test-DailyTask; continue }
        if ($in -match '^(f|folder)$') { Start-Process -FilePath $Root; $msg = 'Opened: ' + $Root; continue }
        $msg = 'Not understood - type a number, S, N, R, C, D, F or Q.'
    }
}

# ---------------- self-test:  SiteHub.bat selftest ----------------
function Test-Check([string]$name, [bool]$ok) {
    if ($ok) {
        Write-Host ('  PASS  ' + $name) -ForegroundColor Green
    } else {
        Write-Host ('  FAIL  ' + $name) -ForegroundColor Red
        $global:Fails++
    }
}

function Invoke-SelfTest {
    $global:Fails = 0
    Write-Host ''
    Write-Host '  SiteHub self-test' -ForegroundColor Cyan

    $c1 = New-Ctx 't'
    $md = '- [ChatGPT](https://chat.openai.com/) - bot' + "`n" + '[![b](https://img.shields.io/x.svg)](https://x.io) [License](LICENSE) [Wiki](https://en.wikipedia.org/wiki/Foo_(bar)) [Free NSFW tool](https://n.example.com)'
    $n1 = Add-FromText $c1 $md 50 $true $null $false
    Test-Check 'markdown: keeps 2 good links, drops badge/license/NSFW' ($n1 -eq 2)
    Test-Check 'markdown: URL with parentheses kept whole' (@($c1.List | Where-Object { $_.Url -like '*Foo_(bar)' }).Count -eq 1)

    $hn = '{"hits":[{"title":"Show HN: Cool Thing","url":"https://cool.example.com/","objectID":"1","_highlightResult":{"title":{"value":"x"}}},{"title":"Ask HN: Who is hiring? (May 2026)","url":null,"objectID":"42"}]}'
    $c2 = New-Ctx 't'
    $a = Add-FromText $c2 $hn 50 $true $null $false
    $c3 = New-Ctx 't'
    $b = Add-FromText $c3 $hn 50 $true $null $true
    Test-Check 'Hacker News JSON: Show HN link only (expect 1)' ($a -eq 1)
    Test-Check 'Hacker News JSON: hiring thread via item link (expect 2)' ($b -eq 2)

    $gh = '{"items":[{"full_name":"foo/awesome-bar","html_url":"https://github.com/foo/awesome-bar","url":"https://api.github.com/repos/foo/awesome-bar","description":"A list","owner":{"login":"foo","html_url":"https://github.com/foo"},"license":{"name":"MIT License","url":"https://api.github.com/licenses/mit"}}]}'
    $c4 = New-Ctx 't'
    $g = Add-FromText $c4 $gh 50 $true $null $false
    Test-Check 'GitHub search JSON: 1 repo, web URL not API URL' ($g -eq 1 -and $c4.List[0].Url -eq 'https://github.com/foo/awesome-bar')

    $jb = '[{"legal":"notice"},{"position":"Senior Python Developer","company":"Acme","url":"https://remoteok.com/remote-jobs/1"},{"position":"Marketing Manager","company":"Foo","url":"https://remoteok.com/remote-jobs/2"}]'
    $c5 = New-Ctx 't'
    $j = Add-FromText $c5 $jb 50 $true $DevJobRx $false
    Test-Check 'Jobs JSON: dev job kept, marketing job filtered (expect 1)' ($j -eq 1)

    $r1 = Resolve-Source 'hn:show:AI'
    Test-Check 'hn:show builds an Algolia query' ($r1.Url -like '*numericFilters=created_at_i%3E*points%3E8*')
    $r2 = Resolve-Source 'gh:new:llm'
    Test-Check 'gh:new builds a GitHub search query' ($r2.Url -like 'https://api.github.com/search/repositories?q=topic%3Allm+created%3A%3E*')

    $tmp = Join-Path $CacheDir '_selftest.tmp'
    Write-Cache $tmp @([pscustomobject]@{ Name = 'A one'; Url = 'https://a.example.com'; Seen = '2026-01-02' })
    Add-Content -LiteralPath $tmp -Value 'Old format|https://old.example.com' -Encoding UTF8
    $back = @(Read-Cache $tmp)
    Test-Check 'cache: keeps first-seen date, still reads old format' ($back.Count -eq 2 -and $back[0].Seen -eq '2026-01-02' -and $back[1].Url -eq 'https://old.example.com')
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue

    Test-Check 'filters: NSFW blocked, Kali allowed' ((Test-Blocked 'free nsfw tool' $true) -and -not (Test-Blocked 'Kali Linux' $true))
    $c6 = New-Ctx 't'
    Add-Link $c6 'x' 'https://x.example.com' 'live' $Today
    Test-Check 'a link first seen today is flagged NEW' ($c6.List[0].IsNew -eq $true)

    try {
        $rl = ConvertFrom-JsonSafe (Invoke-Text 'https://api.github.com/rate_limit' @{ 'Accept' = 'application/vnd.github+json' })
        Test-Check ('network: GitHub reachable (core requests left: ' + $rl.resources.core.remaining + ')') $true
    } catch { Test-Check 'network: GitHub reachable' $false }
    try {
        [void](Invoke-Text 'https://hn.algolia.com/api/v1/search_by_date?tags=story&hitsPerPage=1' @{})
        Test-Check 'network: Hacker News API reachable' $true
    } catch { Test-Check 'network: Hacker News API reachable' $false }

    Write-Host ''
    if ($global:Fails -eq 0) { Write-Host '  All checks passed.' -ForegroundColor Green } else { Write-Host ('  ' + $global:Fails + ' check(s) failed.') -ForegroundColor Red }
    [void](Read-Host '  Press Enter')
    return [int]($global:Fails -gt 0)
}

# ---------------- run ----------------
$exitCode = 0
try {
    if ($ShArgs -match '(?i)^\s*update\b') {
        [void](Update-All 'force' $true $false)
    } elseif ($ShArgs -match '(?i)^\s*selftest\b') {
        $exitCode = Invoke-SelfTest
    } else {
        Show-Main
    }
} catch {
    Write-ErrorLog $_
    Write-Host ''
    Write-Host ('  Error: ' + $_.Exception.Message) -ForegroundColor Red
    Write-Host ('  Details saved to ' + (Join-Path $CacheDir 'error.log')) -ForegroundColor DarkGray
    $exitCode = 1
}
try { if ($null -ne $oldEnc) { [Console]::OutputEncoding = $oldEnc } } catch {}
Write-Host ''
Write-Host '  Bye.'
exit $exitCode
