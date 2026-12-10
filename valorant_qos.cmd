@echo off
setlocal EnableDelayedExpansion
title Valorant QoS - Apply and Verify
color 0B

:: ============================================================
::  Valorant QoS - marks game traffic with DSCP (layer 3) and,
::  optionally, an 802.1p priority (layer 2).
::  Both values are asked when the script runs. The defaults
::  below are what pressing Enter selects.
::  DEF_PCP is a number 0-7, or N for no 802.1p tag.
:: ============================================================
set "DEF_DSCP=32"
set "DEF_PCP=N"
set "EXE=VALORANT-Win64-Shipping.exe"
set "PORT_START=7000"
set "PORT_END=8000"
set "PORT2_START=8180"
set "PORT2_END=8181"
:: Voice chat is real-time too, so its UDP ports are marked as well. TCP ports are left alone on purpose.
set "VOICE_NAEU_START=27016"
set "VOICE_NAEU_END=27024"
set "VOICE_AP_START=54000"
set "VOICE_AP_END=54012"

:: ---- Admin check / auto-elevate ----
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting administrator rights...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

:: ---- Ask for DSCP and 802.1p (after elevation, so you only answer once) ----
echo.
echo ============================================================
echo  SETTINGS - press Enter to accept the value in [brackets]
echo ============================================================
echo   DSCP   : 0-63 or a name like EF, CS1, AF21. Router rule must match.
echo   802.1p : 0-7, layer 2 priority tag. N = do not tag.
echo.

:: DSCP names accepted at the prompt, as name:value pairs. DS0-DS7 are read as CS0-CS7.
set "DSCP_NAMES=EF:46 VA:44 LE:1 DF:0 BE:0 DEFAULT:0 CS0:0 CS1:8 CS2:16 CS3:24 CS4:32 CS5:40 CS6:48 CS7:56 AF11:10 AF12:12 AF13:14 AF21:18 AF22:20 AF23:22 AF31:26 AF32:28 AF33:30 AF41:34 AF42:36 AF43:38"

:ask_dscp
set "DSCP="
set /p "DSCP=  DSCP value (0-63 or name) [%DEF_DSCP%]: "
if not defined DSCP set "DSCP=%DEF_DSCP%"
if /i "!DSCP:~0,2!"=="DS" set "DSCP=CS!DSCP:~2!"
set "DSCP_IN=!DSCP!"
for %%P in (%DSCP_NAMES%) do for /f "tokens=1,2 delims=:" %%A in ("%%P") do if /i "!DSCP!"=="%%A" set "DSCP=%%B"
set "BAD=1"
for /l %%N in (0,1,63) do if "!DSCP!"=="%%N" set "BAD="
if defined BAD (
    echo   Not valid - enter 0 to 63, or a name such as EF, CS1, AF21.
    goto :ask_dscp
)
if /i not "!DSCP_IN!"=="!DSCP!" echo   !DSCP_IN! = DSCP !DSCP!

:ask_pcp
set "PCP="
set /p "PCP=  802.1p priority (0-7, or N for none) [%DEF_PCP%]: "
if not defined PCP set "PCP=%DEF_PCP%"
if not defined PCP goto :pcp_done
if /i "!PCP!"=="N" (
    set "PCP="
    goto :pcp_done
)
set "BAD=1"
for /l %%N in (0,1,7) do if "!PCP!"=="%%N" set "BAD="
if defined BAD (
    echo   Not valid - enter a number from 0 to 7, or N for none.
    goto :ask_pcp
)
:pcp_done

set "PCP_ARG="
set "PCP_TXT=none"
if defined PCP (
    set "PCP_ARG=-PriorityValue8021Action !PCP!"
    set "PCP_TXT=!PCP!"
)
echo.
echo  Applying: DSCP !DSCP!, 802.1p !PCP_TXT!

echo.
echo ============================================================
echo  STEP 1: Allow apps to set DSCP/TOS (DisableUserTOSSetting=0)
echo ============================================================
reg add "HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters" /v DisableUserTOSSetting /t REG_DWORD /d 0 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters" /v DisableUserTOSSetting /t REG_DWORD /d 0 /f

echo.
echo ============================================================
echo  STEP 2: Enable QoS Packet Scheduler on network adapters
echo ============================================================
powershell -NoProfile -Command "Get-NetAdapter -Physical | Where-Object Status -eq 'Up' | ForEach-Object { Enable-NetAdapterBinding -Name $_.Name -ComponentID ms_pacer -ErrorAction SilentlyContinue; Write-Host ('Enabled ms_pacer on: ' + $_.Name) }"

:: ---- 802.1p only: the NIC must be allowed to insert priority tags ----
if not defined PCP goto :nic_done
echo.
echo ============================================================
echo  STEP 3: Enable 802.1p priority tagging on network adapters
echo ============================================================
powershell -NoProfile -Command "Get-NetAdapter -Physical | Where-Object Status -eq 'Up' | ForEach-Object { $n = $_.Name; $p = Get-NetAdapterAdvancedProperty -Name $n -RegistryKeyword '*PriorityVLANTag' -ErrorAction SilentlyContinue; if (-not $p) { Write-Host ($n + ': no Priority and VLAN setting in this driver, 802.1p tags may not be sent'); return }; $v = [int]$p.RegistryValue[0]; if ($v -eq 0 -or $v -eq 2) { Write-Host ($n + ': enabling priority tagging, the adapter will reconnect briefly'); Set-NetAdapterAdvancedProperty -Name $n -RegistryKeyword '*PriorityVLANTag' -RegistryValue ($v + 1); Start-Sleep -Seconds 6; Write-Host ($n + ': priority tagging enabled') } else { Write-Host ($n + ': priority tagging already enabled') } }"
:nic_done

