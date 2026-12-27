# Offline license tool for zebra-bridge
# Compatible with Windows PowerShell 5.1 and PowerShell 7
#
# Usage:
#   .\license-tool.ps1 -Action keygen
#   .\license-tool.ps1 -Action issue -MachineCode ZB-XXXX-XXXX-XXXX-XXXX -Customer "客户名称" -ExpiresAt 2027-12-31
#   .\license-tool.ps1 -Action issue -MachineCode ZB-XXXX-XXXX-XXXX-XXXX -Customer "客户名称" -Days 30
#
# Keep the generated private key offline and backed up. Never commit it or ship it with the app.
param(
    [ValidateSet("keygen", "issue")]
    [string]$Action = "issue",
    [string]$PrivateKeyPath = "",
    [string]$ServerPath = "",
    [string]$MachineCode = "",
    [string]$Customer = "",
    [string]$Email = "",
    [string]$LicenseId = "",
    [string]$ExpiresAt = "",
    [Alias("ValidDays")]
    [string]$Days = "",
    [string]$OutputPath = "license.json",
    [switch]$Force
)

$ErrorActionPreference = "Stop"

if (-not $PrivateKeyPath) {
    $homeDir = $env:USERPROFILE
    if (-not $homeDir) { $homeDir = $env:HOME }
    if (-not $homeDir) { $homeDir = $PSScriptRoot }
    $PrivateKeyPath = Join-Path (Join-Path $homeDir ".zebra-bridge-license") "private-key.xml"
}
if (-not $ServerPath) { $ServerPath = Join-Path $PSScriptRoot "server.ps1" }

$SCRIPT_VERSION = "1"
$SCRIPT_PRODUCT = "zebra-bridge"

function Normalize-MachineCode([string]$code) {
    $s = ([string]$code).Trim().ToUpperInvariant()
    if ($s -match '^ZB-?([0-9A-F]{4})-?([0-9A-F]{4})-?([0-9A-F]{4})-?([0-9A-F]{4})$') {
        return "ZB-" + $matches[1] + "-" + $matches[2] + "-" + $matches[3] + "-" + $matches[4]
    }
    throw "机器码格式错误：应为 ZB-XXXX-XXXX-XXXX-XXXX（示例：ZB-1A2B-3C4D-5E6F-7081）"
}

function Normalize-SingleLine([string]$name, [string]$value) {
    $v = ([string]$value).Trim()
    if ($v -match "[`r`n]") { throw "$name 不能包含换行符" }
    return $v
}

function Get-LicenseSigningText($fields) {
    # Parenthesize each concatenation so PowerShell does not treat `,` and `+` as separate array elements.
    $lines = @(
        "zebra-bridge-license-v1",
        ("version=" + [string]$fields["version"]),
        ("product=" + [string]$fields["product"]),
        ("licenseId=" + [string]$fields["licenseId"]),
        ("customer=" + [string]$fields["customer"]),
        ("email=" + [string]$fields["email"]),
        ("machineCode=" + [string]$fields["machineCode"]),
        ("issuedAt=" + [string]$fields["issuedAt"]),
        ("expiresAt=" + [string]$fields["expiresAt"])
    )
    return ($lines -join "`n")
}

function Update-ServerPublicKey([string]$serverFile, [string]$publicKeyXml) {
    if (-not (Test-Path -LiteralPath $serverFile -PathType Leaf)) {
        throw "找不到 server.ps1：$serverFile"
    }
    $rawBytes = [System.IO.File]::ReadAllBytes($serverFile)
    $hadBom = ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)
    $text = [System.Text.Encoding]::UTF8.GetString($rawBytes)
    if ($hadBom) { $text = $text.TrimStart([char]0xFEFF) }
    $newline = "`n"
    if ($text.Contains("`r`n")) { $newline = "`r`n" }
    $blockLines = @(
        "# >>> LICENSE PUBLIC KEY >>>",
        "`$LICENSE_PUBLIC_KEY_XML = @'",
        $publicKeyXml,
        "'@",
        "# <<< LICENSE PUBLIC KEY <<<"
    )
    $block = ($blockLines -join $newline)
    $pattern = '(?s)# >>> LICENSE PUBLIC KEY >>>.*?# <<< LICENSE PUBLIC KEY <<<'
    if ($text -notmatch $pattern) {
        throw "未在 $serverFile 中找到 LICENSE PUBLIC KEY 标记"
    }
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $block }
    $newText = [regex]::Replace($text, $pattern, $evaluator)
    $utf8 = New-Object System.Text.UTF8Encoding($hadBom)
    [System.IO.File]::WriteAllText($serverFile, $newText, $utf8)
}

