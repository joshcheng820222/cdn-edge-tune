# CDN Edge Tune 中文文档

一套面向 **CDN 边缘节点、HTTP/HTTPS 反向代理和轻量源站** 的保守型 Linux TCP 调优工具。

本项目最初用于一组规格差异很大的 GoEdge 节点：从约 400 MB 内存的微型 VPS，到 112 核、125 GB 内存的独立服务器。它不会把同一套激进参数粗暴地应用到所有机器，而是根据实时硬件规格自动选择调优档位。

[English README](README.md)

## 设计原则

很多“一键 TCP 优化”脚本主要面向代理中转服务器，常见做法包括设置超大 socket 缓冲区、全局 MSS Clamp、强制开启 IP 转发，或在不了解网卡队列和 NUMA 拓扑的情况下启用全核 RPS。

这些操作不一定适合 CDN 和反向代理节点。因此，本工具坚持以下原则：

- 参数保守并按机器规格分档
- 写入前保存原始状态
- 配置可审计、可验证、可回滚
- 不下载或替换内核
- 不添加防火墙规则
- 不强制开启 IPv4/IPv6 转发
- 不盲目修改 RPS、RSS、IRQ affinity 或 NUMA 设置
- 不使用“物理内存固定百分比”作为单 socket 缓冲区上限
- 不包含自动更新和常驻后台服务

## 调整内容

工具会根据机器规格调整：

- 内核支持时启用 BBR + `fq`
- 不支持 BBR 时使用 `cubic + fq_codel`
- TCP 监听队列和 SYN backlog
- 网卡接收 backlog
- TCP 及 socket 缓冲区上限
- TCP MTU 探测
- 空闲连接恢复后的慢启动行为
- SYN Cookie
- TIME_WAIT socket 复用
- 本地临时端口范围
- 系统支持 conntrack 时调整连接跟踪表容量
- 登录会话的文件描述符上限

工具**不会**修改：

- iptables、nftables 或云防火墙
- MSS Clamp
- IP forwarding
- 网卡队列数
- RPS/RFS、RSS、IRQ affinity
- GoEdge、Nginx、OpenResty 等应用自身配置
- systemd 服务的 `LimitNOFILE=`

## 自动分档

默认档位根据实时内存和 CPU 数量自动选择：

| 档位 | 典型机器 | 缓冲区上限 | `somaxconn` | Conntrack 上限 |
|---|---|---:|---:|---:|
| `tiny` | 内存小于 700 MB | 8 MiB | 4,096 | 65,536 |
| `small` | 700 MB–4 GB | 16 MiB | 8,192 | 131,072 |
| `medium` | 4–16 GB | 32 MiB | 16,384 | 262,144 |
| `large` | 不少于 16 GB 或 16 核 CPU | 64 MiB | 32,768 | 524,288 |

这里的缓冲区数值是 socket 自动调优可使用的**上限**，并不代表每个连接都会立即占用这么多内存。

## 安装

从 GitHub 下载脚本：

```bash
curl -fsSL \
  https://raw.githubusercontent.com/joshcheng820222/cdn-edge-tune/main/cdn-edge-tune.sh \
  -o /usr/local/sbin/cdn-edge-tune

chmod +x /usr/local/sbin/cdn-edge-tune
```

先查看当前状态：

```bash
cdn-edge-tune status
```

预览即将生成的配置，不做任何修改：

```bash
cdn-edge-tune render
```

确认后应用自动选择的档位：

```bash
cdn-edge-tune apply
```

也可以显式指定档位：

```bash
cdn-edge-tune apply tiny
cdn-edge-tune apply small
cdn-edge-tune apply medium
cdn-edge-tune apply large
```

## 命令说明

### 查看状态

```bash
cdn-edge-tune status
```

输出内容包括：

- 自动识别的档位
- CPU 和内存规格
- 当前拥塞控制算法和队列调度器
- 当前连接队列与缓冲区上限
- MTU 探测状态
- conntrack 使用量和上限
- socket 汇总信息

