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
7. **自动标签打印**：在网页里管理 BarTender 模板（`.btw`，支持上传、历史模板列表、模板别名和快速切换）、打印机设备和数据源名称；读取到主板后自动填入序列号、`^3B...` 配对码和 `BD_ADDR:` 值，用户点击确认后由本机 BarTender 静默打印标签，并防止同一主板的重复/误打印。
8. **离线授权许可**：基于机器码 + RSA 签名许可证的离线验签，无需自建服务器或联网；未授权 / 过期 / 机器码不匹配时锁定所有设备信息读取、历史记录、打印与打印配置功能（仅保留机器码查看和许可证导入），网页内可查看机器码并导入 `license.json`。
9. **三联标签批量打印**：新增独立页面 `/triple`（`triple.html`），同一个底座依次换板读取 3 块主板，将 3 个配对码填入同一 `.btw` 模板的 3 个可配置配对码字段，一次打印任务输出一张包含 3 个配对码的标签；保留原有单板页面与单板打印流程，共用许可证与打印配置。

```
┌─────────────┐   COM (ExecCommand)   ┌──────────────────┐   HTTP 127.0.0.1:8787   ┌───────────────┐
│ CoreScanner │ ◄──────────────────── │   server.ps1     │ ◄────────────────────── │ 浏览器 / 脚本  │
│  服务/驱动   │ ──────────────────►   │  HTTP 桥接服务    │ ──────────────────────► │ index / triple │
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
| 标签打印（可选） | 本机安装 **BarTender**（Automation / Enterprise 版授权才支持命令行 / BTXML 自动化打印），并准备好绑定命名数据源的 `.btw` 模板 |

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
 Triple UI:   http://127.0.0.1:8787/triple
 Device API:  http://127.0.0.1:8787/deviceinfo
 Status API:  http://127.0.0.1:8787/status
 History API: http://127.0.0.1:8787/history
 Print API:   http://127.0.0.1:8787/print
 Triple API:  http://127.0.0.1:8787/triple/state
 License API: http://127.0.0.1:8787/license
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
6. **离线授权许可（机器码绑定）**
   - 页面顶部「🔑 授权许可」区域显示**本机机器码**（格式 `ZB-XXXX-XXXX-XXXX-XXXX`），可一键复制后发给软件提供方。
   - 收到对应的 `license.json` 后，展开「查看授权信息 / 导入许可证」，粘贴文件内容或点击「📁 选择 license.json」选择文件，再点击「导入许可证」。验证通过后会保存为项目目录下的 `license.json`（已加入 `.gitignore`），页面显示授权客户和到期日。
   - 许可证离线验证：校验 RSA 签名、产品名、机器码和有效期，不联网。**未授权、已过期或机器码不匹配时，所有设备信息读取/状态/历史、打印、打印设置、模板管理以及三联相关接口都会被服务端拒绝（`403 LICENSE_INVALID`）**；页面仅保留本机机器码显示和许可证导入，未授权时不会自动读取或显示任何主板/历史/打印配置信息（本地手动词条码转换工具仍可使用）。
   - 换电脑、重装系统（`MachineGuid` 变化）或更换系统盘/主板后机器码可能变化，需要重新签发许可证。许可证绑定本机，复制整个软件目录到另一台电脑不会生效。
7. **标签打印（BarTender）**
   - 需先导入有效许可证，否则无法保存打印设置和打印。展开页面中的 **「⚙️ 打印设置」**，配置 BarTender 程序路径（留空会自动探测常见安装路径）、`.btw` 模板、打印机设备（下拉选择本机打印机 / 队列）以及三个命名数据源名称，然后点击「💾 保存打印设置」。
   - **历史模板**：上传 `.btw`（保存到 `labels\` 目录）或手动填写模板路径并保存后，模板会进入「📚 历史模板」列表。列表显示别名、文件名和路径，当前使用的模板带「使用中」标记；打印面板顶部的 **「🏷️ 打印模板」下拉框** 或列表里的 **「使用此模板」** 都可快速切换打印对象，无需重新上传。
   - **模板别名**：点击模板条目上的 **「✏️ 别名」** 可修改别名（如「上配对标」「底座标」，留空则恢复为文件名），别名保存在 `print-config.json`；打印状态栏和确认弹窗都会优先显示别名。
   - 模板可从列表 **「移除」**（仅移除历史记录，不会删除磁盘上的 `.btw` 文件；当前正在使用的模板需先切换到其他模板才能移除）。上传同名模板会更新文件并保留原别名。
   - 配置就绪且已读取到当前主板后，页面会预览将写入模板的内容：
     - 序列号 → `SerialNumber` 数据源（可改名）
     - `^3B` 配对码（如 `^3B94FB290425D3`）→ 条码 / 二维码数据源 `PairingCode`（可改名）
     - `BD_ADDR:` + 12 位大写十六进制 MAC（如 `BD_ADDR:94FB290425D3`）→ `BD_ADDR` 数据源（前缀在「打印设置 → BD_ADDR 值前缀」中配置，默认 `BD_ADDR:`，直接与现在模板里的单文本内容格式一致；若模板已单独写死前缀，把前缀留空即可）
   - 点击 **「🖨️ 确认并打印标签」**，二次确认后由 `server.ps1` 生成 BTXML 脚本并调用 `bartend.exe /X /XMLScript=...` 执行打印；打印成功或失败都会显示结果。
   - **防重复打印**：同一主板（序列号 + MAC）在本次服务运行期间已打印过时，再次点击会提示已打印次数并要求确认「重新打印」，服务端也会用 `409 ALREADY_PRINTED` 强制兜底；当前主板与服务端快照不一致时返回 `409 DEVICE_CHANGED`。
   - 打印设置保存在项目目录的 `print-config.json`（已加入 `.gitignore`，不会提交到仓库）；历史记录中会显示每台设备的打印次数和最近打印时间。
   - **模板要求（重要）**：`.btw` 模板中需要有与设置同名的 **命名数据源 / 共享名（Named Data Source / Share Name）**，条码 / 文本对象再绑定这些数据源。仅把对象的数据源类型保持为默认的 `Screen Data` 不够；必须设置共享名，BTXML 里的 `<NamedSubString Name="...">` 才会覆盖模板样本值。配对码条码类型（Code 128 / QR 等）及可读字符请先在 BarTender 中确认，务必实际打印一张并用扫码器验证内容是否为 `^3B...`（本工具早期页面预览的 Code 128 使用了 FNC3 编码，模板中若使用普通 Code 128 / 二维码，请以实际扫码结果为准）。

8. **三联标签批量打印（3 块主板 / 一张标签）**
   - 打开 <http://127.0.0.1:8787/triple>（单板页面标题右侧也有入口），也支持直接打开 `triple.html`。
   - **操作流程**：插入第 1 块主板 → 点击 **「📥 读取当前主板（填入下一空槽）」**（或槽位内的「读取到此槽」）→ 换成第 2、3 块主板依次读取。服务端按槽位 1 → 2 → 3 保存 3 块主板的快照（序列号、蓝牙 MAC、`^3B...` 配对码）；同一块主板不能重复填入不同槽位，配对码 / MAC 不合法会被拒绝。
   - **自动切换 SNAPI 与手动刷新**：三联页面和单板页面一样每 1.5 秒检查连接状态；插入或更换主板后会自动请求 `GET /deviceinfo`，必要时自动将底座从 HID 键盘模式切换到 SNAPI（约 5~10 秒），不会自动写入槽位。如状态或当前主板数据未及时更新，可点击 **「🔌 从本地服务获取」** 手动刷新本地服务连接、当前主板数据与三联槽位（同样会触发 SNAPI 切换，不写入槽位）。
   - 展开 **「🧩 三联打印设置」**，配置：BarTender 程序路径（与单板模式共用）、三联 `.btw` 模板（可填路径或上传，同样进入共享历史模板列表）、打印机（与单板模式共用）以及 3 个配对码字段名（默认 `PairingCode1` / `PairingCode2` / `PairingCode3`，必须 3 个、非空且互不重复）。未授权时无法读取主板、查看槽位/配置、保存设置、上传模板或打印。
   - 3 个槽位全部读取且设置就绪后，页面预览 3 个槽位将写入的字段名和配对码值；点击 **「🖨️ 确认并打印三联标签」** 后，服务端用**同一次 BTXML 打印任务**向三联模板传入 3 个 `<NamedSubString>`（仅这 3 个配对码字段），一次输出一张标签。打印前会校验槽位快照未被改动（`409 SLOT_CHANGED`），同一组 3 块主板在本次服务会话内重复打印会提示并要求确认（`409 ALREADY_PRINTED`，`"reprint": true` 允许重打）。
   - **三联模板要求（重要）**：在一个 `.btw` 模板中放置 3 个配对码对象（条码/文本均可），分别设置共享名/命名数据源 `PairingCode1`、`PairingCode2`、`PairingCode3`（或与页面设置中一致的名称），并停用模板的数据录入表单；`<EnablePrompting>false</EnablePrompting>` 已写入 BTXML，但建议与单板模板一样实际打印并用扫码器核对每个条码均为完整 `^3B...` 字符串。若模板中需要同时显示序列号 / MAC，可自行增加对应共享名，但当前三联打印接口只传 3 个配对码值。
   - 清空槽位只清空三联模式下服务端内存中的 3 个槽位，不影响单板模式当前主板和历史；三联状态与槽位在服务重启后清空。

#### 模板配置（针对已提供的两份 STB3678 模板）

经对 `STB3678上配对标.btw` 与 `STB3678底座标.btw` 的二进制结构解析，两份模板当前都**没有设置共享名**，也没有 `SerialNumber` / `PairingCode` / `BD_ADDR` 数据源，且包含数据录入表单（`副本 1`、`序列号 1` 等）。因此**不能直接配合当前三字段 BTXML 使用**，请先在 BarTender 中按下面步骤设置（BarTender 10.1 界面路径：双击对象 → 选中数据源 → **Data Source** 标签页 → 点击 Name 旁的修改图标 → 输入共享名/链接已有命名数据源；如使用旧版界面则在 **Advanced → Share/Name** 中设置）：

| 模板 | 当前对象 / 样本值 | 需要设置 |
| --- | --- | --- |
| `STB3678上配对标.btw` | `条形码 1`：`^3BC81CFECA3093` | 数据源共享名设为 `PairingCode`，对象绑定该命名数据源；BTXML 传入完整 `^3B...` |
| `STB3678上配对标.btw` | `文本 1`：`BD_ADDR:C81CFECA3093` | 保持文字内容和外观不变，只把该对象数据源的共享名设为 `BD_ADDR`；程序默认传入完整 `BD_ADDR:C81CFECA3093` 格式，无需拆分前缀 |
| `STB3678上配对标.btw` | （无序列号对象） | 仍建议创建共享名为 `SerialNumber` 的命名数据源（即使不绑定到可见对象），保证 BTXML 三个名字都能匹配；当前一次打印只使用“打印设置”中选定的一个模板 |
| `STB3678底座标.btw` | `文本 11`、`条形码 3`：`22342523071224` | 两个对象都绑定同一个共享名 `SerialNumber` 的命名数据源 |
| `STB3678底座标.btw` | `条形码 4`：`^3BC81CFE61F1B8` | 数据源共享名设为 `PairingCode`，BTXML 传入完整 `^3B...` |
| `STB3678底座标.btw` | `文本 16`：`BD_ADDR:C81CFE61F1B8` | 保持文字内容和外观不变，只把该对象数据源的共享名设为 `BD_ADDR`；程序默认传入完整 `BD_ADDR:C81CFE61F1B8` 格式，无需拆分前缀 |

其他注意事项：

- 对象的数据源类型保持 `Screen Data` / 嵌入式数据即可，不要改成数据库字段或公式；设置共享名后，Template 的样本值会被 BTXML 的 `<NamedSubString>` 覆盖。
- 两份模板的**数据录入表单**（底座标的 `副本 1`、`序列号 1` 等）在打印时可能弹窗阻塞。服务端 BTXML 已加入 `<EnablePrompting>false</EnablePrompting>` 禁用数据录入表单；仍建议在 BarTender 表单设计器中删除不需要的输入控件，或把副本/份数默认值确认为 `1`，并在实机打印前用 BarTender 预览确认。
- 三个数据源名称必须与网页「打印设置」中的三个名称一致；本系统传入的值为：`SerialNumber` = 完整序列号，`PairingCode` = 完整 `^3B...` 配对码，`BD_ADDR` = `BD_ADDR:` 前缀 + 12 位大写十六进制 MAC（默认合成 `BD_ADDR:94FB290425D3`；前缀可在网页「打印设置」修改或留空）。如需改模板里的共享名，只需同步修改网页设置即可。
- **关于“不改模板”**：BTXML 只能写入有共享名的命名数据源，这是 BarTender 的限制；如果模板一个共享名都不设置，程序无法把动态值写进去（只能打印模板样本值）。但不需要改动模板的文字、外观或拆分 `BD_ADDR:` 前缀，只需在 BarTender 里给现有几个数据源设置共享名。若模板完全不希望被改动，只能不走 BTXML，改为重新制作可直接绑定命名数据源的模板或改用其他打印方案。

> 注意：配对条码格式以你所用扫描器型号的官方文档或 123Scan 生成的为准，本工具用于快速获取与验证；正式配对前建议用手机扫码或实际扫码器测试确认。

### 方式二：HTTP API

服务监听在本机回环地址，主要接口为 `GET`（清除历史使用 `DELETE` / `POST`，打印设置与打印使用 `POST`），返回 `application/json; charset=utf-8`。`GET` 接口带有宽松的 CORS 头（`Access-Control-Allow-Origin: *`），方便本机脚本/页面读取；**写操作（`POST` / `DELETE`）会校验 `Origin`**，只允许 `http://127.0.0.1:8787`、`http://localhost:8787` 或同 `Host` 来源，避免任意本地网页偷偷触发打印或清空历史（无 `Origin` 头的 curl / 脚本调用不受限制）。

