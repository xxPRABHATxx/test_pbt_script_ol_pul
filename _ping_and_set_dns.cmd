@echo off
title IP Ping Statistics and DNS Manager
color 0A
REM ---- needs Administrator to change DNS; re-launch elevated once ----
fltmc >nul 2>&1 && goto :admin
if /i "%~1"=="/elevated" goto :noadmin
powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList '/elevated' -Verb RunAs"
if errorlevel 1 (echo Elevation was cancelled. & pause)
exit /b
:noadmin
echo Administrator rights are required to change DNS settings.
pause
exit /b 1
:admin
set "SELF=%~f0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$t=[IO.File]::ReadAllText($env:SELF); $i=$t.IndexOf('##PS'+'BEGIN##'); & ([scriptblock]::Create($t.Substring($i)))"
exit /b
##PSBEGIN##
# =====================================================================
#  IP Ping Statistics + DNS Manager   (PowerShell part, runs from the .cmd above)
#  Put .txt files (one IP per line, '#' = comment) next to this script.
# =====================================================================

# ---------------- CONFIG ----------------
$AdapterName = ''                        # '' = auto-detect the adapter that carries the default route; or 'Ethernet' / 'Wi-Fi'
$Threads     = 64                        # servers tested at the same time (one thread each)
$PingCount   = 4                         # pings per server; PING ms = average of the replies, LOSS = % of pings without a reply
$PingProbeMs = 1200                      # timeout of the first ping; when it is not answered the other pings are skipped
$PingTimeoutMs = 800                     # timeout of the other pings
$DnsTimeoutMs  = 1200                    # time a server gets to answer the test lookup (DNS ms = best of 2 lookups)
$ConnPort    = 443                       # CONN ms = time of ONE TCP connect to this port on the address the DNS server returned (a server is listed only if this connect worked)
$ConnTimeoutMs = 1500                    # connect timeout
$RejectJunkAddr = $true                  # ignore DNS answers like 0.0.0.0 / 127.x / 10.x / 192.168.x (blocked or hijacked replies)
$RecheckPasses    = 1                    # extra passes that re-test servers that have no CONN ms (0 = off)
$RecheckThreads   = 32                   # recheck runs gentler: fewer servers at the same time
$RecheckTimeoutMs = 2500                 # recheck waits this long for the DNS answer and for the connect
$ProbeName   = 'glz-ap-1.ap.a.pvp.net'   # endpoint each DNS server resolves; CONN ms = TCP connect to the address it returns
$PickWindow  = 10                        # the "pick from list" page shows this many servers before and after the current DNS
# ----------------------------------------

$Host.UI.RawUI.WindowTitle = 'IP Ping Statistics and DNS Manager'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$ScriptDir = Split-Path -Parent $env:SELF
$DataDir   = Join-Path $env:LOCALAPPDATA 'PingDnsManager'
$GeoCache  = Join-Path $DataDir 'geo_cache.json'

$script:GeoOffline = $false
$script:Results    = @()
$script:Ips        = @()
$script:IpFile     = ''
$script:BadLines   = 0
$script:Elapsed    = 0
$script:Adapter    = ''
$script:CurDns     = @()
$script:Status     = ''

# ---------------- helpers ----------------
function Wait-Key { Write-Host ''; Write-Host 'Press any key to continue...'; [void][Console]::ReadKey($true) }

function Fit([string]$s, [int]$w) {
    $s = $s -replace '[\x00-\x1f]', ' '
    if ($s.Length -gt $w) { $s.Substring(0, $w) } else { $s }
}

function Fmt($v) { if ($null -eq $v) { '-' } else { "$v" } }

function Get-ActiveAdapter {
    if ($AdapterName) { return $AdapterName }
    $r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
         Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    if ($r) { return $r.InterfaceAlias }
    return 'Ethernet'
}

function Get-CurrentDns {
    $a = Get-DnsClientServerAddress -InterfaceAlias $script:Adapter -AddressFamily IPv4 -ErrorAction SilentlyContinue
    if ($a) { @($a.ServerAddresses | Where-Object { $_ }) } else { @() }
}

# ---------------- IP list ----------------
function Select-IpFile {
    $files = @(Get-ChildItem -LiteralPath $ScriptDir -Filter *.txt -File | Sort-Object Name)
    if (-not $files.Count) {
        Clear-Host
        Write-Host 'No .txt files found in this folder.'
        Write-Host ''
        Write-Host 'Create a text file beside this script (e.g. dns-google.txt) with one IP per line.'
        Write-Host 'Lines starting with # are ignored.'
        Wait-Key
        return $null
    }
    if ($files.Count -eq 1) { return $files[0].FullName }
    while ($true) {
        Clear-Host
        Write-Host '====================================='
        Write-Host '        SELECT IP LIST FILE'
        Write-Host '====================================='
        Write-Host ''
        for ($i = 0; $i -lt $files.Count; $i++) { Write-Host ('{0}. {1}' -f ($i + 1), $files[$i].Name) }
        Write-Host ''
        Write-Host 'Q. Exit'
        Write-Host ''
        $c = Read-Host 'Choose an IP list'
        if ($c -match '^[qQ]$') { return $null }
        if ($c -match '^\d+$' -and [int]$c -ge 1 -and [int]$c -le $files.Count) { return $files[[int]$c - 1].FullName }
        Write-Host 'Invalid selection.' -ForegroundColor Yellow
        Start-Sleep -Seconds 1
    }
}