echo.
echo ============================================================
echo  STEP 4: Remove old policies and create new ones
echo ============================================================
powershell -NoProfile -Command "Get-NetQosPolicy -Name 'Valorant*' -ErrorAction SilentlyContinue | Remove-NetQosPolicy -Confirm:$false"
powershell -NoProfile -Command "New-NetQosPolicy -Name 'Valorant' -AppPathNameMatchCondition '%EXE%' -DSCPAction %DSCP% %PCP_ARG% | Out-Null; Write-Host 'Created policy: Valorant (by exe), DSCP %DSCP%, 802.1p %PCP_TXT%'"
powershell -NoProfile -Command "New-NetQosPolicy -Name 'ValorantPorts' -IPProtocolMatchCondition UDP -IPDstPortStartMatchCondition %PORT_START% -IPDstPortEndMatchCondition %PORT_END% -DSCPAction %DSCP% %PCP_ARG% | Out-Null; Write-Host 'Created policy: ValorantPorts (UDP %PORT_START%-%PORT_END%), DSCP %DSCP%, 802.1p %PCP_TXT%'"
powershell -NoProfile -Command "New-NetQosPolicy -Name 'ValorantPorts2' -IPProtocolMatchCondition UDP -IPDstPortStartMatchCondition %PORT2_START% -IPDstPortEndMatchCondition %PORT2_END% -DSCPAction %DSCP% %PCP_ARG% | Out-Null; Write-Host 'Created policy: ValorantPorts2 (UDP %PORT2_START%-%PORT2_END%), DSCP %DSCP%, 802.1p %PCP_TXT%'"
powershell -NoProfile -Command "New-NetQosPolicy -Name 'ValorantVoiceNAEU' -IPProtocolMatchCondition UDP -IPDstPortStartMatchCondition %VOICE_NAEU_START% -IPDstPortEndMatchCondition %VOICE_NAEU_END% -DSCPAction %DSCP% %PCP_ARG% | Out-Null; Write-Host 'Created policy: ValorantVoiceNAEU (UDP %VOICE_NAEU_START%-%VOICE_NAEU_END%), DSCP %DSCP%, 802.1p %PCP_TXT%'"
powershell -NoProfile -Command "New-NetQosPolicy -Name 'ValorantVoiceAP' -IPProtocolMatchCondition UDP -IPDstPortStartMatchCondition %VOICE_AP_START% -IPDstPortEndMatchCondition %VOICE_AP_END% -DSCPAction %DSCP% %PCP_ARG% | Out-Null; Write-Host 'Created policy: ValorantVoiceAP (UDP %VOICE_AP_START%-%VOICE_AP_END%), DSCP %DSCP%, 802.1p %PCP_TXT%'"

echo.
echo ============================================================
echo  STEP 5: Refresh policy
echo ============================================================
gpupdate /target:computer /force >nul 2>&1
echo Done.

echo.
echo ************************************************************
echo  RESULTS
echo ************************************************************
echo.
echo --- Registry: DisableUserTOSSetting (should be 0x0) ---
reg query "HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters" /v DisableUserTOSSetting
reg query "HKLM\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters" /v DisableUserTOSSetting

echo.
echo --- QoS Packet Scheduler binding (Enabled = True) ---
powershell -NoProfile -Command "Get-NetAdapterBinding -ComponentID ms_pacer | Where-Object { (Get-NetAdapter -Name $_.Name).Status -eq 'Up' } | Format-Table Name, DisplayName, Enabled -AutoSize"

echo.
echo --- Active QoS policies (-1 = not set) ---
powershell -NoProfile -Command "Get-NetQosPolicy | Where-Object Name -like 'Valorant*' | Format-Table Name, AppPathName, IPProtocol, IPDstPortStart, IPDstPortEnd, DSCPValue, PriorityValue -AutoSize"

if not defined PCP goto :nic_check_done
echo --- NIC priority tagging, RegistryValue 1 or 3 = 802.1p tags can be sent ---
powershell -NoProfile -Command "Get-NetAdapterAdvancedProperty -RegistryKeyword '*PriorityVLANTag' -ErrorAction SilentlyContinue | Where-Object { (Get-NetAdapter -Name $_.Name -ErrorAction SilentlyContinue).Status -eq 'Up' } | Format-Table Name, DisplayName, DisplayValue, RegistryValue -AutoSize"
:nic_check_done

echo --- Valorant running? ---
tasklist /fi "imagename eq %EXE%" | find /i "%EXE%" >nul
if %errorlevel%==0 (
    echo Valorant is running. Restart it so the policy applies.
) else (
    echo Valorant is not running. Policy will apply when you launch it.
)

echo.
echo --- Quick ping test (latency/jitter baseline) ---
ping -n 8 1.1.1.1 | findstr /i "Minimum Average Maximum Lost"

echo.
echo ************************************************************
echo  CHECKLIST
echo   - DisableUserTOSSetting needs a REBOOT to take effect.
echo   - Router: Upstream 45 Mbps, PQ, DSCP/TC Mark enabled, Save.
echo   - Router rule must match DSCP !DSCP!.
if defined PCP echo   - 802.1p !PCP!: the router port must honor 802.1p. If you get lag or packet loss, run again and answer N.
echo   - Use Ethernet, not Wi-Fi.
echo   - To undo: powershell Remove-NetQosPolicy -Name "Valorant*"
echo ************************************************************
echo.
choice /c YN /m "Reboot now to finish applying"
if %errorlevel%==1 shutdown /r /t 5 /c "Rebooting to apply QoS settings"
echo.
pause
endlocal
