Zebra 桥接服务（zebra-bridge）SDK 安装说明
==========================================

由于许可原因，本仓库不包含 Zebra 官方安装包（闭源专有软件）。
请先从 Zebra 官网下载 64 位安装包并放到本目录，或直接运行安装包按向导安装：

  - CoreScanner 驱动（必需）：
    https://www.zebra.com/us/en/support-downloads/software/scanner-software/corescanner-driver.html
    文件名形如 Zebra_CoreScanner_Driver_(64bit)_v3.08.0022.exe

  - Scanner SDK for Windows（可选，完整包）：
    https://www.zebra.com/us/en/support-downloads/software/developer-tools/scanner-sdk-for-windows.html
    文件名形如 Zebra_Scanner_SDK_(64bit)_v3.07.0014.exe

安装方法
--------
推荐：直接双击 zebra-bridge\start.bat。
      如果电脑未安装 CoreScanner，脚本会提示是否安装 SDK，按 Y 即可调用
      install-sdk.bat 完成静默安装（前提是本目录已有上面两个 .exe）。

或者手动安装：
  右键“以管理员身份运行” sdk\install-sdk.bat（会自动请求管理员权限），
  或分别双击两个 .exe 安装包按向导完成安装。

安装完成后
----------
- 确认 Windows 服务中 CoreScanner 正在运行（安装后一般会自动启动）。
  可在命令行执行：sc query CoreScanner
- 建议重启一次电脑，然后双击 start.bat，浏览器会自动打开
  http://127.0.0.1:8787/
- 首次插入扫描器/底座时，Windows 可能还需要安装对应的 USB 设备驱动；
  如果页面显示未检测到主板，可在设备管理器中确认设备已被识别。

注意
----
- 安装驱动需要管理员权限；
- 如果系统提示需要重启，请重启后再运行 start.bat；
- 请仅使用 Zebra 官方原版安装包。
