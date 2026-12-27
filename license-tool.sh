#!/bin/sh
# macOS / Linux offline license issuer for zebra-bridge (no PowerShell required).
# Uses built-in sh + perl + openssl; signs with RSA/SHA-256 (PKCS#1 v1.5).
# Compatible with private keys saved in .NET RSA XML format (private-key.xml) or PEM.
#
# Usage:
#   ./license-tool.sh -MachineCode ZB-XXXX-XXXX-XXXX-XXXX -Customer "客户名称" -ExpiresAt 2027-12-31
#   ./license-tool.sh -MachineCode ZB-XXXX-XXXX-XXXX-XXXX -Customer "客户名称" -Days 30
#   ./license-tool.sh -MachineCode ZBXXXX... -Customer "客户名称" -OutputPath ./issued/license.json
#   ./license-tool.sh --help
set -eu

SCRIPT_VERSION="1"
SCRIPT_PRODUCT="zebra-bridge"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

Action="issue"
PrivateKeyPath=""
MachineCode=""
Customer=""
Email=""
LicenseId=""
ExpiresAt=""
Days=""
OutputPath="license.json"

KEY_PEM_TMP=""
SIG_FILE=""

cleanup() {
  if [ -n "$KEY_PEM_TMP" ]; then rm -f "$KEY_PEM_TMP"; fi
  if [ -n "$SIG_FILE" ]; then rm -f "$SIG_FILE"; fi
}
trap cleanup EXIT HUP INT TERM

die() {
  printf '错误：%s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
zebra-bridge 离线许可证签发脚本（macOS / Linux）

用法：
  ./license-tool.sh -MachineCode ZB-XXXX-XXXX-XXXX-XXXX [-Customer "客户名称"] [-Days 30]
  ./license-tool.sh -MachineCode ZB-XXXX-XXXX-XXXX-XXXX [-Customer "客户名称"] [-ExpiresAt 2027-12-31] [-OutputPath license.json]

参数（同时支持 --machine-code / --customer 等长参数）：
  -Action issue          仅支持签发（默认值；保留该参数是为了兼容 PowerShell 用法）
  -MachineCode <机器码>   客户 Windows 电脑显示的机器码，必填；支持带/不带横线
  -Customer <名称>        客户名称（显示在授权信息中）
  -Email <邮箱>           客户邮箱
  -LicenseId <编号>       自定义许可证编号；留空自动生成 12 位编号
  -Days <天数>            自定义有效天数（正整数），到期日 = 签发当日（UTC）+ 天数
  -ExpiresAt <yyyy-MM-dd> 指定到期日（UTC）；与 -Days 二选一，都省略表示永久授权
  -OutputPath <路径>      输出文件，默认 ./license.json
  -PrivateKeyPath <路径>  私钥路径，默认 ~/.zebra-bridge-license/private-key.xml
                          支持 .NET RSA XML 格式（.xml）或 PEM 格式（.pem）
  -h, --help              显示本帮助

示例：
  ./license-tool.sh -MachineCode ZB-1A2B-3C4D-5E6F-7081 -Customer "示例客户" \
    -Email customer@example.com -Days 30 -OutputPath ./issued/license.json
  ./license-tool.sh -MachineCode ZB-1A2B-3C4D-5E6F-7081 -Customer "示例客户" \
    -ExpiresAt 2027-12-31 -OutputPath ./issued/license.json

说明：
  1. 需要系统自带的 sh、perl、openssl（macOS 默认均自带，无需安装 PowerShell）。
  2. 私钥只保存在本机，绝对不要提交到 Git 或发给客户。
  3. 脚本会自动把现有的 private-key.xml 临时转换为 PEM 用于签名，退出时自动删除临时文件。
EOF
}

need_arg() {
  [ "$#" -ge 2 ] || die "参数 $1 缺少取值"
}

