# 米家设备接入 Apple「家庭」

MenuBarMijia 的 Python HomeKit 后台。支持灯具、继电器、插座、温湿度计、点按开关和中央空调温控。每个配件使用明确的 MIoT 属性配置，可组合局域网和米家云。后台由当前用户的 launchd 托管，MenuBarMijia 通过本机命令行管理接口连接。

## macOS 安装

在 MenuBarMijia 仓库的 `bridge/` 目录执行以下命令。需要 Python 3.11 或更新版本。先运行 `python3 --version`，若版本较旧，改用已安装的新版 Python 路径执行下方命令。

已经安装过独立版桥接的 Mac 可直接使用同一用户升级。安装器沿用 LaunchAgent 标签和安装位置，保留配件映射、米家会话、设备 token、配对数据和启停状态。

```bash
python3 scripts/install_macos.py --upgrade
```

首次安装时，在仓库外的私有目录准备 `config.toml` 和 `tokens.env`。`tokens.env` 每行写一个 `变量名=设备 token`。仅使用米家云时，该文件可为空。若桥接使用自己的米家授权，可另行提供 `cloud-session.json`。将示例 IPv4 换成 Mac 的局域网地址。

```bash
python3 scripts/install_macos.py /path/to/device-config --address 192.0.2.20
```

登录 macOS 后 launchd 启动桥接后台。配置和配对状态位于 `~/Library/Application Support/MiHomeKitBridge/`；日志位于 `~/Library/Logs/MiHomeKitBridge/`。在 **MenuBarMijia → 设置 → 桥接** 中查看日志、发现米家设备、编辑配件映射，以及显示当前桥的二维码。用 iPhone 或 iPad 的「家庭」添加配件。跨机器搬迁时请保留原桥的状态目录和各配件的 `aid`。

### 使用 MenuBarMijia 的米家授权

在 MenuBarMijia 的连接设置中扫码登录米家。确认登录区服与桥接 `config.toml` 的 `[cloud].region` 一致，再到「设置 → 桥接 → 运行与日志」点「使用主程序授权」。主程序自动续期或重新扫码后，后台会在下一次云请求时使用新会话。退出主程序后，桥仍可使用已同步且有效的会话。

升级桥接和主程序后，使用主程序授权的桥接若连续两次读取属性收到不含有效 `Upgrade` 头的 HTTP 426，会在安装目录原子写入私有文件 `app-cloud-426`，仅包含本次共享的随机编号。主程序只接受两分钟内且与当前共享会话匹配的提示。即使锁屏暂停常规轮询，主程序也会单独刷新一次，独立确认错误后按原有规则尝试续期。桥接通知和主程序核实各自限频为每五分钟最多一次，失败的控制指令不会重放。此功能需要主程序运行、使用米家云且有续期凭据，不能唤醒已睡眠的 Mac。可在授权诊断中查看核实记录。

主程序的会话保存在钥匙串。开启共享后，主程序把桥需要的服务凭据另存到安装目录权限为 `600` 的 `app-cloud-session.json`。退出米家账号会清除其中的服务凭据。切换账号或区服后，需要再次确认共享。

## 模拟测试

模拟配置用于开发测试。在 `bridge/` 目录中运行以下命令可创建一个临时演示桥。

```bash
python3 -m venv .venv
. .venv/bin/activate
python -m pip install -r requirements.txt
python -m mi_bridge -c config.mock.toml run
```

也可直接运行 `python -m unittest discover -s tests -v`，测试使用模拟设备和临时目录。

## 用独立米家授权验证蓝牙灯

1. 从 `config.devices.example.toml` 复制出 `config.local.toml`。填写米家 App 使用的区服。先保留范例里的设备为注释状态。
2. 用自己的小米账号获取扫码会话。这一步借用 Homebridge Miot 的 CLI，需要 Node.js 22 或 24。桥本身由 Python 运行。
3. 查找灯具的 `did` 和 `model`。按实际型号的 [MIoT Spec](https://home.miot-spec.com/) 确认开关的 `siid` 和 `piid`。取消第一条设备的注释，填入这些值。面板每一路使用同一个设备 `did` 和各自的属性编号及配件 `aid`。
4. 先用只读探测确认开关状态；打开或关闭米家 App 里的灯，再探测一次。两个结果一致后启动桥配对，并测试从 Apple「家庭」控制以及从米家 App 改变状态。

```bash
cp config.devices.example.toml config.local.toml
umask 077
npx --yes --package=homebridge-miot@2.3.0 miot cloud login --qr
npx --yes --package=homebridge-miot@2.3.0 miot cloud session
```

第二条 `npx` 命令会打印会话文件的路径。用实际路径替换下面的示意路径。会话过期时重新扫码并本地替换文件，桥会在下次请求时重新读取。会话文件等同于账号凭据，只放在本机，权限设为 `600`。

```bash
install -m 600 "/扫码工具实际打印的目录/micloud.json" ./cloud-session.json
python -m mi_bridge -c config.local.toml discover
python -m mi_bridge -c config.local.toml probe 2
python -m mi_bridge -c config.local.toml run
```

`discover` 打印设备名、型号、设备 ID 等识别字段。蓝牙或 Mesh 子设备是否列出，取决于米家账号、区服、网关以及接口的设备权限。如果灯没有出现或设备返回属性不支持，需要按实际网关和型号再核对兼容性。

## 接入中央空调

如果 Wi-Fi 模块支持局域网 MIoT，在 `config.local.toml` 启用并填写空调示例。请核对实际模块或室内机的开关、模式、室温和目标温度属性，按型号填写 `mode_values` 和温度步进。以 Bash 为例：

```bash
read -rs -p '空调设备 token：' MI_AC_TOKEN
export MI_AC_TOKEN
printf '\n'
python -m mi_bridge -c config.local.toml probe 4
python -m mi_bridge -c config.local.toml run
```

米家若为每台室内机提供独立的设备 ID 或属性组，为每台创建不同的 `aid`。配置 `activity` 和 `activity_values` 可同步实测制冷、制热和待机。设备只提供设定模式时，当前运行状态在开机期间标为不可读。桥接受的空调模式是设备提供且已配置的制冷、制热和自动。

## 设备兼容性

- 米家端的外部变化通过轮询同步。HomeKit 提交指令后，桥排队执行并回读实际状态。网络或设备故障时，相应属性会报告不可用。
- 米家云灯和普通云开关的开关、亮度、色温写入若未获确认（包括 `-704042011`）或请求超时，桥不会重发写入，而是在原有有界延迟窗口内只读回读目标：匹配即停止，最终不匹配时按实际回读状态更新并回报。明确的鉴权或云协议失败不进入重复回读。
- 这些云控制会输出中文 INFO 日志，记录接收时间、设备显示名、局部序号、属性与目标、排队/写请求/回读/总计毫秒、回读次数，以及回读确认、不一致、失败、被新指令取代等结果；云写未确认但回读已匹配会单独标明。日志不包含设备 DID、token、IP 或原始响应，普通轮询不输出该日志。
- 示例属性编号和枚举值用于展示配置，部署前请按实际型号或只读探测结果填写。

本地协议驱动的来源和许可证见 [vendor/README.md](vendor/README.md)。
