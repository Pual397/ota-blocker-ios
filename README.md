# OTA Blocker

[中文](#中文说明) | [English](#english)

---

## 中文说明

适用于 **TrollStore（巨魔）** 及 **越狱环境（含 RootHide / Dopamine / palera1n）** 的轻量级 iOS 系统更新管理工具。

### 主要功能

- **禁止系统更新**：强杀系统更新相关守护进程（`softwareupdateservicesd`、`softwareupdated`、`com.apple.MobileSoftwareUpdate.CleanupPreparePathService`、`Preferences`），重建 `/var/MobileSoftwareUpdate/MobileAsset/AssetsV2/` 目录，设置权限 `0777` 与属主 `mobile:mobile`，并施加 `SF_IMMUTABLE`（`schg/schange/simmutable`）系统不可变锁。
- **恢复系统更新**：递归清除 `/var/MobileSoftwareUpdate/MobileAsset/` 目录下的 `SF_IMMUTABLE` 不可变标志，恢复正常 OTA 更新能力。
- **清除已查询的系统更新信息**（导航栏左上角图标，点击确认后执行）：
  - 清除「设置 → 通用 → 软件更新」已查询到的新系统缓存与红点提示；
  - 通过 `CoreFollowUp.framework` 精准移除设置首页 iCloud 下方的“更新到 iOS xxx”横幅（`com.apple.SoftwareUpdateServices.followup`），不影响其他 iCloud / Apple ID 提示；
  - 自动保持「自动下载」「自动安装」「安全响应与系统文件」全部处于关闭状态；
  - 若清理前已处于禁止更新状态，清理后自动保留 `AssetsV2` 锁定状态。
- **更新服务器连通性检测**：启动或刷新时自动检测设备对 `mesu.apple.com` 与 `gdmf.apple.com` 的连通性（兼容当前 VPN / 代理 / DNS / `/etc/hosts`），默认折叠显示结论，点击提示行可展开查看各域名状态。
- **执行日志一键复制**：实时显示完整执行日志，支持点击「复制」按钮一键复制到剪贴板。

### 运行要求

- iOS 14.0 及以上（`arm64`）
- **必须通过 TrollStore 或越狱环境安装**（普通企业/个人签名证书无法授予所需的 `root` 提权、无沙盒与 `CoreFollowUp` 权限）

---

## English

A lightweight iOS OTA update management utility for **TrollStore** and **jailbroken environments (including RootHide / Dopamine / palera1n)**.

### Features

- **Disable OTA Updates**: Terminates OTA update daemons (`softwareupdateservicesd`, `softwareupdated`, `com.apple.MobileSoftwareUpdate.CleanupPreparePathService`, `Preferences`), resets `/var/MobileSoftwareUpdate/MobileAsset/AssetsV2/`, sets mode `0777` and owner `mobile:mobile`, and applies the `SF_IMMUTABLE` (`schg/schange/simmutable`) flag.
- **Restore OTA Updates**: Recursively clears `SF_IMMUTABLE` flags under `/var/MobileSoftwareUpdate/MobileAsset/` to restore normal OTA updates.
- **Clear Discovered Update Info** (top-left navigation bar icon with confirmation dialog):
  - Clears cached OTA update descriptors and Settings badge keys;
  - Precisely removes the Settings home page "Update to iOS xxx" banner (`com.apple.SoftwareUpdateServices.followup`) via `CoreFollowUp.framework` without affecting other iCloud / Apple ID follow-up items;
  - Explicitly keeps Automatic Downloads, Automatic Installs, and Security Responses & System Files set to OFF;
  - Automatically preserves the `AssetsV2` `SF_IMMUTABLE` lock state if updates were already disabled.
- **Update Server Connectivity Check**: Checks reachability to `mesu.apple.com` and `gdmf.apple.com` (respecting active VPN, proxy, DNS, and `/etc/hosts` rules). Details are collapsed by default and can be toggled by tapping the summary line.
- **One-Tap Log Copy**: Displays full execution logs with a one-tap Copy button.

### Requirements

- iOS 14.0+ (`arm64`)
- **TrollStore or jailbreak environment required** (standard signing certificates cannot grant the required root persona, unsandboxed, and `CoreFollowUp` entitlements).