> **授权要求**：除静态页面和 `GET/POST /license` 外，下面所有接口（设备信息、状态、历史、打印设置、模板管理、三联模式）在许可证无效时均返回 `403 LICENSE_INVALID`，不会读取或返回任何设备信息。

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
      "lastSeen": "2026-12-27T10:30:00.0000000+08:00",
      "printCount": 1,
      "lastPrintedAt": "2026-12-27T10:31:00.0000000+08:00"
    }
  ]
}
```

#### `DELETE /history` — 手动清除历史连接设备

清除历史列表，同时清空当前会话记录的上一个主板信息（不会断开设备，也不会清除当前设备状态）。也支持 `POST /history` 或 `POST /history/clear`。

```json
{ "ok": true, "cleared": 2 }
```

> 历史只保存在 `server.ps1` 的内存中，**重启服务后自动清空**，不会写入磁盘。清除历史会同时清空本次会话的打印计数与最近打印记录。

#### `GET /print/settings` — 读取打印配置与就绪状态

返回已保存的打印设置、模板/BarTender 路径检测结果、可用打印机列表以及打印就绪状态：

```json
{
  "settings": {
    "templatePath": "labels\\pairing.btw",
    "templateResolvedPath": "C:\\zebra-bridge\\labels\\pairing.btw",
    "templateExists": true,
    "templateAlias": "上配对标",
    "printerName": "Zebra ZT411",
    "bartenderPath": "",
    "bartenderEffectivePath": "C:\\Program Files\\Seagull\\BarTender 2022\\bartend.exe",
    "bartenderExists": true,
    "serialField": "SerialNumber",
    "pairingField": "PairingCode",
    "bdAddrField": "BD_ADDR",
    "bdAddrPrefix": "BD_ADDR:"
  },
  "templates": [
    {
      "id": "a1b2c3d4e5",
      "alias": "上配对标",
      "fileName": "pairing.btw",
      "path": "labels\\pairing.btw",
      "resolvedPath": "C:\\zebra-bridge\\labels\\pairing.btw",
      "exists": true,
      "isCurrent": true,
      "addedAt": "2026-12-27T10:00:00.0000000+08:00",
      "lastUsedAt": "2026-12-27T10:30:00.0000000+08:00"
    }
  ],
  "printers": [
    { "name": "Zebra ZT411", "default": true, "workOffline": false }
  ],
  "bartenderCandidates": ["C:\\Program Files\\Seagull\\BarTender Suite\\bartend.exe"],
  "ready": true,
  "error": null,
  "lastPrint": null
}
```

| 字段 | 含义 |
| --- | --- |
| `settings.bartenderPath` | 已保存的 BarTender 路径（留空表示自动探测），`bartenderEffectivePath` / `bartenderExists` 为实际探测结果 |
| `settings.templatePath` | 已保存的模板路径（可为绝对路径，或相对项目目录的路径） |
| `settings.templateResolvedPath` / `templateExists` | 解析后的模板路径及是否存在 |
| `settings.templateAlias` | 当前模板的别名（未设置时为文件名） |
| `templates` | 历史模板列表，按最近使用/添加排序；每项含 `id`、`alias`、`fileName`、`path`、`resolvedPath`、`exists`、`isCurrent`、`addedAt`、`lastUsedAt` |
| `settings.printerName` | 选中的打印机名称；留空表示使用模板保存的打印机 / 系统默认 |
| `settings.serialField` / `pairingField` / `bdAddrField` | 模板中的命名数据源名称 |
| `settings.bdAddrPrefix` | 写入 `BD_ADDR` 数据源时拼在 12 位 MAC 前的前缀，默认 `BD_ADDR:`，可设为空字符串 |
| `printers` | 本机打印机 / 队列列表（`Win32_Printer`，失败时回退 `PrinterSettings`） |
| `ready` / `error` | 是否满足打印条件，以及未就绪原因 |
| `lastPrint` | 本次服务运行期间最近一次成功打印的信息 |

#### `POST /print/settings` — 保存打印配置

请求体为 JSON，可只传需要修改的字段（`templatePath`、`printerName`、`bartenderPath`、`serialField`、`pairingField`、`bdAddrField`、`bdAddrPrefix`）；三个数据源名称为空会被拒绝，`bdAddrPrefix` 可为空字符串。`templatePath` 指向存在的 `.btw` 文件时会自动加入/更新历史模板并设为当前模板。保存成功返回与 `GET /print/settings` 相同结构，配置写入 `print-config.json`。

#### `POST /print/template?name=xxx.btw` — 上传模板文件

请求体为 `.btw` 文件原始字节（最大 50MB，仅允许 `.btw` 扩展名）。文件保存到项目 `labels\` 目录，并把 `templatePath` 设为 `labels\<文件名>`；同时加入历史模板并设为当前模板（同名重传保留原别名）。上传成功后返回与 `GET /print/settings` 相同结构（含 `templates`）。网页上的「📁 上传 .btw」即调用此接口。

#### `POST /print/template/select` — 切换当前打印模板

请求体：`{"id":"模板ID"}`。校验模板文件存在后，把该模板设为当前 `templatePath`，更新 `lastUsedAt` 并移到历史列表最前面，返回与 `GET /print/settings` 相同结构。模板不存在返回 `400`。

#### `POST /print/template/alias` — 设置模板别名

请求体：`{"id":"模板ID","alias":"上配对标"}`。别名最长 80 字符；`alias` 为空时恢复为文件名（去掉 `.btw`）。返回与 `GET /print/settings` 相同结构。

#### `POST /print/template/remove` — 从历史模板移记录

请求体：`{"id":"模板ID"}`。只从历史列表移除记录，**不会删除磁盘上的 `.btw` 文件**；当前正在使用的模板不能移除，返回 `400`。返回与 `GET /print/settings` 相同结构。

#### `POST /print` — 确认打印当前主板标签

请求体：

```json
{
  "serialNumber": "7116000501003",
  "pairingCode": "^3B94FB290425D3",
  "macHex": "94FB290425D3",
  "reprint": false
}
```

服务端会校验请求中的序列号 / 配对码 / MAC 与**当前主板快照**一致，并使用服务端快照生成 BTXML（不信任客户端传入的打印内容）。成功时 `200`：

```json
{
  "ok": true,
  "code": null,
  "error": null,
  "serialNumber": "7116000501003",
  "pairingCode": "^3B94FB290425D3",
  "bdAddr": "94FB290425D3",
  "bdAddrValue": "BD_ADDR:94FB290425D3",
  "printer": "Zebra ZT411",
  "template": "C:\\zebra-bridge\\labels\\pairing.btw",
  "templateAlias": "上配对标",
  "exitCode": 0,
  "printedAt": "2026-12-27T10:31:00.0000000+08:00",
  "count": 1
}
```

常见错误：`403 LICENSE_INVALID`（未授权 / 许可证过期 / 机器码不匹配）、`400 NOT_READY`（缺少模板 / BarTender / 打印机不可用）、`409 NO_DEVICE`（尚未读取到主板）、`409 DEVICE_CHANGED`（请求确认的主板与服务端当前快照不一致）、`409 ALREADY_PRINTED`（同一主板已打印过，需带 `"reprint": true` 重新打印）、`409 BUSY`（正在打印中）、`500 BARTENDER_FAILED` / `PRINT_FAILED`（BarTender 返回非 0 或启动失败/超时）。

> 打印通过生成临时 BTXML 文件并执行 `bartend.exe /X /XMLScript="<临时文件>"` 完成，BTXML 内包含 `<Format>`、`<PrintSetup><EnablePrompting>false</EnablePrompting><Printer>` 和三个 `<NamedSubString>`。单次调用最长等待 20 秒（`$PRINT_TIMEOUT_SEC`），期间本地服务的其他请求会等待，前端已做防重复提交。需要 BarTender Automation 或 Enterprise 授权才支持命令行自动化；若模板条码编码与扫码结果不一致，请先在 BarTender 中调整模板。

#### 三联标签批量接口

三联模式使用独立的内存槽位 `tripleSlots`（3 个）和打印记录 `triplePrinted`，与单板模式共享 `print-config.json`（其中新增 `tripleTemplatePath`、`triplePairingFields`）、历史模板列表、BarTender 路径、打印机与许可证校验。

| 接口 | 说明 |
| --- | --- |
| `GET /triple/state` | 返回 3 个槽位（`slots`、`filledCount`、`complete`）、三联打印设置（`settings`、`templates`、`printers`、`bartenderCandidates`、`ready`、`error`）和最近一次三联打印结果 `lastPrint` |
| `POST /triple/capture` | 读取当前主板并写入指定槽位；请求体 `{"slot":1}`（省略时自动填入下一个空槽，1~3）。成功 `200`；未连接/读取失败 `503 DEVICE_READ_FAILED`；槽位已满 `409 SLOTS_FULL`；重复主板 `409 DUPLICATE_DEVICE`；序列号/配对码/MAC 无效 `400 NO_SERIAL` / `BAD_PAIRING` / `BAD_MAC`；槽位非法 `400 BAD_SLOT` |
| `POST /triple/slot/clear` | 清空槽位：`{"slot":1}` 清空单个槽位，`{"slot":0}` 清空全部；返回 `cleared` 数量 |
| `POST /triple/settings` | 保存三联设置，可传 `tripleTemplatePath`、`pairingFields`（3 个非空且不重复的字段名）、`printerName`、`bartenderPath`（后两者与单板模式共用并写回配置）。成功返回与 `GET /triple/state` 相同结构 |
| `POST /triple/template?name=xxx.btw` | 上传三联 `.btw` 模板原始字节（最大 50MB），保存到 `labels\` 并设为 `tripleTemplatePath`，同时加入共享历史模板 |
| `POST /triple/template/select` | 用历史模板切换三联模板：`{"id":"模板ID"}`；文件不存在返回 `400` |
| `POST /triple/print` | 打印三联标签。请求体示例见下；成功返回 `200` 与 `slots` / `printer` / `template` / `templateAlias` / `count` / `printedAt` |

`POST /triple/print` 请求体示例：

```json
{
  "reprint": false,
  "slots": [
    { "serialNumber": "SN-T1", "pairingCode": "^3B94FB290425D3" },
    { "serialNumber": "SN-T2", "pairingCode": "^3B94FB290425D4" },
    { "serialNumber": "SN-T3", "pairingCode": "^3B94FB290425D5" }
  ]
}
```

`slots` 用于校验客户端确认的槽位内容与服务端快照一致（可省略，但服务端始终使用自身快照生成 BTXML，不信任客户端传入的配对码）。常见错误：`403 LICENSE_INVALID`、`409 TRIPLE_INCOMPLETE`（不足 3 块主板）、`409 SLOT_CHANGED`、`409 ALREADY_PRINTED`（需 `"reprint": true`）、`409 BUSY`、`400 NOT_READY`（模板 / BarTender / 打印机未就绪）、`500 BARTENDER_FAILED` / `PRINT_FAILED`。BTXML 中恰好包含 3 个 `<NamedSubString>`，名称依次为 `triplePairingFields` 的第 1/2/3 项，值为槽位 1/2/3 的完整 `^3B...` 配对码。

#### `GET /license` — 查看离线授权状态

无需许可证即可访问，返回当前机器码和验签结果：

```json
{
  "ok": true,
  "valid": true,
  "code": "OK",
  "error": null,
  "machineCode": "ZB-1A2B-3C4D-5E6F-7081",
  "expectedMachineCode": "ZB-1A2B-3C4D-5E6F-7081",
  "licenseMachineCode": "ZB-1A2B-3C4D-5E6F-7081",
  "product": "zebra-bridge",
  "version": "1",
  "licenseId": "939BE2C01D9E",
  "customer": "示例客户",
  "email": "customer@example.com",
  "issuedAt": "2026-12-27T04:34:30Z",
  "expiresAt": "2027-12-31",
  "perpetual": false,
  "licensePath": "C:\\zebra-bridge\\license.json"
}
```

未授权时 `valid=false`，`code` 可能为：`NO_LICENSE`（没有许可证文件）、`INVALID_SIGNATURE`（签名无效/被篡改）、`MACHINE_MISMATCH`（机器码不匹配）、`EXPIRED`（已过期）、`INVALID_LICENSE`（字段/格式错误）。`GET /license` 始终返回 HTTP `200`，用 `valid` 判断授权状态。

#### `POST /license` — 导入许可证

请求体为 `license.json` 的原始 JSON 内容。服务端先用内置公钥验签并校验机器码/有效期，通过后写入项目目录 `license.json` 并返回与 `GET /license` 相同的结构；校验失败返回 `400 {"ok":false,"valid":false,"code":"LICENSE_REJECTED","error":"..."}`（不会覆盖原有有效许可证）。

#### 授权拦截

以下接口在许可证无效时返回 `403`：

```json
{ "ok": false, "code": "LICENSE_INVALID", "error": "未授权：许可证已过期（到期日：2026-01-01）" }
```

受影响接口：`GET /status`、`GET /deviceinfo`、`GET/DELETE/POST /history`、`POST /history/clear`、`GET/POST /print/settings`、`POST /print`、所有 `POST /print/template*`，以及三联模式的 `GET /triple/state`、`POST /triple/capture`、`POST /triple/slot/clear`、`POST /triple/settings`、`POST /triple/template`、`POST /triple/template/select`、`POST /triple/print`。未授权时仅保留 `GET /license`、`POST /license` 和静态页面（`/`、`/index.html`、`/triple`、`/triple.html`），用于查看本机机器码和导入许可证；前端在未授权时不会发起设备/历史/配置读取请求，授权失效时也会清空已显示的数据。

#### 其他

| 路径 | 说明 |
| --- | --- |
| `GET /`、`GET /index.html` | 返回单板网页 UI |
| `GET /triple`、`GET /triple.html` | 返回三联批量打印网页 UI |
| `OPTIONS *` | CORS 预检，返回 `200` |
| 其他路径 | `404 {"error":"not found"}` |

---

## 离线授权与签发

### 工作原理

- **机器码**：`server.ps1` 收集 Windows 的 `MachineGuid`、主板/系统 UUID（`Win32_ComputerSystemProduct.UUID`）、系统盘卷序列号（`Win32_LogicalDisk.VolumeSerialNumber`；均取不到时会回退），拼接后做 SHA-256，取前 16 位十六进制格式化为 `ZB-XXXX-XXXX-XXXX-XXXX`。结果在单台电脑上保持稳定。
- **许可证**：JSON 文件 `license.json`，包含 `version=1`、`product="zebra-bridge"`、`licenseId`、`customer`、`email`、`machineCode`、`issuedAt`、`expiresAt`（空或省略表示永久）、`signature`。
- **签名内容**：按固定顺序拼接的 UTF-8 文本（与服务端验签完全一致）：

  ```text
  zebra-bridge-license-v1
  version=1
  product=zebra-bridge
  licenseId=<编号>
  customer=<客户名称>
  email=<邮箱>
  machineCode=<机器码>
  issuedAt=<UTC 签发时间>
  expiresAt=<yyyy-MM-dd 或空>
  ```

  使用 RSA-2048 + SHA-256（PKCS#1 v1.5）签名，`signature` 为 Base64。
- **验签与拦截**：`server.ps1` 内置**公钥**（`$LICENSE_PUBLIC_KEY_XML`），运行时不联网；验证签名、产品名、机器码和有效期（`expiresAt` 为日期时按 UTC 当日 23:59:59 截止）。验签失败/缺失/过期/机器码不匹配时，除静态页面和 `/license` 外的所有设备信息、历史、状态、打印配置、模板管理及三联接口都会返回 `403`，错误码 `LICENSE_INVALID`；`GET /license` 可随时查看状态和本机机器码。

### 生成密钥（只需一次，供应方离线保存）

在可信电脑的项目目录运行：

```powershell
.\license-tool.ps1 -Action keygen
```

- 默认在用户目录生成私钥：Windows 为 `%USERPROFILE%\.zebra-bridge-license\private-key.xml`，macOS/Linux 为 `~/.zebra-bridge-license/private-key.xml`（可用 `-PrivateKeyPath` 指定其他位置）。
- 同时会把公钥自动写入 `server.ps1` 的 `LICENSE PUBLIC KEY` 标记区块（保留 UTF-8 BOM）。
- **私钥只留在自己手里并做好离线备份，绝对不要提交到 Git、不要压进分发的 ZIP、不要发给客户。** 本项目仓库只包含公钥；私钥路径已在 `.gitignore` 中忽略。重新执行 `keygen -Force` 会导致所有已签发许可证失效。

> 当前仓库的 `server.ps1` 已内置一把公钥；对应的私钥在本机 `~/.zebra-bridge-license/private-key.xml`。如果你要发给别人的是新克隆/新生成的密钥，请以自己运行 `keygen` 后写入的公钥为准。

### 签发许可证

客户打开软件后把页面显示的机器码发给你，然后在你自己的电脑上（只需私钥，不需要客户机器）运行：

```powershell
# 指定到期日
.\license-tool.ps1 -Action issue `
  -MachineCode "ZB-1A2B-3C4D-5E6F-7081" `
  -Customer "客户名称" `
  -Email "customer@example.com" `
  -ExpiresAt 2027-12-31 `
  -OutputPath ".\issued\license.json"

# 按签发天数自动计算到期日（例如 30 天有效）
.\license-tool.ps1 -Action issue `
  -MachineCode "ZB-1A2B-3C4D-5E6F-7081" `
  -Customer "客户名称" `
  -Days 30 `
  -OutputPath ".\issued\license.json"
```

