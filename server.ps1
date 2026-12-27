# Zebra RSM 534 (Serial Number) / 541 (BT MAC) -> HTTP bridge service
# Uses the installed CoreScanner COM API (CoreScanner.CoreScanner)
# Compatible with Windows PowerShell 5.1 (also works on PowerShell 7 on Windows)
#
# Usage: powershell -ExecutionPolicy Bypass -File server.ps1 [-OpenBrowser]
param(
    [switch]$OpenBrowser
)

$ErrorActionPreference = "Stop"

# ==================== Config ====================
$PORT             = 8787
$SCANNER_ID       = "1"     # Preferred scanner / cradle ID reported by CoreScanner; falls back to detected scanner
$CMD_RSM_ATTR_GET = 5001    # RSM_ATTR_GET (NOT 1003)
$CMD_SWITCH_HOST  = 6200    # DEVICE_SWITCH_HOST_MODE
$HOST_MODE_SNAPI  = "XUA-45001-9"  # USB-SNAPI with Imaging (123Scan switches to this while open)
$SWITCH_WAIT_SEC  = 15      # Max seconds to wait for the cradle to re-enumerate as SNAPI
$ATTR_SERIAL      = "534"   # RSM attribute: serial number
$ATTR_BT_MAC      = "541"   # RSM attribute: Bluetooth MAC
$APP_HANDLE       = 0       # 0 works with this SDK build; non-zero handles can make Open() return status 100

# Fallback paths for Interop.CoreScanner.dll (only needed if the COM ProgID is not registered)
$SDK_CANDIDATES = @(
    "C:\Program Files\Zebra Technologies\Barcode Scanners\Common\Interop.CoreScanner.dll",
    "C:\Program Files (x86)\Zebra Technologies\Barcode Scanners\Common\Interop.CoreScanner.dll",
    "D:\Scanner SDK\Sample Applications\bin\Interop.CoreScanner.dll",
    "C:\Program Files (x86)\Zebra Scanner SDK\CoreScanner.NET.dll",
    "C:\Program Files\Zebra Scanner SDK\CoreScanner.NET.dll"
)

# ==================== State ====================
$script:coreScanner   = $null
$script:scannerId     = $SCANNER_ID
$script:scannerList   = @()
$script:activeScanner = $null
$script:lastGoodKey   = ""
$script:lastError     = $null
# Session-only state (kept in memory; cleared automatically when the service restarts)
$script:history       = New-Object System.Collections.ArrayList
$script:currentInfo   = $null
$script:previousInfo  = $null
$script:lastChangeAt  = $null

# ==================== SDK connection ====================
function New-CoreScannerCom {
    # Preferred: instantiate the registered COM server directly
    try {
        return (New-Object -ComObject CoreScanner.CoreScanner -ErrorAction Stop)
    } catch {
        # Fallback: load the interop assembly, then retry COM
        foreach ($p in $SDK_CANDIDATES) {
            if (-not (Test-Path $p)) { continue }
            try {
                Add-Type -Path $p -ErrorAction Stop
                $cs = New-Object -ComObject CoreScanner.CoreScanner -ErrorAction Stop
                Write-Host "[SDK] Loaded interop: $p"
                return $cs
            } catch {
                Write-Warning "[SDK] Failed to load $p : $($_.Exception.Message)"
            }
        }
    }
    $hint = "CoreScanner COM object not available. Is the Zebra Scanner SDK (CoreScanner service) installed? " +
            "Run '$PSScriptRoot\sdk\install-sdk.bat' as administrator (bundled installer), then restart start.bat."
    throw $hint
}

function Initialize-CoreScanner {
    $cs = New-CoreScannerCom

    # Open connection. ScannerTypesAll = 1
    $scannerTypes = [int16[]]@(1)
    $status = [int]0
    $cs.Open([int]$APP_HANDLE, $scannerTypes, [int16]1, [ref]$status)
    if ($status -ne 0) {
        try { [System.Runtime.InteropServices.Marshal]::ReleaseComObject($cs) | Out-Null } catch { }
        throw "CoreScanner.Open failed with status $status (is the CoreScanner service running?)"
    }

    $script:coreScanner = $cs
    $script:lastError = $null
    Write-Host "[SDK] CoreScanner connected"
}

