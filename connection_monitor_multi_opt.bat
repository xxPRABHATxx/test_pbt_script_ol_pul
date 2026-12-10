@echo off
setlocal EnableExtensions
title Connection Monitor - CONN ms

rem ======================= SETTINGS (change freely) =======================
rem What the PC says out loud when no CONN ms can be read (connection lost).
set "MESSAGE=No connection"
rem Optional high-ping warning: when CONN ms is above SLOW_MS the bar turns red and the PC
rem says SLOW_MESSAGE. Leave SLOW_MS at 0 to switch it off.
set "SLOW_MS=0"
set "SLOW_MESSAGE=High ping"
rem Seconds between checks.
set "INTERVAL_SEC=3"
rem While a problem lasts, repeat the voice every this many seconds (0 = on every check).
set "REPEAT_SEC=5"
rem The CONN ms test itself: TCP port and time limits (same idea as the DNS manager).
set "TCP_PORT=443"
set "DNS_TIMEOUT_MS=1200"
set "TCP_TIMEOUT_MS=1500"
rem ========================================================================

rem Everything below the PowerShell marker at the end of this file runs in ONE PowerShell
rem process. Keep that part at the very end of the file.
set "SELF=%~f0"
set "SELFNAME=%~nx0"
set "MON_ARG=%~1"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$t=[IO.File]::ReadAllText($env:SELF); $i=$t.LastIndexOf('#'+'PS-BEGIN'); & ([ScriptBlock]::Create($t.Substring($i)))"
if errorlevel 1 pause
exit /b %errorlevel%
#PS-BEGIN
# Connection monitor: CONN ms of the DNS server your PC is using right now.
#
# CONN ms = the DNS server is asked (UDP port 53) to resolve the chosen hostname, then a TCP
# connection is opened to the address it returned and the connect time is measured. This is
# the same CONN ms test the DNS manager uses. The settings are the "set" lines at the top of
# the .bat file. One PowerShell process stays open; each check is 1 UDP query + 1 TCP connect.
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- settings
function Get-IntEnv([string]$Name, [int]$Default, [int]$Min, [int]$Max) {
    $v = 0
    if ([int]::TryParse([string][Environment]::GetEnvironmentVariable($Name), [ref]$v)) {
        if ($v -lt $Min) { $v = $Min }
        if ($v -gt $Max) { $v = $Max }
        return $v
    }
    return $Default
}

