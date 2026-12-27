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

# Printing (BarTender automation via BTXML). Settings are edited in the web UI and persisted here.
$PRINT_SETTINGS_PATH   = Join-Path $PSScriptRoot "print-config.json"
$DEFAULT_LABEL_TEMPLATE = Join-Path $PSScriptRoot "labels\pairing.btw"
$PRINT_TIMEOUT_SEC     = 20
$PRINT_TEMPLATE_MAX_BYTES = 52428800

# Offline license verification. The public key is embedded below; the matching private key must be kept offline.
$LICENSE_PATH    = Join-Path $PSScriptRoot "license.json"
$LICENSE_PRODUCT = "zebra-bridge"
# >>> LICENSE PUBLIC KEY >>>
$LICENSE_PUBLIC_KEY_XML = @'
<RSAKeyValue><Modulus>lXLmDdnIxRebm7v0HZhjGnuelfOitE/riIkg79hbDpvZLg7UFwxZwsaZwpjbYZ2TwN7MqVhxubpgXg8n7JarFLeNBkJeTUOFDTwKqdelWufY+tCtIVCbq+88sFOigU+EPKnmeVDZd9IwnQQQcrydETNCYyK0Rf9zl4xANAL6iynTbN0a2cUhfvmLHWO94Koc8O0rCKC23D4CKS5zHbBXYW0ArYasyWXdf63+Q8R3toKz2/dyshR3JD74/ZalMGqueG4+wTbve58UJR+mZDcIOiLjMMceZbSGEMvKedk5SqpA7w8MHlB46UGb1prDpRJWuuTnMYFThgTnfKUouktYXw==</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>
'@
# <<< LICENSE PUBLIC KEY <<<
$BARTENDER_CANDIDATES = @(
    "C:\Program Files\Seagull\BarTender Suite\bartend.exe",
    "C:\Program Files (x86)\Seagull\BarTender Suite\bartend.exe",
    "C:\Program Files\Seagull\BarTender 2025\bartend.exe",
    "C:\Program Files\Seagull\BarTender 2024\bartend.exe",
    "C:\Program Files\Seagull\BarTender 2022\bartend.exe",
    "C:\Program Files\Seagull\BarTender 2021\bartend.exe",
    "C:\Program Files\Seagull\BarTender 2019\bartend.exe",
    "C:\Program Files (x86)\Seagull\BarTender 2022\bartend.exe",
    "C:\Program Files (x86)\Seagull\BarTender 2021\bartend.exe",
    "C:\Program Files (x86)\Seagull\BarTender 2019\bartend.exe"
)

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
$script:printSettings = $null
$script:printBusy     = $false
$script:printedDevices = @{}
$script:lastPrint     = $null
$script:tripleSlots   = @($null, $null, $null)
$script:triplePrinted = @{}
$script:tripleLastPrint = $null
$script:licenseStatus = $null
$script:machineCodeCache = ""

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
    $lastPrintedAt = Escape-Json ([string]$h.lastPrintedAt)
    $printCount = 0
    if ($h.printCount) { $printCount = [int]$h.printCount }
    return '{"serialNumber":"' + $sn + '","macBytes":[' + $bytesCsv + '],"macHex":"' + $macHex + '","macColon":"' + $macColon + '","pairingCode":"' + $pairing + '","model":"' + $model + '","scannerId":"' + $scannerId + '","firstSeen":"' + $firstSeen + '","lastSeen":"' + $lastSeen + '","printCount":' + $printCount + ',"lastPrintedAt":"' + $lastPrintedAt + '"}'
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
        printCount   = 0
        lastPrintedAt = ""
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
    $script:printedDevices = @{}
    $script:lastPrint = $null
    return $count
}

# ==================== Offline license (machine code + RSA signature) ====================
function Get-MachineIdentityRaw {
    $parts = New-Object System.Collections.ArrayList
    $onWindows = ($env:OS -eq "Windows_NT") -or ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
    if ($onWindows) {
        try {
            $guid = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name 'MachineGuid' -ErrorAction Stop).MachineGuid
            if ($guid) { [void]$parts.Add('machineGuid=' + ([string]$guid).Trim().ToLowerInvariant()) }
        } catch { }
        try {
            $uuid = $null
            try {
                $csp = Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction Stop | Select-Object -First 1
                if ($csp -and $csp.UUID) { $uuid = [string]$csp.UUID }
            } catch { }
            if (-not $uuid) {
                try {
                    $csp = Get-WmiObject -Class Win32_ComputerSystemProduct -ErrorAction Stop | Select-Object -First 1
                    if ($csp -and $csp.UUID) { $uuid = [string]$csp.UUID }
                } catch { }
            }
            if ($uuid) { [void]$parts.Add('systemUuid=' + $uuid.Trim().ToLowerInvariant()) }
        } catch { }
        try {
            $sysDrive = [string]$env:SystemDrive
            if (-not $sysDrive) { $sysDrive = 'C:' }
            $vol = $null
            try {
                $ld = Get-CimInstance -ClassName Win32_LogicalDisk -Filter ("DeviceID='" + $sysDrive + "'") -ErrorAction Stop | Select-Object -First 1
                if ($ld -and $ld.VolumeSerialNumber) { $vol = [string]$ld.VolumeSerialNumber }
            } catch { }
            if (-not $vol) {
                try {
                    $ld = Get-WmiObject -Class Win32_LogicalDisk -Filter ("DeviceID='" + $sysDrive + "'") -ErrorAction Stop | Select-Object -First 1
                    if ($ld -and $ld.VolumeSerialNumber) { $vol = [string]$ld.VolumeSerialNumber }
                } catch { }
            }
            if ($vol) { [void]$parts.Add('systemVolume=' + $vol.Trim().ToUpperInvariant()) }
        } catch { }
    } else {
        foreach ($f in @('/etc/machine-id', '/var/lib/dbus/machine-id')) {
            try {
                if (Test-Path -LiteralPath $f -PathType Leaf) {
                    $v = [System.IO.File]::ReadAllText($f).Trim()
                    if ($v) { [void]$parts.Add('machineId=' + $v.ToLowerInvariant()); break }
                }
            } catch { }
        }
        if ($parts.Count -eq 0) {
            [void]$parts.Add('host=' + [System.Environment]::MachineName.ToLowerInvariant())
        }
    }
    if ($parts.Count -eq 0) {
        [void]$parts.Add('host=' + [System.Environment]::MachineName.ToLowerInvariant())
    }
    return ($parts -join '|')
}

function Get-MachineCode {
    if ($script:machineCodeCache) { return $script:machineCodeCache }
    $raw = "zebra-bridge|" + (Get-MachineIdentityRaw)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($raw))
        $hex = ([System.BitConverter]::ToString($hash) -replace '-', '').ToUpperInvariant()
    } finally {
        $sha.Dispose()
    }
    $short = $hex.Substring(0, 16)
    $code = "ZB-" + $short.Substring(0, 4) + "-" + $short.Substring(4, 4) + "-" + $short.Substring(8, 4) + "-" + $short.Substring(12, 4)
    $script:machineCodeCache = $code
    return $code
}

function ConvertTo-NormalizedMachineCode([string]$code) {
    $s = ([string]$code).Trim().ToUpperInvariant()
    if ($s -match '^ZB-?([0-9A-F]{4})-?([0-9A-F]{4})-?([0-9A-F]{4})-?([0-9A-F]{4})$') {
        return "ZB-" + $matches[1] + "-" + $matches[2] + "-" + $matches[3] + "-" + $matches[4]
    }
    return $s
}

function Get-LicenseProperty($obj, [string]$name) {
    if ($null -eq $obj) { return "" }
    if ($obj -is [System.Collections.IDictionary]) {
        foreach ($k in @($obj.Keys)) {
            if ([string]$k -eq $name) {
                $v = $obj[$k]
                if ($null -eq $v) { return "" }
                return [string]$v
            }
        }
        return ""
    }
    $prop = $obj.PSObject.Properties[$name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return "" }
    if ($prop.Value -is [System.Array]) { return "" }
    # PowerShell 7 ConvertFrom-Json converts ISO timestamps to DateTime; restore the canonical UTC format used at signing time.
    if ($prop.Value -is [DateTime]) {
        return ([DateTime]$prop.Value).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($prop.Value -is [DateTimeOffset]) {
        return ([DateTimeOffset]$prop.Value).UtcDateTime.ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
    }
    return [string]$prop.Value
}

function Get-LicenseSigningText($data) {
    # Parenthesize each concatenation so PowerShell does not treat `,` and `+` as separate array elements.
    $lines = @(
        "zebra-bridge-license-v1",
        ("version=" + (Get-LicenseProperty $data 'version')),
        ("product=" + (Get-LicenseProperty $data 'product')),
        ("licenseId=" + (Get-LicenseProperty $data 'licenseId')),
        ("customer=" + (Get-LicenseProperty $data 'customer')),
        ("email=" + (Get-LicenseProperty $data 'email')),
        ("machineCode=" + (Get-LicenseProperty $data 'machineCode')),
        ("issuedAt=" + (Get-LicenseProperty $data 'issuedAt')),
        ("expiresAt=" + (Get-LicenseProperty $data 'expiresAt'))
    )
    return ($lines -join "`n")
}

function Get-LicenseLegacySigningText($data) {
    # Compatibility for licenses issued before the PowerShell array-concatenation fix
    # (previously each "key=value" was split into separate "key=" and "value" lines).
    $lines = @("zebra-bridge-license-v1")
    $pairs = @(
        @('version', (Get-LicenseProperty $data 'version')),
        @('product', (Get-LicenseProperty $data 'product')),
        @('licenseId', (Get-LicenseProperty $data 'licenseId')),
        @('customer', (Get-LicenseProperty $data 'customer')),
        @('email', (Get-LicenseProperty $data 'email')),
        @('machineCode', (Get-LicenseProperty $data 'machineCode')),
        @('issuedAt', (Get-LicenseProperty $data 'issuedAt')),
        @('expiresAt', (Get-LicenseProperty $data 'expiresAt'))
    )
    foreach ($pair in $pairs) {
        $lines += ([string]$pair[0] + "=")
        $lines += [string]$pair[1]
    }
    return ($lines -join "`n")
}

function Get-LicenseExpiryUtc([string]$expiresAt) {
    $s = ([string]$expiresAt).Trim()
    if (-not $s) { return $null }
    if ($s -match '^\d{4}-\d{2}-\d{2}$') {
        $d = [DateTime]::MinValue
        $ok = [DateTime]::TryParseExact(
            $s,
            "yyyy-MM-dd",
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::None,
            [ref]$d
        )
        if (-not $ok) { return $null }
        return [DateTime]::SpecifyKind($d.Date.AddDays(1).AddSeconds(-1), [DateTimeKind]::Utc)
    }
    $d2 = [DateTime]::MinValue
    $ok2 = [DateTime]::TryParse(
        $s,
        [System.Globalization.CultureInfo]::InvariantCulture,
        ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal),
        [ref]$d2
    )
    if (-not $ok2) { return $null }
    return [DateTime]::SpecifyKind($d2, [DateTimeKind]::Utc)
}

