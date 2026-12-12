# macOS 构建验证

云盘同步目录里的文件提供程序可能在构建结束后给 `dist/PaperDesk.app` 重新添加 `com.apple.FinderInfo`，导致该副本无法通过严格验签。验证发布包时，在本机临时目录解压 ZIP，核对解压文件与已签名的构建产物是否一致，并对解压出的应用执行 `codesign --verify --strict --deep`。保留构建脚本中的这项检查。不要递归清除用户目录的扩展属性。
