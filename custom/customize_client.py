#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
RustDesk (Flutter 版) 客户端源码一键定制脚本
支持本地 Windows 开发与 GitHub Actions 云端编译时自动注入：
  1. 中转/ID 服务器地址 (RENDEZVOUS_SERVERS)
  2. 服务器公钥 (RS_PUB_KEY)
  3. 客户端默认强制走中转开关 (可选 --force-relay)
  4. 自定义应用名称 (APP_NAME / Windows Runner.rc / iOS Info.plist)
  5. 自定义 iOS Bundle ID (方便使用个人 Apple ID / Sideloadly / AltStore / 证书签名安装真机)
"""

import argparse
import os
import re
import sys
from pathlib import Path

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
if hasattr(sys.stderr, "reconfigure"):
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")


def resolve_repo_root() -> Path:
    script_path = Path(__file__).resolve()
    # 默认位于 <repo>/custom/customize_client.py
    candidate = script_path.parent.parent
    if (candidate / "libs" / "hbb_common" / "src" / "config.rs").exists():
        return candidate
    cwd = Path.cwd()
    if (cwd / "libs" / "hbb_common" / "src" / "config.rs").exists():
        return cwd
    if (cwd / "rustdesk" / "libs" / "hbb_common" / "src" / "config.rs").exists():
        return cwd / "rustdesk"
    raise FileNotFoundError("未找到 RustDesk 源码目录（缺少 libs/hbb_common/src/config.rs）")


def replace_once(content: str, pattern: str, replacement: str, desc: str) -> str:
    new_content, count = re.subn(pattern, lambda _: replacement, content, count=1, flags=re.MULTILINE)
    if count == 0:
        raise RuntimeError(f"未能在源码中匹配到 [{desc}]，请检查源码版本是否变更")
    return new_content


def patch_config_rs(
    repo_root: Path,
    servers: list[str],
    pub_key: str,
    app_name: str | None,
    force_relay: bool,
    dry_run: bool,
) -> None:
    config_path = repo_root / "libs" / "hbb_common" / "src" / "config.rs"
    text = config_path.read_text(encoding="utf-8")

    if servers:
        servers_literal = ", ".join(f'"{s.strip()}"' for s in servers if s.strip())
        text = replace_once(
            text,
            r'pub const RENDEZVOUS_SERVERS:\s*&\[&str\]\s*=\s*&\[[^\]]*\];',
            f"pub const RENDEZVOUS_SERVERS: &[&str] = &[{servers_literal}];",
            "RENDEZVOUS_SERVERS",
        )
        print(f"[+] 已注入中转服务器地址 RENDEZVOUS_SERVERS = [{servers_literal}]")

    if pub_key is not None and pub_key != "":
        escaped_key = pub_key.strip().replace("\\", "\\\\").replace('"', '\\"')
        text = replace_once(
            text,
            r'pub const RS_PUB_KEY:\s*&str\s*=\s*"[^"]*";',
            f'pub const RS_PUB_KEY: &str = "{escaped_key}";',
            "RS_PUB_KEY",
        )
        print(f"[+] 已注入服务器公钥 RS_PUB_KEY = {escaped_key}")

    if app_name:
        escaped_name = app_name.strip().replace("\\", "\\\\").replace('"', '\\"')
        text = replace_once(
            text,
            r'pub static ref APP_NAME:\s*RwLock<String>\s*=\s*RwLock::new\("[^"]*"\.to_owned\(\)\);',
            f'pub static ref APP_NAME: RwLock<String> = RwLock::new("{escaped_name}".to_owned());',
            "APP_NAME",
        )
        print(f"[+] 已更新 Rust 核心 APP_NAME = {escaped_name}")

    if force_relay:
        # 让客户端默认把 force-always-relay 视为开启（除非显式设为 N），与服务端 ALWAYS_USE_RELAY=Y 双重保障全程走服务器中转
        if '|| option == "force-always-relay"' in text:
            text = text.replace('        || option == "force-always-relay"\n', "")
            text = text.replace('        || option == "force-always-relay"\r\n', "")
            print("[+] 已开启客户端默认强制中转模式 (force-always-relay 默认生效)")

    if not dry_run:
        config_path.write_text(text, encoding="utf-8")


def patch_ios_metadata(
    repo_root: Path,
    app_name: str | None,
    bundle_id: str | None,
    dry_run: bool,
) -> None:
    if app_name:
        plist_path = repo_root / "flutter" / "ios" / "Runner" / "Info.plist"
        plist_text = plist_path.read_text(encoding="utf-8")
        for key in ("CFBundleDisplayName", "CFBundleName"):
            plist_text = replace_once(
                plist_text,
                rf"<key>{key}</key>\s*<string>[^<]*</string>",
                f"<key>{key}</key>\n\t<string>{app_name}</string>",
                f"Info.plist:{key}",
            )
        if not dry_run:
            plist_path.write_text(plist_text, encoding="utf-8")
        print(f"[+] 已更新 iOS Info.plist 显示名称 = {app_name}")

    if bundle_id:
        pbx_path = repo_root / "flutter" / "ios" / "Runner.xcodeproj" / "project.pbxproj"
        pbx_text = pbx_path.read_text(encoding="utf-8")
        new_pbx, count = re.subn(
            r"PRODUCT_BUNDLE_IDENTIFIER\s*=\s*[^;]+;",
            f"PRODUCT_BUNDLE_IDENTIFIER = {bundle_id};",
            pbx_text,
        )
        if count == 0:
            raise RuntimeError("未能在 project.pbxproj 中找到 PRODUCT_BUNDLE_IDENTIFIER")
        if not dry_run:
            pbx_path.write_text(new_pbx, encoding="utf-8")
        print(f"[+] 已更新 iOS PRODUCT_BUNDLE_IDENTIFIER = {bundle_id} (共 {count} 处)")


def patch_windows_metadata(
    repo_root: Path,
    app_name: str | None,
    dry_run: bool,
) -> None:
    if not app_name:
        return
    rc_path = repo_root / "flutter" / "windows" / "runner" / "Runner.rc"
    rc_text = rc_path.read_text(encoding="utf-8")
    escaped_name = app_name.strip().replace('"', "")
    rc_text = replace_once(
        rc_text,
        r'VALUE "FileDescription",\s*"[^"]*"',
        f'VALUE "FileDescription", "{escaped_name} Remote Desktop"',
        "Runner.rc:FileDescription",
    )
    rc_text = replace_once(
        rc_text,
        r'VALUE "ProductName",\s*"[^"]*"',
        f'VALUE "ProductName", "{escaped_name}"',
        "Runner.rc:ProductName",
    )
    if not dry_run:
        rc_path.write_text(rc_text, encoding="utf-8")
    print(f"[+] 已更新 Windows Runner.rc 产品名称 = {escaped_name}")


def main() -> int:
    parser = argparse.ArgumentParser(description="RustDesk Flutter 客户端源码定制脚本")
    parser.add_argument(
        "--server",
        default=os.environ.get("RENDEZVOUS_SERVER", "").strip(),
        help="中转服务器 IP 或域名（多个用英文逗号分隔），也可通过环境变量 RENDEZVOUS_SERVER 传入",
    )
    parser.add_argument(
        "--key",
        default=os.environ.get("RS_PUB_KEY", "").strip(),
        help="服务器 id_ed25519.pub 公钥内容，也可通过环境变量 RS_PUB_KEY 传入",
    )
    parser.add_argument(
        "--app-name",
        default=os.environ.get("APP_NAME", "").strip(),
        help="可选：自定义应用名称（默认保持 RustDesk）",
    )
    parser.add_argument(
        "--ios-bundle-id",
        default=os.environ.get("IOS_BUNDLE_ID", "").strip(),
        help="可选：自定义 iOS Bundle Identifier（例如 com.yourname.remote，个人签装真机必填）",
    )
    parser.add_argument(
        "--force-relay",
        action="store_true",
        default=os.environ.get("FORCE_ALWAYS_RELAY", "").strip().upper() in ("1", "Y", "TRUE", "YES"),
        help="可选：客户端默认开启强制走服务器中转",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="仅验证源码正则匹配，不实际写入文件",
    )

    args = parser.parse_args()
    repo_root = resolve_repo_root()
    print(f"[*] RustDesk 源码目录: {repo_root}")

    servers = [s.strip() for s in args.server.split(",") if s.strip()] if args.server else []

    if not any([servers, args.key, args.app_name, args.ios_bundle_id, args.force_relay]):
        print("[!] 未传入任何定制参数（--server / --key / --app-name / --ios-bundle-id / --force-relay），跳过修改。")
        return 0

    patch_config_rs(
        repo_root=repo_root,
        servers=servers,
        pub_key=args.key,
        app_name=args.app_name or None,
        force_relay=args.force_relay,
        dry_run=args.dry_run,
    )
    patch_ios_metadata(
        repo_root=repo_root,
        app_name=args.app_name or None,
        bundle_id=args.ios_bundle_id or None,
        dry_run=args.dry_run,
    )
    patch_windows_metadata(
        repo_root=repo_root,
        app_name=args.app_name or None,
        dry_run=args.dry_run,
    )

    mode = "预检通过 (dry-run 未改写文件)" if args.dry_run else "源码定制完成！"
    print(f"[✓] {mode}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
