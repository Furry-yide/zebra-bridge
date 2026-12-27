# zebra-bridge

把 Zebra（斑马）条码扫描器 / 底座（STB3678 等）的**设备序列号**和**蓝牙 MAC 地址**读出来，并生成**配对码与 Code 128 配对条码**的本地小工具。

一个 PowerShell 脚本 + 一个网页，零依赖、零安装（除官方驱动外），双击 `start.bat` 即可使用。

> 适用场景：更换扫描器主板 / 底座后，需要重新获取新主板的序列号（RSM 534）与蓝牙 MAC（RSM 541），生成 `^3B` 开头的配对条码并扫码配对，而手边没有或不想打开 123Scan。

---

## 它解决了什么问题

Zebra 扫描器底座（例如 STB3678）的蓝牙配对码来自主板的蓝牙 MAC 地址，正常流程要用 123Scan 连接底座、读取 RSM 534 / 541 属性，再生成配对条码。换主板、批量维护、或只是想快速看设备信息时，这套流程比较重。

zebra-bridge 做的事：

1. 直接调用 Zebra 官方 **CoreScanner COM API**（`CoreScanner.CoreScanner`），通过 `ExecCommand` 读取：
   - **RSM 534**：主板序列号（Serial Number）
   - **RSM 541**：蓝牙 MAC 地址（Bluetooth MAC）
2. 底座如果处于 USB HID 键盘模式，自动静默切换为 **SNAPI** 模式（与 123Scan 打开时的行为一致），**无需打开 123Scan**。
3. 在本机起一个 HTTP 服务（默认 `127.0.0.1:8787`），提供 `/status`、`/deviceinfo`、`/history` 等 JSON 接口，任何脚本/系统都能方便地集成。
4. 内置网页 UI：自动/手动两种方式获取数据，实时转换出多种格式的 MAC、`^3B` 配对码，并渲染 Code 128 配对条码，支持一键复制。
5. 每 1.5 秒轮询一次设备状态，**插入、拔出、更换主板后自动重新读取**，无需手动刷新；检测到主板变化时会提示，并展示上一个版本的主板信息。
6. 自动记录本次服务运行期间连接过的设备历史，可在页面查看/载入/一键清除；历史只保存在内存中，服务重启后自动清空。

```
┌─────────────┐   COM (ExecCommand)   ┌──────────────────┐   HTTP 127.0.0.1:8787   ┌───────────────┐
│ CoreScanner │ ◄──────────────────── │   server.ps1     │ ◄────────────────────── │ 浏览器 / 脚本  │
│  服务/驱动   │ ──────────────────►   │  HTTP 桥接服务    │ ──────────────────────► │ index.html/curl│
└──────┬──────┘  RSM 534 / RSM 541    └──────────────────┘   /status /deviceinfo   └───────────────┘
       │ USB
┌──────▼──────┐
│ 扫描器 / 底座 │
└─────────────┘
```

---

## 环境要求

| 项目 | 要求 |
| --- | --- |
| 操作系统 | Windows 10 / 11（64 位） |
| PowerShell | Windows PowerShell 5.1 或 PowerShell 7（Windows 版） |
| 驱动 | **Zebra CoreScanner 驱动**（必需，提供 `CoreScanner` 服务和 COM 接口） |
| 硬件 | Zebra 扫描器及底座（如 STB3678 / RSM 系列），USB 连接 |
| 浏览器 | Chrome / Edge / Firefox 等现代浏览器（仅使用网页 UI 时需要） |

> `server.ps1` 只使用了 .NET Framework 自带的 `System.Net.HttpListener` 和 COM 互操作，不需要安装 Python、Node.js 或其他运行时。

---

## 安装与启动

### 1. 获取项目

```powershell
git clone https://github.com/Furry-yide/zebra-bridge.git
cd zebra-bridge
```

或直接从 GitHub 下载 ZIP 并解压。

### 2. 安装 Zebra CoreScanner 驱动（只需一次）

由于许可原因，本仓库**不包含** Zebra 的闭源安装包，请从 Zebra 官方下载并安装：