- `-Days`（别名 `-ValidDays`）为正整数，表示自定义有效天数：到期日按签发当日（UTC）+ 天数自动计算，到期日当天 23:59:59（UTC）截止；例如签发当天是 `2026-12-27`，`-Days 7` 会生成 `expiresAt: "2027-01-03"`。
- `-ExpiresAt` 格式为 `yyyy-MM-dd`，按 UTC 日期计算；与 `-Days` 二选一，同时指定会报错；两者都省略或留空表示永久授权。
- `-Customer` / `-Email` 会显示在网页授权信息里；`-LicenseId` 可自定义编号（默认随机 12 位）。
- 许可证有效期是签名字段的一部分，已签发的许可证不能直接修改有效期；要缩短或延长时间，请重新签发 `license.json` 并让客户重新导入（或覆盖客户项目目录下的 `license.json` 后重启服务）。
- 把生成的 `license.json` 发给客户，让客户在网页「导入许可证」即可；也可以直接把文件放到客户项目目录下命名为 `license.json`。

#### macOS / Linux 使用 `license-tool.sh` 签发

Mac 上不需要安装 PowerShell，直接用仓库里的 shell 脚本（依赖系统自带 `sh`、`perl`、`openssl`）即可签发，默认读取同一个私钥 `~/.zebra-bridge-license/private-key.xml`：

