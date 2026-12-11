# MenuBarMijia · Windows 自用版

适用于 Windows 11 x64。从任务栏通知区域点击图标，或按默认快捷键 `Alt+M` 呼出面板。首次启动可扫码连接米家云，或在设置里连接 Home Assistant。

- 点顶部搜索图标或按 `Ctrl+F` 展开搜索，按 `Esc` 收起。支持设备名、别名、房间名、拼音和拼音首字母。
- 设备卡片、场景和快捷动作可以直接操作设备。支持的操作完成后可在面板里撤销。
- 拖动左上角可以调整面板宽高。设置里可以恢复默认尺寸。
- 顶部默认显示一个主要温湿度读数，可在设置中指定传感器或关闭显示。
- 设置中的“开机自启”开关控制登录 Windows 后自动在托盘启动。
- 右键设备卡片可选择“隐藏此设备”。在设置的“已隐藏的设备”里可以恢复显示，也可开启“隐藏离线设备”。
- 米家扫码与 Home Assistant 连接继续使用 Windows 凭据管理器。已有 Windows 版安装可沿用原来的账号与布局。
- Home Assistant 多路开关可分卡片独立控制。普通开关默认显示为灯，在布局编辑模式可按通道改为风扇、开关或插座。
- 米家同步失败会保留上次设备。应用运行期间，带续期凭据的米家会话会在到期时自动续期，暂时性故障会重试。续期凭据只写入 Windows 凭据管理器。旧会话缺少续期凭据或小米拒绝续期时，可在面板内点“重新扫码”。

## 本地构建

需要 Node.js、Rust MSVC 工具链、Visual Studio C++ Build Tools、Windows SDK 和 WebView2。

```powershell
npm ci
npm test
npm run build
cargo test --locked --manifest-path src-tauri/Cargo.toml
npm run tauri -- build --bundles nsis -- --locked
```

以上命令在本目录运行。安装包位于 `src-tauri/target/release/bundle/nsis/`。自用版通过重新构建的安装包更新。