function Get-TextEnv([string]$Name, [string]$Default) {
    $v = [string][Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    return $v.Trim()
}

$intervalSec = Get-IntEnv 'INTERVAL_SEC' 3 1 3600
$repeatSec   = Get-IntEnv 'REPEAT_SEC' 10 0 3600
$tcpPort     = Get-IntEnv 'TCP_PORT' 443 1 65535
$dnsLimitMs  = Get-IntEnv 'DNS_TIMEOUT_MS' 1200 200 10000
$tcpLimitMs  = Get-IntEnv 'TCP_TIMEOUT_MS' 1500 200 10000
$slowMs      = Get-IntEnv 'SLOW_MS' 0 0 60000
$msgLost     = Get-TextEnv 'MESSAGE' 'No connection'
$msgSlow     = Get-TextEnv 'SLOW_MESSAGE' 'High ping'
$selfName    = Get-TextEnv 'SELFNAME' 'connection_monitor_conn_ms.bat'

# ---------------------------------------------------------------- voice
# The synthesizer is created once. Speaking is asynchronous, so a spoken warning never delays a check.
$synth = $null
try {
    Add-Type -AssemblyName System.Speech
    $synth = New-Object System.Speech.Synthesis.SpeechSynthesizer
} catch {
    $synth = $null
}

function Say([string]$Text, [bool]$Wait) {
    if ($null -ne $synth) {
        try {
            if ($Wait) {
                $synth.Speak($Text)
            } else {
                $synth.SpeakAsyncCancelAll()
                [void]$synth.SpeakAsync($Text)
            }
            return
        } catch { }
    }
    # No speech voice available: fall back to a plain beep.
    try { [Console]::Beep(880, 300) } catch { }
}

# ---------------------------------------------------------------- CONN ms test
function Skip-Name([byte[]]$d, [int]$p) {
    while ($p -lt $d.Length) {
        $l = $d[$p]
        if ($l -eq 0) { return ($p + 1) }
        if (($l -band 0xC0) -eq 0xC0) { return ($p + 2) }
        $p += $l + 1
    }
    return $p
}

# One A lookup sent straight to $Server on UDP port 53. Returns the first IPv4 answer, or $null.
function Query-A([string]$Server, [string]$Name, [int]$LimitMs) {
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
        [void]$udp.Send($pkt, $pkt.Length)
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $r = $udp.Receive([ref]$ep)
        if ($r.Length -lt 12 -or $r[0] -ne $hi -or $r[1] -ne $lo) { return $null }
        if (($r[2] -band 0x80) -eq 0) { return $null }
        if (($r[3] -band 0x0F) -ne 0) { return $null }
        $qd = ($r[4] * 256) + $r[5]
        $an = ($r[6] * 256) + $r[7]
        $p = 12
        for ($i = 0; $i -lt $qd; $i++) { $p = Skip-Name $r $p; $p += 4 }
        for ($i = 0; $i -lt $an; $i++) {
            $p = Skip-Name $r $p
            $type = ($r[$p] * 256) + $r[$p + 1]
            $rdlen = ($r[$p + 8] * 256) + $r[$p + 9]
            $p += 10
            if ($type -eq 1 -and $rdlen -eq 4) {
                return ('{0}.{1}.{2}.{3}' -f $r[$p], $r[$p + 1], $r[$p + 2], $r[$p + 3])
            }
            $p += $rdlen
        }
        return $null
    } catch {
        return $null
    } finally {
        if ($null -ne $udp) { $udp.Close() }
    }
}

# Short readable reason for a failed connect, e.g. "connection refused" or "network unreachable".
function Get-SockWhy($ex) {
    $e = $ex
    while ($null -ne $e) {
        if ($e -is [System.Net.Sockets.SocketException]) {
            return (($e.SocketErrorCode.ToString() -creplace '(?<=[a-z])(?=[A-Z])', ' ').ToLower())
        }
        $e = $e.InnerException
    }
    return 'connect error'
}

# CONN ms for one DNS server: resolve the hostname through it, then time a TCP connect to the
# address it returned. The lookup is tried twice, so one lost UDP packet is not a false alarm.
# Returns @{ Ok; Stage; Addr; Ms; Why }.
function Test-Conn([string]$Server, [string]$Name) {
    $addr = $null
    for ($t = 0; $t -lt 2 -and $null -eq $addr; $t++) {
        $addr = Query-A $Server $Name $dnsLimitMs
    }
    if ($null -eq $addr) {
        return @{ Ok = $false; Stage = 'dns'; Addr = ''; Ms = 0; Why = 'no answer' }
    }
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $ip = [System.Net.IPAddress]::Parse($addr)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $iar = $client.BeginConnect($ip, $tcpPort, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($tcpLimitMs)) {
            return @{ Ok = $false; Stage = 'tcp'; Addr = $addr; Ms = 0; Why = 'timed out' }
        }
        $client.EndConnect($iar)
        $sw.Stop()
        return @{ Ok = $true; Stage = ''; Addr = $addr; Ms = [int][math]::Round($sw.Elapsed.TotalMilliseconds); Why = '' }
    } catch {
        return @{ Ok = $false; Stage = 'tcp'; Addr = $addr; Ms = 0; Why = (Get-SockWhy $_.Exception) }
    } finally {
        $client.Close()
    }
}