```sh
./license-tool.sh \
  -MachineCode "ZB-1A2B-3C4D-5E6F-7081" \
  -Customer "客户名称" \
  -Email "customer@example.com" \
  -Days 30 \
  -OutputPath "./issued/license.json"

# 或指定具体到期日
./license-tool.sh \
  -MachineCode "ZB-1A2B-3C4D-5E6F-7081" \
  -Customer "客户名称" \
  -ExpiresAt 2027-12-31 \
  -OutputPath "./issued/license.json"
```

- 也支持 `--machine-code`、`--customer`、`--days` 等长参数；`--help` 可查看全部说明。
- `-Days` / `--days` 为正整数有效天数，到期日 = 签发当日（UTC）+ 天数；与 `-ExpiresAt` 二选一，同时指定会报错；两者都省略表示永久授权。
- 省略 `-OutputPath` 时输出到当前目录 `license.json`。
- `license-tool.sh` 与 `license-tool.ps1` 使用完全相同的签名文本和 RSA-SHA256 格式，签出的许可证可直接被 `server.ps1` 验证。
- 脚本仅用于签发，不提供 `keygen`；生成/更换密钥请继续使用 `license-tool.ps1`，并且不要把 `license-tool.sh`、`license-tool.ps1` 或私钥发给客户。

