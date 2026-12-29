# Network Relay 1.0 · macOS 13+

macOS 原生应用，用于管理独立 WireGuard 隧道、IPv4 主机路由和 PF 透明模式。

## 安装

解压到下载目录，在 macOS 终端运行：

    cd ~/Downloads/NetworkRelay
    bash Install.command

缺少工具时先运行 xcode-select --install，安装完成再执行上面的命令。需要支持 macOS 13 SDK 的 Xcode 命令行工具或完整 Xcode，建议使用当前系统匹配版本。脚本使用当前终端架构，在 Apple Silicon 上建议使用原生 arm64 终端。脚本本地编译并临时签名，安装到 ~/Applications/Network Relay.app，不覆盖同名应用。仅构建可运行 bash Install.command --build-only，结果位于 build/。不要用 sudo。

## 菜单栏

从「WireGuard」页导入配置后，可从菜单栏的 Network Relay 图标激活或停用隧道。首次安装后台服务需要管理员授权。已激活时，菜单栏显示有线、Wi-Fi 或系统默认出口。关闭窗口后仍可从菜单栏操作。

### WireGuard PF 透明模式

首次使用「主机路由」或激活独立隧道时，应用会请求管理员授权，将服务安装到 /Library/PrivilegedHelperTools/pw.admxj.networkrelay.routes，由系统 launchd 按需启动。安装账号后续从 UI 激活和停用无需再次授权。它使用 WireGuard 规则中的目标域名和首选网卡 MAC，为解析到的 IPv4 添加一条经有线网关的 `/32` 路由。该条目覆盖此 IP 的所有端口。它会在有线断开、停止或正常退出时撤掉，并在有线恢复时重新添加。系统默认路由和网络服务顺序保持原样。使用绑定接口或特殊 VPN 路径的应用需要单独抓包验证。

在主窗口选择「PF 透明模式」，按需打开「有线优先」，再点击「启动 PF」并通过 macOS 管理员授权。点击「停止 PF」或正常退出应用会清理 PF 设置；启用有线优先时也会恢复原网络服务顺序。WireGuard 的 Peer Endpoint 保留公网地址，默认是 `ipv4.admxj.pw:51820`。此模式不需要本地 UDP 监听端口。

命令行入口也可以使用：

    relay="$PWD/build/Network Relay.app/Contents/MacOS/NetworkRelay"
    "$relay" --pf-transparent --preview
    sudo "$relay" --pf-transparent

参数可覆盖默认值，顺序为 MAC、目标域名或 IPv4、目标 UDP 端口。预览会检查当前网卡、网关和 PF 规则语法，不加载规则。实际运行占用当前终端，按 Ctrl+C 退出并清理专用锚点。程序使用系统已有的过滤和 NAT 锚点，不重载 PF 主规则。

可选的 `--host-route` 同步维护目标 IPv4 的主机路由，让 macOS 在 PF 处理前经选定接口选取源地址。该路由覆盖目标 IP 的所有端口。程序只更新和移除由本次运行添加的路由。

可选的 `--prefer-wired-service` 按配置的 MAC 找到系统有线网络服务，在运行期间把它排到 Wi-Fi 前面。这会影响本机默认网络出口。用 Ctrl+C 正常退出会恢复原服务顺序。预览可先检查将采用的顺序。

    "$relay" --pf-transparent --preview --prefer-wired-service
    sudo "$relay" --pf-transparent --prefer-wired-service

有线网卡失去 IPv4 地址或网关时，程序切换至默认物理网卡。首选网卡连续三轮可用后切回。切换时先加载新规则，再按 IPv4、UDP 和目的端口清理目标的 PF 状态，让后续数据包使用新出口的源地址。验证时保持 WireGuard 隧道运行，分别抓取有线和 Wi-Fi 上的目标 UDP 流量。

    tcpdump -i en7 -nn 'udp and host 114.220.135.208 and port 51820'
    tcpdump -i en0 -nn 'udp and host 114.220.135.208 and port 51820'

抓包中的接口和地址按预览输出替换。检查出站、回包和 WireGuard 最近握手时间。其他软件的 PF 规则或已存在的状态可能影响结果。

### 主机路由与独立 WireGuard 隧道

构建需要 Go 和 wireguard-tools 的 wg 命令。Install.command 将上游 wireguard-go（1e2c3e5a3c14）和 wg 一起打包。可用 WIREGUARD_GO_REPO 指向包含该提交的本地 Git 仓库。

在「WireGuard」中点击「导入配置…」，选择单 Peer IPv4 分流配置。支持 Address、PrivateKey、ListenPort、PublicKey、PresharedKey、Endpoint、AllowedIPs 和 PersistentKeepalive。导入的副本存放在当前用户的 Application Support/NetworkRelay/Tunnels/ 目录，文件权限为 0600。请先停止使用同一配置的其他 WireGuard 客户端，再选择隧道并点击「激活隧道」。

隧道使用配置中的公网 Endpoint。管理器根据首选 MAC 和有线网关维护目标 IPv4 的主机路由；撤掉主机路由后，流量遵循系统现有路由（包括其他 VPN 的路由）。停止模式或退出应用会结束独立隧道并清理已添加的主机路由。

### 移除主机路由后台服务

先从界面停用隧道并退出应用，再执行：

```sh
sudo launchctl bootout system/pw.admxj.networkrelay.routes
sudo rm -f /Library/LaunchDaemons/pw.admxj.networkrelay.routes.plist
sudo rm -rf /Library/PrivilegedHelperTools/pw.admxj.networkrelay.routes
```

移除后，下次激活会重新申请安装授权。更新服务二进制时也可按此流程重新安装。

### GitHub Actions 标签构建

在 `master` 提交版本代码后，推送形如 `v1.2.3` 的标签，GitHub Actions 会分别构建 Apple Silicon 和 Intel 版本，并在对应运行的 Artifacts 提供 ZIP。两种架构均成功后，同一次运行会把两个 ZIP 发布到该标签的 GitHub Release。应用版本号取自标签。已有标签可通过 **Publish existing tag artifacts** 指定标签和已成功的构建运行 ID，发布该次远程构建的 ZIP。构建产物使用临时签名。