while [ $# -gt 0 ]; do
  case "$1" in
    -Action|--action) need_arg "$@"; Action="$2"; shift 2 ;;
    -Action=*) Action="${1#*=}"; shift ;;
    -MachineCode|--machine-code) need_arg "$@"; MachineCode="$2"; shift 2 ;;
    -MachineCode=*|--machine-code=*) MachineCode="${1#*=}"; shift ;;
    -Customer|--customer) need_arg "$@"; Customer="$2"; shift 2 ;;
    -Customer=*|--customer=*) Customer="${1#*=}"; shift ;;
    -Email|--email) need_arg "$@"; Email="$2"; shift 2 ;;
    -Email=*|--email=*) Email="${1#*=}"; shift ;;
    -LicenseId|--license-id) need_arg "$@"; LicenseId="$2"; shift 2 ;;
    -LicenseId=*|--license-id=*) LicenseId="${1#*=}"; shift ;;
    -ExpiresAt|--expires-at) need_arg "$@"; ExpiresAt="$2"; shift 2 ;;
    -ExpiresAt=*|--expires-at=*) ExpiresAt="${1#*=}"; shift ;;
    -Days|--days|-ValidDays|--valid-days) need_arg "$@"; Days="$2"; shift 2 ;;
    -Days=*|--days=*|-ValidDays=*|--valid-days=*) Days="${1#*=}"; shift ;;
    -OutputPath|--output|-o) need_arg "$@"; OutputPath="$2"; shift 2 ;;
    -OutputPath=*|--output=*) OutputPath="${1#*=}"; shift ;;
    -PrivateKeyPath|--private-key) need_arg "$@"; PrivateKeyPath="$2"; shift 2 ;;
    -PrivateKeyPath=*|--private-key=*) PrivateKeyPath="${1#*=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) die "未知参数：$1（使用 --help 查看用法）" ;;
    *) die "多余的位置参数：$1（请使用 -MachineCode / -Customer 等参数）" ;;
  esac
done

if [ "$Action" != "issue" ]; then
  die "当前 Shell 脚本仅支持签发（-Action issue）；生成/更换密钥请保留现有私钥，不要把 keygen 当日常操作。"
fi

# 默认私钥位置与 license-tool.ps1 保持一致：~/.zebra-bridge-license/private-key.xml
if [ -z "$PrivateKeyPath" ]; then
  home_dir="${HOME:-$SCRIPT_DIR}"
  PrivateKeyPath="$home_dir/.zebra-bridge-license/private-key.xml"
else
  case "$PrivateKeyPath" in
    "~/"*) PrivateKeyPath="${HOME:-$SCRIPT_DIR}/${PrivateKeyPath#~/}" ;;
  esac
fi
[ -f "$PrivateKeyPath" ] || die "找不到私钥：$PrivateKeyPath
请确认私钥文件存在（默认 ~/.zebra-bridge-license/private-key.xml），或用 -PrivateKeyPath 指定路径。"

for tool in perl openssl base64; do
  command -v "$tool" >/dev/null 2>&1 || die "缺少必要命令：$tool"
done