### 分发建议

1. 分发前删除项目目录下的 `license.json`、`print-config.json`，确认不包含 `.zebra-bridge-license` 或任何私钥文件。
2. 不要把 `license-tool.ps1`、`license-tool.sh` 和私钥交给客户；客户端只需要 `server.ps1`、`index.html`、`triple.html`、`start.bat` 等运行文件（以及公钥已内嵌的 `server.ps1`）。
3. 每次给客户签发绑定其机器码的许可证；如果客户换机或倒卖，旧许可证在别的机器上无法通过机器码校验，过期后也无法使用。

### 安全边界（请务必了解）

离线许可能防止“直接复制软件目录到别的电脑使用”、阻止没有许可证的人使用打印功能，也能通过客户名/编号做一定追溯；但由于本项目是**明文 PowerShell + HTML**：

- 懂技术的人可以直接修改 `server.ps1` / `index.html` 删除验签代码，或者替换内置公钥后自己签许可证；RSA 只能保证许可证不能在不改软件的前提下伪造。
- 所以它适合作为轻量级防转卖/授权提示，不是绝对防破解。若需要更强保护，需要把关键校验放到服务端/云函数，或把程序打包为 exe 并做代码混淆/加壳。
- 机器码由系统 `MachineGuid` 等硬件/系统信息派生；重装系统、更换主板或系统盘会改变机器码，需要重新签发。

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
| `$PRINT_SETTINGS_PATH` | `print-config.json` | 打印设置持久化文件（运行时通过网页配置，一般无需手改） |
| `$DEFAULT_LABEL_TEMPLATE` | `labels\pairing.btw` | 默认标签模板路径 |
| `$PRINT_TIMEOUT_SEC` | `20` | 等待 BarTender 打印进程退出的最长秒数 |
| `$PRINT_TEMPLATE_MAX_BYTES` | `52428800` | 上传模板大小上限（50MB） |
| `$LICENSE_PATH` | `license.json` | 许可证文件路径（项目目录下，已加入 `.gitignore`） |
| `$LICENSE_PUBLIC_KEY_XML` | 内置 RSA 公钥 | 许可证验签公钥（由 `license-tool.ps1 -Action keygen` 自动写入；私钥不要放进仓库） |

