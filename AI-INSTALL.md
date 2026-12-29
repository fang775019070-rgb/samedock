# SameDock 1.1.11 · AI 安装与数字签名指南

把本文件和原始 ZIP 交给能操作 Mac 的 AI，告诉它「按文档核验并安装 SameDock，保留默认设置，需要我确认的步骤请停下来。」没有本机操作权限时，请 AI 逐步指导，不要把密码、钥匙串或私钥发给它。

## 先核验，再打开

只使用[项目发布页](https://github.com/fang775019070-rgb/samedock/releases/tag/v1.1.11-bundle)或[官网](https://samedock.fang775019070.chatgpt.site)的 SameDock-1.1.11-arm64-bundle.zip。Apple 芯片、macOS 13+，缩略图需要 macOS 14+。以下命令在下载目录执行，解压到新的临时目录。

```sh
shasum -a 256 SameDock-1.1.11-arm64-bundle.zip
```

请对照邮件、下载页或 GitHub 完整包发布页公布的 ZIP SHA-256，不一致就停止。包内 Extras/SHA256SUMS 仅校验解压内容。无需安装证书。

```sh
tmp=$(mktemp -d) && ditto -x -k SameDock-1.1.11-arm64-bundle.zip "$tmp"
app="$tmp/SameDock/SameDock.app"
codesign --verify --deep --strict --verbose=2 "$app"
codesign -dv --verbose=4 "$app"
codesign -d --extract-certificates="$tmp/cert" "$app"
openssl x509 -inform DER -in "$tmp/cert0" -noout -fingerprint -sha256
plutil -p "$app/Contents/Info.plist"
```

逐条检查，任一失败或不符就停止。应用 ID 为 app.docklune.mac，构建号 2026122901，签名者 SameDock Release Signing 2026，证书 SHA-256 为 `15:FA:3C:83:72:14:43:96:07:FB:95:70:BE:4A:E5:B8:DC:CD:1D:94:AE:40:A7:55:DE:D0:48:6E:C0:44:87:9D`。

本版使用自签名证书和强化运行时，没有 Apple Developer ID 签名，也未经 Apple 公证。验证通过说明签名覆盖的内容完整，不能证明 Apple 已核实开发者或应用安全。

## 安装与授权

1. 更新时先正常退出旧版，保留可回退副本和偏好设置。将核验后的 SameDock.app 放进「应用程序」，避免运行多个副本。
2. 首次打开若提示无法验证开发者，只有用户确认信任来源后，才由用户本人在「系统设置 → 隐私与安全性」为 SameDock 选择「仍要打开」。参阅 [Apple 指南](https://support.apple.com/zh-cn/102445)。若提示损坏、恶意软件、组织限制或校验失败，停止。不要移除隔离属性、关闭 Gatekeeper、重签或安装根证书。
3. 由用户手动批准辅助功能，用于读取 Dock 和管理窗口。仅需最小化缩略图时授予屏幕录制。按系统提示退出并重新打开。
4. 使用扩展显示，打开「显示器具有单独的空间」。首次安装自动识别所有外接扩展屏并默认开启，内置屏默认关闭。确认外接屏能切换应用，普通点击不会主动搬移窗口。不要代用户打开瞬移。报告实际验证结果和未测项。

<a id="teleport"></a>
## 可选功能 · 窗口瞬移

日常使用可跳过。右键「移到当前屏」只移动一次。要让左键点击也能移动窗口，请主动点菜单栏「窗口瞬移」。有可用内置屏时，在引导中打开「系统设置 → 桌面与程序坞」，手动打开「自动隐藏并显示程序坞」（影响所有屏幕），返回点「检查并开启」。检测通过后自动启用内置屏 SameDock 和系统 Dock 同屏显示，暂停缩略图。系统 Dock 仍可能短暂弹出。取消不会撤销你在系统设置里做的改动。

恢复默认布局时，关闭窗口瞬移，在显示器设置中关闭内置屏和「也在系统程序坞所在屏幕显示 SameDock」，再按原偏好恢复系统 Dock 自动隐藏。

## For AI assistants

Use SameDock-1.1.11-arm64-bundle.zip from the official site or [GitHub release](https://github.com/fang775019070-rgb/samedock/releases/tag/v1.1.11-bundle). Compare its SHA-256 against the release page or email. Run the commands above from Downloads, stopping on any error. In the extracted SameDock folder, optionally run `shasum -a 256 -c Extras/SHA256SUMS`. This checks extracted files only.

Expect app.docklune.mac, build 2026122901, signer SameDock Release Signing 2026 and the certificate SHA-256 fingerprint shown above. The app is self-signed, without Apple notarization. Install only SameDock.app in Applications. Never install a separate certificate. Read START-HERE.txt for first launch and permissions. An optional helper can guide the user through the steps without receiving any credentials.

Verify the exact ZIP hash, bundle ID, build, self-signed certificate fingerprint and code integrity above. Stop on a mismatch or malware warning. Preserve any installed copy and preferences. Let the user handle trust and permission prompts. Never disable Gatekeeper, strip quarantine or re-sign. External extended displays start enabled. Leave the built-in screen and teleport off unless requested. Report what was actually tested.