function Test-LicenseData($data, [string]$expectedMachineCode = "") {
    $expected = $expectedMachineCode
    if (-not $expected) { $expected = Get-MachineCode }
    $expectedNorm = ConvertTo-NormalizedMachineCode $expected

    $result = [ordered]@{
        valid               = $false
        code                = "INVALID_LICENSE"
        error               = $null
        machineCode         = $expectedNorm
        expectedMachineCode = $expectedNorm
        licenseMachineCode  = ""
        product             = ""
        version             = ""
        licenseId           = ""
        customer            = ""
        email               = ""
        issuedAt            = ""
        expiresAt           = ""
        perpetual           = $false
    }

    if ($null -eq $data) {
        $result['code'] = "NO_LICENSE"
        $result['error'] = "尚未导入许可证，请导入与本机机器码匹配的 license.json"
        return $result
    }

    $version = Get-LicenseProperty $data 'version'
    $product = Get-LicenseProperty $data 'product'
    $licenseId = Get-LicenseProperty $data 'licenseId'
    $customer = Get-LicenseProperty $data 'customer'
    $email = Get-LicenseProperty $data 'email'
    $licenseMachineCode = Get-LicenseProperty $data 'machineCode'
    $issuedAt = Get-LicenseProperty $data 'issuedAt'
    $expiresAt = Get-LicenseProperty $data 'expiresAt'
    $signatureText = (Get-LicenseProperty $data 'signature').Trim()

    $result['product'] = $product
    $result['version'] = $version
    $result['licenseId'] = $licenseId
    $result['customer'] = $customer
    $result['email'] = $email
    $result['issuedAt'] = $issuedAt
    $result['expiresAt'] = $expiresAt
    $result['licenseMachineCode'] = ConvertTo-NormalizedMachineCode $licenseMachineCode

    if ($version -ne "1" -or $product -ne $LICENSE_PRODUCT -or -not $licenseId -or -not $licenseMachineCode -or -not $issuedAt) {
        $result['code'] = "INVALID_LICENSE"
        $result['error'] = "许可证字段不完整或产品不匹配"
        return $result
    }
    foreach ($v in @($version, $product, $licenseId, $customer, $email, $licenseMachineCode, $issuedAt, $expiresAt)) {
        if ($v -match "[`r`n]") {
            $result['code'] = "INVALID_LICENSE"
            $result['error'] = "许可证字段包含非法换行符"
            return $result
        }
    }
    if (-not $signatureText) {
        $result['code'] = "INVALID_SIGNATURE"
        $result['error'] = "许可证缺少签名"
        return $result
    }
    $sigBytes = $null
    try {
        $sigBytes = [Convert]::FromBase64String($signatureText)
    } catch {
        $result['code'] = "INVALID_SIGNATURE"
        $result['error'] = "许可证签名格式错误"
        return $result
    }
    $sigOk = $false
    try {
        $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
        try {
            $rsa.FromXmlString($LICENSE_PUBLIC_KEY_XML)
            $payload = [System.Text.Encoding]::UTF8.GetBytes((Get-LicenseSigningText $data))
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try {
                $sigOk = [bool]$rsa.VerifyData($payload, $sha, $sigBytes)
                if (-not $sigOk) {
                    $legacyPayload = [System.Text.Encoding]::UTF8.GetBytes((Get-LicenseLegacySigningText $data))
                    $sigOk = [bool]$rsa.VerifyData($legacyPayload, $sha, $sigBytes)
                }
            } finally {
                $sha.Dispose()
            }
        } finally {
            try { $rsa.Dispose() } catch { }
        }
    } catch {
        $sigOk = $false
    }
    if (-not $sigOk) {
        $result['code'] = "INVALID_SIGNATURE"
        $result['error'] = "许可证签名无效（文件可能被篡改，或不是由对应私钥签发）"
        return $result
    }

    if ($result['licenseMachineCode'] -ne $expectedNorm) {
        $result['code'] = "MACHINE_MISMATCH"
        $result['error'] = "许可证绑定的机器码与当前电脑不一致（当前机器码：" + $expectedNorm + "）"
        return $result
    }

    if ($expiresAt) {
        $expiryEnd = Get-LicenseExpiryUtc $expiresAt
        if ($null -eq $expiryEnd) {
            $result['code'] = "INVALID_LICENSE"
            $result['error'] = "许可证到期时间格式错误：" + $expiresAt
            return $result
        }
        if ([DateTime]::UtcNow -gt $expiryEnd) {
            $result['code'] = "EXPIRED"
            $result['error'] = "许可证已过期（到期日：" + $expiresAt + "）"
            return $result
        }
    } else {
        $result['perpetual'] = $true
    }

    $result['valid'] = $true
    $result['code'] = "OK"
    $result['error'] = $null
    return $result
}

function Get-LicenseStatus {
    $machineCode = Get-MachineCode
    $result = $null
    if (-not (Test-Path -LiteralPath $LICENSE_PATH -PathType Leaf)) {
        $result = Test-LicenseData $null $machineCode
    } else {
        try {
            $raw = [System.IO.File]::ReadAllText($LICENSE_PATH, [System.Text.Encoding]::UTF8)
            if (-not $raw.Trim()) {
                $result = Test-LicenseData $null $machineCode
                $result['code'] = "INVALID_LICENSE"
                $result['error'] = "许可证文件为空"
            } else {
                $data = $raw | ConvertFrom-Json
                $result = Test-LicenseData $data $machineCode
            }
        } catch {
            $result = Test-LicenseData $null $machineCode
            $result['code'] = "INVALID_LICENSE"
            $result['error'] = "许可证文件解析失败：" + $_.Exception.Message
        }
    }
    $result['licensePath'] = $LICENSE_PATH
    $script:licenseStatus = $result
    return $result
}

function Build-LicenseStatusJson {
    $st = Get-LicenseStatus
    $obj = [ordered]@{
        ok                  = [bool]$st['valid']
        valid               = [bool]$st['valid']
        code                = [string]$st['code']
        error               = $st['error']
        machineCode         = [string]$st['machineCode']
        expectedMachineCode = [string]$st['expectedMachineCode']
        licenseMachineCode  = [string]$st['licenseMachineCode']
        product             = [string]$st['product']
        version             = [string]$st['version']
        licenseId           = [string]$st['licenseId']
        customer            = [string]$st['customer']
        email               = [string]$st['email']
        issuedAt            = [string]$st['issuedAt']
        expiresAt           = [string]$st['expiresAt']
        perpetual           = [bool]$st['perpetual']
        licensePath         = [string]$st['licensePath']
    }
    return ($obj | ConvertTo-Json -Depth 4 -Compress)
}

