# Offhand 有线版（iPhone USB 直连 Windows）— 验证结论与骨架

GPL-3.0 开源（见 LICENSE）。代码由 Kimi K3.2 Flash 经 wb2api 代理、`reasoning_effort=max`、非 paid 入口写，未直连；现成轮子调研与本 README 验证结论由子代理完成。仓库内无密钥、token、个人地址、服务器 IP（已扫描）。

## 结论：能做

主线成立：**服务器后端 MCP + AI 循环 → 手机中转 → USB usbmux 隧道 → Windows 接收端 SendInput 注入 + 截图回传**。不给电脑网络。

证据：
- usbmux 转发到 iPhone 上 App 监听的 localhost 端口是成熟机制：libimobiledevice 的 iproxy 就是干这个的；pymobiledevice3 有 `usbmux forward` 且支持 Windows；go-ios 有 `ios forward` 单二进制。Windows 上由 Apple Mobile Device Service 提供 usbmux，监听 127.0.0.1:27015。
- SendInput 是 Windows 用户态 API，接收端免安装、免管理员（她有电脑权限，Apple 驱动缺了也能装）。
- AI 接入回合制循环（参考 Skydive 开源版：截图 → AI 看图想下一步 → 发动作 → 再截图）已落骨架：服务器 MCP 工具 screenshot/mouse_move/click/type_text/key/stop，agent_loop 调 OpenAI 兼容视觉模型返回 JSON 动作。
- 本机实测：`mcp_server.py`、`agent_loop.py` py_compile 通过；MCP stdio initialize + tools/list 实跑返回 6 个工具；agent_loop --help 正常；Go 接收端括号配平、关键路径齐全（27015、ListDevices、Connect 端口字节交换、SendInput、BitBlt 截图）。

## 骨架文件

- `receiver/main.go`（734 行，Go 标准库，`GOOS=windows go build` 出单文件 exe）：连 usbmux、ListDevices、Connect 到手机 47821 端口、长度前缀帧解析、SendInput 键鼠（中文 Unicode 注入）、GDI 截图 JPEG 回传、停止/断连全释放。
- `ios/WiredServer.swift`（270 行）：NWListener 监听 47821，收帧回调、发帧、状态发布；与服务器连接留接口。
- `server/mcp_server.py`（436 行）：服务器后端 MCP，stdio JSON-RPC，6 工具，经 TCP 连手机中转（环境变量 `OFFHAND_PHONE_HOST`/`OFFHAND_PHONE_PORT`）。
- `server/agent_loop.py`（209 行）：AI 循环，环境变量 `OFFHAND_AI_BASE`/`OFFHAND_AI_KEY`/`OFFHAND_AI_MODEL`，`--dry-run` 只打印不执行。
- `docs/协议与实测清单.md`：帧表、usbmux 握手、轮子对比、实测清单。

## 未验证项（明说）

- 未真机实测：iPhone 插 Windows 的信任弹窗、Apple 驱动、usbmux 连通、SendInput 注入、截图清晰度，都要她在公司或元旦照实测清单验。
- Go 接收端未本地编译（本机与服务器均无 Go 工具链），只做静态检查；Windows 上首次 `go build` 可能要修小错。
- iOS 端未 Xcode 编译、未真机运行；手机到服务器的中转连接只留接口，未接通。
- AI 循环未接真实模型跑通（需她服务器后端配模型环境变量后实测）。
- 锁屏、UAC、BIOS、管理员窗口控制不了（接收端用户态限制），ESP32 版保留补位。

## 派单与余额

Kimi 派单前国际版 2040.02 / 国内版 2332.39，派单后复核同为 2040.02 / 2332.39（余额缓存未变，账本记 0 不等于免费，以她控制台为准）。此前 DeepSeek 派单在她改令后已停，未产出代码。
