#!/usr/bin/env python3
"""Build with Xcode automatic development signing. No account secrets or exported keys."""
import argparse
import datetime
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import ssl
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "iOS/PaperDesk.xcodeproj"
DERIVED = Path.home() / "Library/Developer/Xcode/DerivedData" / (
    "PaperDeskMobile-" + hashlib.sha256(str(PROJECT).encode()).hexdigest()[:10])
PROJECT_ARGS = ["-project", str(PROJECT), "-scheme", "PaperDesk", "-configuration", "Release",
                "-derivedDataPath", str(DERIVED)]
TEAM_ID = re.compile(r"[A-Z0-9]{10}")


def output(*args, data=None):
    return subprocess.run(args, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          check=True).stdout


def select_xcode():
    # Never change the system-wide xcode-select setting.
    if os.environ.get("DEVELOPER_DIR"):
        choices = [Path(os.environ["DEVELOPER_DIR"])]
    else:
        choices = [Path(output("xcode-select", "-p").decode().strip()), Path("/Applications/Xcode.app"),
                   Path.home() / "Applications/Xcode.app"]
        choices.extend(sorted(Path("/Applications").glob("Xcode*.app")))
    for path in choices:
        if path.suffix == ".app":
            path = path / "Contents/Developer"
        if (path / "usr/bin/xcodebuild").is_file():
            os.environ["DEVELOPER_DIR"] = str(path)
            return path
    return None


def teams():
    # Certificate common names include a personal ID. Use the certificate's
    # organizational unit instead, and require a matching valid signing identity.
    valid = set(re.findall(rb"\b[A-Fa-f0-9]{40}\b", output("security", "find-identity", "-v", "-p", "codesigning")))
    if not valid:
        return []
    result = set()
    for kind in ("Apple Development:", "iPhone Developer:"):
        try:
            pem = output("security", "find-certificate", "-a", "-c", kind, "-p")
        except subprocess.CalledProcessError:
            continue
        for cert in re.findall(rb"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", pem, re.S):
            sha = hashlib.sha1(ssl.PEM_cert_to_DER_cert(cert.decode())).hexdigest().upper().encode()
            if sha not in valid:
                continue
            subject = output("/usr/bin/openssl", "x509", "-noout", "-subject", "-nameopt", "RFC2253", data=cert).decode()
            match = re.search(r"(?:^|[, ])OU=([A-Z0-9]{10})(?:,|$)", subject)
            if match and f"CN={kind}" in subject:
                result.add(match.group(1))
    return sorted(result)


def devices():
    tool = ["xcrun", "devicectl"] if os.environ.get("DEVELOPER_DIR") else [shutil.which("devicectl") or "devicectl"]
    with tempfile.TemporaryDirectory() as folder:
        report = Path(folder) / "phones.json"
        output(*tool, "list", "devices", "--quiet", "--json-output", str(report))
        items = json.loads(report.read_bytes())["result"]["devices"]
    phones = []
    for item in items:
        hw = item.get("hardwareProperties", {})
        conn = item.get("connectionProperties", {})
        properties = item.get("deviceProperties", {})
        if hw.get("deviceType") not in ("iPhone", "iPad") or not hw.get("udid"):
            continue
        phones.append((hw["udid"], properties.get("name") or hw["deviceType"],
                       conn.get("tunnelState", "unknown"), properties.get("developerModeStatus", "unknown")))
    return phones


def choose(choices, label):
    if len(choices) == 1:
        return choices[0][0]
    if not choices or not sys.stdin.isatty():
        raise SystemExit("无法唯一确定" + label + "。请在 Xcode 中选择，或在命令行显式指定。")
    for number, (_, text) in enumerate(choices, 1):
        print(f"  {number}. {text}")
    value = input(f"选择{label}编号，回车取消  ").strip()
    if not value.isdecimal() or not 1 <= int(value) <= len(choices):
        raise SystemExit("已取消。")
    return choices[int(value) - 1][0]


def project_team():
    data = json.loads(output("xcodebuild", *PROJECT_ARGS, "-destination", "generic/platform=iOS",
                             "-showBuildSettings", "-json"))
    return next((row["buildSettings"].get("DEVELOPMENT_TEAM") for row in data
                 if row.get("target") == "PaperDesk"), None)