function Close-CoreScanner {
    if ($script:coreScanner) {
        try {
            $c = [int]0
            $script:coreScanner.Close([int]$APP_HANDLE, [ref]$c)
        } catch { }
        try { [System.Runtime.InteropServices.Marshal]::ReleaseComObject($script:coreScanner) | Out-Null } catch { }
        $script:coreScanner = $null
    }
}

function Ensure-CoreScanner {
    if ($script:coreScanner) { return }
    try {
        Initialize-CoreScanner
    } catch {
        $script:lastError = $_.Exception.Message
        throw $script:lastError
    }
}

function Get-ScannerList {
    Ensure-CoreScanner

    $count  = [int16]0
    $ids    = New-Object int[] 32
    $xml    = [string]''
    $status = [int]0
    $script:coreScanner.GetScanners([ref]$count, $ids, [ref]$xml, [ref]$status)
    if ($status -ne 0) {
        throw "CoreScanner.GetScanners failed with status $status"
    }

    # Scanner info is taken from the returned XML (the int[] out param is not filled reliably by this SDK build)
    $list = @()
    if ($xml -and $xml.Trim()) {
        [xml]$scanDoc = $xml
        foreach ($node in $scanDoc.SelectNodes('//scanner')) {
            $idNode = $node.SelectSingleNode('scannerID')
            if (-not $idNode) { continue }
            $serialNode = $node.SelectSingleNode('serialnumber')
            $modelNode  = $node.SelectSingleNode('modelnumber')
            $serial = ""
            $model  = ""
            if ($serialNode) { $serial = $serialNode.InnerText.Trim() }
            if ($modelNode)  { $model  = $modelNode.InnerText.Trim() }
            $item = [pscustomobject]@{
                id     = $idNode.InnerText.Trim()
                serial = $serial
                model  = $model
                type   = $node.GetAttribute('type')
            }
            $list += $item
        }
    }

    $script:scannerList = @($list)
    return $script:scannerList
}

function Get-ScannerKey($s) {
    if (-not $s) { return "" }
    return ("{0}|{1}|{2}" -f $s.id, $s.serial, $s.model)
}

function Select-ActiveScanner($list, [string]$preferSerial = "", [string]$preferModel = "") {
    $list = @($list)
    if ($list.Count -eq 0) {
        if ($script:activeScanner) {
            Write-Host "[SDK] Scanner disconnected (was ID=$($script:activeScanner.id), serial=$($script:activeScanner.serial))"
        }
        $script:activeScanner = $null
        $script:scannerId = ""
        $script:lastGoodKey = ""
        return $null
    }

    $chosen = $null
    # Prefer the same physical device (serial/model) when it re-enumerates with a new scanner ID
    if ($preferSerial) {
        foreach ($s in $list) {
            if ([string]$s.serial -eq $preferSerial -and (-not $preferModel -or [string]$s.model -eq $preferModel)) {
                $chosen = $s; break
            }
        }
    }
    if (-not $chosen -and $SCANNER_ID) {
        foreach ($s in $list) { if ($s.id -eq $SCANNER_ID) { $chosen = $s; break } }
    }
    if (-not $chosen -and $script:activeScanner) {
        foreach ($s in $list) { if ($s.id -eq $script:activeScanner.id) { $chosen = $s; break } }
    }
    if (-not $chosen) { $chosen = $list[0] }

    $prevKey = Get-ScannerKey $script:activeScanner
    $newKey  = Get-ScannerKey $chosen
    if ($newKey -ne $prevKey) {
        Write-Host "[SDK] Active scanner: ID=$($chosen.id), model=$($chosen.model), serial=$($chosen.serial)"
    }

    $script:activeScanner = $chosen
    $script:scannerId = $chosen.id
    return $chosen
}