# 单行字段：拒绝 CR/LF，避免破坏签名文本和 JSON
newline='
'
cr=$(printf '\r')
check_single_line() {
  name="$1"
  value="$2"
  case "$value" in
    *"$newline"*|*"$cr"*) die "$name 不能包含换行符" ;;
  esac
}
strip_ws() {
  printf '%s' "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

check_single_line "机器码" "$MachineCode"
check_single_line "客户名称" "$Customer"
check_single_line "邮箱" "$Email"
check_single_line "许可证编号" "$LicenseId"
check_single_line "到期日期" "$ExpiresAt"
check_single_line "有效天数" "$Days"

# 机器码规范化：ZB-XXXX-XXXX-XXXX-XXXX（不区分大小写，横线可省略）
mc_upper=$(printf '%s' "$MachineCode" | LC_ALL=C tr '[:lower:]' '[:upper:]' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
[ -n "$mc_upper" ] || die "缺少机器码，请使用 -MachineCode 传入客户电脑显示的机器码"
mc_norm=$(printf '%s' "$mc_upper" | LC_ALL=C sed -E 's/^ZB-?([0-9A-F]{4})-?([0-9A-F]{4})-?([0-9A-F]{4})-?([0-9A-F]{4})$/ZB-\1-\2-\3-\4/')
if ! printf '%s' "$mc_norm" | LC_ALL=C grep -Eq '^ZB-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}$'; then
  die "机器码格式错误：应为 ZB-XXXX-XXXX-XXXX-XXXX（示例：ZB-1A2B-3C4D-5E6F-7081）"
fi

customer_val=$(strip_ws "$Customer")
email_val=$(strip_ws "$Email")
license_id_val=$(strip_ws "$LicenseId")
if [ -z "$license_id_val" ]; then
  license_id_val=$(openssl rand -hex 6 2>/dev/null | LC_ALL=C tr '[:lower:]' '[:upper:]' | tr -d '[:space:]' || true)
  if [ "${#license_id_val}" -ne 12 ]; then
    license_id_val=$(od -An -N6 -tx1 /dev/urandom | tr -d '[:space:]' | LC_ALL=C tr '[:lower:]' '[:upper:]')
  fi
fi

expires_val=$(strip_ws "$ExpiresAt")
days_val=$(strip_ws "$Days")
if [ -n "$days_val" ]; then
  [ -z "$expires_val" ] || die "不能同时指定 -Days 和 -ExpiresAt，请只保留其中一个"
  case "$days_val" in
    *[!0-9]*) die "有效天数应为正整数（例如 7、30、365）" ;;
  esac
  days_num=$(printf '%s' "$days_val" | sed 's/^0*//')
  [ -n "$days_num" ] || die "有效天数应为 1 到 36500 之间的整数"
  [ "${#days_num}" -le 5 ] || die "有效天数应为 1 到 36500 之间的整数"
  if [ "$days_num" -lt 1 ] || [ "$days_num" -gt 36500 ]; then
    die "有效天数应为 1 到 36500 之间的整数"
  fi
  today_utc=$(date -u "+%Y-%m-%d")
  expires_val=$(perl -MTime::Local=timegm -MPOSIX=strftime -e '
    my ($y, $m, $d, $n) = @ARGV;
    my $t = timegm(12, 0, 0, $d, $m - 1, $y) + $n * 86400;
    print strftime("%Y-%m-%d", gmtime($t));
  ' "${today_utc%%-*}" "$(printf '%s' "$today_utc" | cut -d- -f2)" "${today_utc##*-}" "$days_num") || die "计算到期日期失败"
fi
if [ -n "$expires_val" ]; then
  case "$expires_val" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) die "到期日期格式应为 yyyy-MM-dd（例如 2027-12-31）；或用 -Days 指定有效天数；都省略表示永久授权" ;;
  esac
  parsed_date=""
  if parsed_date=$(date -u -j -f "%Y-%m-%d" "$expires_val" "+%Y-%m-%d" 2>/dev/null); then
    :
  elif parsed_date=$(date -u -d "$expires_val" "+%Y-%m-%d" 2>/dev/null); then
    :
  else
    die "无效的到期日期：$expires_val"
  fi
  [ "$parsed_date" = "$expires_val" ] || die "无效的到期日期：$expires_val"
  today_utc=$(date -u "+%Y-%m-%d")
  if [ "$parsed_date" \< "$today_utc" ]; then
    die "到期日期不能早于今天（UTC）：$expires_val"
  fi
fi

issued_at=$(date -u "+%Y-%m-%dT%H:%M:%SZ")

# 准备签名用的 PEM 私钥：PEM 直接使用；.NET XML 私钥用 perl 临时转换为 PKCS#1 PEM
key_head=$(head -n 1 "$PrivateKeyPath" | tr -d '\r')
case "$key_head" in
  "-----BEGIN "*)
    key_pem="$PrivateKeyPath"
    ;;
  *)
    KEY_PEM_TMP=$(mktemp "${TMPDIR:-/tmp}/zebra-bridge-key.XXXXXX") || die "无法创建临时文件"
    perl - "$PrivateKeyPath" "$KEY_PEM_TMP" <<'PERL' || die "转换私钥 XML 失败（请确认私钥是有效的 .NET RSA XML 格式）"
use strict;
use warnings;
use MIME::Base64 qw(decode_base64 encode_base64);

my ($in, $out) = @ARGV;
open my $fh, '<:raw', $in or die "cannot open private key: $!\n";
local $/;
my $xml = <$fh>;
close $fh;

sub tag_bytes {
    my ($tag) = @_;
    $xml =~ m{<\Q$tag\E>([^<]*)</\Q$tag\E>}s or die "missing <$tag> in private key XML\n";
    my $v = $1;
    $v =~ s/\s+//g;
    return decode_base64($v);
}

sub der_len {
    my ($len) = @_;
    return chr($len) if $len < 0x80;
    my $bytes = '';
    while ($len > 0) {
        $bytes = chr($len & 0xFF) . $bytes;
        $len >>= 8;
    }
    return chr(0x80 | length($bytes)) . $bytes;
}

sub der_part {
    my ($tag, $body) = @_;
    return chr($tag) . der_len(length($body)) . $body;
}

sub der_int {
    my ($bytes) = @_;
    $bytes =~ s/^\x00+//;
    $bytes = "\x00" if $bytes eq '';
    $bytes = "\x00" . $bytes if (ord(substr($bytes, 0, 1)) & 0x80);
    return der_part(0x02, $bytes);
}