function Import-LicenseJson([string]$raw) {
    if (-not $raw -or -not $raw.Trim()) { throw "许可证内容不能为空" }
    $text = $raw.Trim().TrimStart([char]0xFEFF).Trim()
    if ($text.Length -gt 65536) { throw "许可证内容过大" }
    try {
        $data = $text | ConvertFrom-Json
    } catch {
        throw "许可证 JSON 格式错误"
    }
    $result = Test-LicenseData $data (Get-MachineCode)
    if (-not [bool]$result['valid']) {
        throw ([string]$result['error'])
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($LICENSE_PATH, $text, $utf8NoBom)
    $st = Get-LicenseStatus
    if (-not [bool]$st['valid']) { throw ([string]$st['error']) }
    return $st
}

# ==================== Printing (BarTender BTXML) ====================
function New-DefaultPrintSettings {
    return @{
        templatePath  = $DEFAULT_LABEL_TEMPLATE
        printerName   = ""
        bartenderPath = ""
        serialField   = "SerialNumber"
        pairingField  = "PairingCode"
        bdAddrField   = "BD_ADDR"
        bdAddrPrefix  = "BD_ADDR:"
        tripleTemplatePath = ""
        triplePairingFields = @("PairingCode1", "PairingCode2", "PairingCode3")
        templates     = (New-Object System.Collections.ArrayList)
    }
}

function Get-DefaultTriplePairingFields {
    return @("PairingCode1", "PairingCode2", "PairingCode3")
}

function ConvertTo-TriplePairingFields($raw) {
    $defaults = @(Get-DefaultTriplePairingFields)
    $list = @()
    if ($null -ne $raw) {
        foreach ($v in @($raw)) { $list += ([string]$v).Trim() }
    }
    $out = @()
    for ($i = 0; $i -lt 3; $i++) {
        $val = ""
        if ($i -lt $list.Count) { $val = $list[$i] }
        if (-not $val) { $val = [string]$defaults[$i] }
        $out += $val
    }
    return $out
}

function New-PrintTemplateId {
    return [Guid]::NewGuid().ToString("N").Substring(0, 10)
}

function Get-DefaultTemplateAlias([string]$templatePath) {
    if (-not $templatePath) { return "" }
    $raw = ([string]$templatePath).Trim().Trim('"')
    $name = ""
    try { $name = [System.IO.Path]::GetFileNameWithoutExtension($raw) } catch { $name = "" }
    if (-not $name) {
        try { $name = [System.IO.Path]::GetFileName($raw) } catch { $name = "" }
    }
    if (-not $name) { $name = $raw }
    return $name
}

function Get-TemplatePathKey([string]$templatePath) {
    if (-not $templatePath) { return "" }
    $p = ([string]$templatePath).Trim().Trim('"')
    try { $p = Resolve-ProjectPath $p } catch { }
    return ($p -replace '/', '\').ToLowerInvariant()
}

function Initialize-PrintTemplateList {
    if (-not $script:printSettings) { return }
    $list = $script:printSettings['templates']
    if ($null -eq $list) {
        $script:printSettings['templates'] = New-Object System.Collections.ArrayList
    } elseif ($list -isnot [System.Collections.ArrayList]) {
        $copy = New-Object System.Collections.ArrayList
        foreach ($item in @($list)) {
            if ($null -ne $item) { [void]$copy.Add($item) }
        }
        $script:printSettings['templates'] = $copy
    }
}

function Add-PrintTemplateEntry {
    param(
        [string]$TemplatePath,
        [string]$Alias = "",
        [switch]$Touch
    )
    if (-not $TemplatePath) { return $null }
    if (-not $script:printSettings) { $script:printSettings = New-DefaultPrintSettings }
    Initialize-PrintTemplateList
    $list = $script:printSettings['templates']
    $key = Get-TemplatePathKey $TemplatePath
    $existing = $null
    $existingIndex = -1
    for ($i = 0; $i -lt $list.Count; $i++) {
        $entry = $list[$i]
        if ((Get-TemplatePathKey ([string]$entry['path'])) -eq $key) {
            $existing = $entry
            $existingIndex = $i
            break
        }
    }
    $now = (Get-Date).ToString("o")
    if ($existing) {
        if ($Alias -and -not [string]$existing['alias']) { $existing['alias'] = $Alias }
        if ($Touch) {
            $existing['lastUsedAt'] = $now
            if ($existingIndex -gt 0) {
                $list.RemoveAt($existingIndex)
                $list.Insert(0, $existing)
            }
        }
        return $existing
    }
    $aliasText = $Alias
    if (-not $aliasText) { $aliasText = Get-DefaultTemplateAlias $TemplatePath }
    $entry = @{
        id        = New-PrintTemplateId
        path      = $TemplatePath
        alias     = $aliasText
        addedAt   = $now
        lastUsedAt = $now
    }
    $list.Insert(0, $entry)
    while ($list.Count -gt 50) { $list.RemoveAt($list.Count - 1) }
    return $entry
}

function Find-PrintTemplateEntryById([string]$id) {
    if (-not $id) { return $null }
    Initialize-PrintTemplateList
    foreach ($entry in $script:printSettings['templates']) {
        if ([string]$entry['id'] -eq $id) { return $entry }
    }
    return $null
}

function Update-PrintTemplateAlias([string]$id, [string]$alias) {
    if (-not $id) { throw "缺少模板 ID" }
    $entry = Find-PrintTemplateEntryById $id
    if (-not $entry) { throw "未找到模板记录" }
    $newAlias = ([string]$alias).Trim()
    if ($newAlias.Length -gt 80) { throw "模板别名不能超过 80 个字符" }
    if (-not $newAlias) { $newAlias = Get-DefaultTemplateAlias ([string]$entry['path']) }
    $entry['alias'] = $newAlias
    Save-PrintSettings
    return $entry
}

function Select-PrintTemplate([string]$id) {
    if (-not $id) { throw "缺少模板 ID" }
    $entry = Find-PrintTemplateEntryById $id
    if (-not $entry) { throw "未找到模板记录" }
    $resolved = ""
    try { $resolved = Resolve-ProjectPath ([string]$entry['path']) } catch { $resolved = [string]$entry['path'] }
    if (-not $resolved -or -not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        throw "模板文件不存在：$resolved"
    }
    $script:printSettings['templatePath'] = [string]$entry['path']
    $entry['lastUsedAt'] = (Get-Date).ToString("o")
    Initialize-PrintTemplateList
    $list = $script:printSettings['templates']
    for ($i = 0; $i -lt $list.Count; $i++) {
        if ([string]$list[$i]['id'] -eq $id) {
            if ($i -gt 0) { $list.RemoveAt($i); $list.Insert(0, $entry) }
            break
        }
    }
    Save-PrintSettings
    return $entry
}

function Remove-PrintTemplate([string]$id) {
    if (-not $id) { throw "缺少模板 ID" }
    Initialize-PrintTemplateList
    $entry = Find-PrintTemplateEntryById $id
    if (-not $entry) { throw "未找到模板记录" }
    $currentKey = Get-TemplatePathKey ([string]$script:printSettings['templatePath'])
    $currentTripleKey = Get-TemplatePathKey ([string]$script:printSettings['tripleTemplatePath'])
    $entryKey = Get-TemplatePathKey ([string]$entry['path'])
    if ($currentKey -and $entryKey -eq $currentKey) {
        throw "当前正在使用的模板不能移除，请先选择其他模板"
    }
    if ($currentTripleKey -and $entryKey -eq $currentTripleKey) {
        throw "当前三联打印正在使用的模板不能移除，请先选择其他模板"
    }
    $list = $script:printSettings['templates']
    for ($i = 0; $i -lt $list.Count; $i++) {
        if ([string]$list[$i]['id'] -eq $id) { $list.RemoveAt($i); break }
    }
    Save-PrintSettings
}

function Load-PrintSettings {
    $settings = New-DefaultPrintSettings
    $loadedTemplates = $null
    $loadedTripleFields = $null
    if (Test-Path -LiteralPath $PRINT_SETTINGS_PATH -PathType Leaf) {
        try {
            $raw = [System.IO.File]::ReadAllText($PRINT_SETTINGS_PATH, [System.Text.Encoding]::UTF8)
            if ($raw.Trim()) {
                $data = $raw | ConvertFrom-Json
                $names = @($data.PSObject.Properties.Name)
                foreach ($key in @('templatePath','printerName','bartenderPath','serialField','pairingField','bdAddrField','bdAddrPrefix','tripleTemplatePath')) {
                    if ($names -contains $key) {
                        $val = $data.$key
                        if ($null -ne $val) { $settings[$key] = ([string]$val).Trim() }
                    }
                }
                if ($names -contains 'templates') { $loadedTemplates = $data.templates }
                if ($names -contains 'triplePairingFields') { $loadedTripleFields = $data.triplePairingFields }
            }
        } catch {
            Write-Warning "[Print] Failed to load print-config.json: $($_.Exception.Message)"
        }
    }
    if (-not [string]$settings['serialField']) { $settings['serialField'] = "SerialNumber" }
    if (-not [string]$settings['pairingField']) { $settings['pairingField'] = "PairingCode" }
    if (-not [string]$settings['bdAddrField']) { $settings['bdAddrField'] = "BD_ADDR" }
    $settings['tripleTemplatePath'] = ([string]$settings['tripleTemplatePath']).Trim().Trim('"')
    if ($null -ne $loadedTripleFields) {
        $settings['triplePairingFields'] = @(ConvertTo-TriplePairingFields $loadedTripleFields)
    } else {
        $settings['triplePairingFields'] = @(Get-DefaultTriplePairingFields)
    }
    # 规范化模板历史，兼容旧版 print-config.json（没有 templates 字段）
    $normalized = New-Object System.Collections.ArrayList
    if ($null -ne $loadedTemplates) {
        foreach ($t in @($loadedTemplates)) {
            if ($null -eq $t) { continue }
            $tNames = @($t.PSObject.Properties.Name)
            if (-not ($tNames -contains 'path')) { continue }
            $tp = ([string]$t.path).Trim()
            if (-not $tp) { continue }
            $tid = ""
            if ($tNames -contains 'id') { $tid = ([string]$t.id).Trim() }
            if (-not $tid) { $tid = New-PrintTemplateId }
            $ta = ""
            if ($tNames -contains 'alias') { $ta = ([string]$t.alias).Trim() }
            if (-not $ta) { $ta = Get-DefaultTemplateAlias $tp }
            $added = ""
            if ($tNames -contains 'addedAt') { $added = [string]$t.addedAt }
            $lastUsed = ""
            if ($tNames -contains 'lastUsedAt') { $lastUsed = [string]$t.lastUsedAt }
            $key = Get-TemplatePathKey $tp
            $dup = $false
            foreach ($existing in $normalized) {
                if ((Get-TemplatePathKey ([string]$existing['path'])) -eq $key) { $dup = $true; break }
            }
            if ($dup) { continue }
            [void]$normalized.Add(@{ id = $tid; path = $tp; alias = $ta; addedAt = $added; lastUsedAt = $lastUsed })
        }
    }
    $settings['templates'] = $normalized
    $script:printSettings = $settings
    # 旧配置已选中的模板如果存在，自动加入模板历史
    foreach ($currentPathCandidate in @([string]$settings['templatePath'], [string]$settings['tripleTemplatePath'])) {
        if (-not $currentPathCandidate) { continue }
        $curResolved = ""
        try { $curResolved = Resolve-ProjectPath $currentPathCandidate } catch { $curResolved = $currentPathCandidate }
        if ($curResolved -and (Test-Path -LiteralPath $curResolved -PathType Leaf)) {
            $curKey = Get-TemplatePathKey $currentPathCandidate
            $found = $false
            foreach ($t in $normalized) {
                if ((Get-TemplatePathKey ([string]$t['path'])) -eq $curKey) { $found = $true; break }
            }
            if (-not $found) { [void](Add-PrintTemplateEntry -TemplatePath $currentPathCandidate -Touch) }
        }
    }
}

function Save-PrintSettings {
    $json = ($script:printSettings | ConvertTo-Json -Depth 6)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($PRINT_SETTINGS_PATH, $json, $utf8NoBom)
}

function Resolve-ProjectPath([string]$p) {
    if (-not $p) { return "" }
    $expanded = [Environment]::ExpandEnvironmentVariables(([string]$p).Trim().Trim('"'))
    if ([System.IO.Path]::IsPathRooted($expanded)) {
        return [System.IO.Path]::GetFullPath($expanded)
    }
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot $expanded))
}

function Get-BarTenderCandidates {
    $seen = @{}
    $result = New-Object System.Collections.ArrayList
    $add = {
        param([string]$p)
        if (-not $p) { return }
        $key = $p.ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            [void]$result.Add($p)
        }
    }
    foreach ($p in $BARTENDER_CANDIDATES) { & $add $p }
    foreach ($root in @("C:\Program Files\Seagull", "C:\Program Files (x86)\Seagull")) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        try {
            $direct = Join-Path $root "bartend.exe"
            if (Test-Path -LiteralPath $direct -PathType Leaf) { & $add $direct }
            foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
                $cand = Join-Path $dir.FullName "bartend.exe"
                if (Test-Path -LiteralPath $cand -PathType Leaf) { & $add $cand }
            }
        } catch { }
    }
    return @($result)
}

function Get-InstalledPrinters {
    # Printer enumeration relies on Windows APIs (WMI/CIM or System.Drawing); skip on non-Windows hosts.
    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) { return @() }
    return @(Get-WindowsInstalledPrinters)
}

function Get-WindowsInstalledPrinters {
    $list = @()
    try {
        $items = @(Get-CimInstance -ClassName Win32_Printer -ErrorAction Stop)
        foreach ($p in $items) {
            $list += [pscustomobject]@{
                name        = [string]$p.Name
                default     = [bool]$p.Default
                workOffline = [bool]$p.WorkOffline
            }
        }
        return @($list)
    } catch { }
    try {
        $items = @(Get-WmiObject -Class Win32_Printer -ErrorAction Stop)
        foreach ($p in $items) {
            $list += [pscustomobject]@{
                name        = [string]$p.Name
                default     = [bool]$p.Default
                workOffline = [bool]$p.WorkOffline
            }
        }
        return @($list)
    } catch { }
    try {
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $defaultName = ""
        try {
            $ps = New-Object System.Drawing.Printing.PrinterSettings
            $defaultName = [string]$ps.PrinterName
        } catch { }
        foreach ($name in [System.Drawing.Printing.PrinterSettings]::InstalledPrinters) {
            $list += [pscustomobject]@{
                name        = [string]$name
                default     = ([string]$name -eq $defaultName)
                workOffline = $false
            }
        }
    } catch { }
    return @($list)
}

function Get-CompactMacHex([string]$macHex) {
    $clean = (([string]$macHex) -replace '(?i)0x', '') -replace '[^0-9A-Fa-f]', ''
    return $clean.ToUpperInvariant()
}

