[English](README.md) | 简体中文

# MenuBarMijia

MenuBarMijia 是由 Phowx 维护的自用桌面智能家居控制面板。你可以从 macOS 菜单栏或 Windows 11 托盘打开面板，控制米家或自己部署的 Home Assistant 设备。

<img src="docs/assets/personal/panel.png" width="376" alt="macOS 面板上的房间和设备卡片，截图使用示例数据">

## 日常使用

- 按房间查看设备，将常用设备加入收藏，支持按名称、拼音或拼音首字母搜索。
- 通过卡片控制灯光、插座、风扇、空调等设备。具体操作取决于设备型号和连接方式。
- Home Assistant 的多路开关可以分卡片单独控制。普通开关默认显示为灯，布局编辑时可以为每个通道选择类型和图标。
- 面板支持拖拽缩放，并记住上次尺寸。macOS 默认按 `⌥M` 呼出，Windows 默认按 `Alt+M` 呼出，两端都可自定义。

## 连接设备

在设置中选择「米家云」或「Home Assistant」。面板每次使用一种连接。

- **米家云**通过米家 App 扫码登录，需要联网。两端保存了续期凭据的会话到期后会自动尝试续期。缺少续期凭据或小米拒绝续期时，可以在面板内重新扫码。续期凭据保存在 macOS 钥匙串或 Windows 凭据管理器中。
- **Home Assistant**使用自己的服务器地址和长期访问令牌连接。

## 本地构建

### macOS

支持 macOS 14 及以上。使用完整 Xcode 可构建同时支持 Apple Silicon 和 Intel 的应用，并生成系统快捷指令所需的元数据。

```bash
bash scripts/check.sh
bash scripts/build_app.sh
```

脚本会在仓库目录生成 `MenuBarMijia.app`。如果应用已在运行，脚本会重启它。若当前命令行工具指向 Command Line Tools，可在执行每条命令时加上 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`。

### Windows

支持 Windows 11 x64。工具链、测试和安装包构建命令见 [Windows 构建说明](windows/README.md#本地构建)。

需要更新时，从本仓库重新构建并替换本机应用。

## Apple「家庭」桥接

可选的 [HomeKit Bridge](bridge/README.md) 在 macOS 上运行，可将兼容的米家设备接入 Apple「家庭」。在「设置 → 桥接」启用共享后，桥接可以复用主程序的米家授权。主程序自动续期或重新扫码后，桥接会在下一次云请求时使用新会话。

## 许可证与致谢

项目采用 [MIT 许可证](LICENSE)。代码源自 jryang1997（一群小羊说）的 MenuBarMijia，由 Phowx 维护此仓库。随附的第三方代码保留各自的许可声明，包括[桥接驱动](bridge/vendor/README.md)和 [Windows GrokBall 资源](windows/src/vendor/grok-ball/LICENSE)。