- CoreScanner 驱动：<https://www.zebra.com/us/en/support-downloads/software/scanner-software/corescanner-driver.html>
- Scanner SDK for Windows（完整包，含 CoreScanner 驱动）：<https://www.zebra.com/us/en/support-downloads/software/developer-tools/scanner-sdk-for-windows.html>

选择 **64 位** 版本，下载 `Zebra_CoreScanner_Driver_(64bit)_*.exe`（必需）以及可选的 `Zebra_Scanner_SDK_(64bit)_*.exe`，按向导完成安装，安装后建议重启一次电脑。

**离线 / 批量部署可选做法**：把下载好的两个安装包放进 `sdk\` 目录，然后右键以管理员身份运行 `sdk\install-sdk.bat` 即可静默安装（会自动请求管理员权限）。`start.bat` 检测到未安装驱动时也会提示是否调用它。

确认驱动正常：

```powershell
sc query CoreScanner
```

应能看到 `STATE : 4 RUNNING`。

### 3. 启动服务

双击项目根目录的 **`start.bat`**。

脚本会：

1. 检查 `CoreScanner` 服务是否已安装（未安装会提示安装）；
2. 启动 `server.ps1`，监听 `http://127.0.0.1:8787/` 与 `http://localhost:8787/`；
3. 自动打开浏览器进入网页 UI。

也可以手动在 PowerShell 中启动：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\server.ps1 -OpenBrowser
# 不加 -OpenBrowser 则只启动服务，不打开浏览器
```

看到下面的输出就说明启动成功：

```
========================================
 Zebra bridge service started
 Web UI:      http://127.0.0.1:8787/
 Device API:  http://127.0.0.1:8787/deviceinfo
 Status API:  http://127.0.0.1:8787/status
 History API: http://127.0.0.1:8787/history
 Press Ctrl+C to stop