function Read-IpList([string]$Path) {
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $list = New-Object 'System.Collections.Generic.List[string]'
    $script:BadLines = 0
    foreach ($line in (Get-Content -LiteralPath $Path)) {
        $t = ($line -replace '#.*$', '').Trim()
        if (-not $t) { continue }
        $tok  = ($t -split '[\s,;]+')[0]
        $addr = $null
        if ($tok -match '^\d{1,3}(\.\d{1,3}){3}$' -and [System.Net.IPAddress]::TryParse($tok, [ref]$addr)) {
            if ($seen.Add($addr.ToString())) { $list.Add($addr.ToString()) }
        } else { $script:BadLines++ }
    }
    $script:Ips = $list.ToArray()
}

# ---------------- probing ----------------
# Same method as the failover .bat: one job per server does the ping, the DNS lookups and the TCP connect, all in
# one thread. A bounded runspace pool runs the jobs and only a small window of jobs exists at once. DNS ms and CONN ms
# are tested whether or not the server answers ping.
$Worker = {
    param([string]$Ip, [int]$Count, [int]$TimeoutMs, [int]$ProbeMs, [string]$Endpoint, [int]$TcpPort, [int]$TcpMs, [int]$DnsLimitMs, [bool]$Strict)

    function Skip-Name([byte[]]$d, [int]$p) {
        while ($p -lt $d.Length) {
            $l = $d[$p]
            if ($l -eq 0) { return ($p + 1) }
            if (($l -band 0xC0) -eq 0xC0) { return ($p + 2) }
            $p += $l + 1
        }
        return $p
    }

    # False for addresses that cannot be a real public host: 0.x, 10.x, 127.x, 169.254.x, 172.16-31.x, 192.168.x,
    # 100.64-127.x, test / benchmark ranges, multicast and reserved. A DNS server that answers with one of these is
    # blocking or hijacking the name, and connecting to it would give a fake (near zero) CONN ms.
    function Test-PublicV4([byte[]]$b) {
        $o1 = [int]$b[0]
        $o2 = [int]$b[1]
        $o3 = [int]$b[2]
        if ($o1 -eq 0 -or $o1 -eq 10 -or $o1 -eq 127 -or $o1 -ge 224) { return $false }
        if ($o1 -eq 100 -and $o2 -ge 64 -and $o2 -le 127) { return $false }
        if ($o1 -eq 169 -and $o2 -eq 254) { return $false }
        if ($o1 -eq 172 -and $o2 -ge 16 -and $o2 -le 31) { return $false }
        if ($o1 -eq 192 -and $o2 -eq 168) { return $false }
        if ($o1 -eq 192 -and $o2 -eq 0 -and ($o3 -eq 0 -or $o3 -eq 2)) { return $false }
        if ($o1 -eq 198 -and ($o2 -eq 18 -or $o2 -eq 19)) { return $false }
        if ($o1 -eq 198 -and $o2 -eq 51 -and $o3 -eq 100) { return $false }
        if ($o1 -eq 203 -and $o2 -eq 0 -and $o3 -eq 113) { return $false }
        return $true
    }

    # One A lookup sent straight to $Server on UDP port 53. Returns @{Ms; Addr} (the first usable A record of the
    # answer) or $null.
    function Query-A([string]$Server, [string]$Name, [int]$LimitMs, [bool]$Strict) {
        $udp = $null
        try {
            $rid = Get-Random -Minimum 1 -Maximum 65535
            $hi = [byte]($rid -shr 8)
            $lo = [byte]($rid -band 255)
            $q = New-Object System.Collections.Generic.List[byte]
            $q.Add($hi)
            $q.Add($lo)
            $q.AddRange([byte[]](1, 0, 0, 1, 0, 0, 0, 0, 0, 0))
            foreach ($label in $Name.Split('.')) {
                $lb = [System.Text.Encoding]::ASCII.GetBytes($label)
                $q.Add([byte]$lb.Length)
                $q.AddRange($lb)
            }
            $q.AddRange([byte[]](0, 0, 1, 0, 1))
            $pkt = $q.ToArray()
            $udp = New-Object System.Net.Sockets.UdpClient
            $udp.Client.ReceiveTimeout = $LimitMs
            $udp.Client.SendTimeout = $LimitMs
            $udp.Connect($Server, 53)
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            [void]$udp.Send($pkt, $pkt.Length)
            $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
            $r = $udp.Receive([ref]$ep)
            $sw.Stop()
            # valid reply: same ID, QR bit set, RCODE = 0 (NOERROR)
            if ($r.Length -lt 12 -or $r[0] -ne $hi -or $r[1] -ne $lo) { return $null }
            if (($r[2] -band 0x80) -eq 0) { return $null }
            if (($r[3] -band 0x0F) -ne 0) { return $null }
            $qd = ($r[4] * 256) + $r[5]
            $an = ($r[6] * 256) + $r[7]
            $p = 12
            for ($i = 0; $i -lt $qd; $i++) { $p = Skip-Name $r $p; $p += 4 }
            # first usable A record of the answer (a CNAME chain in front of it is skipped)
            for ($i = 0; $i -lt $an; $i++) {
                $p = Skip-Name $r $p
                if (($p + 10) -gt $r.Length) { break }
                $type  = ($r[$p] * 256) + $r[$p + 1]
                $rdlen = ($r[$p + 8] * 256) + $r[$p + 9]
                $p += 10
                if (($p + $rdlen) -gt $r.Length) { break }
                if ($type -eq 1 -and $rdlen -eq 4) {
                    $ab = [byte[]]($r[$p], $r[$p + 1], $r[$p + 2], $r[$p + 3])
                    if ((-not $Strict) -or (Test-PublicV4 $ab)) {
                        return @{ Ms = $sw.Elapsed.TotalMilliseconds; Addr = ('{0}.{1}.{2}.{3}' -f $ab[0], $ab[1], $ab[2], $ab[3]) }
                    }
                }
                $p += $rdlen
            }
            # nothing usable in the answer counts as no answer
            return $null
        } catch {
            return $null
        } finally {
            if ($null -ne $udp) { $udp.Close() }
        }
    }

    # PING ms: up to $Count pings, one after the other. The first ping is a quick probe (longer timeout); when it is
    # not answered the other pings are skipped. PING ms = average of the replies, LOSS = % of pings without a reply.
    $sent = 0
    $received = 0
    $total = 0.0
    for ($i = 0; $i -lt $Count; $i++) {
        $limit = $TimeoutMs
        if ($i -eq 0) { $limit = $ProbeMs }

        $reply = $null
        $pinger = New-Object System.Net.NetworkInformation.Ping
        try {
            $reply = $pinger.Send($Ip, $limit)
        } catch {
            $reply = $null
        } finally {
            $pinger.Dispose()
        }

        $sent++
        if ($null -ne $reply -and $reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
            $received++
            $total += [double]$reply.RoundtripTime
        } elseif ($i -eq 0) {
            break
        }
    }

    # DNS ms: best of 2 lookups (the first one can be a cold, recursive lookup). A failed first lookup ends the
    # test for this server. CONN ms: ONE TCP connect to the address the lookup returned.
    $dnsOut = $null
    $connOut = $null
    $addrOut = $null
    $best = $null
    for ($k = 0; $k -lt 2; $k++) {
        $res = Query-A $Ip $Endpoint $DnsLimitMs $Strict
        if ($null -eq $res) { break }
        $addrOut = $res.Addr
        if ($null -eq $best -or $res.Ms -lt $best) { $best = $res.Ms }
    }
    if ($null -ne $best) { $dnsOut = [int][Math]::Round($best) }
    if ($null -ne $addrOut -and $TcpPort -gt 0) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $iar = $client.BeginConnect($addrOut, $TcpPort, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne($TcpMs) -and $client.Connected) {
                $client.EndConnect($iar)
                $watch.Stop()
                $connOut = [int][Math]::Round($watch.Elapsed.TotalMilliseconds)
            }
        } catch { } finally { $client.Close() }
    }

    $icmpOut = $null
    if ($received -gt 0) { $icmpOut = [int][Math]::Round($total / $received) }
    $loss = 100
    if ($sent -gt 0) { $loss = [int][Math]::Round((($sent - $received) * 100.0) / $sent) }
    [pscustomobject]@{
        Ip      = $Ip
        DnsMs   = $dnsOut
        IcmpAvg = $icmpOut
        ConnMs  = $connOut
        Addr    = $addrOut
        Loss    = $loss
    }
}