# ---------------------------------------------------------------- which DNS server is in use
# Same rule as the old monitor: the first IPv4 DNS server of the adapter that holds the default
# route (lowest route + interface metric). Asking Windows for that costs 100-250 ms, so it is only
# redone when the network setup changes (adapters, addresses, gateways or DNS servers, which is
# what a DNS switch does) and otherwise every 30 seconds. The cheap change check takes a few ms.
$script:dnsSig = $null
$script:dnsPick = $null
$script:dnsAt = [DateTime]::MinValue

function Get-NetSignature {
    $sb = New-Object System.Text.StringBuilder
    foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        try {
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            $props = $nic.GetIPProperties()
            [void]$sb.Append($nic.Id).Append('|')
            foreach ($u in $props.UnicastAddresses) { [void]$sb.Append($u.Address.ToString()).Append(',') }
            [void]$sb.Append('|')
            foreach ($g in $props.GatewayAddresses) { [void]$sb.Append($g.Address.ToString()).Append(',') }
            [void]$sb.Append('|')
            foreach ($d in $props.DnsAddresses) { [void]$sb.Append($d.ToString()).Append(',') }
            [void]$sb.Append(';')
        } catch { }
    }
    return $sb.ToString()
}

function Get-ActiveDns {
    $sig = $null
    try { $sig = Get-NetSignature } catch { $sig = $null }
    if ($null -ne $sig -and $sig -eq $script:dnsSig -and ([DateTime]::UtcNow - $script:dnsAt).TotalSeconds -lt 30) {
        return $script:dnsPick
    }
    $pick = $null
    try {
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
            Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
        if ($route) {
            $found = Get-DnsClientServerAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop |
                ForEach-Object { $_.ServerAddresses } | Select-Object -First 1
            if ($found) { $pick = [string]$found }
        }
    } catch {
        $pick = $null
    }
    $script:dnsSig = $sig
    $script:dnsPick = $pick
    $script:dnsAt = [DateTime]::UtcNow
    return $pick
}

# ---------------------------------------------------------------- screen
# The screen is redrawn in place (no clear, no flicker): a status bar and the 5 latest records.
$script:logTop = 0
$script:status = @{ Text = ' Checking...'; Fore = ''; Back = '' }
$script:log = New-Object 'System.Collections.Generic.List[object]'

function Add-Log([string]$Text, [string]$Color) {
    $script:log.Add(@{ Text = $Text; Color = $Color })
    while ($script:log.Count -gt 5) { $script:log.RemoveAt(0) }
}

function Set-Status([string]$Text, [string]$Fore, [string]$Back) {
    $script:status = @{ Text = $Text; Fore = $Fore; Back = $Back }
}

function Set-Title([string]$Text) {
    try { $Host.UI.RawUI.WindowTitle = $Text } catch { }
}

function Write-Row([string]$Text, [string]$Fore, [string]$Back) {
    $w = 79
    try { $w = [Math]::Min([Console]::BufferWidth, [Console]::WindowWidth) - 1 } catch { }
    if ($w -lt 20) { $w = 20 }
    if ($Text.Length -gt $w) { $Text = $Text.Substring(0, $w) }
    [Console]::ResetColor()
    if ($Fore) { [Console]::ForegroundColor = [ConsoleColor]$Fore }
    if ($Back) { [Console]::BackgroundColor = [ConsoleColor]$Back }
    [Console]::WriteLine($Text.PadRight($w))
    [Console]::ResetColor()
}

function Render {
    try {
        [Console]::SetCursorPosition(0, $script:logTop)
        Write-Row $script:status.Text $script:status.Fore $script:status.Back
        Write-Row '' '' ''
        $count = $script:log.Count
        for ($i = 0; $i -lt 5; $i++) {
            if ($i -lt $count) {
                $item = $script:log[$i]
                $rowText = $item.Text
                $rowColor = $item.Color
                Write-Row $rowText $rowColor ''
            } else {
                Write-Row '' '' ''
            }
        }
        # 7 rows were written; this also corrects the top row if the window scrolled.
        $script:logTop = [Console]::CursorTop - 7
    } catch {
        # The console cannot be positioned (unusual host): print the newest record as plain scrolling text.
        try {
            if ($script:log.Count -gt 0) {
                $last = $script:log[$script:log.Count - 1]
                Write-Host $last.Text -ForegroundColor $last.Color
            }
        } catch { }
    }
}