### 预览配置

```bash
cdn-edge-tune render
cdn-edge-tune render small
```

只把配置打印到终端，不写文件，也不修改运行参数。

### 应用配置

```bash
cdn-edge-tune apply
cdn-edge-tune apply small
```

首次执行时，工具会把原始状态保存到：

```text
/var/lib/cdn-edge-tune/backup/
```

随后写入：

```text
/etc/sysctl.d/99-zz-cdn-edge-tuning.conf
/etc/security/limits.d/99-cdn-edge-tuning.conf
```

`99-zz-` 前缀用于确保该配置在常见的 `99-snell.conf`、`99-bbr.conf` 等旧配置之后加载，避免重启后因文件加载顺序产生不确定结果。

### 验证配置

```bash
cdn-edge-tune verify
cdn-edge-tune verify small
```

验证关键运行参数是否与目标档位一致。验证失败时返回非零退出码，便于接入自动化部署。

### 回滚

```bash
cdn-edge-tune rollback
```

回滚会：

1. 删除本工具管理的配置文件；
2. 恢复这些路径原先存在的文件；
3. 重新加载主机原有的 sysctl 配置栈；
4. 尝试恢复首次应用前记录的运行参数。

如果从未执行过 `apply`，工具会拒绝回滚，避免无依据地猜测系统默认值。

## 推荐部署流程

不要一开始就在所有节点上批量执行。更稳妥的流程是：

1. 在所有节点运行 `status`，保存基线；
2. 使用 `render` 审核自动档位和目标参数；
3. 选择一台非核心边缘节点作为金丝雀；
4. 执行 `apply` 和 `verify`；
5. 检查 HTTP/HTTPS、源站回源、TCP 重传、内存和 SoftIRQ；
6. 观察稳定后再逐台推广；
7. 最后调优核心源站或 CDN 管理节点。

## 文件描述符说明

工具会通过 `/etc/security/limits.d/` 设置登录会话的 `nofile` 上限，但已有进程不会自动获得新限制。

如果 CDN 服务由 systemd 管理，服务单元中的：

```ini
LimitNOFILE=
```

优先级更高。是否修改并重启服务，应在维护窗口中结合实际连接量单独决定。本工具不会擅自重启业务进程。

## 为什么不自动设置 RPS/RFS

RPS 是否有益取决于：

- 物理网卡还是 virtio 虚拟网卡
- RX/TX 队列数量
- 是否已有硬件 RSS
- CPU 数量和 NUMA 拓扑
- IRQ 当前分布
- SoftIRQ 是否真的形成单核瓶颈

在多队列物理网卡上盲目启用全核 RPS，可能增加跨 NUMA 访问和 CPU cache 抖动；在只有一个 CPU 的 VPS 上则完全没有收益。因此，这部分必须先测量，再单独调整。

## 为什么不添加 MSS Clamp

全局 MSS Clamp 会改变所有转发 TCP 流量，而且通常通过防火墙 mangle 表实现。CDN 反向代理并不等同于 NAT 中转服务器。在没有确认 PMTU 黑洞之前，不应该给所有连接添加全局 Clamp 规则。

本工具只启用：

```text
net.ipv4.tcp_mtu_probing = 1
```

它比修改全局防火墙规则更克制，也更容易回滚。

## 兼容性

主要面向：

- Debian 11/12/13
- Ubuntu 20.04 及以上版本
- Linux 5.x / 6.x
- GoEdge、Nginx、OpenResty、Caddy 等反向代理或 CDN 节点

其他发行版只要具备 Bash、`sysctl`、`ss` 和标准 `/etc/sysctl.d/` 机制，通常也可以运行，但建议先使用 `render` 检查。

## 安全说明

脚本运行时：

- 不向外部服务器发送信息
- 不自动下载依赖
- 不创建定时任务
- 不安装 systemd 服务
- 不收集遥测数据
- 不修改 SSH、防火墙和用户账户

所有持久化修改都集中在两个明确的配置文件中，便于审计和删除。

## 许可证

MIT