如需修改端口，记得同时重启服务，网页 UI 通过同源地址访问接口，无需改 `index.html`。

打印相关配置（单板模板路径、三联模板路径 `tripleTemplatePath`、三联 3 个配对码字段名 `triplePairingFields`、历史模板及别名、打印机、BarTender 路径、单板数据源名称、BD_ADDR 前缀）在网页「打印设置」/「三联打印设置」中修改并保存在 `print-config.json`，无需编辑 `server.ps1`。

---

## 常见问题（FAQ）

**Q：页面一直显示「本地服务未连接（127.0.0.1:8787）」？**
确认 `start.bat` 窗口没有关闭、没有被防火墙/安全软件拦截；浏览器直接访问 <http://127.0.0.1:8787/license> 看是否有 JSON 返回（未授权时也会返回机器码和授权状态；`/status` 等设备接口未授权时返回 `403` 属正常）。端口被占用时，可在 `server.ps1` 中改 `$PORT`。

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
可以。脚本兼容 Windows PowerShell 5.1 与 PowerShell 7（Windows 版），COM 互操作需要 Windows 环境。注意 `server.ps1` 含中文提示，文件必须保存为 **UTF-8 with BOM**；否则 Windows PowerShell 5.1 会按系统 ANSI 代码页（中文系统为 GBK）解析，出现乱码甚至语法错误。如果编辑后报 `意外的标记` / 中文乱码，请把文件重新另存为 UTF-8 BOM。

