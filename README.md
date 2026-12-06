# VPSToolBox

一个面向 **Debian / Ubuntu** 的轻量级一体化 VPS 运维、网络测速与安全加固工具箱。

## 快速使用

### 一键安装（推荐）

```bash
curl -fsSL https://raw.githubusercontent.com/retort-hubbub/VPSToolBox/main/install.sh | sudo bash
```

安装完成后，在任意目录输入以下命令即可启动或快捷调用：

```bash
vtb              # 打开交互式主菜单（或使用 vpstoolbox）
vtb --sysinfo    # 仅打印本地系统状态面板
vtb --version    # 查看版本
vtb --uninstall  # 一键卸载（不影响已部署的系统服务）
```

> 也可以直接克隆仓库运行：`git clone https://github.com/retort-hubbub/VPSToolBox.git && cd VPSToolBox && sudo bash install.sh`

---

## 核心特性

- **开箱即用，全功能模块化**：涵盖系统调优、SSH 加固、防火墙与 Fail2ban、网络测速、IP 体检、性能基准、常用工具与 Docker 全生命周期管理，并提供可逐项勾选的交互式初始化向导。
- **零不安全第三方依赖**：所有脚本与规则库均内嵌于本仓库，绝不通过第三方短链或匿名代理 `curl | bash` 执行未知代码；全网请求强制 `HTTPS (TLS 1.2+)`，GitHub 二进制包（Starship / NextTrace）强制校验固定 `SHA256`，Docker APT 仓库强制核对官方 GPG 指纹。
- **隐私优先，默认零上报**：主菜单系统面板 100% 本地离线采集；带宽测速、性能压测与 IP 质量检测结果仅在本地展示，不上传至任何公网报告网站或统计接口；可能涉及服务商条款的检测项（如 25 端口、流媒体探测）默认关闭且需显式确认。
- **防误操作与防锁死**：TCP 调优提供「保守」与「激进」双策略并支持一键回滚；SSH 改端口与禁密码前自动检测 `authorized_keys`、`sshd -t` 与 `ssh.socket`，失败自动回滚；Fail2ban 自动同步真实 SSH 端口；Docker 清理分级隔离防止误删数据卷。
- **纯开源工具链**：基于官方 APT 的 `sysbench`、`fio`、`iperf3`、`mtr-tiny` 与 `curl` HTTPS 测速构建，组件轻量透明、源码公开。

---

## 支持功能

### 1. 系统安全与运维管理
- **系统更新**：一键 `apt update && upgrade` 预览可升级包并提示内核重启需求。
- **安全系统清理**：清理 APT 缓存、可控保留时长的 `journald` 日志与临时文件（保留系统审计与用户日志）。
- **TCP 调优（双策略 + 回滚）**：
  - **保守/均衡**：按物理内存分档自适应缓冲与连接追踪上限，保留内核 `tcp_mem` 自动管理，低 OOM 风险。
  - **激进/高吞吐**：针对高 BDP 跨境链路与 BBR 优化（16MB–64MB 缓冲、按物理内存比例动态计算 `tcp_mem`、`tcp_notsent_lowat = 16384` 等）。
  - 支持查看实时内核参数与一键回滚。
- **BBR 管理**：一键开启 `fq + bbr` 或恢复 `cubic`。
- **时区与 SWAP**：常用时区切换与自定义校验；支持 Btrfs 与空间余量保护的安全 `/swapfile` 增删。
- **SSH 安全加固**：采用 `01-vtb-hardening.conf` 优先覆盖云镜像默认配置，支持改端口（自动适配 `ssh.socket` 与防火墙）、导入本地公钥（或 `/dev/shm` 内存临时生成后擦除私钥）、禁用密码登录及配置回滚。
- **Fail2ban 与 UFW 防火墙**：Fail2ban 自动绑定实际 SSH 端口与 `nftables-multiport`/`ufw`（支持 IPv6）；UFW 启用前自动先放行 SSH 端口。

### 2. 性能与网络测试
- **IP 质量综合体检**：结合 RIPE RIR、IPinfo、ProxyCheck、IPwhois、DB-IP 与 Scamalytics 判定原生/广播 IP 与欺诈风险，展示 VPN/Proxy/Tor/Hosting 风险矩阵，并发查询 30 个 DNSBL 黑名单，并测试 ChatGPT/OpenAI、Claude、Gemini、Google 搜索、Netflix、YouTube、Disney+、TikTok、Prime Video、Spotify、Reddit 等全平台解锁状态。
- **网络质量综合体检**：通过 RIPE Stat 与 PeeringDB 分析 BGP 前缀、RPKI、IX 接入数、Tier-1 与中资骨干上游互联，测试全球核心节点 TCP 延迟与抖动、北上广三网回程线路以及多区域 HTTPS 单线程下载速率。
- **三网回程线路测试**：自动识别电信 CN2 GIA/GT/CTGNet/163、联通 9929/4837、移动 CMIN2/CMI 线路（支持快速 MTR 9 节点汇总表或校验版 NextTrace 可视化）。
- **跨境带宽与加密基准**：多区域 HTTPS 单线程测速与多节点 `iperf3`（支持单/多线程）；`sysbench` + 4 块大小（4K/64K/512K/1M）`fio` + `AES-256-GCM` / `ChaCha20-Poly1305` 代理加密吞吐测试；一键代理综合体检。
- **72 列可视化报告与防误触存档**：所有测试报告统一采用 72 列终端视觉排版，结束后自动同时归档纯文本 (`.txt`) 与彩色版 (`.ans`) 至本地报告目录，退出需明确输入 `q`/`0` 防止误触丢结果，并可在菜单 `10. 查看历史测试报告` 中随时翻阅与清理。

### 3. 常用开源工具安装
- 一键或单独从官方 APT 安装 `curl`、`wget`、`nano`、`unzip`、`tar`、`tmux`、`iftop`、`btop`、`gdu`、`fzf`、`jq`、`mtr-tiny`、`git`。
- `zsh + Starship` 终端美化（从 GitHub Releases 下载并校验官方 `SHA256`）。

### 4. Docker 管理
- **安装 Docker CE**：支持官方源及清华/阿里镜像站，统一强制校验 Docker 官方 GPG 指纹后写入 `signed-by` 源并生成默认日志轮转配置。
- **状态与分级清理**：查看版本、容器、镜像、卷与网络；清理分为悬空缓存、无用容器/镜像、高危数据卷（需输入确认短语）三档。
- **镜像源与 IPv6 管理**：基于 `jq` 原子更新 `/etc/docker/daemon.json`，仅允许 HTTPS 镜像源；IPv6 自动生成随机 RFC 4193 私有 ULA 网段。
- **安全卸载**：卸载引擎与源配置，数据目录需二次确认才移除。

### 9. 交互式初始化向导
- 以可勾选清单形式串联更新、BBR、TCP 调优（可选保守/激进/跳过）、时区、SWAP、常用工具、SSH 加固、UFW+Fail2ban 及 Docker 安装，高影响操作默认不勾选，所见即所得。

---

## 支持系统与目录结构

- **支持系统**：Debian 11 / 12 / 13、Ubuntu 20.04 / 22.04 / 24.04（需具备 `root` / `sudo` 权限）。
- **核心文件**：`install.sh`（安全安装器）、`vtb.sh`（主入口）、`lib/`（公共库与离线面板）、`modules/`（运维/测速/工具/Docker/向导模块）、`vendor/`（固定校验和、静态 DNSBL 列表、本地 IP 审计与基准脚本）。

## 许可证

[MIT License](LICENSE)