# Runs $ScriptText once per entry of $ArgSets (each entry = the positional arguments of one job) on a pool of
# $ThreadCount runspaces. Returns an array with one result per job, in the same order ($null if a job failed).
# Jobs are queued ahead (twice the thread count) so the pool never waits. $Line is the progress text ({0} of {1}).
function Invoke-Pool([string]$ScriptText, $ArgSets, [int]$ThreadCount, [string]$Line) {
    $total   = $ArgSets.Count
    $results = New-Object 'object[]' $total
    if ($total -gt 0) {
        $nThreads = [Math]::Max(1, [Math]::Min($ThreadCount, $total))
        $pool = [runspacefactory]::CreateRunspacePool(1, $nThreads)
        $pool.Open()
        try {
            $window    = $nThreads * 2
            $jobs      = New-Object 'object[]' $total
            $submitted = 0
            for ($done = 0; $done -lt $total; $done++) {
                while ($submitted -lt $total -and ($submitted - $done) -lt $window) {
                    $shell = [powershell]::Create()
                    $shell.RunspacePool = $pool
                    [void]$shell.AddScript($ScriptText)
                    foreach ($arg in $ArgSets[$submitted]) { [void]$shell.AddArgument($arg) }
                    $jobs[$submitted] = [pscustomobject]@{ Shell = $shell; Handle = $shell.BeginInvoke() }
                    $submitted++
                }
                $job = $jobs[$done]
                $jobs[$done] = $null
                try {
                    $o = @($job.Shell.EndInvoke($job.Handle))
                    if ($o.Count -gt 0) { $results[$done] = $o[$o.Count - 1] }
                } catch { }
                try { $job.Shell.Dispose() } catch { }
                if ((($done + 1) % 10) -eq 0 -or ($done + 1) -eq $total) {
                    Write-Host -NoNewline ("`r" + ($Line -f ($done + 1), $total))
                }
            }
        } finally {
            try { $pool.Close(); $pool.Dispose() } catch { }
        }
        Write-Host ''
    }
    return ,$results
}