my $modulus   = tag_bytes('Modulus');
my $exponent  = tag_bytes('Exponent');
my $d         = tag_bytes('D');
my $p         = tag_bytes('P');
my $q         = tag_bytes('Q');
my $dp        = tag_bytes('DP');
my $dq        = tag_bytes('DQ');
my $inverse_q = tag_bytes('InverseQ');

my $der = der_part(0x30,
    der_int("\x00") .
    der_int($modulus) .
    der_int($exponent) .
    der_int($d) .
    der_int($p) .
    der_int($q) .
    der_int($dp) .
    der_int($dq) .
    der_int($inverse_q)
);

open my $out_fh, '>:raw', $out or die "cannot write temp key: $!\n";
print $out_fh "-----BEGIN RSA PRIVATE KEY-----\n";
print $out_fh encode_base64($der, "\n");
print $out_fh "-----END RSA PRIVATE KEY-----\n";
close $out_fh;
PERL
    key_pem="$KEY_PEM_TMP"
    ;;
esac

# 与 server.ps1 / license-tool.ps1 完全一致的签名文本（LF 分隔、末尾无换行）
signing_text="zebra-bridge-license-v1
version=$SCRIPT_VERSION
product=$SCRIPT_PRODUCT
licenseId=$license_id_val
customer=$customer_val
email=$email_val
machineCode=$mc_norm
issuedAt=$issued_at
expiresAt=$expires_val"

SIG_FILE=$(mktemp "${TMPDIR:-/tmp}/zebra-bridge-sig.XXXXXX") || die "无法创建临时文件"
printf '%s' "$signing_text" | openssl dgst -sha256 -sign "$key_pem" -out "$SIG_FILE" || die "RSA 签名失败，请确认私钥文件有效"
signature_b64=$(base64 < "$SIG_FILE" | tr -d '[:space:]')
[ -n "$signature_b64" ] || die "RSA 签名失败：签名为空"

json_escape() {
  printf '%s' "$1" | perl -0777 -pe 's/\\/\\\\/g; s/"/\\"/g; s/\t/\\t/g; s/\r/\\r/g; s/\n/\\n/g; s/([\x00-\x1f])/sprintf("\\u%04x", ord($1))/ge'
}

esc_customer=$(json_escape "$customer_val")
esc_email=$(json_escape "$email_val")
esc_license_id=$(json_escape "$license_id_val")
esc_machine=$(json_escape "$mc_norm")
esc_issued=$(json_escape "$issued_at")
esc_expires=$(json_escape "$expires_val")

out_full="$OutputPath"
case "$out_full" in
  "~/"*) out_full="${HOME:-$SCRIPT_DIR}/${out_full#~/}" ;;
  /*) ;;
  *) out_full="$(pwd)/$out_full" ;;
esac
out_dir=$(dirname "$out_full")
if [ -n "$out_dir" ] && [ ! -d "$out_dir" ]; then
  mkdir -p "$out_dir" || die "无法创建输出目录：$out_dir"
fi

{
  printf '{\n'
  printf '  "version": "%s",\n' "$SCRIPT_VERSION"
  printf '  "product": "%s",\n' "$SCRIPT_PRODUCT"
  printf '  "licenseId": "%s",\n' "$esc_license_id"
  printf '  "customer": "%s",\n' "$esc_customer"
  printf '  "email": "%s",\n' "$esc_email"
  printf '  "machineCode": "%s",\n' "$esc_machine"
  printf '  "issuedAt": "%s",\n' "$esc_issued"
  printf '  "expiresAt": "%s",\n' "$esc_expires"
  printf '  "signature": "%s"\n' "$signature_b64"
  printf '}\n'
} > "$out_full" || die "无法写入许可证文件：$out_full"

printf '许可证已生成：%s\n' "$out_full"
if [ -n "$customer_val" ]; then
  printf '  客户：%s\n' "$customer_val"
else
  printf '  客户：(未填写)\n'
fi
printf '  机器码：%s\n' "$mc_norm"
if [ -n "$expires_val" ]; then
  if [ -n "$days_val" ]; then
    printf '  有效期：%s（自签发起 %s 天）\n' "$expires_val" "$days_num"
  else
    printf '  有效期：%s\n' "$expires_val"
  fi
else
  printf '  有效期：永久\n'
fi
printf '  编号：%s\n' "$license_id_val"