def verify_profile(profile, entitlements, bundle, team, udid, now):
    if team not in profile["TeamIdentifier"] or entitlements.get("com.apple.developer.team-identifier") != team:
        raise SystemExit("签名团队与目标不匹配。")
    if not profile.get("Entitlements", {}).get("get-task-allow") or udid not in profile.get("ProvisionedDevices", []):
        raise SystemExit("开发描述文件未包含当前设备。")
    app_id = entitlements.get("application-identifier", "")
    pattern = profile["Entitlements"].get("application-identifier", "")
    if not app_id.endswith("." + bundle) or not fnmatch.fnmatchcase(app_id, pattern):
        raise SystemExit("签名中的应用标识与描述文件不匹配。")
    expiry = profile["ExpirationDate"]
    if expiry <= now:
        raise SystemExit("开发描述文件已过期，请在 Xcode 中续签。")
    return expiry


def verify(app, team, udid):
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    profile = plistlib.loads(output("security", "cms", "-D", "-i", str(app / "embedded.mobileprovision")))
    entitlements = plistlib.loads(output("codesign", "-d", "--entitlements", "-", str(app)))
    bundle = plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"]
    expiry = verify_profile(profile, entitlements, bundle, team, udid, datetime.datetime.utcnow())
    local = expiry.replace(tzinfo=datetime.timezone.utc).astimezone()
    print(f"开发签名通过，描述文件有效期至 {local:%Y-%m-%d %H:%M %Z}。", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["doctor", "build", "sign", "install"])
    parser.add_argument("--team", help="Apple development team ID")
    parser.add_argument("--device", help="iOS device UDID")
    args = parser.parse_args()
    xcode = select_xcode()
    sdk = None
    if xcode:
        try:
            sdk = output("xcrun", "--sdk", "iphoneos", "--show-sdk-version").decode().strip()
        except subprocess.CalledProcessError:
            pass
    if args.action == "doctor":
        print(f"iOS SDK {sdk}" if sdk else "未找到 iOS SDK，请安装并完成 Xcode 首次启动。")
        print(f"可用开发证书所属团队数　{len(teams())}")
        try:
            found = devices()
            print(f"已发现 iPhone 或 iPad　{len(found)} 台")
            for i, (_, _, connection, mode) in enumerate(found, 1):
                print(f"设备 {i}　连接 {connection}　开发者模式 {mode}")
        except (OSError, subprocess.CalledProcessError, KeyError):
            print("设备信息不可用，请在 Xcode 中检查设备信任状态。")
        return
    if not sdk:
        raise SystemExit("需要完整 Xcode 和 iOS SDK。打开 Xcode 完成初始设置，再到「设置 → Apple 账户」登录。")
    if args.action == "build":
        subprocess.run(["xcodebuild", *PROJECT_ARGS, "-destination", "generic/platform=iOS",
                        "CODE_SIGNING_ALLOWED=NO", "build"], check=True)
        print("iOS 工程编译通过。本次仅编译，未签名。")
        return

    available = devices()
    if args.device:
        available = [phone for phone in available if phone[0] == args.device]
    else:
        active = [phone for phone in available if phone[2] == "connected"]
        if active:
            available = active
    if not available:
        raise SystemExit("请用数据线连接并解锁 iPhone，在手机上确认信任。")
    udid = choose([(u, f"{name} · {u[-4:]} · {link}") for u, name, link, _ in available], "设备")
    if args.action == "install" and next(p[3] for p in available if p[0] == udid) == "disabled":
        raise SystemExit("请先连接并解锁设备，在「设置 → 隐私与安全性 → 开发者模式」按提示开启。")
    team = args.team or project_team()
    if not team:
        choices = teams()
        if not choices:
            raise SystemExit("首次使用请在 Xcode 登录 Apple 账户，在 Signing & Capabilities 选择 Team，或用 --team 指定团队 ID。")
        team = choose([(t, t) for t in choices], "开发团队")
    if not TEAM_ID.fullmatch(team):
        raise SystemExit("Team ID 应为 10 位大写字母和数字。")
    print("正在请求 Xcode 自动开发签名…", flush=True)
    subprocess.run(["xcodebuild", *PROJECT_ARGS, "-quiet", "-destination", f"platform=iOS,id={udid}",
                    "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration",
                    "CODE_SIGN_STYLE=Automatic", "DEVELOPMENT_TEAM=" + team, "build"], check=True)
    app = DERIVED / "Build/Products/Release-iphoneos/PaperDesk.app"
    verify(app, team, udid)
    if args.action == "install":
        subprocess.run(["xcrun", "devicectl", "device", "install", "app", "--device", udid, str(app)], check=True)
        print("已在所选设备上安装 PaperDesk。")
    else:
        print(app)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as exc:
        if exc.stderr:
            print(exc.stderr.decode(errors="replace")[-1000:], file=sys.stderr)
        raise SystemExit(f"{exc.cmd[0]} 未完成。请在 Xcode 核对登录、签名和设备状态。")