# Tests a list of servers. Returns one row per server, in list order. $LimitMs (rechecks) = how long a server gets
# to answer the DNS lookup and to accept the connect, instead of the normal timeouts.
function Measure-Servers([string[]]$Ips, [int]$ThreadCount = 0, [int]$LimitMs = 0, [string]$Label = 'Tested') {
    if ($ThreadCount -le 0) { $ThreadCount = $Threads }
    $dnsMs = $DnsTimeoutMs
    $tcpMs = $ConnTimeoutMs
    if ($LimitMs -gt 0) { $dnsMs = $LimitMs; $tcpMs = $LimitMs }

    $text    = $Worker.ToString()
    $argSets = New-Object System.Collections.ArrayList
    foreach ($ip in $Ips) {
        [void]$argSets.Add([object[]]@($ip, $PingCount, $PingTimeoutMs, $PingProbeMs, $ProbeName, $ConnPort, $tcpMs, $dnsMs, [bool]$RejectJunkAddr))
    }
    $got = Invoke-Pool $text $argSets $ThreadCount ("  $Label {0} of {1} servers ...")

    $rows = New-Object 'System.Collections.Generic.List[object]'
    for ($i = 0; $i -lt $Ips.Count; $i++) {
        $res = $got[$i]
        if ($null -eq $res) { $res = [pscustomobject]@{ Ip = $Ips[$i]; DnsMs = $null; IcmpAvg = $null; ConnMs = $null; Addr = $null; Loss = 100 } }
        $rows.Add([pscustomobject]@{
            Ip       = $res.Ip
            DnsMs    = $res.DnsMs
            IcmpAvg  = $res.IcmpAvg
            ConnMs   = $res.ConnMs
            Addr     = $res.Addr
            Loss     = $res.Loss
            Provider = 'Unavailable'
            Location = 'Unavailable'
        })
    }
    return $rows.ToArray()
}

