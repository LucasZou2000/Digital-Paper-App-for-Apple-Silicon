# PaperDesk

**在 Mac 上管理 Sony Digital Paper 的 PDF、手写批注和会议画面。**

Native SwiftUI and PDFKit companion for Sony DPT-RP1 / DPT-CP1 on Apple silicon.
Independent project, unaffiliated with Sony. The interface is in Simplified Chinese.

[下载预览版](https://github.com/LucasZou2000/Digital-Paper-App-for-Apple-Silicon/releases) · [构建与贡献](CONTRIBUTING.md) · [参考项目和许可](THIRD_PARTY_NOTICES.md)

## 先看兼容性

- 面向 Apple 芯片 Mac，部署目标 macOS 14 或更高。运行时无需 Rosetta、Python、Electron 或原版应用。
- 目标设备为使用 Sony Digital Paper 协议的 DPT-RP1 和 DPT-CP1。优先使用同一局域网的 Wi-Fi。USB 仅适用于已经提供可访问网络接口的设备，不包含 USB 初始化驱动或蓝牙配对。
- **首版为技术预览。** 已做本机 PDFKit 阅读测试和独立模拟设备联调。实际固件、配对、USB、无线延迟、手写笔迹兼容性仍需要实机验收。不能用普通网页上传服务或其端口替代设备协议。
- 压缩包采用本地临时签名，未经 Apple 公证。若 macOS 阻止打开，建议审查源码后在本机构建。无需关闭 Gatekeeper。

## 开始使用

1. **本机阅读**　点“打开文件夹”或拖入目录。单击 PDF 预览，用页码框跳页，按 `⌘B` 搜索多层书签。应用在本机记住阅读位置。也可用 `⌘O` 打开单份 PDF。
2. **连接设备**　解锁电子纸，点“连接电子纸”，按提示允许访问本地网络。选择 Bonjour 发现的设备，或输入设备 Wi-Fi 设置中的 IP 地址。首次配对时在 Mac 上输入电子纸显示的 PIN。可以取消勾选钥匙串保存。
3. **先试一份**　在电子纸侧栏新建测试文件夹，把一份 PDF 拖进窗口或按 `⌘U` 多选。检查目标后发送。已存在的同名文件会跳过。预览电子纸文件时，点“在电子纸打开”可让设备翻到当前页。
4. **取回批注**　先在电子纸上保存笔记。用“保存副本”取回当前 PDF，或用 `⇧⌘S` 选择本机与电子纸目录，切到“只从电子纸取回”，预览差异后执行。批注跟随设备返回的完整 PDF 保存，应用不会把文档重新打印或展平。
5. **开会**　点工具栏投屏按钮，在会议软件里只共享“电子纸投屏”窗口。可旋转、暂停或用 `⇧⌘H` 隐藏画面。暂停会保留上一帧，隐藏会清空画面。默认每 0.5 秒请求一次截图，可选 0.25、0.5、1、2 秒。上一个请求未完成时不会叠加新请求。实际刷新速度受设备和网络限制。

## 同步如何保护笔记

同步由你手动发起，先看清单，再决定是否执行。建议把一个电子纸目录与一个专用本机文件夹配对。新建子目录时会保留原有层次。

| 当前状态 | 双向补齐 | 只从电子纸取回 |
| --- | --- | --- |
| 只有本机存在 | 上传为新文档 | 跳过 |
| 只有电子纸存在 | 下载 PDF | 下载 PDF |
| 首次同名，或检测到任一侧修改 | 回读设备文件，内容不同时保留两个版本 | 同左 |
| 已核对且文件与记录一致 | 跳过 | 跳过 |

本机原稿始终保留。不同版本的设备文件写入所选目录内的 `PaperDesk Backups/<批次>/<相对路径>`，相同副本不会反复保存。首次上传后下次同步可能会回读以建立校验记录。若要把修改后的本机原稿再发给设备，请先另存新文件名。没有逐笔合并或自动删除。单侧删除的文件可能在双向补齐时重新出现。

同步会忽略隐藏文件、符号链接、应用包和保留目录 `PaperDesk Backups`。完成回读后会写入隐藏的 `.paperdesk-*.json` 清单，用来记录文档编号、时间、大小和内容摘要。中断后请刷新目录并重新预览。若上传在创建记录后中断，设备可能留有空记录，应用不会主动删除。请先确认设备端状态。

## 隐私与边界

- 仅在可信网络中配对。配对使用设备的 HTTP 8080 接口、PIN 和协议校验，文档使用 HTTPS 8443。客户端限定信任配对时取得的设备证书或 CA，不跟随重定向。旧固件的 TLS 或证书问题可能导致连接失败。
- 应用使用独立身份，不读取其他应用的私钥。可选的持久配对记录放在 Mac 钥匙串。应用偏好保存曾选择的路径、设备地址、目录对和阅读页码。投屏只保留当前画面，不录制视频。
- 本机同步目标若位于 iCloud 等云盘中，备份也会遵循该文件夹的同步设置。会议时请注意共享窗口中出现的内容。

## 从源码构建

在 Apple 芯片 Mac 上安装带 Swift 6 的 Xcode 或命令行工具。首次构建需要下载 BigInt。

```sh
git clone https://github.com/LucasZou2000/Digital-Paper-App-for-Apple-Silicon.git
cd Digital-Paper-App-for-Apple-Silicon
Scripts/test.sh
Scripts/build.sh
open dist/PaperDesk.app
```

应用只有一个 SwiftPM 运行时依赖。Python 仅用于可选的模拟电子纸测试，见[贡献指南](CONTRIBUTING.md)。

## 来源与许可

协议行为参考 [janten/dpt-rp1-py](https://github.com/janten/dpt-rp1-py)。配对使用 [attaswift/BigInt](https://github.com/attaswift/BigInt) 进行大整数运算。设备交互参考 Sony 的[文件夹同步指南](https://helpguide.sony.net/dpt/rp1/v1/en/contents/TP0001273119.html)和[投屏指南](https://helpguide.sony.net/dpt/rp1/v1/en/contents/TP0001690538.html)。本项目独立实现，未打包 Sony 软件、商标图形或固件。[第三方声明](THIRD_PARTY_NOTICES.md)随应用一起分发。

项目以 [MIT](LICENSE) 发布。允许任何人使用、复制、修改、分发、发布和商业使用。明确欢迎任意形式的 AI 使用，包括训练、推理、检索、自动化修改和代码生成。分发软件副本或实质性部分时请保留适用的版权和许可声明。使用 AI 与否不影响贡献资格，提交者对代码质量和验证负责。
