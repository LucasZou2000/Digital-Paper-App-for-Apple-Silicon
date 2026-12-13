# PaperDesk · iPhone 和 iPad

在同一 Wi-Fi 下直连 Sony Digital Paper，浏览电子纸目录，经系统「文件」App 收发单份 PDF。移动版面向 iOS 和 iPadOS 17 及以上。日常传输无需电脑在线。

## 直接安装 · Mac 或 Windows，无需本机 Xcode

1. 到 [Releases](https://github.com/LucasZou2000/Digital-Paper-App-for-Apple-Silicon/releases) 下载 `PaperDesk-iOS-unsigned.ipa` 和 `SHA256SUMS.txt`。在 Mac 上可用 `shasum -a 256 PaperDesk-iOS-unsigned.ipa`，Windows 可用 `Get-FileHash .\PaperDesk-iOS-unsigned.ipa -Algorithm SHA256`，核对输出与校验文件一致。保留 IPA 原样。
2. 从 [AltStore 官网](https://altstore.io/) 下载 AltServer，按它的 [Mac](https://faq.altstore.io/altstore-classic/how-to-install-altstore-macos) 或 [Windows](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows) 说明准备好电脑端程序。用数据线连接并解锁手机，确认信任这台电脑。
3. 启动 AltServer。在 Mac 上按住 **Option ⌥** 点击菜单栏图标，在 Windows 上按住 **Shift** 点击托盘图标。选 **Sideload .ipa…**，选中手机和下载的 IPA。这个[直接安装入口](https://faq.altstore.io/release-notes/altserver)无需先在手机上安装 AltStore。
4. 确认信任这个第三方工具后，在本机 AltServer 窗口中自行完成 Apple 账户登录和验证。不要向聊天、GitHub 或工作流提交账户密码、验证码、签名私钥或配对文件。遇到撤销其他开发证书的提示，请先核实对已有应用的影响。
5. 按手机提示到「设置 → 通用 → VPN 与设备管理」信任自己的开发者身份。再按需到「设置 → 隐私与安全性 → [开发者模式](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device/)」开启并重启确认。打开 PaperDesk，允许访问本地网络。

普通 Apple 账户的[免费描述文件有效期为 7 天](https://developer.apple.com/help/account/basics/about-your-developer-account/)。用 AltServer 直接安装时，保留 IPA，到期前用同一个 Apple 账户重复第 3、4 步即可续签。建议原位更新，卸载会丢失手机上的本地配对记录。安装是否成功还取决于第三方工具、账户和系统版本。

## 可选 · 在本机用 Xcode 开发

1. 在 Mac 上安装 [Xcode](https://apps.apple.com/app/xcode/id497799835)。首次打开时完成初始化并安装 iOS 平台支持。用自己的 Apple 账户登录 Xcode 的「设置 → Apple 账户」。无需把密码或验证码交给脚本。
2. 用数据线连接并解锁 iPhone，确认信任。在「设置 → 隐私与安全性 → 开发者模式」按提示重启并确认。若入口尚未出现，先在 Xcode 选择手机并开始配对。[Apple 开发者模式说明](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device/)
3. 打开 [PaperDesk.xcodeproj](PaperDesk.xcodeproj)，选中 PaperDesk 应用目标，在 **Signing & Capabilities** 中保留自动签名并选择自己的 Team。个人账户可以使用 Personal Team。如果应用标识已被占用，改用自己的唯一 Bundle Identifier。选手机作为运行目标，按 `⌘R`。Xcode 会请求开发证书和描述文件。[Apple 真机运行说明](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices)
4. 后续连接手机，双击[安装或续签.command](安装或续签.command)。保持同一团队和应用标识以便原位更新。免费 Personal Team 的描述文件有效期为 7 天，到期后需重新签名安装。[Apple 个人团队限制](https://developer.apple.com/help/account/basics/about-your-developer-account/)

签名需要你本人完成 Apple 登录、设备信任及系统确认。不要把证书私钥、账号凭据或签名文件提交到仓库。Xcode 里直接选择 Team 会改动项目文件，共享代码前请检查差异。也可在本地新建已被 Git 忽略的 `iOS/Signing.local.xcconfig`，写入自己的 `DEVELOPMENT_TEAM = 团队ID`，必要时加一行 `PRODUCT_BUNDLE_IDENTIFIER = 自己的唯一标识`。

## 使用

- **连接**　给 PaperDesk 本地网络权限，解锁电子纸，点附近的设备，或输入设备 Wi-Fi 设置里的 IP 地址。iPhone 和 Mac 独立配对。首次连接输入电子纸显示的配对码。选中“在此设备记住电子纸”后，冷启动会尝试重连上次地址。设备换地址后可重新选择。
- **浏览**　轻点文件夹逐级进入，下拉刷新或点右上角刷新。搜索只作用于当前层。右上角菜单可以断开。
- **上传**　先进入目标目录，点“从「文件」上传 PDF”。从本机、iCloud 云盘或其他文件提供方选一份 PDF，再核对文件名和路径。重名会建议新编号。确认前不会往电子纸写入。写完会回读并核对字节数和 SHA-256。中途断网或提示结果不明时，先刷新检查设备上是否已经出现文件。
- **下载**　先在电子纸上保存笔记，轻点 PDF，在系统保存面板选位置和名称。目标同名时留意系统的替换提示。原始 PDF 和其中已有的独立 Ink 批注会一起保留。取消保存不会删除设备文件。

App 内没有预览、批量传输、目录同步、删除或后台常驻服务。传输期间请保持 App 在前台，尤其是大文件。文件按块处理，上传暂存一份请求体，下载暂存一份原始 PDF，需预留磁盘空间。文件选择器结束后会释放临时文件，异常退出遗留的副本在下次启动时清理。配对记录在应用容器内以 AES-GCM 加密，密钥与密文分开存放，配对目录排除在系统备份之外。不保存配对码。

## GitHub Actions 云端编译

在 [PaperDesk 工作流](https://github.com/LucasZou2000/Digital-Paper-App-for-Apple-Silicon/actions/workflows/check.yml) 选择 **Run workflow**，或从自己的 fork 运行。成功后下载 `PaperDesk-iOS` 构建产物并解压外层 ZIP，里面是 IPA 和校验文件。工作流使用 GitHub 的 macOS 环境，运行 `Scripts/build-ios.sh`，检查 arm64、iPhoneOS 平台和解压后的应用内容。构建不读取任何 Apple 账户或证书，也不会自动创建 Release。

## Xcode 本机构建与检查

在仓库根目录运行以下命令。首次构建会通过 Swift Package Manager 获取固定版本的 BigInt。

```sh
Scripts/ios.py doctor
Scripts/ios.py build
Scripts/ios.py sign
Scripts/ios.py install
```

- `doctor` 只检查 SDK、可用开发证书团队数和设备状态。离线设备信息来自上次记录。
- `build` 用真实 iOS SDK 编译设备目标，跳过签名和安装。
- `sign` 请求 Xcode 自动开发签名和设备注册，验证签名、应用标识、团队、设备和描述文件期限，打印本地应用路径。
- `install` 签名并验证通过后，使用 Apple 的 `devicectl` 安装到选定设备。可用 `--team` 和 `--device` 指定团队 ID 和设备 UDID。脚本不分发应用，不上传代码或 PDF，不导出私钥。
- 若 Xcode 在其他路径，运行前将 `DEVELOPER_DIR` 指向该应用的 `Contents/Developer`。脚本只在自身进程选择工具链。

[本机模拟联调](../CONTRIBUTING.md)使用独立的回环设备、测试 PDF、临时偏好和模拟配对身份。Mac Catalyst 验收不能替代 iPhone SDK 构建、实机「文件」提供方授权或实际电子纸固件测试。