# ---------------- provider / location (cached on disk) ----------------
function Get-GeoInfo([string[]]$Ips) {
    $cache = @{}
    if (Test-Path -LiteralPath $GeoCache) {
        try {
            $saved = Get-Content -LiteralPath $GeoCache -Raw | ConvertFrom-Json
            foreach ($p in $saved.PSObject.Properties) {
                $cache[$p.Name] = @{ Provider = [string]$p.Value.Provider; Location = [string]$p.Value.Location }
            }
        } catch { }
    }
    $changed = $false
    $need = @($Ips | Where-Object { $_ -and -not $cache.ContainsKey($_) })

    if ($need.Count -and -not $script:GeoOffline) {
        for ($o = 0; $o -lt $need.Count; $o += 100) {
            $chunk = @($need[$o..([Math]::Min($o + 99, $need.Count - 1))])
            try {
                $ans = Invoke-RestMethod -Uri 'http://ip-api.com/batch?fields=status,country,regionName,city,isp,org,asname,query' `
                        -Method Post -Body (ConvertTo-Json -InputObject $chunk -Compress) -ContentType 'application/json' -TimeoutSec 10 -ErrorAction Stop
                foreach ($x in @($ans)) {
                    if ($x.status -ne 'success') { continue }
                    $prov = @($x.isp, $x.org, $x.asname) | Where-Object { $_ } | Select-Object -First 1
                    $loc  = (@($x.city, $x.regionName, $x.country) | Where-Object { $_ }) -join ', '
                    if ($prov -and $loc) { $cache[[string]$x.query] = @{ Provider = [string]$prov; Location = $loc }; $changed = $true }
                }
            } catch { $script:GeoOffline = $true; break }
        }
        # small fallback for anything ip-api could not answer
        if (-not $script:GeoOffline) {
            $left = @($need | Where-Object { -not $cache.ContainsKey($_) }) | Select-Object -First 15
            foreach ($ip in $left) {
                try {
                    $x    = Invoke-RestMethod -Uri "https://ipinfo.io/$ip/json" -TimeoutSec 5 -ErrorAction Stop
                    $prov = ([string]$x.org) -replace '^AS\d+\s+', ''
                    $loc  = (@($x.city, $x.region, $x.country) | Where-Object { $_ }) -join ', '
                    if ($prov -and $loc) { $cache[$ip] = @{ Provider = $prov; Location = $loc }; $changed = $true }
                } catch { }
            }
        }
    }
    if ($changed) {
        try {
            if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
            $cache | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $GeoCache -Encoding UTF8
        } catch { }
    }
    $out = @{}
    foreach ($ip in $Ips) {
        if ($cache.ContainsKey($ip)) { $out[$ip] = $cache[$ip] } else { $out[$ip] = @{ Provider = 'Unavailable'; Location = 'Unavailable' } }
    }
    return $out
}

function Invoke-Tests {
    Clear-Host
    Write-Host '====================================='
    Write-Host '        IP PING STATISTICS'
    Write-Host '====================================='
    Write-Host ''
    Write-Host ('Selected file: ' + (Split-Path -Leaf $script:IpFile))
    if ($script:BadLines) { Write-Host ("Skipped {0} line(s) that are not valid IPv4 addresses." -f $script:BadLines) -ForegroundColor Yellow }
    Write-Host ''
    $script:GeoOffline = $false
    $script:CurDns = @(Get-CurrentDns)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $stats = @(Measure-Servers $script:Ips)
    # Completeness: a server with no CONN ms may only have been hit by packet loss while many servers were
    # probed at once. Those are re-tested again, gently (fewer at a time, longer timeout), before the list is built.
    for ($pass = 1; $pass -le $RecheckPasses; $pass++) {
        $miss = @($stats | Where-Object { $null -eq $_.ConnMs } | ForEach-Object { $_.Ip })
        if (-not $miss.Count) { break }
        Write-Host ("  Rechecking {0} server(s) with no CONN ms (pass {1} of {2}) ..." -f $miss.Count, $pass, $RecheckPasses)
        $again = @{}
        foreach ($x in @(Measure-Servers $miss $RecheckThreads $RecheckTimeoutMs 'Rechecked')) { $again[$x.Ip] = $x }
        $stats = @($stats | ForEach-Object { if ($again.ContainsKey($_.Ip)) { $again[$_.Ip] } else { $_ } })
    }
    # keep a server only if CONN ms answered (DNS ms / PING ms may be empty)
    $up = @($stats | Where-Object { $null -ne $_.ConnMs })
    if ($up.Count) {
        Write-Host '  Looking up provider / location ...'
        $geo = Get-GeoInfo @($up | ForEach-Object { $_.Ip })
        foreach ($r in $up) { $r.Provider = $geo[$r.Ip].Provider; $r.Location = $geo[$r.Ip].Location }
    }
    # keep the same order as the IP list file (no sorting)
    $script:Results = @($up)
    $script:Elapsed = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
}

# ---------------- display ----------------
# Column layout shared by the results page and the pick page. The fixed columns take 70; PROVIDER and LOCATION get
# the rest of the window (so a wider window shows more). The two widths are chosen from the names in the list: when
# they do not all fit, a column is cut where it hides the fewest names. Every row uses the same widths, so the
# columns stay aligned and no row wraps.
function Get-Layout {
    $cw = 120
    try { $cw = [Console]::WindowWidth } catch { }
    # room for PROVIDER + LOCATION: window width minus the fixed columns (70) and the space between the two
    $avail = [Math]::Max(100, $cw - 1) - 71

    # how many rows have a provider / location of each length; start from the longest name in the list
    $cntP = @{}
    $cntL = @{}
    $pw = 8
    $lw = 8
    foreach ($r in $script:Results) {
        $provLen = ([string]$r.Provider).Length
        $locLen  = ([string]$r.Location).Length
        if ($provLen -gt $pw) { $pw = $provLen }
        if ($locLen -gt $lw) { $lw = $locLen }
        $cntP[$provLen] = 1 + [int]$cntP[$provLen]
        $cntL[$locLen]  = 1 + [int]$cntL[$locLen]
    }

    # too wide for the window: take one character at a time off the column where it cuts the fewest names
    $minP = 12
    $minL = 14
    while (($pw + $lw) -gt $avail -and ($pw -gt $minP -or $lw -gt $minL)) {
        $cutP = $true
        if ($pw -le $minP) {
            $cutP = $false
        } elseif ($lw -gt $minL) {
            $costP = [int]$cntP[$pw]
            $costL = [int]$cntL[$lw]
            if ($costL -lt $costP) { $cutP = $false }
            elseif ($costL -eq $costP -and $lw -gt $pw) { $cutP = $false }
        }
        if ($cutP) { $pw-- } else { $lw-- }
    }
    # a very narrow window: share what is left
    if (($pw + $lw) -gt $avail) {
        $pw = [Math]::Max(8, [int][Math]::Floor($avail * 0.4))
        $lw = [Math]::Max(8, $avail - $pw)
    }

    $tw  = 70 + $pw + 1 + $lw
    $W   = [Math]::Min([Math]::Max(100, $cw - 1), [Math]::Max(119, $tw))
    $fmt = '{0,-5}{1,-16}{2,8}{3,8}{4,8}{5,7}  {6,-15} {7,-' + $pw + '} {8}'
    [pscustomobject]@{
        W   = $W
        Pw  = $pw
        Lw  = $lw
        Fmt = $fmt
        Hdr = ($fmt -f 'REF', 'IP ADDRESS', 'CONN ms', 'DNS ms', 'PING ms', 'LOSS', 'ADDR', 'PROVIDER', 'LOCATION')
    }
}

# One table row. $j = index into $script:Results, $isCur = this server is a current DNS (marked with *).
function Format-Row($Lay, [int]$j, [bool]$isCur) {
    $r = $script:Results[$j]
    $mark = ''
    if ($isCur) { $mark = '*' }
    $addrText = '-'
    if ($r.Addr) { $addrText = $r.Addr }
    return ($Lay.Fmt -f ("{0}{1}" -f ($j + 1), $mark), $r.Ip, (Fmt $r.ConnMs), (Fmt $r.DnsMs), (Fmt $r.IcmpAvg), ("{0}%" -f $r.Loss), $addrText, (Fit $r.Provider $Lay.Pw), (Fit $r.Location $Lay.Lw))
}

# Draws a page. The console only keeps as many lines as its screen buffer is tall, so the buffer is first made big
# enough for the whole page (no row at the top gets lost). Lines whose index is in $Hot are written in colour.
function Write-Page($Lines, $Hot) {
    try {
        $raw  = $Host.UI.RawUI
        $size = $raw.BufferSize
        $want = [Math]::Min(32766, [Math]::Max($Lines.Count + 25, $raw.WindowSize.Height))
        if ($size.Height -lt $want) {
            $size.Height = $want
            $raw.BufferSize = $size
        }
    } catch { }
    Clear-Host
    # plain lines go out in one block (fast); only the active rows are written separately, in colour
    $buf = New-Object 'System.Collections.Generic.List[string]'
    for ($k = 0; $k -lt $Lines.Count; $k++) {
        if ($Hot.Contains($k)) {
            if ($buf.Count) { Write-Host ($buf -join "`n"); $buf.Clear() }
            Write-Host $Lines[$k] -ForegroundColor Cyan
        } else { $buf.Add($Lines[$k]) }
    }
    if ($buf.Count) { Write-Host ($buf -join "`n") }
}

# The main page: the COMPLETE list, once. The active DNS is highlighted in its own row, nothing is repeated.
function Show-Results {
    $cur = @($script:CurDns)
    $lay = Get-Layout
    $W   = $lay.W
    $L   = New-Object 'System.Collections.Generic.List[string]'
    $hot = New-Object 'System.Collections.Generic.HashSet[int]'
    $L.Add('=' * $W)
    $L.Add((' ' * [Math]::Max(0, [int][Math]::Floor(($W - 25) / 2))) + 'ONLINE DNS SERVER RESULTS')
    $L.Add('=' * $W)
    $L.Add(('List   : {0}   ({1} tested, {2} with CONN ms, {3}s)' -f (Split-Path -Leaf $script:IpFile), $script:Ips.Count, $script:Results.Count, $script:Elapsed))
    $L.Add(('Adapter: {0}     Current DNS: {1}' -f $script:Adapter, $(if ($cur.Count) { $cur -join ', ' } else { '(none / automatic)' })))
    $L.Add('')
    if (-not $script:Results.Count) {
        $L.Add('No server answered a CONN (TCP connect) test.')
    } else {
        $L.Add($lay.Hdr)
        $L.Add('-' * $W)
        for ($j = 0; $j -lt $script:Results.Count; $j++) {
            $isCur = [bool]($cur -contains $script:Results[$j].Ip)
            if ($isCur) { [void]$hot.Add($L.Count) }
            $L.Add((Format-Row $lay $j $isCur))
        }
        $L.Add('')
        $L.Add('* = currently set (shown in bright cyan).')
        $L.Add('CONN ms = time of one TCP connect to ADDR, the address that server returned for the test lookup.')
        $L.Add('DNS ms = best of 2 real DNS lookups.  PING ms = average of the ping replies.  LOSS = % of pings without a reply.')
    }
    if ($script:Status) { $L.Add(''); $L.Add($script:Status); $script:Status = '' }
    Write-Page $L $hot
}

# The "pick from list" page: only the servers around the current DNS ($PickWindow before and after it), with the
# current DNS highlighted. REF numbers are the same as on the main page, so any REF can still be typed.
function Show-PickPage {
    $cur = @($script:CurDns)
    $n   = $script:Results.Count
    $lay = Get-Layout
    $W   = $lay.W
    $L   = New-Object 'System.Collections.Generic.List[string]'
    $hot = New-Object 'System.Collections.Generic.HashSet[int]'
    $title = 'SET DNS ON THIS ADAPTER - PICK FROM LIST'
    $L.Add('=' * $W)
    $L.Add((' ' * [Math]::Max(0, [int][Math]::Floor(($W - $title.Length) / 2))) + $title)
    $L.Add('=' * $W)
    $L.Add(('Adapter: {0}     Current DNS: {1}' -f $script:Adapter, $(if ($cur.Count) { $cur -join ', ' } else { '(none / automatic)' })))
    $L.Add('')

    # first row that is a current DNS = the centre of the window
    $ai = -1
    for ($j = 0; $j -lt $n; $j++) {
        if ($cur -contains $script:Results[$j].Ip) { $ai = $j; break }
    }
    if ($ai -ge 0) {
        $first = [Math]::Max(0, $ai - $PickWindow)
        $last  = [Math]::Min($n - 1, $ai + $PickWindow)
        $L.Add(('Showing REF {0}-{1} of {2}: up to {3} servers before and after the current DNS.' -f ($first + 1), ($last + 1), $n, $PickWindow))
    } else {
        $first = 0
        $last  = [Math]::Min($n - 1, 2 * $PickWindow)
        $L.Add(('The current DNS is not in this list. Showing REF {0}-{1} of {2}.' -f ($first + 1), ($last + 1), $n))
    }
    $L.Add($lay.Hdr)
    $L.Add('-' * $W)
    if ($first -gt 0) { $L.Add(('  ... {0} more above (REF 1-{0})' -f $first)) }
    for ($j = $first; $j -le $last; $j++) {
        $isCur = [bool]($cur -contains $script:Results[$j].Ip)
        if ($isCur) { [void]$hot.Add($L.Count) }
        $L.Add((Format-Row $lay $j $isCur))
    }
    if ($last -lt ($n - 1)) { $L.Add(('  ... {0} more below (REF {1}-{2})' -f ($n - 1 - $last), ($last + 2), $n)) }
    $L.Add('')
    $L.Add('* = currently set (shown in bright cyan).')
    if ($script:Status) { $L.Add(''); $L.Add($script:Status); $script:Status = '' }
    Write-Page $L $hot
}

# ---------------- DNS changes (fast: netsh with validate=no, no read-back, no pauses) ----------------
function Invoke-Netsh([string]$ArgLine) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo -ArgumentList 'netsh.exe', $ArgLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEnd() + $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    [pscustomobject]@{ Code = $p.ExitCode; Out = $o.Trim() }
}

