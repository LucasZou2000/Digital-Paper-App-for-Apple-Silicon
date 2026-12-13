#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
if ! /usr/bin/python3 -B Scripts/ios.py install; then
    echo "未完成安装。可运行 Scripts/ios.py doctor 检查环境。"
    if [[ -d /Applications/Xcode.app ]]; then
        open -a Xcode iOS/PaperDesk.xcodeproj
    else
        echo "Xcode 下载地址 https://apps.apple.com/app/xcode/id497799835"
    fi
    exit 1
fi