# ==================== JSON helpers ====================
function Escape-Json([string]$s) {
    if ($null -eq $s) { return "" }
    return $s.Replace('\','\\').Replace('"','\"').Replace("`n",'\n').Replace("`r",'\r').Replace("`t",'\t')
}

function Format-MacColon($bytes) {
    if (-not $bytes -or $bytes.Count -lt 6) { return "" }
    return (($bytes | ForEach-Object { "{0:X2}" -f $_ }) -join ':')
}

function New-DeviceSnapshot($info, $scanner) {
    $model = ""
    $scannerId = ""
    if ($scanner) {
        $model = [string]$scanner.model
        $scannerId = [string]$scanner.id
    }
    $bytes = @()
    if ($info.macBytes) { $bytes = @($info.macBytes) }
    return [pscustomobject]@{
        serialNumber = [string]$info.serialNumber
        macBytes     = $bytes
        macHex       = [string]$info.macHex
        macColon     = (Format-MacColon $bytes)
        pairingCode  = [string]$info.pairingCode
        model        = $model
        scannerId    = $scannerId
        at           = (Get-Date).ToString("o")
    }
}

function Build-DeviceSnapshotJson($snap) {
    if (-not $snap) { return "null" }
    $sn = Escape-Json ([string]$snap.serialNumber)
    $bytesCsv = ""
    if ($snap.macBytes -and $snap.macBytes.Count -gt 0) {
        $bytesCsv = (($snap.macBytes | ForEach-Object { "$_" }) -join ",")
    }
    $macHex    = Escape-Json ([string]$snap.macHex)
    $macColon  = Escape-Json ([string]$snap.macColon)
    $pairing   = Escape-Json ([string]$snap.pairingCode)
    $model     = Escape-Json ([string]$snap.model)
    $scannerId = Escape-Json ([string]$snap.scannerId)
    $at        = Escape-Json ([string]$snap.at)
    return '{"serialNumber":"' + $sn + '","macBytes":[' + $bytesCsv + '],"macHex":"' + $macHex + '","macColon":"' + $macColon + '","pairingCode":"' + $pairing + '","model":"' + $model + '","scannerId":"' + $scannerId + '","at":"' + $at + '"}'
}

function Build-HistoryEntryJson($h) {
    if (-not $h) { return "null" }
    $sn = Escape-Json ([string]$h.serialNumber)
    $bytesCsv = ""
    if ($h.macBytes -and $h.macBytes.Count -gt 0) {
        $bytesCsv = (($h.macBytes | ForEach-Object { "$_" }) -join ",")
    }
    $macHex     = Escape-Json ([string]$h.macHex)
    $macColon   = Escape-Json ([string]$h.macColon)
    $pairing    = Escape-Json ([string]$h.pairingCode)
    $model      = Escape-Json ([string]$h.model)
    $scannerId  = Escape-Json ([string]$h.scannerId)
    $firstSeen  = Escape-Json ([string]$h.firstSeen)
    $lastSeen   = Escape-Json ([string]$h.lastSeen)
    return '{"serialNumber":"' + $sn + '","macBytes":[' + $bytesCsv + '],"macHex":"' + $macHex + '","macColon":"' + $macColon + '","pairingCode":"' + $pairing + '","model":"' + $model + '","scannerId":"' + $scannerId + '","firstSeen":"' + $firstSeen + '","lastSeen":"' + $lastSeen + '"}'
}

function Build-Json($info) {
    $sn = Escape-Json ([string]$info.serialNumber)
    $bytesCsv = ""
    if ($info.macBytes -and $info.macBytes.Count -gt 0) {
        $bytesCsv = (($info.macBytes | ForEach-Object { "$_" }) -join ",")
    }
    $macHex  = Escape-Json ([string]$info.macHex)
    $pairing = Escape-Json ([string]$info.pairingCode)

    $changed = "false"
    if ($info.ContainsKey('changed') -and $info['changed']) { $changed = "true" }
    $changeId = ""
    if ($info.ContainsKey('changeId') -and $info['changeId']) {
        $changeId = Escape-Json ([string]$info['changeId'])
    }
    $prevJson = "null"
    if ($info.ContainsKey('previous') -and $info['previous']) {
        $prevJson = Build-DeviceSnapshotJson ($info['previous'])
    }

    return '{"serialNumber":"' + $sn + '","macBytes":[' + $bytesCsv + '],"macHex":"' + $macHex + '","pairingCode":"' + $pairing + '","changed":' + $changed + ',"changeId":"' + $changeId + '","previous":' + $prevJson + '}'
}

function Build-HistoryJson {
    $parts = @()
    foreach ($h in $script:history) {
        $parts += (Build-HistoryEntryJson $h)
    }
    $devicesJson = '[' + ($parts -join ',') + ']'
    return '{"ok":true,"count":' + $script:history.Count + ',"devices":' + $devicesJson + '}'
}

function Build-StatusJson($st) {
    $obj = @{
        ok           = $st.ok
        connected    = $st.connected
        ready        = $st.ready
        scanners     = [object[]]$st.scanners
        active       = $st.active
        lastGoodKey  = $st.lastGoodKey
        historyCount = $st.historyCount
        error        = $st.error
    }
    return ($obj | ConvertTo-Json -Depth 6 -Compress)
}

# ---------- Session history / mainboard change tracking ----------
function Add-HistorySnapshot($snap) {
    $id = $snap.serialNumber + "|" + $snap.macHex
    for ($i = 0; $i -lt $script:history.Count; $i++) {
        $h = $script:history[$i]
        if (([string]$h.serialNumber + "|" + [string]$h.macHex) -eq $id) {
            $h.lastSeen  = $snap.at
            $h.model     = $snap.model
            $h.scannerId = $snap.scannerId
            $script:history.RemoveAt($i)
            $script:history.Insert(0, $h)
            return
        }
    }
    $entry = [pscustomobject]@{
        serialNumber = $snap.serialNumber
        macBytes     = $snap.macBytes
        macHex       = $snap.macHex
        macColon     = $snap.macColon
        pairingCode  = $snap.pairingCode
        model        = $snap.model
        scannerId    = $snap.scannerId
        firstSeen    = $snap.at
        lastSeen     = $snap.at
    }
    $script:history.Insert(0, $entry)
}

function Register-DeviceRead($info, $scanner) {
    $snap = New-DeviceSnapshot $info $scanner
    $id = $snap.serialNumber + "|" + $snap.macHex

    $currentId = ""
    if ($script:currentInfo) {
        $currentId = [string]$script:currentInfo.serialNumber + "|" + [string]$script:currentInfo.macHex
    }
    if ($script:currentInfo -and $id -ne $currentId) {
        # Different mainboard detected: remember the previous one for the UI notice
        $script:previousInfo = $script:currentInfo
        $script:lastChangeAt = $snap.at
    }
    $script:currentInfo = $snap
    Add-HistorySnapshot $snap

    $changed = $false
    if ($script:previousInfo) {
        $prevId = [string]$script:previousInfo.serialNumber + "|" + [string]$script:previousInfo.macHex
        if ($prevId -ne $id) { $changed = $true }
    }
    $changeId = ""
    if ($script:lastChangeAt) { $changeId = [string]$script:lastChangeAt }

    $info['changed']  = $changed
    $info['previous'] = $script:previousInfo
    $info['changeId'] = $changeId
}

function Clear-DeviceHistory {
    $count = $script:history.Count
    $script:history.Clear()
    $script:previousInfo = $null
    $script:lastChangeAt = $null
    return $count
}

# ==================== Query device info ====================
function Invoke-ExecCommand([int]$opcode, [string]$inXml) {
    $outXml = [string]''
    $status = [int]0
    $in     = [string]$inXml
    $script:coreScanner.ExecCommand($opcode, [ref]$in, [ref]$outXml, [ref]$status)
    return @{ Status = $status; OutXml = $outXml }
}

function Convert-MacToBytes([string]$raw) {
    if (-not $raw) { return @() }
    # Keep only hex digits: "0x78 0xb8 ..." / "78:B8:..." / "78B8..." all become "78b8..."
    $cleaned = ($raw -replace '(?i)0x','') -replace '[^0-9A-Fa-f]',''
    $bytes = @()
    if ($cleaned.Length -eq 12) {
        for ($i = 0; $i -lt 12; $i += 2) {
            $bytes += [Convert]::ToByte($cleaned.Substring($i, 2), 16)
        }
    }
    return $bytes
}

function Test-IsHidKeyboardScanner($s) {
    if (-not $s) { return $false }
    return ([string]$s.type -match 'HIDKB')
}

function Invoke-SwitchHostMode([string]$scannerId, [string]$hostMode) {
    # Same call 123Scan makes on startup: silent=TRUE, permanent=FALSE
    $xml = '<inArgs><scannerID>' + $scannerId + '</scannerID><cmdArgs>' +
           '<arg-string>' + $hostMode + '</arg-string>' +
           '<arg-bool>TRUE</arg-bool><arg-bool>FALSE</arg-bool>' +
           '</cmdArgs></inArgs>'
    return Invoke-ExecCommand $CMD_SWITCH_HOST $xml
}

# Sends RSM_ATTR_GET for serial (534) + BT MAC (541) to the given scanner and parses the response.
function Read-ScannerDeviceInfo($scanner) {
    $inXml = '<inArgs><scannerID>' + $scanner.id + '</scannerID>' +
             '<cmdArgs><arg-xml><attrib_list>' + $ATTR_SERIAL + ',' + $ATTR_BT_MAC + '</attrib_list></arg-xml></cmdArgs></inArgs>'

    $res = Invoke-ExecCommand $CMD_RSM_ATTR_GET $inXml
    if ($res.Status -ne 0) {
        throw "RSM_ATTR_GET (opcode $CMD_RSM_ATTR_GET) failed with status $($res.Status)"
    }
    if (-not $res.OutXml) { throw "Empty response XML from scanner (device not ready yet)" }

    [xml]$doc = $res.OutXml

    # Collect <attribute><id>..</id><value>..</value></attribute> pairs
    $attrs = @{}
    foreach ($node in $doc.SelectNodes('//attribute')) {
        $idNode  = $node.SelectSingleNode('id')
        $valNode = $node.SelectSingleNode('value')
        if ($idNode -and $valNode) {
            $attrs[$idNode.InnerText.Trim()] = $valNode.InnerText.Trim()
        }
    }

    $result = @{
        serialNumber = ""
        macBytes     = @()
        macHex       = ""
        pairingCode  = ""
    }

    # Serial number: RSM 534, fallback to <serialnumber>
    if ($attrs.ContainsKey($ATTR_SERIAL) -and $attrs[$ATTR_SERIAL]) {
        $result.serialNumber = $attrs[$ATTR_SERIAL]
    } else {
        $snNode = $doc.SelectSingleNode('//serialnumber')
        if ($snNode) { $result.serialNumber = $snNode.InnerText.Trim() }
    }

    # Bluetooth MAC: RSM 541
    if ($attrs.ContainsKey($ATTR_BT_MAC) -and $attrs[$ATTR_BT_MAC]) {
        $bytes = Convert-MacToBytes $attrs[$ATTR_BT_MAC]
        $result.macBytes = $bytes
        if ($bytes.Count -gt 0) {
            $result.macHex      = (($bytes | ForEach-Object { "0x{0:X2}" -f $_ }) -join ' ')
            $compact            = (($bytes | ForEach-Object { "{0:X2}" -f $_ }) -join '')
            $result.pairingCode = "^3B" + $compact
        }
    }

    return $result
}

function Get-DeviceInfo {
    $lastErr = $null

    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        $switchAttempted = $false
        try {
            # Re-enumerate on every request so a newly plugged / swapped cradle is picked up automatically
            $list   = @(Get-ScannerList)
            $active = Select-ActiveScanner $list
            if (-not $active) { throw "No scanner connected" }

            if (Test-IsHidKeyboardScanner $active) {
                # The STB3678 cradle boots in USB HID keyboard mode, where RSM_ATTR_GET fails.
                # 123Scan normally switches it to SNAPI while it is open; do the same here so the
                # bridge works without 123Scan. The switch is silent + non-permanent, like 123Scan.
                $switchAttempted = $true
                Write-Host "[SDK] Scanner ID=$($active.id) is in HID keyboard mode ($($active.type)); switching to SNAPI..."
                $sw = Invoke-SwitchHostMode $active.id $HOST_MODE_SNAPI
                if ($sw.Status -ne 0) {
                    throw "DEVICE_SWITCH_HOST_MODE (opcode $CMD_SWITCH_HOST) failed with status $($sw.Status)"
                }

                $prevSerial = [string]$active.serial
                $prevModel  = [string]$active.model
                $deadline   = (Get-Date).AddSeconds($SWITCH_WAIT_SEC)
                $seenSnapi  = $false
                while ((Get-Date) -lt $deadline) {
                    Start-Sleep -Milliseconds 500
                    try {
                        $list = @(Get-ScannerList)
                    } catch {
                        continue
                    }
                    $cand = Select-ActiveScanner $list $prevSerial $prevModel
                    if (-not $cand -or (Test-IsHidKeyboardScanner $cand)) { continue }
                    $seenSnapi = $true
                    try {
                        $result = Read-ScannerDeviceInfo $cand
                        $script:lastGoodKey = Get-ScannerKey $cand
                        $script:lastError   = $null
                        Register-DeviceRead $result $cand
                        Write-Host "[SDK] Switched to SNAPI (ID=$($cand.id), type=$($cand.type)); device info read OK"
                        return $result
                    } catch {
                        # Re-enumerated but not activated yet: keep waiting/retrying until the deadline
                        $lastErr = $_.Exception.Message
                    }
                }
                if (-not $seenSnapi) {
                    throw "Timed out after $SWITCH_WAIT_SEC s waiting for scanner to re-enumerate in SNAPI mode"
                }
                throw "Scanner switched to SNAPI but RSM_ATTR_GET is still failing: $lastErr"
            }

            $result = Read-ScannerDeviceInfo $active
            $script:lastGoodKey = Get-ScannerKey $active
            $script:lastError = $null
            Register-DeviceRead $result $active
            return $result
        } catch {
            $lastErr = $_.Exception.Message
            # Do not restart a timed-out host-mode switch in the same request (avoids doubling the wait);
            # for other failures reconnect once in case the COM handle / device is stale.
            if ($attempt -eq 0 -and -not $switchAttempted) {
                Close-CoreScanner
                Start-Sleep -Milliseconds 250
            } elseif ($switchAttempted) {
                break
            }
        }
    }

    $script:lastError = $lastErr
    $script:lastGoodKey = ""
    throw $lastErr
}

function Get-BridgeStatus {
    $err = $null
    try {
        $list = @(Get-ScannerList)
        Select-ActiveScanner $list | Out-Null
    } catch {
        $err = $_.Exception.Message
        Close-CoreScanner
        $script:scannerList = @()
        $script:activeScanner = $null
        $script:lastGoodKey = ""
        $script:lastError = $err
    }

    $key = Get-ScannerKey $script:activeScanner
    return @{
        ok           = ($null -eq $err)
        connected    = ($null -ne $script:activeScanner)
        ready        = ($null -ne $script:activeScanner -and $key -ne "" -and $script:lastGoodKey -eq $key)
        scanners     = @($script:scannerList)
        active       = $script:activeScanner
        lastGoodKey  = $script:lastGoodKey
        historyCount = $script:history.Count
        error        = $err
    }
}

function Send-Response($res, [int]$code, [string]$contentType, [byte[]]$buf) {
    $res.StatusCode      = $code
    $res.ContentType     = $contentType
    $res.ContentLength64 = $buf.Length
    if ($buf.Length -gt 0) {
        $res.OutputStream.Write($buf, 0, $buf.Length)
    }
}

function Send-Json($res, [int]$code, [string]$json) {
    $buf = [System.Text.Encoding]::UTF8.GetBytes($json)
    Send-Response $res $code "application/json; charset=utf-8" $buf
}

# ==================== Start HTTP server ====================
$listener = $null
try {
    $listener = New-Object System.Net.HttpListener
    # Listen on both loopback names so http://127.0.0.1:PORT/ and http://localhost:PORT/ both work
    foreach ($prefix in @("http://127.0.0.1:$PORT/", "http://localhost:$PORT/")) {
        try { $listener.Prefixes.Add($prefix) } catch { Write-Warning "[HTTP] Cannot add prefix ${prefix}: $($_.Exception.Message)" }
    }
    $listener.Start()
} catch {
    # If the service is already running, just open the existing page (handy when start.bat is run twice)
    $alreadyRunning = $false
    foreach ($probeUrl in @("http://127.0.0.1:$PORT/deviceinfo", "http://localhost:$PORT/deviceinfo")) {
        try {
            $probe = Invoke-WebRequest -UseBasicParsing -Uri $probeUrl -TimeoutSec 2
            if ($probe.StatusCode -eq 200) { $alreadyRunning = $true; break }
        } catch { }
    }
    if ($alreadyRunning) {
        Write-Host "[INFO] Zebra bridge service is already running on port $PORT"
        Close-CoreScanner
        if ($OpenBrowser) {
            Write-Host " Opening http://127.0.0.1:$PORT/ in default browser..."
            try { Start-Process "http://127.0.0.1:$PORT/" } catch { Write-Warning "[HTTP] Cannot open browser: $($_.Exception.Message)" }
        }
        exit 0
    }
    Write-Host "[ERROR] Cannot start HTTP service: $($_.Exception.Message)"
    Write-Host "Hint: port $PORT may already be in use by another program"
    exit 1
}

# Connect to the scanner SDK after the port is bound (so a second start.bat run never touches the SDK).
# Having no scanner connected at startup is fine: the service keeps running and detects it when plugged in.
try {
    Initialize-CoreScanner
} catch {
    $script:lastError = $_.Exception.Message
    Write-Warning "[SDK] Not initialized: $($script:lastError)"
    Write-Warning "[SDK] /status and /deviceinfo will retry initialization automatically."
}

Write-Host "========================================"
Write-Host " Zebra bridge service started"
Write-Host " Web UI:      http://127.0.0.1:$PORT/"
Write-Host " Device API:  http://127.0.0.1:$PORT/deviceinfo"
Write-Host " Status API:  http://127.0.0.1:$PORT/status"
Write-Host " History API: http://127.0.0.1:$PORT/history"
Write-Host " Press Ctrl+C to stop"
Write-Host "========================================"

if ($OpenBrowser) {
    Write-Host " Opening http://127.0.0.1:$PORT/ in default browser..."
    try { Start-Process "http://127.0.0.1:$PORT/" } catch { Write-Warning "[HTTP] Cannot open browser: $($_.Exception.Message)" }
}

$indexPath = Join-Path $PSScriptRoot "index.html"

try {
    while ($listener.IsListening) {
        try {
            $ctx = $listener.GetContext()
            $req = $ctx.Request
            $res = $ctx.Response
            $path = $req.Url.AbsolutePath
            $method = $req.HttpMethod

            $res.Headers.Add("Access-Control-Allow-Origin","*")
            $res.Headers.Add("Access-Control-Allow-Methods","GET, POST, DELETE, OPTIONS")
            $res.Headers.Add("Access-Control-Allow-Headers","Content-Type")
            $res.Headers.Add("Cache-Control","no-store")

            if ($method -eq "OPTIONS") {
                $res.StatusCode = 200
                $res.Close()
                continue
            }

            if (($path -eq "/" -or $path -eq "/index.html") -and $method -eq "GET") {
                if (Test-Path -LiteralPath $indexPath) {
                    $buf = [System.IO.File]::ReadAllBytes($indexPath)
                    Send-Response $res 200 "text/html; charset=utf-8" $buf
                } else {
                    Send-Json $res 404 '{"error":"index.html not found"}'
                }
            } elseif ($path -eq "/history" -and $method -eq "GET") {
                $json = Build-HistoryJson
                Send-Json $res 200 $json
                Write-Host "[GET] /history -> 200 ($($script:history.Count) device(s))"
            } elseif (($path -eq "/history" -and ($method -eq "DELETE" -or $method -eq "POST")) -or ($path -eq "/history/clear" -and $method -eq "POST")) {
                $cleared = Clear-DeviceHistory
                Send-Json $res 200 ('{"ok":true,"cleared":' + $cleared + '}')
                Write-Host "[HTTP] $method $path -> history cleared ($cleared device(s))"
            } elseif ($path -eq "/status" -and $method -eq "GET") {
                try {
                    $st = Get-BridgeStatus
                    $json = Build-StatusJson $st
                    Send-Json $res 200 $json
                } catch {
                    $msg  = Escape-Json $_.Exception.Message
                    Send-Json $res 500 ('{"ok":false,"error":"' + $msg + '"}')
                }
            } elseif ($path -eq "/deviceinfo" -and $method -eq "GET") {
                try {
                    $info = Get-DeviceInfo
                    $json = Build-Json $info
                    Send-Json $res 200 $json
                    Write-Host "[GET] /deviceinfo -> 200 (SN=$($info.serialNumber), MAC=$($info.macHex))"
                } catch {
                    $msg  = Escape-Json $_.Exception.Message
                    $json = '{"error":"' + $msg + '"}'
                    Send-Json $res 503 $json
                    Write-Host "[GET] /deviceinfo -> 503 $($_.Exception.Message)"
                }
            } elseif ($path -eq "/favicon.ico" -and $method -eq "GET") {
                $res.StatusCode = 204
                $res.ContentLength64 = 0
            } else {
                Send-Json $res 404 '{"error":"not found"}'
            }

            $res.Close()
        } catch {
            Write-Warning "Request handling error: $($_.Exception.Message)"
        }
    }
} finally {
    Close-CoreScanner
    if ($listener) { try { $listener.Stop(); $listener.Close() } catch { } }
}