function Test-Quit {
    try {
        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq [ConsoleKey]::Q) { return $true }
            if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $true }
        }
    } catch { }
    return $false
}

# ---- main ----
# Voice test: connection_monitor_conn_ms.bat test
if ((Get-TextEnv 'MON_ARG' '') -eq 'test') {
    Write-Host ('Speaking: ' + $msgLost) -ForegroundColor Red
    Say $msgLost $true
    if ($slowMs -gt 0) {
        Write-Host ('Speaking: ' + $msgSlow) -ForegroundColor Red
        Say $msgSlow $true
    }
    if ($null -ne $synth) { $synth.Dispose() }
    exit 0
}

$endpoints = @(
    @{ Label = 'Google';                     Name = 'google.com' },
    @{ Label = 'VALORANT';                   Name = 'playvalorant.com' },
    @{ Label = 'VALORANT AP shared service'; Name = 'shared.ap.a.pvp.net' },
    @{ Label = 'VALORANT AP player data';    Name = 'pd.ap.a.pvp.net' },
    @{ Label = 'VALORANT AP game lobby';     Name = 'glz-ap-1.ap.a.pvp.net' }
)

$choice = 0
while ($choice -eq 0) {
    Clear-Host
    Write-Host '============================================================'
    Write-Host '      SELECT HOSTNAME FOR THE CONN ms CHECK'
    Write-Host '============================================================'
    for ($i = 0; $i -lt $endpoints.Count; $i++) {
        $line = '{0}. {1} ({2})' -f ($i + 1), $endpoints[$i].Label, $endpoints[$i].Name
        if ($i -eq 4) { $line += ' - default' }
        Write-Host $line
    }
    Write-Host ''
    $answer = ([string](Read-Host 'Choose endpoint (ENTER = 5)')).Trim()
    if ($answer -eq '') { $answer = '5' }
    if ($answer -match '^[1-5]$') {
        $choice = [int]$answer
    } else {
        Write-Host 'Invalid choice. Select 1 through 5.' -ForegroundColor Red
        Start-Sleep -Seconds 2
    }
}
$hostName = $endpoints[$choice - 1].Name