**Q：可以部署到服务器给其他电脑访问吗？**
当前只监听 `127.0.0.1` / `localhost`，仅本机可用。如确需局域网访问，请自行修改 `server.ps1` 中的监听前缀，并注意该接口没有鉴权，仅在可信内网使用。

**Q：支持哪些扫描器？**
所有被 Zebra CoreScanner 识别、且支持 RSM 534 / 541 属性的设备（如实测的 STB3678 底座配 RSM 系列扫描器）。其他型号/固件若属性 ID 不同，可修改 `$ATTR_SERIAL`、`$ATTR_BT_MAC`。

**Q：历史设备记录存在哪里？重启后会保留吗？**
只保存在 `server.ps1` 进程内存中，不写磁盘，**重启服务/电脑后自动清空**；也可以在页面上点击「清除历史」或调用 `DELETE /history` 手动清除。

**Q：怎么判断主板换了？**
每次成功读取时比较序列号（RSM 534）与蓝牙 MAC（RSM 541）：与上一次不同即视为主板变更，页面会弹出提示并展示上一个版本的序列号、MAC 和配对码，`/deviceinfo` 的 `changed` / `previous` 字段也会返回对应信息。清除历史会同时清除当前会话的上一个主板记录。

**Q：打印设置显示「未找到 BarTender」或「模板文件不存在」？**
网页的打印设置面板会显示探测到的路径和缺失项。请填写实际的 `bartend.exe` 路径（或确认已安装 BarTender），模板路径可用绝对路径，或上传 `.btw` 文件到 `labels\` 目录。另请确认浏览器是通过 `http://127.0.0.1:8787/` 打开页面（不是双击 `index.html`），否则浏览器会因同源策略被服务端拒绝。