function Set-Dns([string[]]$Servers) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $q = '"' + $script:Adapter + '"'
    $r = Invoke-Netsh ('interface ipv4 set dnsservers name={0} source=static address={1} register=primary validate=no' -f $q, $Servers[0])
    for ($i = 1; $i -lt $Servers.Count -and $r.Code -eq 0; $i++) {
        $r = Invoke-Netsh ('interface ipv4 add dnsservers name={0} address={1} index={2} validate=no' -f $q, $Servers[$i], ($i + 1))
    }
    if ($r.Code -ne 0) {
        try { Set-DnsClientServerAddress -InterfaceAlias $script:Adapter -ServerAddresses $Servers -ErrorAction Stop }
        catch { $script:Status = 'FAILED to set DNS: ' + $_.Exception.Message + ' ' + $r.Out; return $false }
    }
    & ipconfig.exe /flushdns | Out-Null
    $script:CurDns = @($Servers)
    $script:Status = ('DNS set: {0}   ({1} ms)' -f ($Servers -join ', '), $clock.ElapsedMilliseconds)
    return $true
}

function Reset-Dns {
    $q = '"' + $script:Adapter + '"'
    $r = Invoke-Netsh ('interface ipv4 set dnsservers name={0} source=dhcp' -f $q)
    if ($r.Code -ne 0) {
        try { Set-DnsClientServerAddress -InterfaceAlias $script:Adapter -ResetServerAddresses -ErrorAction Stop }
        catch { $script:Status = 'FAILED to restore DNS: ' + $_.Exception.Message + ' ' + $r.Out; return }
    }
    & ipconfig.exe /flushdns | Out-Null
    $script:CurDns = @(Get-CurrentDns)
    $script:Status = 'DNS restored to automatic (DHCP).'
}