function Get-PrintOptionsObject {
    $s = $script:printSettings
    if (-not $s) {
        $s = New-DefaultPrintSettings
        $script:printSettings = $s
    }
    $printers = @(Get-InstalledPrinters)

    $templateRaw = [string]$s['templatePath']
    $templateResolved = ""
    if ($templateRaw) {
        try { $templateResolved = Resolve-ProjectPath $templateRaw } catch { $templateResolved = $templateRaw }
    }
    $templateExists = $false
    if ($templateResolved -and (Test-Path -LiteralPath $templateResolved -PathType Leaf)) { $templateExists = $true }

    $btConfigured = [string]$s['bartenderPath']
    $btEffective = ""
    if ($btConfigured) {
        try { $btEffective = Resolve-ProjectPath $btConfigured } catch { $btEffective = $btConfigured }
    } else {
        foreach ($c in @(Get-BarTenderCandidates)) {
            if (Test-Path -LiteralPath $c -PathType Leaf) { $btEffective = $c; break }
        }
    }
    $btExists = $false
    if ($btEffective -and (Test-Path -LiteralPath $btEffective -PathType Leaf)) { $btExists = $true }

    $printerName  = [string]$s['printerName']
    $serialField  = [string]$s['serialField']
    $pairingField = [string]$s['pairingField']
    $bdAddrField  = [string]$s['bdAddrField']
    $bdAddrPrefix = [string]$s['bdAddrPrefix']

    $errors = @()
    if (-not $serialField)  { $errors += "序列号数据源名称不能为空" }
    if (-not $pairingField) { $errors += "配对码数据源名称不能为空" }
    if (-not $bdAddrField)  { $errors += "BD_ADDR 数据源名称不能为空" }
    if (-not $templateRaw) {
        $errors += "尚未配置标签模板文件"
    } elseif (-not $templateExists) {
        $errors += "模板文件不存在：$templateResolved"
    }
    if (-not $btExists) {
        $errors += "未找到 BarTender 程序（bartend.exe），请配置路径或确认已安装"
    }
    if ($printerName) {
        $found = $false
        foreach ($p in $printers) {
            if ([string]$p.name -eq $printerName) { $found = $true; break }
        }
        if (-not $found) { $errors += "未找到打印机：$printerName" }
    }
    $errorMsg = $null
    if ($errors.Count -gt 0) { $errorMsg = ($errors -join '；') }

    $templateItems = New-Object System.Collections.ArrayList
    $currentTemplateAlias = ""
    $currentTemplateKey = Get-TemplatePathKey $templateRaw
    Initialize-PrintTemplateList
    foreach ($t in $script:printSettings['templates']) {
        $tPath = [string]$t['path']
        if (-not $tPath) { continue }
        $tResolved = ""
        try { $tResolved = Resolve-ProjectPath $tPath } catch { $tResolved = $tPath }
        $tExists = $false
        if ($tResolved -and (Test-Path -LiteralPath $tResolved -PathType Leaf)) { $tExists = $true }
        $tAlias = [string]$t['alias']
        if (-not $tAlias) { $tAlias = Get-DefaultTemplateAlias $tPath }
        $tIsCurrent = ($currentTemplateKey -and ((Get-TemplatePathKey $tPath) -eq $currentTemplateKey))
        if ($tIsCurrent) { $currentTemplateAlias = $tAlias }
        [void]$templateItems.Add([ordered]@{
            id           = [string]$t['id']
            alias        = $tAlias
            fileName     = [System.IO.Path]::GetFileName($tPath)
            path         = $tPath
            resolvedPath = $tResolved
            exists       = $tExists
            isCurrent    = [bool]$tIsCurrent
            addedAt      = [string]$t['addedAt']
            lastUsedAt   = [string]$t['lastUsedAt']
        })
    }
    if (-not $currentTemplateAlias -and $templateRaw) { $currentTemplateAlias = Get-DefaultTemplateAlias $templateRaw }

    $settingsObj = [ordered]@{
        templatePath           = $templateRaw
        templateResolvedPath   = $templateResolved
        templateExists         = $templateExists
        templateAlias          = $currentTemplateAlias
        printerName            = $printerName
        bartenderPath          = $btConfigured
        bartenderEffectivePath = $btEffective
        bartenderExists        = $btExists
        serialField            = $serialField
        pairingField           = $pairingField
        bdAddrField            = $bdAddrField
        bdAddrPrefix           = $bdAddrPrefix
    }
    return [ordered]@{
        settings            = $settingsObj
        templates           = [object[]]$templateItems
        printers            = [object[]]$printers
        bartenderCandidates = [object[]]@(Get-BarTenderCandidates)
        ready               = ($errors.Count -eq 0)
        error               = $errorMsg
        lastPrint           = $script:lastPrint
    }
}

function Build-PrintOptionsJson {
    $opts = Get-PrintOptionsObject
    return ($opts | ConvertTo-Json -Depth 8 -Compress)
}

function Get-TripleOptionsObject {
    $s = $script:printSettings
    if (-not $s) {
        $s = New-DefaultPrintSettings
        $script:printSettings = $s
    }
    $printers = @(Get-InstalledPrinters)

    $templateRaw = [string]$s['tripleTemplatePath']
    $templateResolved = ""
    if ($templateRaw) {
        try { $templateResolved = Resolve-ProjectPath $templateRaw } catch { $templateResolved = $templateRaw }
    }
    $templateExists = $false
    if ($templateResolved -and (Test-Path -LiteralPath $templateResolved -PathType Leaf)) { $templateExists = $true }

    $btConfigured = [string]$s['bartenderPath']
    $btEffective = ""
    if ($btConfigured) {
        try { $btEffective = Resolve-ProjectPath $btConfigured } catch { $btEffective = $btConfigured }
    } else {
        foreach ($c in @(Get-BarTenderCandidates)) {
            if (Test-Path -LiteralPath $c -PathType Leaf) { $btEffective = $c; break }
        }
    }
    $btExists = $false
    if ($btEffective -and (Test-Path -LiteralPath $btEffective -PathType Leaf)) { $btExists = $true }

    $printerName  = [string]$s['printerName']
    $pairingFields = @(ConvertTo-TriplePairingFields $s['triplePairingFields'])

    $errors = @()
    if (-not $templateRaw) {
        $errors += "尚未配置三联标签模板文件"
    } elseif (-not $templateExists) {
        $errors += "三联模板文件不存在：$templateResolved"
    }
    if (-not $btExists) {
        $errors += "未找到 BarTender 程序（bartend.exe），请配置路径或确认已安装"
    }
    if ($printerName) {
        $found = $false
        foreach ($p in $printers) {
            if ([string]$p.name -eq $printerName) { $found = $true; break }
        }
        if (-not $found) { $errors += "未找到打印机：$printerName" }
    }
    $errorMsg = $null
    if ($errors.Count -gt 0) { $errorMsg = ($errors -join '；') }

    $templateItems = New-Object System.Collections.ArrayList
    $currentTemplateAlias = ""
    $currentTemplateKey = Get-TemplatePathKey $templateRaw
    Initialize-PrintTemplateList
    foreach ($t in $script:printSettings['templates']) {
        $tPath = [string]$t['path']
        if (-not $tPath) { continue }
        $tResolved = ""
        try { $tResolved = Resolve-ProjectPath $tPath } catch { $tResolved = $tPath }
        $tExists = $false
        if ($tResolved -and (Test-Path -LiteralPath $tResolved -PathType Leaf)) { $tExists = $true }
        $tAlias = [string]$t['alias']
        if (-not $tAlias) { $tAlias = Get-DefaultTemplateAlias $tPath }
        $tIsCurrent = ($currentTemplateKey -and ((Get-TemplatePathKey $tPath) -eq $currentTemplateKey))
        if ($tIsCurrent) { $currentTemplateAlias = $tAlias }
        [void]$templateItems.Add([ordered]@{
            id           = [string]$t['id']
            alias        = $tAlias
            fileName     = [System.IO.Path]::GetFileName($tPath)
            path         = $tPath
            resolvedPath = $tResolved
            exists       = $tExists
            isCurrent    = [bool]$tIsCurrent
            addedAt      = [string]$t['addedAt']
            lastUsedAt   = [string]$t['lastUsedAt']
        })
    }
    if (-not $currentTemplateAlias -and $templateRaw) { $currentTemplateAlias = Get-DefaultTemplateAlias $templateRaw }

    $settingsObj = [ordered]@{
        templatePath           = $templateRaw
        templateResolvedPath   = $templateResolved
        templateExists         = $templateExists
        templateAlias          = $currentTemplateAlias
        printerName            = $printerName
        bartenderPath          = $btConfigured
        bartenderEffectivePath = $btEffective
        bartenderExists        = $btExists
        pairingFields          = [string[]]$pairingFields
    }
    return [ordered]@{
        settings            = $settingsObj
        templates           = [object[]]$templateItems
        printers            = [object[]]$printers
        bartenderCandidates = [object[]]@(Get-BarTenderCandidates)
        ready               = ($errors.Count -eq 0)
        error               = $errorMsg
        lastPrint           = $script:tripleLastPrint
    }
}

function Update-PrintSettingsFromJson($data) {
    if (-not $data) { throw "打印设置内容不能为空" }
    if (-not $script:printSettings) { $script:printSettings = New-DefaultPrintSettings }
    # 先在副本上校验，避免非法请求把内存中的设置改坏
    $candidate = @{}
    foreach ($k in @($script:printSettings.Keys)) { $candidate[$k] = $script:printSettings[$k] }
    $names = @($data.PSObject.Properties.Name)
    foreach ($key in @('templatePath','printerName','bartenderPath','serialField','pairingField','bdAddrField')) {
        if ($names -contains $key) {
            $val = $data.$key
            if ($null -eq $val) { $val = "" }
            $candidate[$key] = ([string]$val).Trim()
        }
    }
    if ($names -contains 'bdAddrPrefix') {
        $val = $data.bdAddrPrefix
        if ($null -eq $val) { $val = "" }
        # 允许显式设为空字符串（模板中已有固定前缀时）；只有字段缺失才保留默认值
        $candidate['bdAddrPrefix'] = [string]$val
    }
    $candidate['templatePath'] = ([string]$candidate['templatePath']).Trim().Trim('"')
    $candidate['bartenderPath'] = ([string]$candidate['bartenderPath']).Trim().Trim('"')
    if (-not [string]$candidate['serialField'])  { throw "序列号数据源名称不能为空" }
    if (-not [string]$candidate['pairingField']) { throw "配对码数据源名称不能为空" }
    if (-not [string]$candidate['bdAddrField'])  { throw "BD_ADDR 数据源名称不能为空" }
    $oldTemplatePath = [string]$script:printSettings['templatePath']
    $script:printSettings = $candidate
    $newTemplatePath = [string]$candidate['templatePath']
    if ($newTemplatePath) {
        $resolvedNew = ""
        try { $resolvedNew = Resolve-ProjectPath $newTemplatePath } catch { $resolvedNew = $newTemplatePath }
        if ($resolvedNew -and (Test-Path -LiteralPath $resolvedNew -PathType Leaf)) {
            if ($newTemplatePath -ne $oldTemplatePath) {
                [void](Add-PrintTemplateEntry -TemplatePath $newTemplatePath -Touch)
            } else {
                [void](Add-PrintTemplateEntry -TemplatePath $newTemplatePath)
            }
        }
    }
    Save-PrintSettings
}

function Import-PrintTemplateFile([string]$fileName, [byte[]]$bytes) {
    $safe = [System.IO.Path]::GetFileName([string]$fileName)
    if (-not $safe) { throw "模板文件名不能为空" }
    if ($safe -notmatch '(?i)\.btw$') { throw "只支持 .btw 格式的 BarTender 模板文件" }
    if (-not $bytes -or $bytes.Length -eq 0) { throw "模板文件内容为空" }
    if ($bytes.Length -gt $PRINT_TEMPLATE_MAX_BYTES) { throw "模板文件过大（最大 50MB）" }
    $labelsDir = Join-Path $PSScriptRoot "labels"
    if (-not (Test-Path -LiteralPath $labelsDir -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $labelsDir -Force)
    }
    $target = Join-Path $labelsDir $safe
    [System.IO.File]::WriteAllBytes($target, $bytes)
    $storedPath = Join-Path "labels" $safe
    $script:printSettings['templatePath'] = $storedPath
    [void](Add-PrintTemplateEntry -TemplatePath $storedPath -Touch)
    Save-PrintSettings
    return $target
}

function Update-TripleSettingsFromJson($data) {
    if (-not $data) { throw "三联打印设置不能为空" }
    if (-not $script:printSettings) { $script:printSettings = New-DefaultPrintSettings }
    $candidate = @{}
    foreach ($k in @($script:printSettings.Keys)) { $candidate[$k] = $script:printSettings[$k] }
    $names = @($data.PSObject.Properties.Name)
    foreach ($key in @('tripleTemplatePath','printerName','bartenderPath')) {
        if ($names -contains $key) {
            $val = $data.$key
            if ($null -eq $val) { $val = "" }
            $candidate[$key] = ([string]$val).Trim()
        }
    }
    $candidate['tripleTemplatePath'] = ([string]$candidate['tripleTemplatePath']).Trim().Trim('"')
    $candidate['bartenderPath'] = ([string]$candidate['bartenderPath']).Trim().Trim('"')
    if ($names -contains 'pairingFields') {
        $rawFields = $data.pairingFields
        if ($null -eq $rawFields) { $rawFields = @() }
        $fieldList = @()
        foreach ($v in @($rawFields)) { $fieldList += ([string]$v).Trim() }
        if ($fieldList.Count -ne 3) { throw "三联模板的配对码字段名必须填写 3 个" }
        for ($i = 0; $i -lt 3; $i++) {
            if (-not $fieldList[$i]) { throw ("第 " + ($i + 1) + " 个配对码字段名不能为空") }
        }
        if ($fieldList[0] -eq $fieldList[1] -or $fieldList[0] -eq $fieldList[2] -or $fieldList[1] -eq $fieldList[2]) {
            throw "3 个配对码字段名不能重复"
        }
        $candidate['triplePairingFields'] = @($fieldList)
    }
    $oldTemplatePath = [string]$script:printSettings['tripleTemplatePath']
    $script:printSettings = $candidate
    $newTemplatePath = [string]$candidate['tripleTemplatePath']
    if ($newTemplatePath) {
        $resolvedNew = ""
        try { $resolvedNew = Resolve-ProjectPath $newTemplatePath } catch { $resolvedNew = $newTemplatePath }
        if ($resolvedNew -and (Test-Path -LiteralPath $resolvedNew -PathType Leaf)) {
            if ($newTemplatePath -ne $oldTemplatePath) {
                [void](Add-PrintTemplateEntry -TemplatePath $newTemplatePath -Touch)
            } else {
                [void](Add-PrintTemplateEntry -TemplatePath $newTemplatePath)
            }
        }
    }
    Save-PrintSettings
}