**Q：点击打印后没有标签出来 / 条码扫出来不对？**
先看网页显示的打印结果和 `server.ps1` 窗口日志。BarTender 返回非 0、模板缺少同名命名数据源、打印机脱机、或授权不是 Automation/Enterprise 都会失败。模板条码类型（Code 128 / QR）与 `^3B` 前缀的编码方式需在 BarTender 中确认，务必先打印一张实际扫码验证。

**Q：打印设置保存在哪里？**
保存在项目目录的 `print-config.json`（已加入 `.gitignore`）。删除该文件或通过接口重新保存即可恢复默认配置；历史打印次数仅在本次服务内存中，重启后清空。

**Q：页面提示「软件未授权，设备信息与打印功能已锁定」怎么办？**
页面顶部会显示本机机器码（`ZB-XXXX-XXXX-XXXX-XXXX`），复制后发给软件提供方，获取对应机器码的 `license.json`，然后展开「查看授权信息 / 导入许可证」粘贴内容或选择文件导入。导入成功后立即解锁设备信息读取、历史/配置查看和打印功能。许可证离线验证，不联网。

**Q：换了电脑 / 重装系统后提示机器码不匹配或签名无效？**
机器码由 Windows `MachineGuid`、主板/系统 UUID、系统盘卷序列号等派生；换电脑、重装系统或更换硬件后机器码会变化，需要重新把新机器码发给提供方签发新许可证。把旧的 `license.json` 复制到另一台电脑不会生效。

**Q：如何给客户签发许可证？私钥放哪里？**
在你自己电脑的项目目录运行 `.\license-tool.ps1 -Action keygen` 生成密钥（公钥自动写入 `server.ps1`，私钥默认保存在 `%USERPROFILE%\.zebra-bridge-license\private-key.xml`），再用 `.\license-tool.ps1 -Action issue -MachineCode "ZB-..." -Customer "客户名" -Days 30 -OutputPath .\issued\license.json`（或 `-ExpiresAt 2027-12-31`）签发；macOS/Linux 上可直接用 `./license-tool.sh -MachineCode "ZB-..." -Days 30 ...` 签发（与 PowerShell 版本共用同一私钥）。私钥不要提交、不要随软件分发；分发前删除项目里的 `license.json`、`license-tool.ps1` 和 `license-tool.sh`。详见「离线授权与签发」。

**Q：离线许可证能完全防止别人倒卖软件吗？**
不能完全防止。它能防止直接把软件目录复制到别的电脑使用（机器码不匹配），并要求许可证签名有效、未过期；但本工具是明文 PowerShell + HTML，懂技术的人仍可直接修改脚本删除验签逻辑或替换公钥。若需要更强保护，应把关键校验放到服务端/云函数，或对程序打包混淆。详见「安全边界」。

---

## 目录结构

```
zebra-bridge/
├── start.bat            # Windows 一键启动（检查驱动 → 启动服务 → 打开网页）
├── server.ps1           # HTTP 桥接服务（CoreScanner COM → JSON API，内置许可证公钥）
├── index.html           # 单板网页 UI（设备信息转换 + 条码生成 + 热插拔轮询 + 历史设备/变更提示 + 授权许可 + 打印设置/确认）
├── triple.html          # 三联批量打印网页 UI（3 槽位依次换板读取 + 单标签打印 3 个配对码 + 三联模板/字段配置）
├── license-tool.ps1     # 供应方离线签发许可证工具（keygen / issue；客户端分发时可删除）
├── license-tool.sh      # macOS / Linux 签发脚本（sh + perl + openssl，仅 issue；客户端分发时可删除）
├── license.json         # 本机许可证（导入后生成，已忽略，不提交）
├── labels/              # 上传的 .btw 模板目录（运行后自动创建，可自行放置模板）
├── print-config.json    # 本地打印设置（首次保存后生成，已忽略，不提交）
├── sdk/
│   ├── README.txt       # SDK 安装说明
│   └── install-sdk.bat  # 静默安装脚本（需自行将官方安装包放入本目录）
├── .gitignore
├── LICENSE
└── README.md

> 私钥默认保存在用户目录 `~/.zebra-bridge-license/private-key.xml`（Windows 为 `%USERPROFILE%\.zebra-bridge-license\private-key.xml`），不在项目目录内，也不应分发。
```

---

## 安全与隐私说明

- 服务仅监听本机回环地址 `127.0.0.1` / `localhost`，不对局域网或公网开放，且不发送任何数据到外部网络（包括许可证验证，完全离线）。
- 接口无账号鉴权；写操作（删除历史、保存打印设置、上传模板、触发打印、导入许可证）会校验 `Origin` 只允许本机服务页面，但仍请勿将服务直接暴露到不可信网络。
- 离线许可证只包含公钥验签逻辑；私钥只由供应方离线保存。由于客户端是明文脚本，离线许可不能阻止直接改代码绕过，详见「安全边界（请务必了解）」。
- 仓库不包含任何 Zebra 专有二进制文件、设备序列号或 MAC 等真实数据；示例中的数值均为演示用。

## 免责声明

- Zebra、CoreScanner、123Scan 等是 Zebra Technologies Corporation 的商标或注册商标，本项目为个人开发的非官方工具，与 Zebra Technologies 无任何关联或背书。
- 本项目按「现状」提供，不对配对成功率、数据准确性作任何担保；使用前请以设备官方文档 / 123Scan 生成结果为准，因使用本工具造成的任何设备问题或损失由使用者自行承担。

## 许可证

[MIT](./LICENSE)