$exitCode = 0
$baseTitle = 'Connection Monitor - CONN ms'
$oldCtrl = $false
try { $oldCtrl = [Console]::TreatControlCAsInput } catch { }
try {
    # Ctrl+C is read as a key, so the monitor can stop cleanly without the batch "Terminate (Y/N)?" prompt.
    try { [Console]::TreatControlCAsInput = $true } catch { }
    try { [Console]::CursorVisible = $false } catch { }

    Set-Title $baseTitle
    Clear-Host
    Write-Host '============================================================'
    Write-Host ' CONNECTION MONITOR - CONN ms of the DNS server in use'
    Write-Host '============================================================'
    Write-Host (' Hostname : {0}  (TCP {1})' -f $hostName, $tcpPort)
    Write-Host (' Checks   : every {0} s, DNS server re-detected each time' -f $intervalSec)
    Write-Host (' Voice    : says "{0}" when no CONN ms can be read' -f $msgLost)
    if ($slowMs -gt 0) {
        Write-Host (' High ping: says "{0}" when CONN ms is above {1}' -f $msgSlow, $slowMs)
    }
    Write-Host (' Stop     : Q or Ctrl+C      Voice test: {0} test' -f $selfName)
    Write-Host '============================================================'
    Write-Host ''
    try { $script:logTop = [Console]::CursorTop } catch { $script:logTop = 0 }
    Render

    $dnsKnown = ''
    $badKind = ''
    $lastSpoke = [DateTime]::MinValue
    $quit = $false

    while (-not $quit) {
        $started = [DateTime]::UtcNow
        $stamp = [DateTime]::Now.ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        $kind = ''
        $dnsNow = Get-ActiveDns

        if (-not $dnsNow) {
            $kind = 'lost'
            Add-Log ('[{0}] NO CONNECTION - no active network or DNS server found' -f $stamp) 'Red'
            Set-Status ' NO CONNECTION   no active network or DNS server' 'White' 'Red'
            Set-Title 'Connection Monitor - NO CONNECTION'
        } else {
            if ($dnsKnown -and $dnsKnown -ne $dnsNow) {
                Add-Log ('[{0}] DNS server changed: {1} to {2}' -f $stamp, $dnsKnown, $dnsNow) 'Cyan'
            }
            $dnsKnown = $dnsNow
            $res = Test-Conn $dnsNow $hostName
            if (-not $res.Ok) {
                $kind = 'lost'
                if ($res.Stage -eq 'dns') {
                    Add-Log ('[{0}] NO CONN ms - DNS {1} could not resolve {2}' -f $stamp, $dnsNow, $hostName) 'Red'
                } else {
                    Add-Log ('[{0}] NO CONN ms - {1}:{2} {3} (DNS {4})' -f $stamp, $res.Addr, $tcpPort, $res.Why, $dnsNow) 'Red'
                }
                Set-Status (' NO CONNECTION   no CONN ms   DNS {0}' -f $dnsNow) 'White' 'Red'
                Set-Title 'Connection Monitor - NO CONNECTION'
            } elseif ($slowMs -gt 0 -and $res.Ms -gt $slowMs) {
                $kind = 'slow'
                Add-Log ('[{0}] HIGH PING - CONN {1} ms via DNS {2} (limit {3} ms)' -f $stamp, $res.Ms, $dnsNow, $slowMs) 'Red'
                Set-Status (' HIGH PING   CONN {0} ms   DNS {1}' -f $res.Ms, $dnsNow) 'White' 'Red'
                Set-Title ('Connection Monitor - HIGH PING {0} ms' -f $res.Ms)
            } else {
                Add-Log ('[{0}] OK - CONN {1} ms via DNS {2}' -f $stamp, $res.Ms, $dnsNow) 'Green'
                Set-Status (' CONNECTED   CONN {0} ms   DNS {1}' -f $res.Ms, $dnsNow) 'Black' 'Green'
                Set-Title ('Connection Monitor - OK {0} ms' -f $res.Ms)
            }
        }

        # Voice: speak when a problem starts or changes, then repeat every REPEAT_SEC while it lasts.
        if ($kind -ne '') {
            $due = ($kind -ne $badKind) -or ($repeatSec -eq 0) -or (([DateTime]::UtcNow - $lastSpoke).TotalSeconds -ge $repeatSec)
            if ($due) {
                if ($kind -eq 'slow') { Say $msgSlow $false } else { Say $msgLost $false }
                $lastSpoke = [DateTime]::UtcNow
            }
        }
        $badKind = $kind

        Render

        if (Test-Quit) { $quit = $true }
        $next = $started.AddSeconds($intervalSec)
        while (-not $quit -and [DateTime]::UtcNow -lt $next) {
            if (Test-Quit) { $quit = $true } else { Start-Sleep -Milliseconds 100 }
        }
    }
    Write-Host ''
    Write-Host 'Monitor stopped.'
} catch {
    try { [Console]::ResetColor() } catch { }
    Write-Host ''
    Write-Host ('Monitor stopped: ' + $_.Exception.Message) -ForegroundColor Red
    $exitCode = 1
} finally {
    try { [Console]::TreatControlCAsInput = $oldCtrl } catch { }
    try { [Console]::CursorVisible = $true } catch { }
    try { [Console]::ResetColor() } catch { }
    Set-Title $baseTitle
    if ($null -ne $synth) { try { $synth.Dispose() } catch { } }
}
exit $exitCode