function Get-Best2 {
    # lowest CONN ms first, then lowest DNS ms, then fewest lost pings
    @($script:Results | Where-Object { $null -ne $_.ConnMs } |
        Sort-Object @{ Expression = { $_.ConnMs } }, @{ Expression = { if ($null -eq $_.DnsMs) { [int]::MaxValue } else { $_.DnsMs } } }, @{ Expression = { $_.Loss } } |
        Select-Object -First 2 | ForEach-Object { $_.Ip })
}

# Enter / Backspace on an empty prompt = step; quick repeated presses are merged into ONE move.
function Read-Choice([string]$Prompt) {
    Write-Host $Prompt -NoNewline
    $buf = ''
    while ($true) {
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq 'Enter' -or ($k.Key -eq 'Backspace' -and $buf.Length -eq 0)) {
            if ($k.Key -eq 'Enter' -and $buf) { Write-Host ''; return $buf }
            $delta = if ($k.Key -eq 'Enter') { 1 } else { -1 }
            $until = [DateTime]::UtcNow.AddMilliseconds(100)
            while ([DateTime]::UtcNow -lt $until) {
                while ([Console]::KeyAvailable) {
                    $k2 = [Console]::ReadKey($true)
                    if ($k2.Key -eq 'Enter') { $delta++ } elseif ($k2.Key -eq 'Backspace') { $delta-- }
                }
                [Threading.Thread]::Sleep(5)
            }
            Write-Host ''
            return "STEP:$delta"
        }
        elseif ($k.Key -eq 'Escape') { Write-Host ''; return '0' }
        elseif ($k.Key -eq 'Backspace') {
            $buf = $buf.Substring(0, $buf.Length - 1)
            Write-Host "`b `b" -NoNewline
        }
        elseif ($k.KeyChar -match '^[0-9 ,]$') { $buf += $k.KeyChar; Write-Host $k.KeyChar -NoNewline }
        elseif ($k.KeyChar -match '^[bB]$' -and $buf.Length -eq 0) { Write-Host ''; return 'BEST' }
    }
}