if ($Action -eq "keygen") {
    if ((Test-Path -LiteralPath $PrivateKeyPath -PathType Leaf) -and -not $Force) {
        throw "私钥已存在：$PrivateKeyPath`n如确实要重新生成（会使所有旧许可证失效），请加 -Force。"
    }
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider(2048)
    try {
        $privateXml = $rsa.ToXmlString($true)
        $publicXml = $rsa.ToXmlString($false)
    } finally {
        try { $rsa.Dispose() } catch { }
    }
    $keyDir = Split-Path -Parent $PrivateKeyPath
    if ($keyDir -and -not (Test-Path -LiteralPath $keyDir -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $keyDir -Force)
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($PrivateKeyPath, $privateXml, $utf8NoBom)
    if ($env:OS -ne "Windows_NT") {
        try { & chmod 600 $PrivateKeyPath 2>$null | Out-Null } catch { }
    }
    Update-ServerPublicKey $ServerPath $publicXml

    Write-Host "RSA 密钥对已生成。"
    Write-Host "  私钥（务必离线备份，切勿提交或随软件分发）：$PrivateKeyPath"
    Write-Host "  公钥已写入：$ServerPath"
    Write-Host "重新签发许可证：.\license-tool.ps1 -Action issue -MachineCode ZB-XXXX-XXXX-XXXX-XXXX -Customer `"客户名称`" -ExpiresAt 2027-12-31"
    exit 0
}

if ($Action -eq "issue") {
    if (-not (Test-Path -LiteralPath $PrivateKeyPath -PathType Leaf)) {
        throw "找不到私钥：$PrivateKeyPath`n请先在一台可信电脑上运行：.\license-tool.ps1 -Action keygen"
    }
    $mc = Normalize-MachineCode $MachineCode
    $customerVal = Normalize-SingleLine "客户名称" $Customer
    $emailVal = Normalize-SingleLine "邮箱" $Email
    $licenseIdVal = Normalize-SingleLine "许可证编号" $LicenseId
    if (-not $licenseIdVal) {
        $licenseIdVal = ([guid]::NewGuid().ToString("N").Substring(0, 12)).ToUpperInvariant()
    }
    $issuedAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $expiresVal = ([string]$ExpiresAt).Trim()
    $daysRaw = ([string]$Days).Trim()
    if ($daysRaw) {
        if ($expiresVal) { throw "不能同时指定 -Days 和 -ExpiresAt，请只保留其中一个" }
        if ($daysRaw -notmatch '^\d+$') { throw "有效天数应为正整数（例如 7、30、365）" }
        $daysInt = 0
        if (-not [int]::TryParse($daysRaw, [ref]$daysInt) -or $daysInt -lt 1 -or $daysInt -gt 36500) {
            throw "有效天数应为 1 到 36500 之间的整数"
        }
        $expiresVal = [DateTime]::UtcNow.Date.AddDays($daysInt).ToString("yyyy-MM-dd")
    }
    if ($expiresVal) {
        if ($expiresVal -notmatch '^\d{4}-\d{2}-\d{2}$') {
            throw "到期日期格式应为 yyyy-MM-dd（例如 2027-12-31）；留空或省略表示永久授权"
        }
        $parsedDate = [DateTime]::MinValue
        $okDate = [DateTime]::TryParseExact(
            $expiresVal,
            "yyyy-MM-dd",
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::None,
            [ref]$parsedDate
        )
        if (-not $okDate) { throw "无效的到期日期：$expiresVal" }
        if ($parsedDate.Date -lt [DateTime]::UtcNow.Date) {
            throw "到期日期不能早于今天（UTC）：$expiresVal"
        }
    }

    $fields = [ordered]@{
        version    = $SCRIPT_VERSION
        product    = $SCRIPT_PRODUCT
        licenseId  = $licenseIdVal
        customer   = $customerVal
        email      = $emailVal
        machineCode = $mc
        issuedAt   = $issuedAt
        expiresAt  = $expiresVal
    }
    $signingText = Get-LicenseSigningText $fields
    $privateXml = [System.IO.File]::ReadAllText($PrivateKeyPath, [System.Text.Encoding]::UTF8)
    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    try {
        $rsa.FromXmlString($privateXml)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $sig = $rsa.SignData([System.Text.Encoding]::UTF8.GetBytes($signingText), $sha)
        } finally {
            $sha.Dispose()
        }
    } finally {
        try { $rsa.Dispose() } catch { }
    }
    $fields["signature"] = [Convert]::ToBase64String($sig)
    $json = $fields | ConvertTo-Json -Depth 4

    $outFull = $OutputPath
    if (-not [System.IO.Path]::IsPathRooted($outFull)) {
        $outFull = Join-Path (Get-Location).Path $outFull
    }
    $outDir = Split-Path -Parent $outFull
    if ($outDir -and -not (Test-Path -LiteralPath $outDir -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $outDir -Force)
    }
    [System.IO.File]::WriteAllText($outFull, $json, (New-Object System.Text.UTF8Encoding($false)))

    Write-Host "许可证已生成：$outFull"
    Write-Host "  客户：$(if ($customerVal) { $customerVal } else { '(未填写)' })"
    Write-Host "  机器码：$mc"
    $expiryLabel = if ($expiresVal) { $expiresVal } else { "永久" }
    if ($daysRaw) { $expiryLabel += "（自签发起 $daysRaw 天）" }
    Write-Host "  有效期：$expiryLabel"
    Write-Host "  编号：$licenseIdVal"
    exit 0
}