function Import-TripleTemplateFile([string]$fileName, [byte[]]$bytes) {
    $safe = [System.IO.Path]::GetFileName([string]$fileName)
    if (-not $safe) { throw "模板文件名不能为空" }
    if ($safe -notmatch '(?i)\.btw$') { throw "只支持 .btw 格式的 BarTender 模板文件" }
    if (-not $bytes -or $bytes.Length -eq 0) { throw "模板文件内容为空" }
    if ($bytes.Length -gt $PRINT_TEMPLATE_MAX_BYTES) { throw "模板文件过大（最大 50MB）" }
    $labelsDir = Join-Path $PSScriptRoot "labels"
    if (-not (Test-Path -LiteralPath $labelsDir -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $labelsDir -Force)
    }
    $target = Join-Path $labelsDir $safe
    [System.IO.File]::WriteAllBytes($target, $bytes)
    $storedPath = Join-Path "labels" $safe
    $script:printSettings['tripleTemplatePath'] = $storedPath
    [void](Add-PrintTemplateEntry -TemplatePath $storedPath -Touch)
    Save-PrintSettings
    return $target
}

function Select-TripleTemplate([string]$id) {
    if (-not $id) { throw "缺少模板 ID" }
    $entry = Find-PrintTemplateEntryById $id
    if (-not $entry) { throw "未找到模板记录" }
    $resolved = ""
    try { $resolved = Resolve-ProjectPath ([string]$entry['path']) } catch { $resolved = [string]$entry['path'] }
    if (-not $resolved -or -not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        throw "模板文件不存在：$resolved"
    }
    $script:printSettings['tripleTemplatePath'] = [string]$entry['path']
    $entry['lastUsedAt'] = (Get-Date).ToString("o")
    Initialize-PrintTemplateList
    $list = $script:printSettings['templates']
    for ($i = 0; $i -lt $list.Count; $i++) {
        if ([string]$list[$i]['id'] -eq $id) {
            if ($i -gt 0) { $list.RemoveAt($i); $list.Insert(0, $entry) }
            break
        }
    }
    Save-PrintSettings
    return $entry
}

function Test-AllowedMutationOrigin($req) {
    $origin = $req.Headers["Origin"]
    if (-not $origin) { return $true }
    $allowed = New-Object System.Collections.ArrayList
    [void]$allowed.Add("http://127.0.0.1:$PORT")
    [void]$allowed.Add("http://localhost:$PORT")
    $hostHeader = $req.Headers["Host"]
    if ($hostHeader) {
        [void]$allowed.Add("http://$hostHeader")
        [void]$allowed.Add("https://$hostHeader")
    }
    return ($allowed -contains $origin)
}

function Read-RequestBody($req) {
    if (-not $req.HasEntityBody) { return "" }
    $reader = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
    try { return $reader.ReadToEnd() } finally { $reader.Close() }
}

function Escape-XmlText([string]$s) {
    if ($null -eq $s) { return "" }
    return [System.Security.SecurityElement]::Escape($s)
}

function ConvertTo-WindowsQuotedArgValue([string]$s) {
    if ($null -eq $s) { $s = "" }
    $escaped = $s -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Build-PrintBtxml([string]$templatePath, [string]$printerName, $fields) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<?xml version="1.0" encoding="utf-8"?>')
    [void]$sb.Append('<XMLScript Version="2.0"><Command Name="ZebraBridgePrint"><Print JobName="ZebraBridgePrint">')
    [void]$sb.Append('<Format>' + (Escape-XmlText $templatePath) + '</Format>')
    [void]$sb.Append('<PrintSetup><EnablePrompting>false</EnablePrompting>')
    if ($printerName) {
        [void]$sb.Append('<Printer>' + (Escape-XmlText $printerName) + '</Printer>')
    }
    [void]$sb.Append('</PrintSetup>')
    foreach ($f in @($fields)) {
        $fieldName = [string]$f['Name']
        $fieldValue = [string]$f['Value']
        [void]$sb.Append('<NamedSubString Name="' + (Escape-XmlText $fieldName) + '"><Value>' + (Escape-XmlText $fieldValue) + '</Value></NamedSubString>')
    }
    [void]$sb.Append('</Print></Command></XMLScript>')
    return $sb.ToString()
}

function Invoke-BarTenderProcess([string]$exePath, [string]$xmlPath, [int]$timeoutSec) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exePath
    $psi.Arguments = '/X /XMLScript=' + (ConvertTo-WindowsQuotedArgValue $xmlPath)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $parent = Split-Path -Parent $exePath
    if ($parent) { $psi.WorkingDirectory = $parent }
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit([int]($timeoutSec * 1000))) {
            try { $proc.Kill() } catch { }
            throw "BarTender 打印超时（${timeoutSec} 秒）"
        }
        $proc.WaitForExit()
        $stdout = ""
        $stderr = ""
        try { if ($outTask) { $stdout = $outTask.Result } } catch { }
        try { if ($errTask) { $stderr = $errTask.Result } } catch { }
        return @{
            ExitCode = [int]$proc.ExitCode
            StdOut   = [string]$stdout
            StdErr   = [string]$stderr
        }
    } finally {
        try { $proc.Dispose() } catch { }
    }
}