# The "pick from list" page: same controls as ever, but the list shows only the servers around the current DNS.
function Invoke-SetDns {
    $n = $script:Results.Count
    if ($n -eq 0) { $script:Status = 'No responding servers to choose from.'; return }
    while ($true) {
        Show-PickPage
        Write-Host ''
        Write-Host 'Type a REF number (or two, e.g. "1 3" = primary + secondary).'
        Write-Host 'Enter = next server | Backspace = previous | B = the 2 fastest | Esc or 0 = back'
        $choice = Read-Choice 'REF: '
        if ($choice -eq '0') { return }

        $servers = @()
        if ($choice -like 'STEP:*') {
            $delta = [int]$choice.Substring(5)
            if ($delta -eq 0) { continue }
            $cur = @($script:CurDns)
            $idx = -1
            for ($i = 0; $i -lt $n; $i++) { if ($cur.Count -and $script:Results[$i].Ip -eq $cur[0]) { $idx = $i; break } }
            if ($idx -ge 0) { $start = $idx } elseif ($delta -gt 0) { $start = -1 } else { $start = 0 }
            $pick = ((($start + $delta) % $n) + $n) % $n
            $servers = @($script:Results[$pick].Ip)
        }
        elseif ($choice -eq 'BEST') { $servers = Get-Best2 }
        else {
            $nums = @($choice -split '[\s,]+' | Where-Object { $_ })
            $bad  = ($nums.Count -eq 0 -or $nums.Count -gt 2)
            foreach ($x in $nums) { if ($x -notmatch '^\d+$' -or [int]$x -lt 1 -or [int]$x -gt $n) { $bad = $true } }
            if ($bad) { $script:Status = 'Invalid reference number.'; continue }
            $servers = @($nums | ForEach-Object { $script:Results[[int]$_ - 1].Ip } | Select-Object -Unique)
        }

        if (-not $servers.Count) { $script:Status = 'No server to set.'; continue }
        [void](Set-Dns $servers)
    }
}

# ---------------- main ----------------
function Main {
    $script:Adapter = Get-ActiveAdapter
    $quit = $false
    while (-not $quit) {
        $script:IpFile = Select-IpFile
        if (-not $script:IpFile) { break }
        Read-IpList $script:IpFile
        if (-not $script:Ips.Count) {
            Write-Host ('No valid IPv4 addresses found in ' + (Split-Path -Leaf $script:IpFile)) -ForegroundColor Yellow
            Wait-Key
            continue
        }
        Invoke-Tests
        $back = $false
        while (-not $back -and -not $quit) {
            Show-Results
            Write-Host ''
            Write-Host ('=' * 50)
            Write-Host '1. Set DNS on this adapter (pick from list)'
            Write-Host '2. Restore DNS to automatic (DHCP)'
            Write-Host '3. Refresh results'
            Write-Host '4. Choose / reload IP list'
            Write-Host '5. Exit'
            Write-Host 'B. Set the 2 best servers (primary + secondary)'
            Write-Host ('=' * 50)
            $c = (Read-Host 'Select option').Trim()
            if     ($c -eq '1') { Invoke-SetDns }
            elseif ($c -eq '2') { Reset-Dns }
            elseif ($c -eq '3') { Invoke-Tests }
            elseif ($c -eq '4') { $back = $true }
            elseif ($c -eq '5' -or $c -match '^[qQ]$') { $quit = $true }
            elseif ($c -match '^[bB]$') {
                $best = Get-Best2
                if ($best.Count) { [void](Set-Dns $best) } else { $script:Status = 'No server answered a DNS query.' }
            }
            else { Write-Host 'Invalid option.' -ForegroundColor Yellow; Start-Sleep -Seconds 1 }
        }
    }
}

try { Main }
catch {
    Write-Host ''
    Write-Host ('ERROR: ' + $_.Exception.Message) -ForegroundColor Red
    Write-Host $_.ScriptStackTrace
    Read-Host 'Press Enter to close' | Out-Null
}
