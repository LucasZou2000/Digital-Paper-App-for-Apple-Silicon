# PaperDesk · iPhone 和 iPad

在同一 Wi-Fi 下直连 Sony Digital Paper，浏览电子纸目录，经系统「文件」App 收发单份 PDF。移动版面向 iOS 和 iPadOS 17 及以上。Mac 参与开发签名和安装，日常传输不需要 Mac 在线。

## 装到自己的手机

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

## 构建与检查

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