========================================
```

> 重复运行 `start.bat` 不会报错：检测到服务已在运行时，只会重新打开网页。
> 启动时没有插入扫描器也没关系，服务会持续运行，插入设备后自动识别。

---

## 使用方法

### 方式一：网页 UI（推荐）

打开 <http://127.0.0.1:8787/>：

1. **自动模式**
   - 插入扫描器 / 底座（或更换主板）后，页面每 1.5 秒轮询 `/status`，检测到新设备会自动请求 `/deviceinfo` 并填充数据。
   - 如果底座在 HID 键盘模式，状态栏会提示正在切换到 SNAPI（约 5~10 秒），切换完成后自动读取，无需任何操作。
   - 也可以随时点击 **「🔌 从本地服务获取」** 手动拉取一次。
2. **手动模式**
   - 直接双击打开 `index.html`（或服务不在线时），手动填写序列号、粘贴 SDK 读到的 RSM 541 字节（如 `0x94 0xfb 0x29 0x04 0x25 0xd3`），点击 **「⚡ 转换并生成条码」**。
   - 支持 `0x94 0xfb ...`、`94:FB:...`、`94FB...`、逗号/空格分隔等多种写法。
3. **输出内容**

   | 字段 | 示例 | 说明 |
   | --- | --- | --- |
   | 序列号 | `7116000501003` | RSM 534 原始值 |
   | 蓝牙 MAC（带冒号） | `94:FB:29:04:25:D3` | 便于阅读与核对 |
   | 无前缀十六进制串 | `94FB290425D3` | 12 位大写十六进制 |
   | Zebra 配对码 | `^3B94FB290425D3` | `^3B` 前缀 + MAC |
   | 配对条码 | Code 128 | START B + **FNC3** + `B` + MAC 字符 + 校验位 + STOP，图上标注 `^3B...` |

   每一项都带有 **复制** 按钮。点击 **「📋 填入示例」** 可快速体验转换效果，**「🗑️ 清空」** 重置输入。
4. **主板变更提示**
   - 当读取到的主板与上一次不同（序列号或蓝牙 MAC 变化）时，页面顶部会出现橙色提示条，说明主板信息已变更，并列出**上一个版本**的序列号、蓝牙 MAC、配对码（以及型号和记录时间）。
   - 可通过提示条上的 **「知道了」** 暂时收起；下一次主板变化会再次提示。
5. **历史连接设备**
   - 页面底部列出本次服务运行期间成功读取过的设备，包含序列号、型号、蓝牙 MAC、配对码、首次/最近读取时间，按最近读取排序。
   - 每条记录可点击 **「载入」** 填回上方输入区；**「🔄 刷新」** 手动刷新列表；**「🗑️ 清除历史」** 清空列表及当前会话的上一个主板记录。
   - 历史只保存在 `server.ps1` 进程内存中，**重启服务后自动清空**。

> 注意：配对条码格式以你所用扫描器型号的官方文档或 123Scan 生成的为准，本工具用于快速获取与验证；正式配对前建议用手机扫码或实际扫码器测试确认。

### 方式二：HTTP API

服务监听在本机回环地址，主要接口为 `GET`（清除历史使用 `DELETE` / `POST`），返回 `application/json; charset=utf-8`，并带有宽松的 CORS 头（`Access-Control-Allow-Origin: *`，允许方法 `GET, POST, DELETE, OPTIONS`），可从任意本机页面或程序调用。

#### `GET /deviceinfo` — 读取当前设备信息

成功时 `200`：

```json
{
  "serialNumber": "7116000501003",
  "macBytes": [148, 251, 41, 4, 37, 211],
  "macHex": "0x94 0xFB 0x29 0x04 0x25 0xD3",
  "pairingCode": "^3B94FB290425D3",
  "changed": true,
  "changeId": "2026-12-27T10:30:00.0000000+08:00",
  "previous": {
    "serialNumber": "7116000501001",
    "macBytes": [148, 251, 41, 4, 37, 200],
    "macHex": "0x94 0xFB 0x29 0x04 0x25 0xC8",
    "macColon": "94:FB:29:04:25:C8",
    "pairingCode": "^3B94FB290425C8",
    "model": "STB3678",
    "scannerId": "1",
    "at": "2026-12-27T10:20:00.0000000+08:00"
  }
}
```

| 字段 | 含义 |
| --- | --- |
| `serialNumber` / `macBytes` / `macHex` / `pairingCode` | 当前主板信息（与旧版一致） |
| `changed` | 本次服务运行期间是否检测到过主板变更（且上一个主板与当前不同）。首次读取或重启后为 `false` |
| `changeId` | 最近一次主板变更的时间标识，可用于区分不同的变更事件 |
| `previous` | 上一个版本的主板快照；没有发生过变更时为 `null` |

失败时（未连接设备、SDK 未就绪、切换模式超时等）返回 `503`：

```json
{ "error": "No scanner connected" }
```

> 每次请求都会重新枚举设备。如果底座处于 HID 键盘模式，本次请求会等待其切换为 SNAPI 并读取数据（最长约 15 秒）。
> 每次成功读取都会更新内存中的历史设备列表；当读取到的主板与上一次不同（序列号或蓝牙 MAC 变化）时，会记录变更并保留上一个版本的信息。

调用示例：

```powershell
# PowerShell
Invoke-RestMethod http://127.0.0.1:8787/deviceinfo
```

```bash
# curl
curl http://127.0.0.1:8787/deviceinfo
```

```python
# Python
import urllib.request, json
info = json.load(urllib.request.urlopen("http://127.0.0.1:8787/deviceinfo"))
print(info["serialNumber"], info["pairingCode"])
```

```js
// 浏览器 / Node.js 18+
const info = await (await fetch("http://127.0.0.1:8787/deviceinfo")).json();
console.log(info.serialNumber, info.pairingCode);
```

#### `GET /status` — 查看服务与设备状态

```json
{
  "ok": true,
  "connected": true,
  "ready": true,
  "scanners": [
    { "id": "1", "serial": "7116000501003", "model": "STB3678", "type": "SNAPI" }
  ],
  "active": { "id": "1", "serial": "7116000501003", "model": "STB3678", "type": "SNAPI" },
  "lastGoodKey": "1|7116000501003|STB3678",
  "historyCount": 2,
  "error": null
}
```

| 字段 | 含义 |
| --- | --- |
| `ok` | 服务本身是否正常（CoreScanner 是否可用），与是否插入设备无关 |
| `connected` | 当前是否检测到至少一台设备 |
| `ready` | 当前活动设备是否已经成功读取过一次数据（即 `/deviceinfo` 可用） |
| `scanners` | CoreScanner 枚举到的所有设备 |
| `active` | 当前选中的设备（优先匹配 `$SCANNER_ID`，否则取第一台） |
| `lastGoodKey` | 上次成功读取数据时的设备标识（`id\|serial\|model`），用于判断更换了主板 |
| `historyCount` | 当前内存中的历史连接设备数量 |
| `error` | 最近一次错误信息，正常时为 `null` |

#### `GET /history` — 查看历史连接设备

返回本次服务运行期间成功读取过的设备（同一序列号 + MAC 视为同一台设备，按最近读取排序）：

```json
{
  "ok": true,
  "count": 2,
  "devices": [
    {
      "serialNumber": "7116000501003",
      "macBytes": [148, 251, 41, 4, 37, 211],
      "macHex": "0x94 0xFB 0x29 0x04 0x25 0xD3",
      "macColon": "94:FB:29:04:25:D3",
      "pairingCode": "^3B94FB290425D3",
      "model": "STB3678",
      "scannerId": "1",
      "firstSeen": "2026-12-27T10:20:00.0000000+08:00",
      "lastSeen": "2026-12-27T10:30:00.0000000+08:00"
    }
  ]
}
```

#### `DELETE /history` — 手动清除历史连接设备

清除历史列表，同时清空当前会话记录的上一个主板信息（不会断开设备，也不会清除当前设备状态）。也支持 `POST /history` 或 `POST /history/clear`。

```json
{ "ok": true, "cleared": 2 }
```

> 历史只保存在 `server.ps1` 的内存中，**重启服务后自动清空**，不会写入磁盘。

#### 其他

| 路径 | 说明 |
| --- | --- |
| `GET /`、`GET /index.html` | 返回网页 UI |
| `OPTIONS *` | CORS 预检，返回 `200` |
| 其他路径 | `404 {"error":"not found"}` |

---

## 配置

所有可调参数都在 `server.ps1` 顶部的 **Config** 区块：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `$PORT` | `8787` | HTTP 监听端口 |
| `$SCANNER_ID` | `"1"` | 优先选择的 CoreScanner 设备 ID；找不到时回退到第一台设备 |
| `$CMD_RSM_ATTR_GET` | `5001` | `RSM_ATTR_GET` 命令码（注意不是 `1003`） |
| `$CMD_SWITCH_HOST` | `6200` | `DEVICE_SWITCH_HOST_MODE` 命令码 |
| `$HOST_MODE_SNAPI` | `"XUA-45001-9"` | 切换目标模式：带 Imaging 的 USB SNAPI |
| `$SWITCH_WAIT_SEC` | `15` | 等待底座重新枚举为 SNAPI 的最长秒数 |
| `$ATTR_SERIAL` | `"534"` | RSM 属性：序列号 |
| `$ATTR_BT_MAC` | `"541"` | RSM 属性：蓝牙 MAC |
| `$APP_HANDLE` | `0` | CoreScanner `Open()` 的应用句柄；此 SDK 版本用 `0`，非零可能导致打开失败（状态码 100） |

如需修改端口，记得同时重启服务，网页 UI 通过同源地址访问接口，无需改 `index.html`。

---

## 常见问题（FAQ）

**Q：页面一直显示「本地服务未连接（127.0.0.1:8787）」？**
确认 `start.bat` 窗口没有关闭、没有被防火墙/安全软件拦截；浏览器直接访问 <http://127.0.0.1:8787/status> 看是否有 JSON 返回。端口被占用时，可在 `server.ps1` 中改 `$PORT`。

**Q：服务启动了，但提示 `CoreScanner COM object not available` 或 `Open failed with status ...`？**
说明 CoreScanner 驱动 / 服务未安装或未运行。重新安装官方驱动并重启电脑，然后执行 `sc query CoreScanner` 确认服务为 `RUNNING`。

**Q：页面提示「未检测到主板」？**
检查 USB 是否插好，在 Windows 设备管理器中确认设备已被识别。首次插入时系统可能还需要安装对应 USB 设备驱动。设备插入后 1~2 秒内页面会自动刷新。

**Q：检测到设备但一直显示「等待激活」或读取失败？**
底座刚切换模式或刚插入时需要几秒激活，页面会自动每 2 秒重试。若长时间失败，可拔插一次 USB，或确认设备没有被 123Scan 等其他程序独占。

**Q：底座是 HID 键盘模式（`type` 含 `HIDKB`）有影响吗？**
没有。服务会自动调用 `DEVICE_SWITCH_HOST_MODE` 将其静默、非永久地切换为 SNAPI（和 123Scan 的行为一致），**不需要打开 123Scan**。首次读取可能需要 5~10 秒，期间请耐心等待页面自动完成。

**Q：`macHex` 和 `pairingCode` 是怎么得到的？**
`macHex` 由 RSM 541 的原始值清洗后按字节格式化（`0x94 0xFB ...`）；`pairingCode` 为 `^3B` 加上 12 位大写 MAC 十六进制串。网页端的配对条码编码规则为 Code 128：`START B` + `FNC3` + 字符 `B` + MAC 的 ASCII 字符 + 校验位 + `STOP`。

**Q：能用 PowerShell 7 吗？**
可以。脚本兼容 Windows PowerShell 5.1 与 PowerShell 7（Windows 版），COM 互操作需要 Windows 环境。

**Q：可以部署到服务器给其他电脑访问吗？**
当前只监听 `127.0.0.1` / `localhost`，仅本机可用。如确需局域网访问，请自行修改 `server.ps1` 中的监听前缀，并注意该接口没有鉴权，仅在可信内网使用。

**Q：支持哪些扫描器？**
所有被 Zebra CoreScanner 识别、且支持 RSM 534 / 541 属性的设备（如实测的 STB3678 底座配 RSM 系列扫描器）。其他型号/固件若属性 ID 不同，可修改 `$ATTR_SERIAL`、`$ATTR_BT_MAC`。

**Q：历史设备记录存在哪里？重启后会保留吗？**
只保存在 `server.ps1` 进程内存中，不写磁盘，**重启服务/电脑后自动清空**；也可以在页面上点击「清除历史」或调用 `DELETE /history` 手动清除。

**Q：怎么判断主板换了？**
每次成功读取时比较序列号（RSM 534）与蓝牙 MAC（RSM 541）：与上一次不同即视为主板变更，页面会弹出提示并展示上一个版本的序列号、MAC 和配对码，`/deviceinfo` 的 `changed` / `previous` 字段也会返回对应信息。清除历史会同时清除当前会话的上一个主板记录。

---

## 目录结构

```
zebra-bridge/
├── start.bat            # Windows 一键启动（检查驱动 → 启动服务 → 打开网页）
├── server.ps1           # HTTP 桥接服务（CoreScanner COM → JSON API）
├── index.html           # 网页 UI（设备信息转换 + 条码生成 + 热插拔轮询 + 历史设备/变更提示）
├── sdk/
│   ├── README.txt       # SDK 安装说明
│   └── install-sdk.bat  # 静默安装脚本（需自行将官方安装包放入本目录）
├── .gitignore
├── LICENSE
└── README.md
```

---

## 安全与隐私说明

- 服务仅监听本机回环地址 `127.0.0.1` / `localhost`，不对局域网或公网开放，且不发送任何数据到外部网络。
- 接口无鉴权，除清除历史（`DELETE /history`）外均为只读 `GET`；请勿将其直接暴露到不可信网络。
- 仓库不包含任何 Zebra 专有二进制文件、设备序列号或 MAC 等真实数据；示例中的数值均为演示用。

## 免责声明

- Zebra、CoreScanner、123Scan 等是 Zebra Technologies Corporation 的商标或注册商标，本项目为个人开发的非官方工具，与 Zebra Technologies 无任何关联或背书。
- 本项目按「现状」提供，不对配对成功率、数据准确性作任何担保；使用前请以设备官方文档 / 123Scan 生成结果为准，因使用本工具造成的任何设备问题或损失由使用者自行承担。

## 许可证

[MIT](./LICENSE)