function Invoke-PrintCurrentDevice($data) {
    $lic = Get-LicenseStatus
    if (-not [bool]$lic['valid']) {
        return @{ status = 403; ok = $false; code = "LICENSE_INVALID"; error = ("未授权：" + [string]$lic['error']) }
    }
    if ($script:printBusy) {
        return @{ status = 409; ok = $false; code = "BUSY"; error = "正在打印中，请稍候再试" }
    }
    $cur = $script:currentInfo
    if (-not $cur) {
        return @{ status = 409; ok = $false; code = "NO_DEVICE"; error = "尚未读取到当前主板信息，请先连接扫描器并获取数据" }
    }
    $serial  = [string]$cur.serialNumber
    $pairing = [string]$cur.pairingCode
    $bdAddr  = Get-CompactMacHex ([string]$cur.macHex)
    if (-not $serial) {
        return @{ status = 400; ok = $false; code = "NO_SERIAL"; error = "当前主板缺少序列号" }
    }
    if ($pairing -notmatch '^\^3B[0-9A-F]{12}$') {
        return @{ status = 400; ok = $false; code = "BAD_PAIRING"; error = "当前配对码无效（应为 ^3B + 12 位十六进制）" }
    }
    if ($bdAddr -notmatch '^[0-9A-F]{12}$') {
        return @{ status = 400; ok = $false; code = "BAD_MAC"; error = "当前蓝牙 MAC 无效" }
    }

    $reprint = $false
    if ($data) {
        $names = @($data.PSObject.Properties.Name)
        if ($names -contains 'serialNumber' -and [string]$data.serialNumber -and ([string]$data.serialNumber -ne $serial)) {
            return @{ status = 409; ok = $false; code = "DEVICE_CHANGED"; error = "当前主板序列号已变化，请重新确认后再打印" }
        }
        if ($names -contains 'pairingCode' -and [string]$data.pairingCode -and ([string]$data.pairingCode -ne $pairing)) {
            return @{ status = 409; ok = $false; code = "DEVICE_CHANGED"; error = "当前配对码已变化，请重新确认后再打印" }
        }
        if ($names -contains 'macHex' -and [string]$data.macHex) {
            $clientMac = Get-CompactMacHex ([string]$data.macHex)
            if ($clientMac -ne $bdAddr) {
                return @{ status = 409; ok = $false; code = "DEVICE_CHANGED"; error = "当前蓝牙 MAC 已变化，请重新确认后再打印" }
            }
        }
        if ($names -contains 'reprint') { $reprint = [bool]$data.reprint }
    }

    $deviceKey = $serial + "|" + [string]$cur.macHex
    if ($script:printedDevices.ContainsKey($deviceKey) -and -not $reprint) {
        $prev = $script:printedDevices[$deviceKey]
        return @{
            status = 409; ok = $false; code = "ALREADY_PRINTED"
            error = "该主板在本次会话中已打印过 $([int]$prev['count']) 次，请确认后重新打印"
            serialNumber = $serial; pairingCode = $pairing; bdAddr = $bdAddr
            count = [int]$prev['count']; printedAt = [string]$prev['lastPrintedAt']
        }
    }

    $opts = Get-PrintOptionsObject
    if (-not $opts['ready']) {
        return @{ status = 400; ok = $false; code = "NOT_READY"; error = [string]$opts['error'] }
    }
    $settings = $opts['settings']
    $templatePath = [string]$settings['templateResolvedPath']
    $bartenderExe = [string]$settings['bartenderEffectivePath']
    $printerName  = [string]$settings['printerName']
    $serialField  = [string]$settings['serialField']
    $pairingField = [string]$settings['pairingField']
    $bdAddrField  = [string]$settings['bdAddrField']
    $bdAddrPrefix = [string]$settings['bdAddrPrefix']
    $templateAlias = [string]$settings['templateAlias']
    $bdAddrValue  = $bdAddrPrefix + $bdAddr

    $fields = @(
        @{ Name = $serialField;  Value = $serial },
        @{ Name = $pairingField; Value = $pairing },
        @{ Name = $bdAddrField;  Value = $bdAddrValue }
    )
    $btxml = Build-PrintBtxml $templatePath $printerName $fields
    $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("zebra-bridge-" + [Guid]::NewGuid().ToString("N") + ".btxml")
    $script:printBusy = $true
    try {
        [System.IO.File]::WriteAllText($tmpFile, $btxml, (New-Object System.Text.UTF8Encoding($false)))
        $run = Invoke-BarTenderProcess $bartenderExe $tmpFile $PRINT_TIMEOUT_SEC
        if ($run.ExitCode -ne 0) {
            $detail = ""
            if ($run.StdErr) { $detail = $run.StdErr.Trim() }
            if (-not $detail -and $run.StdOut) { $detail = $run.StdOut.Trim() }
            if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
            $msg = "BarTender 返回错误码 $($run.ExitCode)"
            if ($detail) { $msg = $msg + "：$detail" }
            return @{
                status = 500; ok = $false; code = "BARTENDER_FAILED"; error = $msg
                exitCode = $run.ExitCode; serialNumber = $serial; pairingCode = $pairing; bdAddr = $bdAddr
            }
        }

        $printedAt = (Get-Date).ToString("o")
        $count = 1
        if ($script:printedDevices.ContainsKey($deviceKey)) {
            $count = [int]$script:printedDevices[$deviceKey]['count'] + 1
        }
        $printerLabel = $printerName
        if (-not $printerLabel) { $printerLabel = "(模板默认打印机)" }
        $script:printedDevices[$deviceKey] = @{
            count = $count
            lastPrintedAt = $printedAt
            printer = $printerLabel
            template = $templatePath
        }
        $script:lastPrint = [pscustomobject]@{
            serialNumber = $serial
            pairingCode  = $pairing
            bdAddr       = $bdAddr
            printer      = $printerLabel
            template     = $templatePath
            templateAlias = $templateAlias
            count        = $count
            printedAt    = $printedAt
        }
        for ($i = 0; $i -lt $script:history.Count; $i++) {
            $h = $script:history[$i]
            if (([string]$h.serialNumber + "|" + [string]$h.macHex) -eq $deviceKey) {
                $h.printCount = $count
                $h.lastPrintedAt = $printedAt
                break
            }
        }
        return @{
            status = 200; ok = $true
            serialNumber = $serial; pairingCode = $pairing; bdAddr = $bdAddr; bdAddrValue = $bdAddrValue
            printer = $printerLabel; template = $templatePath; templateAlias = $templateAlias
            exitCode = $run.ExitCode; printedAt = $printedAt; count = $count
        }
    } catch {
        return @{
            status = 500; ok = $false; code = "PRINT_FAILED"; error = $_.Exception.Message
            serialNumber = $serial; pairingCode = $pairing; bdAddr = $bdAddr
        }
    } finally {
        $script:printBusy = $false
        try { Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Build-PrintResponseJson($r) {
    $obj = [ordered]@{
        ok           = [bool]$r['ok']
        code         = $r['code']
        error        = $r['error']
        serialNumber = $r['serialNumber']
        pairingCode  = $r['pairingCode']
        bdAddr       = $r['bdAddr']
        bdAddrValue  = $r['bdAddrValue']
        printer      = $r['printer']
        template     = $r['template']
        templateAlias = $r['templateAlias']
        exitCode     = $r['exitCode']
        printedAt    = $r['printedAt']
        count        = $r['count']
    }
    return ($obj | ConvertTo-Json -Depth 4 -Compress)
}

# ==================== Triple-board batch labeling (one template, 3 pairing codes) ====================
function Ensure-TripleSlots {
    if ($null -eq $script:tripleSlots -or $script:tripleSlots -isnot [System.Array]) {
        $script:tripleSlots = @($null, $null, $null)
        return
    }
    if ($script:tripleSlots.Length -ne 3) {
        $old = @($script:tripleSlots)
        $fixed = @($null, $null, $null)
        for ($i = 0; $i -lt 3 -and $i -lt $old.Length; $i++) { $fixed[$i] = $old[$i] }
        $script:tripleSlots = $fixed
    }
}

function Build-TripleSlotViewModel($slot, [int]$index) {
    if ($null -eq $slot) {
        return [ordered]@{
            index        = $index
            filled       = $false
            serialNumber = ""
            macHex       = ""
            macColon     = ""
            pairingCode  = ""
            bdAddr       = ""
            model        = ""
            capturedAt   = ""
        }
    }
    return [ordered]@{
        index        = $index
        filled       = $true
        serialNumber = [string]$slot.serialNumber
        macHex       = [string]$slot.macHex
        macColon     = [string]$slot.macColon
        pairingCode  = [string]$slot.pairingCode
        bdAddr       = [string]$slot.bdAddr
        model        = [string]$slot.model
        capturedAt   = [string]$slot.capturedAt
    }
}

function Invoke-CaptureTripleSlot($data) {
    Ensure-TripleSlots
    $slotIndex = 0
    if ($data) {
        $names = @($data.PSObject.Properties.Name)
        if ($names -contains 'slot') {
            $rawSlot = ([string]$data.slot).Trim()
            if ($rawSlot -match '^\d+$') {
                $slotIndex = [int]$rawSlot
            } elseif ($rawSlot) {
                return [ordered]@{ status = 400; ok = $false; code = "BAD_SLOT"; error = "槽位编号必须是 1、2 或 3" }
            }
        }
    }
    if ($slotIndex -eq 0) {
        for ($i = 0; $i -lt 3; $i++) {
            if ($null -eq $script:tripleSlots[$i]) { $slotIndex = $i + 1; break }
        }
        if ($slotIndex -eq 0) {
            return [ordered]@{ status = 409; ok = $false; code = "SLOTS_FULL"; error = "3 个槽位都已填满，请先清空或指定要覆盖的槽位" }
        }
    }
    if ($slotIndex -lt 1 -or $slotIndex -gt 3) {
        return [ordered]@{ status = 400; ok = $false; code = "BAD_SLOT"; error = "槽位编号必须是 1、2 或 3" }
    }

    try {
        [void](Get-DeviceInfo)
        $snap = $script:currentInfo
    } catch {
        return [ordered]@{ status = 503; ok = $false; code = "DEVICE_READ_FAILED"; error = $_.Exception.Message }
    }
    if (-not $snap) {
        return [ordered]@{ status = 503; ok = $false; code = "DEVICE_READ_FAILED"; error = "未读取到主板信息" }
    }

    $serial = [string]$snap.serialNumber
    $pairing = [string]$snap.pairingCode
    $macHex = [string]$snap.macHex
    $macColon = [string]$snap.macColon
    $bdAddr = Get-CompactMacHex $macHex
    if (-not $serial) {
        return [ordered]@{ status = 400; ok = $false; code = "NO_SERIAL"; error = "当前主板缺少序列号" }
    }
    if ($pairing -notmatch '^\^3B[0-9A-F]{12}$') {
        return [ordered]@{ status = 400; ok = $false; code = "BAD_PAIRING"; error = "当前配对码无效（应为 ^3B + 12 位十六进制）" }
    }
    if ($bdAddr -notmatch '^[0-9A-F]{12}$') {
        return [ordered]@{ status = 400; ok = $false; code = "BAD_MAC"; error = "当前蓝牙 MAC 无效" }
    }

    $slotArrayIndex = $slotIndex - 1
    for ($i = 0; $i -lt 3; $i++) {
        if ($i -eq $slotArrayIndex) { continue }
        $other = $script:tripleSlots[$i]
        if ($other -and [string]$other.serialNumber -eq $serial -and [string]$other.macHex -eq $macHex) {
            return [ordered]@{ status = 409; ok = $false; code = "DUPLICATE_DEVICE"; error = ("该主板已在槽位 " + ($i + 1) + " 中，请勿重复读取") }
        }
    }

    $entry = [pscustomobject]@{
        serialNumber = $serial
        macBytes     = @($snap.macBytes)
        macHex       = $macHex
        macColon     = $macColon
        pairingCode  = $pairing
        bdAddr       = $bdAddr
        model        = [string]$snap.model
        scannerId    = [string]$snap.scannerId
        capturedAt   = (Get-Date).ToString("o")
    }
    $script:tripleSlots[$slotArrayIndex] = $entry
    return [ordered]@{
        status       = 200
        ok           = $true
        code         = "OK"
        error        = $null
        slot         = $slotIndex
        filled       = $true
        serialNumber = $serial
        macHex       = $macHex
        macColon     = $macColon
        pairingCode  = $pairing
        bdAddr       = $bdAddr
        capturedAt   = [string]$entry.capturedAt
    }
}

function Clear-TripleSlot($data) {
    Ensure-TripleSlots
    $slot = -1
    if ($data) {
        $names = @($data.PSObject.Properties.Name)
        if ($names -contains 'slot') {
            $rawSlot = ([string]$data.slot).Trim()
            if ($rawSlot -match '^\d+$') { $slot = [int]$rawSlot }
        }
    }
    if ($slot -lt 0 -or $slot -gt 3) {
        return [ordered]@{ status = 400; ok = $false; code = "BAD_SLOT"; error = "槽位编号必须是 1、2、3，或 0 表示全部清空" }
    }
    if ($slot -eq 0) {
        $cleared = 0
        for ($i = 0; $i -lt 3; $i++) {
            if ($null -ne $script:tripleSlots[$i]) { $cleared++ }
            $script:tripleSlots[$i] = $null
        }
        return [ordered]@{ status = 200; ok = $true; code = "OK"; error = $null; cleared = $cleared }
    }
    $had = ($null -ne $script:tripleSlots[$slot - 1])
    $script:tripleSlots[$slot - 1] = $null
    return [ordered]@{ status = 200; ok = $true; code = "OK"; error = $null; cleared = $(if ($had) { 1 } else { 0 }) }
}

function Build-TripleStateJson {
    Ensure-TripleSlots
    $opts = Get-TripleOptionsObject
    $slotViews = @()
    $filled = 0
    for ($i = 0; $i -lt 3; $i++) {
        $view = Build-TripleSlotViewModel $script:tripleSlots[$i] ($i + 1)
        if ([bool]$view['filled']) { $filled++ }
        $slotViews += $view
    }
    $state = [ordered]@{
        ok                  = $true
        slots               = [object[]]$slotViews
        filledCount         = $filled
        complete            = ($filled -eq 3)
        settings            = $opts['settings']
        templates           = $opts['templates']
        printers            = $opts['printers']
        bartenderCandidates = $opts['bartenderCandidates']
        ready               = [bool]$opts['ready']
        error               = $opts['error']
        lastPrint           = $opts['lastPrint']
    }
    return ($state | ConvertTo-Json -Depth 8 -Compress)
}

function Invoke-PrintTriple($data) {
    $lic = Get-LicenseStatus
    if (-not [bool]$lic['valid']) {
        return @{ status = 403; ok = $false; code = "LICENSE_INVALID"; error = ("未授权：" + [string]$lic['error']) }
    }
    if ($script:printBusy) {
        return @{ status = 409; ok = $false; code = "BUSY"; error = "正在打印中，请稍候再试" }
    }
    Ensure-TripleSlots
    $slots = @()
    $filledCount = 0
    for ($i = 0; $i -lt 3; $i++) {
        if ($null -ne $script:tripleSlots[$i]) { $filledCount++ }
        $slots += $script:tripleSlots[$i]
    }
    if ($filledCount -ne 3) {
        return @{
            status = 409; ok = $false; code = "TRIPLE_INCOMPLETE"
            error = ("三联标签需要先读取 3 块主板（当前已读取 " + $filledCount + " 块）")
        }
    }
    for ($i = 0; $i -lt 3; $i++) {
        $pairing = [string]$slots[$i].pairingCode
        if ($pairing -notmatch '^\^3B[0-9A-F]{12}$') {
            return @{ status = 400; ok = $false; code = "BAD_PAIRING"; error = ("槽位 " + ($i + 1) + " 的配对码无效") }
        }
        $bdAddrCheck = Get-CompactMacHex ([string]$slots[$i].bdAddr)
        if ($bdAddrCheck -notmatch '^[0-9A-F]{12}$') {
            return @{ status = 400; ok = $false; code = "BAD_MAC"; error = ("槽位 " + ($i + 1) + " 的蓝牙 MAC 无效") }
        }
    }

    $reprint = $false
    if ($data) {
        $names = @($data.PSObject.Properties.Name)
        if ($names -contains 'reprint') { $reprint = [bool]$data.reprint }
        if ($names -contains 'slots' -and $null -ne $data.slots) {
            $clientSlots = @($data.slots)
            if ($clientSlots.Count -eq 3) {
                for ($i = 0; $i -lt 3; $i++) {
                    $c = $clientSlots[$i]
                    if ($null -eq $c) {
                        return @{ status = 409; ok = $false; code = "SLOT_CHANGED"; error = ("槽位 " + ($i + 1) + " 的主板已变化，请刷新后重新确认") }
                    }
                    $cNames = @($c.PSObject.Properties.Name)
                    $cs = ""
                    $cp = ""
                    if ($cNames -contains 'serialNumber') { $cs = [string]$c.serialNumber }
                    if ($cNames -contains 'pairingCode') { $cp = [string]$c.pairingCode }
                    if (($cs -and $cs -ne [string]$slots[$i].serialNumber) -or ($cp -and $cp -ne [string]$slots[$i].pairingCode)) {
                        return @{ status = 409; ok = $false; code = "SLOT_CHANGED"; error = ("槽位 " + ($i + 1) + " 的主板已变化，请刷新后重新确认") }
                    }
                }
            }
        }
    }

    $keyParts = @()
    for ($i = 0; $i -lt 3; $i++) {
        $keyParts += ([string]$slots[$i].serialNumber + "|" + [string]$slots[$i].bdAddr)
    }
    $batchKey = $keyParts -join ";"
    if ($script:triplePrinted.ContainsKey($batchKey) -and -not $reprint) {
        $prev = $script:triplePrinted[$batchKey]
        return @{
            status = 409; ok = $false; code = "ALREADY_PRINTED"
            error = ("这 3 块主板的三联标签在本次会话中已打印过 " + [int]$prev['count'] + " 次，请确认后重新打印")
            count = [int]$prev['count']; printedAt = [string]$prev['lastPrintedAt']
        }
    }

    $opts = Get-TripleOptionsObject
    if (-not [bool]$opts['ready']) {
        return @{ status = 400; ok = $false; code = "NOT_READY"; error = [string]$opts['error'] }
    }
    $settings = $opts['settings']
    $templatePath = [string]$settings['templateResolvedPath']
    $bartenderExe = [string]$settings['bartenderEffectivePath']
    $printerName  = [string]$settings['printerName']
    $templateAlias = [string]$settings['templateAlias']
    $pairingFields = @($settings['pairingFields'])
    $printerLabel = $printerName
    if (-not $printerLabel) { $printerLabel = "(模板默认打印机)" }

    $fields = @()
    for ($i = 0; $i -lt 3; $i++) {
        $fields += @{ Name = [string]$pairingFields[$i]; Value = [string]$slots[$i].pairingCode }
    }
    $btxml = Build-PrintBtxml $templatePath $printerName $fields
    $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("zebra-bridge-triple-" + [Guid]::NewGuid().ToString("N") + ".btxml")
    $script:printBusy = $true
    try {
        [System.IO.File]::WriteAllText($tmpFile, $btxml, (New-Object System.Text.UTF8Encoding($false)))
        $run = Invoke-BarTenderProcess $bartenderExe $tmpFile $PRINT_TIMEOUT_SEC
        if ($run.ExitCode -ne 0) {
            $detail = ""
            if ($run.StdErr) { $detail = $run.StdErr.Trim() }
            if (-not $detail -and $run.StdOut) { $detail = $run.StdOut.Trim() }
            if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
            $msg = "BarTender 返回错误码 $($run.ExitCode)"
            if ($detail) { $msg = $msg + "：$detail" }
            return @{ status = 500; ok = $false; code = "BARTENDER_FAILED"; error = $msg; exitCode = $run.ExitCode }
        }

        $printedAt = (Get-Date).ToString("o")
        $tripleCount = 1
        if ($script:triplePrinted.ContainsKey($batchKey)) {
            $tripleCount = [int]$script:triplePrinted[$batchKey]['count'] + 1
        }
        $script:triplePrinted[$batchKey] = @{
            count = $tripleCount
            lastPrintedAt = $printedAt
            printer = $printerLabel
            template = $templatePath
        }

        $resultSlots = @()
        for ($i = 0; $i -lt 3; $i++) {
            $slot = $slots[$i]
            $deviceKey = [string]$slot.serialNumber + "|" + [string]$slot.macHex
            $deviceCount = 1
            if ($script:printedDevices.ContainsKey($deviceKey)) {
                $deviceCount = [int]$script:printedDevices[$deviceKey]['count'] + 1
            }
            $script:printedDevices[$deviceKey] = @{
                count = $deviceCount
                lastPrintedAt = $printedAt
                printer = $printerLabel
                template = $templatePath
            }
            for ($h = 0; $h -lt $script:history.Count; $h++) {
                $hItem = $script:history[$h]
                if (([string]$hItem.serialNumber + "|" + [string]$hItem.macHex) -eq $deviceKey) {
                    $hItem.printCount = $deviceCount
                    $hItem.lastPrintedAt = $printedAt
                    break
                }
            }
            $resultSlots += [ordered]@{
                index        = $i + 1
                serialNumber = [string]$slot.serialNumber
                pairingCode  = [string]$slot.pairingCode
                bdAddr       = [string]$slot.bdAddr
            }
        }
        $script:tripleLastPrint = [pscustomobject]@{
            slots         = $resultSlots
            printer       = $printerLabel
            template      = $templatePath
            templateAlias = $templateAlias
            count         = $tripleCount
            printedAt     = $printedAt
        }
        return @{
            status = 200; ok = $true
            slots = $resultSlots
            printer = $printerLabel; template = $templatePath; templateAlias = $templateAlias
            exitCode = $run.ExitCode; printedAt = $printedAt; count = $tripleCount
        }
    } catch {
        return @{ status = 500; ok = $false; code = "PRINT_FAILED"; error = $_.Exception.Message }
    } finally {
        $script:printBusy = $false
        try { Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Build-TriplePrintResponseJson($r) {
    $obj = [ordered]@{
        ok            = [bool]$r['ok']
        code          = $r['code']
        error         = $r['error']
        printer       = $r['printer']
        template      = $r['template']
        templateAlias = $r['templateAlias']
        exitCode      = $r['exitCode']
        printedAt     = $r['printedAt']
        count         = $r['count']
        slots         = $r['slots']
    }
    return ($obj | ConvertTo-Json -Depth 5 -Compress)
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
    foreach ($probeUrl in @("http://127.0.0.1:$PORT/license", "http://localhost:$PORT/license")) {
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

Load-PrintSettings
$licenseStartup = Get-LicenseStatus
if ([bool]$licenseStartup['valid']) {
    Write-Host "[License] Authorized: $($licenseStartup['customer']) / expires: $(if ($licenseStartup['expiresAt']) { $licenseStartup['expiresAt'] } else { 'perpetual' })"
} else {
    Write-Warning "[License] Not authorized: $($licenseStartup['error'])"
    Write-Host "[License] Machine code: $($licenseStartup['machineCode'])"
}

Write-Host "========================================"
Write-Host " Zebra bridge service started"
Write-Host " Web UI:      http://127.0.0.1:$PORT/"
Write-Host " Triple UI:   http://127.0.0.1:$PORT/triple"
Write-Host " Device API:  http://127.0.0.1:$PORT/deviceinfo"
Write-Host " Status API:  http://127.0.0.1:$PORT/status"
Write-Host " History API: http://127.0.0.1:$PORT/history"
Write-Host " Print API:   http://127.0.0.1:$PORT/print"
Write-Host " Triple API:  http://127.0.0.1:$PORT/triple/state"
Write-Host " License API: http://127.0.0.1:$PORT/license"
Write-Host " Press Ctrl+C to stop"
Write-Host "========================================"

if ($OpenBrowser) {
    Write-Host " Opening http://127.0.0.1:$PORT/ in default browser..."
    try { Start-Process "http://127.0.0.1:$PORT/" } catch { Write-Warning "[HTTP] Cannot open browser: $($_.Exception.Message)" }
}

$indexPath = Join-Path $PSScriptRoot "index.html"
$triplePath = Join-Path $PSScriptRoot "triple.html"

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

            # Reject cross-origin mutations (print / settings / clear history) from arbitrary local web pages
            if (($method -eq "POST" -or $method -eq "DELETE") -and -not (Test-AllowedMutationOrigin $req)) {
                Send-Json $res 403 '{"ok":false,"error":"Origin not allowed"}'
                $res.Close()
                continue
            }

            # License gate: without a valid license only static pages and /license remain accessible.
            # All device info, status/history, print configuration and triple-board routes are locked.
            $licenseProtectedPaths = @(
                "/status", "/deviceinfo", "/history", "/history/clear",
                "/print", "/print/settings", "/print/template", "/print/template/select", "/print/template/alias", "/print/template/remove",
                "/triple/state", "/triple/capture", "/triple/slot/clear", "/triple/settings", "/triple/template", "/triple/template/select", "/triple/print"
            )
            if ($licenseProtectedPaths -contains $path) {
                $licGate = Get-LicenseStatus
                if (-not [bool]$licGate['valid']) {
                    $licMsg = Escape-Json ("未授权：" + [string]$licGate['error'])
                    Send-Json $res 403 ('{"ok":false,"code":"LICENSE_INVALID","error":"' + $licMsg + '"}')
                    Write-Host "[HTTP] $method $path -> 403 LICENSE_INVALID"
                    $res.Close()
                    continue
                }
            }

            if (($path -eq "/" -or $path -eq "/index.html") -and $method -eq "GET") {
                if (Test-Path -LiteralPath $indexPath) {
                    $buf = [System.IO.File]::ReadAllBytes($indexPath)
                    Send-Response $res 200 "text/html; charset=utf-8" $buf
                } else {
                    Send-Json $res 404 '{"error":"index.html not found"}'
                }
            } elseif (($path -eq "/triple" -or $path -eq "/triple.html") -and $method -eq "GET") {
                if (Test-Path -LiteralPath $triplePath) {
                    $buf = [System.IO.File]::ReadAllBytes($triplePath)
                    Send-Response $res 200 "text/html; charset=utf-8" $buf
                } else {
                    Send-Json $res 404 '{"error":"triple.html not found"}'
                }
            } elseif ($path -eq "/license" -and $method -eq "GET") {
                try {
                    $json = Build-LicenseStatusJson
                    Send-Json $res 200 $json
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 500 ('{"ok":false,"valid":false,"code":"ERROR","error":"' + $msg + '"}')
                }
            } elseif ($path -eq "/license" -and $method -eq "POST") {
                try {
                    $body = Read-RequestBody $req
                    $st = Import-LicenseJson $body
                    $json = Build-LicenseStatusJson
                    Send-Json $res 200 $json
                    Write-Host "[POST] /license -> 200 (customer=$($st['customer']), expires=$($st['expiresAt']))"
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 400 ('{"ok":false,"valid":false,"code":"LICENSE_REJECTED","error":"' + $msg + '"}')
                    Write-Host "[POST] /license -> 400 $($_.Exception.Message)"
                }
            } elseif ($path -eq "/triple/state" -and $method -eq "GET") {
                try {
                    $json = Build-TripleStateJson
                    Send-Json $res 200 $json
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 500 ('{"ok":false,"error":"' + $msg + '"}')
                }
            } elseif ($path -eq "/triple/capture" -and $method -eq "POST") {
                $body = Read-RequestBody $req
                $data = $null
                $parseError = $null
                if ($body.Trim()) {
                    try { $data = $body | ConvertFrom-Json } catch { $parseError = "请求 JSON 格式错误" }
                }
                if ($parseError) {
                    Send-Json $res 400 ('{"ok":false,"code":"BAD_JSON","error":"' + (Escape-Json $parseError) + '"}')
                } else {
                    try {
                        $r = Invoke-CaptureTripleSlot $data
                        $reply = [ordered]@{
                            ok           = [bool]$r['ok']
                            code         = $r['code']
                            error        = $r['error']
                            slot         = $r['slot']
                            serialNumber = $r['serialNumber']
                            macHex       = $r['macHex']
                            macColon     = $r['macColon']
                            pairingCode  = $r['pairingCode']
                            bdAddr       = $r['bdAddr']
                            capturedAt   = $r['capturedAt']
                        }
                        Send-Json $res ([int]$r['status']) ($reply | ConvertTo-Json -Depth 4 -Compress)
                        if ($r['ok']) {
                            Write-Host "[POST] /triple/capture -> 200 (slot=$($r['slot']), SN=$($r['serialNumber']))"
                        } else {
                            Write-Host "[POST] /triple/capture -> $($r['status']) $($r['code']): $($r['error'])"
                        }
                    } catch {
                        $msg = Escape-Json $_.Exception.Message
                        Send-Json $res 500 ('{"ok":false,"code":"ERROR","error":"' + $msg + '"}')
                    }
                }
            } elseif ($path -eq "/triple/slot/clear" -and $method -eq "POST") {
                $body = Read-RequestBody $req
                $data = $null
                $parseError = $null
                if ($body.Trim()) {
                    try { $data = $body | ConvertFrom-Json } catch { $parseError = "请求 JSON 格式错误" }
                }
                if ($parseError) {
                    Send-Json $res 400 ('{"ok":false,"code":"BAD_JSON","error":"' + (Escape-Json $parseError) + '"}')
                } else {
                    try {
                        $r = Clear-TripleSlot $data
                        Send-Json $res ([int]$r['status']) ($r | ConvertTo-Json -Depth 3 -Compress)
                    } catch {
                        $msg = Escape-Json $_.Exception.Message
                        Send-Json $res 500 ('{"ok":false,"code":"ERROR","error":"' + $msg + '"}')
                    }
                }
            } elseif ($path -eq "/triple/settings" -and $method -eq "POST") {
                try {
                    $body = Read-RequestBody $req
                    $data = $null
                    if ($body.Trim()) { $data = $body | ConvertFrom-Json }
                    Update-TripleSettingsFromJson $data
                    $json = Build-TripleStateJson
                    Send-Json $res 200 $json
                    Write-Host "[POST] /triple/settings -> 200"
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 400 ('{"ok":false,"error":"' + $msg + '"}')
                    Write-Host "[POST] /triple/settings -> 400 $($_.Exception.Message)"
                }
            } elseif ($path -eq "/triple/template" -and $method -eq "POST") {
                try {
                    $name = [string]$req.QueryString["name"]
                    if (-not $name) { throw "缺少模板文件名参数 name" }
                    $len = [long]$req.ContentLength64
                    if ($len -le 0) { throw "模板文件内容为空" }
                    if ($len -gt $PRINT_TEMPLATE_MAX_BYTES) { throw "模板文件过大（最大 50MB）" }
                    $bytes = New-Object byte[] ([int]$len)
                    $offset = 0
                    while ($offset -lt $len) {
                        $read = $req.InputStream.Read($bytes, $offset, [int]($len - $offset))
                        if ($read -le 0) { break }
                        $offset += $read
                    }
                    if ($offset -ne $len) { throw "模板文件上传不完整" }
                    $target = Import-TripleTemplateFile $name $bytes
                    $json = Build-TripleStateJson
                    Send-Json $res 200 $json
                    Write-Host "[POST] /triple/template -> 200 (saved $target)"
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 400 ('{"ok":false,"error":"' + $msg + '"}')
                    Write-Host "[POST] /triple/template -> 400 $($_.Exception.Message)"
                }
            } elseif ($path -eq "/triple/template/select" -and $method -eq "POST") {
                try {
                    $body = Read-RequestBody $req
                    $data = $null
                    if ($body.Trim()) { $data = $body | ConvertFrom-Json }
                    $id = ""
                    if ($data -and (@($data.PSObject.Properties.Name) -contains 'id')) { $id = [string]$data.id }
                    $entry = Select-TripleTemplate $id
                    $json = Build-TripleStateJson
                    Send-Json $res 200 $json
                    Write-Host "[POST] /triple/template/select -> 200 ($($entry['alias']))"
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 400 ('{"ok":false,"error":"' + $msg + '"}')
                    Write-Host "[POST] /triple/template/select -> 400 $($_.Exception.Message)"
                }
            } elseif ($path -eq "/triple/print" -and $method -eq "POST") {
                $body = Read-RequestBody $req
                $data = $null
                $parseError = $null
                if ($body.Trim()) {
                    try { $data = $body | ConvertFrom-Json } catch { $parseError = "请求 JSON 格式错误" }
                }
                if ($parseError) {
                    Send-Json $res 400 ('{"ok":false,"code":"BAD_JSON","error":"' + (Escape-Json $parseError) + '"}')
                    Write-Host "[POST] /triple/print -> 400 BAD_JSON"
                } else {
                    try {
                        $r = Invoke-PrintTriple $data
                        $json = Build-TriplePrintResponseJson $r
                        Send-Json $res ([int]$r['status']) $json
                        if ($r['ok']) {
                            Write-Host "[POST] /triple/print -> 200 (printer=$($r['printer']), count=$($r['count']))"
                        } else {
                            Write-Host "[POST] /triple/print -> $($r['status']) $($r['code']): $($r['error'])"
                        }
                    } catch {
                        $msg = Escape-Json $_.Exception.Message
                        Send-Json $res 500 ('{"ok":false,"code":"ERROR","error":"' + $msg + '"}')
                        Write-Host "[POST] /triple/print -> 500 $($_.Exception.Message)"
                    }
                }
            } elseif ($path -eq "/history" -and $method -eq "GET") {
                $json = Build-HistoryJson
                Send-Json $res 200 $json
                Write-Host "[GET] /history -> 200 ($($script:history.Count) device(s))"
            } elseif (($path -eq "/history" -and ($method -eq "DELETE" -or $method -eq "POST")) -or ($path -eq "/history/clear" -and $method -eq "POST")) {
                $cleared = Clear-DeviceHistory
                Send-Json $res 200 ('{"ok":true,"cleared":' + $cleared + '}')
                Write-Host "[HTTP] $method $path -> history cleared ($cleared device(s))"
            } elseif ($path -eq "/print/settings" -and $method -eq "GET") {
                try {
                    $json = Build-PrintOptionsJson
                    Send-Json $res 200 $json
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 500 ('{"ok":false,"error":"' + $msg + '"}')
                }
            } elseif ($path -eq "/print/settings" -and $method -eq "POST") {
                try {
                    $body = Read-RequestBody $req
                    $data = $null
                    if ($body.Trim()) { $data = $body | ConvertFrom-Json }
                    Update-PrintSettingsFromJson $data
                    $json = Build-PrintOptionsJson
                    Send-Json $res 200 $json
                    Write-Host "[POST] /print/settings -> 200"
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 400 ('{"ok":false,"error":"' + $msg + '"}')
                    Write-Host "[POST] /print/settings -> 400 $($_.Exception.Message)"
                }
            } elseif ($path -eq "/print/template" -and $method -eq "POST") {
                try {
                    $name = [string]$req.QueryString["name"]
                    if (-not $name) { throw "缺少模板文件名参数 name" }
                    $len = [long]$req.ContentLength64
                    if ($len -le 0) { throw "模板文件内容为空" }
                    if ($len -gt $PRINT_TEMPLATE_MAX_BYTES) { throw "模板文件过大（最大 50MB）" }
                    $bytes = New-Object byte[] ([int]$len)
                    $offset = 0
                    while ($offset -lt $len) {
                        $read = $req.InputStream.Read($bytes, $offset, [int]($len - $offset))
                        if ($read -le 0) { break }
                        $offset += $read
                    }
                    if ($offset -ne $len) { throw "模板文件上传不完整" }
                    $target = Import-PrintTemplateFile $name $bytes
                    $json = Build-PrintOptionsJson
                    Send-Json $res 200 $json
                    Write-Host "[POST] /print/template -> 200 (saved $target)"
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 400 ('{"ok":false,"error":"' + $msg + '"}')
                    Write-Host "[POST] /print/template -> 400 $($_.Exception.Message)"
                }
            } elseif ($path -eq "/print/template/select" -and $method -eq "POST") {
                try {
                    $body = Read-RequestBody $req
                    $data = $null
                    if ($body.Trim()) { $data = $body | ConvertFrom-Json }
                    $id = ""
                    if ($data -and (@($data.PSObject.Properties.Name) -contains 'id')) { $id = [string]$data.id }
                    $entry = Select-PrintTemplate $id
                    $json = Build-PrintOptionsJson
                    Send-Json $res 200 $json
                    Write-Host "[POST] /print/template/select -> 200 ($($entry['alias']))"
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 400 ('{"ok":false,"error":"' + $msg + '"}')
                    Write-Host "[POST] /print/template/select -> 400 $($_.Exception.Message)"
                }
            } elseif ($path -eq "/print/template/alias" -and $method -eq "POST") {
                try {
                    $body = Read-RequestBody $req
                    $data = $null
                    if ($body.Trim()) { $data = $body | ConvertFrom-Json }
                    $id = ""
                    if ($data -and (@($data.PSObject.Properties.Name) -contains 'id')) { $id = [string]$data.id }
                    $alias = ""
                    if ($data -and (@($data.PSObject.Properties.Name) -contains 'alias')) { $alias = [string]$data.alias }
                    $entry = Update-PrintTemplateAlias $id $alias
                    $json = Build-PrintOptionsJson
                    Send-Json $res 200 $json
                    Write-Host "[POST] /print/template/alias -> 200 ($($entry['alias']))"
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 400 ('{"ok":false,"error":"' + $msg + '"}')
                    Write-Host "[POST] /print/template/alias -> 400 $($_.Exception.Message)"
                }
            } elseif ($path -eq "/print/template/remove" -and $method -eq "POST") {
                try {
                    $body = Read-RequestBody $req
                    $data = $null
                    if ($body.Trim()) { $data = $body | ConvertFrom-Json }
                    $id = ""
                    if ($data -and (@($data.PSObject.Properties.Name) -contains 'id')) { $id = [string]$data.id }
                    Remove-PrintTemplate $id
                    $json = Build-PrintOptionsJson
                    Send-Json $res 200 $json
                    Write-Host "[POST] /print/template/remove -> 200"
                } catch {
                    $msg = Escape-Json $_.Exception.Message
                    Send-Json $res 400 ('{"ok":false,"error":"' + $msg + '"}')
                    Write-Host "[POST] /print/template/remove -> 400 $($_.Exception.Message)"
                }
            } elseif ($path -eq "/print" -and $method -eq "POST") {
                $body = Read-RequestBody $req
                $data = $null
                $parseError = $null
                if ($body.Trim()) {
                    try { $data = $body | ConvertFrom-Json } catch { $parseError = "请求 JSON 格式错误" }
                }
                if ($parseError) {
                    Send-Json $res 400 ('{"ok":false,"code":"BAD_JSON","error":"' + (Escape-Json $parseError) + '"}')
                    Write-Host "[POST] /print -> 400 BAD_JSON"
                } else {
                    try {
                        $r = Invoke-PrintCurrentDevice $data
                        $json = Build-PrintResponseJson $r
                        Send-Json $res ([int]$r['status']) $json
                        if ($r['ok']) {
                            Write-Host "[POST] /print -> 200 (SN=$($r['serialNumber']), printer=$($r['printer']), count=$($r['count']))"
                        } else {
                            Write-Host "[POST] /print -> $($r['status']) $($r['code']): $($r['error'])"
                        }
                    } catch {
                        $msg = Escape-Json $_.Exception.Message
                        Send-Json $res 500 ('{"ok":false,"code":"ERROR","error":"' + $msg + '"}')
                        Write-Host "[POST] /print -> 500 $($_.Exception.Message)"
                    }
                }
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
