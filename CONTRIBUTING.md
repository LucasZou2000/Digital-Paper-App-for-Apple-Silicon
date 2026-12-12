# 参与 PaperDesk

欢迎经过验证的修改。可以使用任何 AI 工具，工具的选择不影响评审。提交者负责理解代码、验证行为、处理回归、遵守依赖许可并说明参考来源。提交贡献即表示有权以本项目的 MIT 许可提供这些修改。

## 分支与提交

- 日常开发使用 `Develop`。请从它建立功能分支，向 `Develop` 发起 PR。尽量让单次提交只解决一个问题。
- 里程碑通过合并提交进入 `main`，再将 `Develop` 快进到里程碑。公共分支保留历史，不需要强制推送。
- PR 说明应包含动机、行为变化、验证方法和结果、仍未验证的边界。与界面有关的变更可附不含私人内容的截图。涉及设备协议时请区分模拟器验证和实机验证。
- 不提交真实设备序列号、私钥、会话、PIN、个人路径、用户文档或未获授权的第三方资源。引入代码和依赖时在 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) 保留所需说明。

## 验证

```sh
Scripts/test.sh
Scripts/build.sh
```

普通单元测试无需电子纸。`Scripts/test.sh` 在部分独立命令行工具安装中会显式加载 Swift Testing 宏。构建脚本输出本地临时签名的 `dist/PaperDesk.app` 和 `dist/PaperDesk-arm64.zip`，包含 MIT 许可及第三方声明。

### 窗口回归

登录 Mac 图形桌面后运行 `Scripts/window-test.sh`。脚本在独立的调试进程中创建 SwiftUI 窗口，连续关闭重开三次，检查最小化、仅留投屏窗口、重复唤起、目录和查询保留。它直接调用应用的重开回调，不操作 Dock，也不访问配对凭据。发布构建不含这段测试。设置 `PAPERDESK_TEST_PDF` 指向至少三页的测试 PDF，可额外验证连续三次关闭重开后恢复原书和页码。手工验收时再点红色关闭按钮，接着点 Dock 图标，确认原文库恢复且没有重复窗口。

### 在本机模拟设备

需要 Python 3.12 和空闲的本机端口 8080、8443。仅测试辅助程序使用 Python。

```sh
python3 -m venv .venv
source .venv/bin/activate
python3 -m pip install -r Integration/requirements.txt
Scripts/integration.sh
```

脚本在回环地址启动临时服务，验证注册消息、错误 PIN、证书限定、RSA 登录、过期会话并发恢复、禁止重放写入、预览后更新笔迹但保持文件大小和时间不变、PDF 批注、屏幕取图、打开指定页、中文路径和同名保护。服务数据只保存在内存中，每次重建测试证书，退出时自动停止。本机模拟不代表真实固件兼容。

可单独运行 `python3 Integration/reader.py` 用界面联调。在测试应用中填 `127.0.0.1`，模拟 PIN 为 `1234`，取消勾选钥匙串保存。只用测试文档。若已保存旧模拟凭据，请使用“重新配对”。按 Ctrl-C 结束模拟器。

### 可选的本地文库验收

用一个自己有权使用的 PDF 和一个独立测试目录。下列命令会在临时目录渲染包含真实文档内容的图片，不应将它们提交到仓库。目录测试仅生成计划，不联网、不执行传输。

```sh
PAPERDESK_TEST_PDF="/path/to/example.pdf" PAPERDESK_RENDER_DIR="$(mktemp -d)" Scripts/test.sh --filter renderLibrary
PAPERDESK_TEST_TREE="/path/to/test-folder" Scripts/test.sh --filter planLibrary
```

在第一条命令中可额外设置 `PAPERDESK_TEST_FIND` 为文中存在的词，验证全文查找。此测试还会在临时目录中替换一份一次性副本，检查刷新失败和修复后的阅读状态。故意使用的残缺 PDF 可能引发 CoreGraphics 的解析警告。自动检查使用 PDFKit 读取实际内容与视图状态，离屏截图可能无法呈现 macOS 的系统材质及所有 PDF 图层。

### 实机检查建议

1. 在测试目录使用一份可丢弃的 PDF。记录设备型号、固件、macOS 和连接方式。用新 PIN 配对，断开后重新连接。
2. 上传带空格、加号和中文的文件。再次发送应跳过同名项。在 Mac 上选页，让设备打开该页。
3. 在设备上手写、保存并关闭文档，刷新后只取回到单独目录，核对笔迹。分别修改两端后双向补齐，确认两份内容都保留。再同步一次，检查副本不会无限增加。
4. 在投屏窗口中翻页、书写、暂停、隐藏、旋转。断开网络，检查报错和重连。切勿共享个人笔记或配对码。
5. 传输期间取消一次，确认已有内容完整。重新预览待办项，检查半完成的记录并报告实际结果。
