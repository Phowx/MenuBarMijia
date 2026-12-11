English | [简体中文](README.zh-CN.md)

# MenuBarMijia

MenuBarMijia is a desktop smart home panel maintained by Phowx for personal use. Open it from the macOS menu bar or the Windows 11 system tray to control devices from Xiaomi Home or your own Home Assistant.

<img src="docs/assets/personal/panel.png" width="376" alt="MenuBarMijia on macOS, showing rooms and device cards with sample data">

## What you can do

- Browse devices by room, pin favorites, and search by name, pinyin, or pinyin initials.
- Adjust lights, plugs, fans, AC units, and other supported devices. The controls available depend on the model and connection.
- Assign Home Assistant switch channels their own cards. Generic switches appear as lights by default. In layout editing mode, choose the icon and type for each channel.
- Resize the panel and keep its dimensions between launches. Open it with the default shortcut `Option+M` on macOS or `Alt+M` on Windows. Both shortcuts are customizable.

## Connect your devices

Choose **Xiaomi Cloud** or **Home Assistant** in Settings. The panel uses one connection at a time.

- **Xiaomi Cloud** uses the QR scanner in the Xiaomi Home app and needs an internet connection. On both platforms, the desktop app can renew an expired session when it has a renewal credential. If Xiaomi rejects renewal or the current session lacks that credential, scan again in the panel. Renewal credentials are stored in macOS Keychain or Windows Credential Manager.
- **Home Assistant** connects to your server using its URL and a long-lived access token.

## Build locally

### macOS

Requires macOS 14 or later. Use Xcode to produce a universal app for Apple Silicon and Intel, including Apple Shortcuts support.

```bash
bash scripts/check.sh
bash scripts/build_app.sh
```

The build creates `MenuBarMijia.app` in the repository and restarts it if it was already running. If the command-line tools point to Command Line Tools, prefix each command with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

### Windows

Requires Windows 11 x64. See the [Windows build guide](windows/README.md#本地构建) for the toolchain, tests, and installer command.

Build a fresh copy from this repository when updating either platform.

## Apple Home bridge

The optional [HomeKit Bridge](bridge/README.md) runs on macOS and exposes supported Xiaomi devices to Apple Home. Enable session sharing in Settings → Bridge to let it use the desktop app’s Xiaomi Home session. After the app renews its session or you scan again, the bridge picks up the new service session on its next cloud request.

## License and credits

The project is available under the [MIT License](LICENSE). It builds on the original MenuBarMijia by jryang1997 (一群小羊说). Phowx maintains this repository. Bundled third-party code carries its own notices, including the [bridge driver](bridge/vendor/README.md) and [Windows GrokBall assets](windows/src/vendor/grok-ball/LICENSE).
