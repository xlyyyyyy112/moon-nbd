# MoonNBD

[![持续集成](https://github.com/xlyyyyyy112/moon-nbd/actions/workflows/ci.yml/badge.svg)](https://github.com/xlyyyyyy112/moon-nbd/actions/workflows/ci.yml)

MoonNBD 是用 MoonBit 编写的网络块设备（NBD）客户端与服务端。客户端可以访问远端镜像、读取和修改数据、复制镜像、比较差异及检查数据完整性；服务端可以将内存或本地普通文件作为镜像导出，并与 QEMU 互通。

Mooncakes 已发布版本为 `xlyyyyyy112/moon-nbd@0.1.3`。当前源码的 native 客户端支持要求 TLS 的导出。每条连接按顺序处理请求。同一个内存或文件导出可服务多条连接，文件后端串行化共享请求并在 FLUSH 时刷盘。命令行服务端监听 `127.0.0.1`。

客户端与服务端的能力对应关系、后端差异和暂不支持范围见[功能矩阵](docs/功能矩阵.md)。

## 环境准备

本地复现使用 moonc 1.0.0-rc3（可用 `moon version --all` 核对）。需要 C 编译器，以及 `moonbitlang/async` 依赖。克隆仓库后，在项目根目录执行：

```sh
moon update
moon check --target native --deny-warn
moon test --target native --deny-warn
```

构建命令行程序：

```sh
moon build --target native cmd/nbd
```

## 端到端使用流程

下面以本地文件镜像为例，展示创建镜像、启动服务、查询信息、导出和比对的完整过程。先在 Linux 或 WSL 安装 QEMU 工具，并在仓库根目录打开两个终端。

在终端一创建一个新的 16 MiB 镜像，然后启动只读服务端：

```sh
qemu-img create -f raw demo.raw 16M
moon run --target native cmd/nbd -- serve demo.raw 11091
```

服务端会保持运行并监听本机 `127.0.0.1:11091`。该示例以只读方式导出文件。

在终端二查询导出信息，再将镜像完整导出到一个新文件：

```sh
moon run --target native cmd/nbd -- info 127.0.0.1 11091
moon run --target native cmd/nbd -- export 127.0.0.1 11091 backup.raw
qemu-img compare demo.raw backup.raw
```

`info` 显示镜像大小和能力。导出命令使用独占创建，不会覆盖已有的 `backup.raw`；导出过程中失败时可能留下不完整文件。比对命令成功退出表示两个镜像内容一致。完成后在终端一按 `Ctrl+C` 停止服务端。

也可以把本地镜像导入到远端可写导出，或者校验本地镜像与远端是否一致：

```sh
# 终端一用 --write 启动服务端
moon run --target native cmd/nbd -- serve demo.raw 11091 --write

# 终端二导入一个与导出大小相同的本地镜像
moon run --target native cmd/nbd -- import 127.0.0.1 11091 replacement.raw

# 校验远端镜像和本地文件，数据不同会以失败状态退出
moon run --target native cmd/nbd -- verify 127.0.0.1 11091 replacement.raw
```

导入会按块发送数据，并在服务端支持时执行 FLUSH。中途失败可能已有部分数据写入远端；执行前应确认服务端导出可写且目标数据允许被覆盖。

若确实要允许客户端写入文件镜像，启动时必须明确加上 `--write`：

```sh
moon run --target native cmd/nbd -- serve demo.raw 11091 --write
```

写入、刷盘、TRIM 或写零或扩容请求发送后若连接中断，客户端会报告 `OutcomeUnknown`。服务端可能已经执行该操作，调用方应先检查数据，再决定后续处理，不要盲目重试。

## TLS、扩容与多连接

```sh
moon run --target native cmd/nbd -- serve demo.raw 11091 --write --max-size 33554432 --tls-cert server-cert.pem --tls-key server-key.pem
moon run --target native cmd/nbd -- info 127.0.0.1 11091 --tls-ca ca-cert.pem --tls-name localhost
moon run --target native cmd/nbd -- resize 127.0.0.1 11091 33554432 --tls-ca ca-cert.pem --tls-name localhost
```

客户端用 `--tls` 选择系统信任根，或用 `--tls-ca` 指定该连接的 PEM 信任根。默认核对连接地址对应的证书名，`--tls-name` 可指定预期服务器名。Linux / WSL 上，配置证书的服务端要求 STARTTLS，并使用固定版本 `moonbitlang/async` 的 OpenSSL 入口。

服务端按 NBD 的实验性 RESIZE 扩展处理命令 8。扩容必须显式启用并设置上限，新增区间读回零，原数据保留。发起扩容的客户端收到成功确认后更新容量，其他已经连接的 MoonNBD 客户端需重新连接以获取新边界。扩容回复丢失时，重新查询容量。

在 Linux 或 WSL 安装 `qemu-utils` 和 `openssl`，构建 CLI 后运行 `python3 -B scripts/tls-resize-interop.py`。该脚本验证双方通过 STARTTLS 互读、错误服务器名与明文连接被拒绝、容量变化和跨连接写入可见性。已在 QEMU 8.2.2 上通过。

## 命令行参考

命令均在仓库根目录执行：

```sh
# 列出服务端导出
moon run --target native cmd/nbd -- list 127.0.0.1 10809

# 查询默认导出信息
moon run --target native cmd/nbd -- info 127.0.0.1 10809

# 查看整个镜像的分配状态（需要对端支持 base:allocation）
moon run --target native cmd/nbd -- allocation 127.0.0.1 10809 0 16777216

# 从偏移 0 读取 512 字节到新文件
moon run --target native cmd/nbd -- read 127.0.0.1 10809 0 512 sector.bin

# 完整导出到新文件
moon run --target native cmd/nbd -- export 127.0.0.1 10809 backup.raw

# 根据对端分配信息稀疏导出
moon run --target native cmd/nbd -- export-sparse 127.0.0.1 10809 sparse-backup.raw

# 将同尺寸本地镜像导入可写远端
moon run --target native cmd/nbd -- import 127.0.0.1 10809 image.raw

# 比较本地镜像和远端导出
moon run --target native cmd/nbd -- verify 127.0.0.1 10809 image.raw

# 以只读方式导出本地镜像
moon run --target native cmd/nbd -- serve demo.raw 11091
```

`info`、`read`、两种导出命令、`import` 和 `verify` 可在末尾追加导出名称。`info` 通过 `NBD_OPT_INFO` 查询，不会进入数据传输阶段。服务端可用 `--name NAME` 设置导出名称，默认只读；只有显式指定 `--write` 才允许远端修改底层文件。

`allocation` 命令的参数依次为偏移和长度，输出服务端报告的空洞区段、明确为零的区段及其他状态的字节数和区段数。空洞与零标记可以重叠；“其他状态”只表示服务端没有返回这两种标记，不表示内容一定非零。可在长度后追加导出名称。

稀疏导出要求对端支持 `base:allocation`。它只跳过服务端明确标记为 `ZERO` 的区段；单独标记为 `HOLE` 的区段仍会读取，以免错误地把未知数据变成零。稀疏导出目标同样必须是新文件，源镜像在导出过程中应保持不变。

## MoonBit 库接口

```moonbit nocheck
let disk = @nbd.Client::connect("127.0.0.1", 10809, b"")
let data = disk.read_at(0UL, 512)
disk.disconnect()
```

客户端支持命名导出、导出列表、结构化读取、`base:allocation` 块状态、读写、刷盘、TRIM、写零、缓存提示和主动断开。单次读写最大为 16 MiB；操作默认超时 30 秒，可通过 `timeout_ms` 调整。服务端支持内存和本地普通文件后端。

备份与校验相关接口包括：

- `copy_to_file`：分块完整复制到空文件。
- `copy_from_file`：把同尺寸本地镜像分块写入远端导出，并在支持时刷盘。
- `read_bytes`：读取任意字节边界的小范围数据，自动按服务端最小块要求对齐请求。
- `compare_file`：逐字节比较同尺寸本地镜像与远端指定范围，返回合并后的差异区间。
- `copy_file_ranges` 和 `copy_differences_from_file`：将本地指定区间或差异区间写入远端，写前验证区间计划。
- `copy_sparse_to_file`：根据对端明确报告为零的区段稀疏复制。
- `copy_ranges_to_file`：将指定范围写入同尺寸的本地镜像，并在写入前检查全部范围。
- `copy_differences_to_file`：比较两个稳定的远端镜像，并将差异范围复制到本地镜像。差异会扩展到合法块边界，复制范围可能大于实际变化范围。
- `compare_ranges`：比较两个远端镜像并返回差异区间。
- `allocation_summary`：汇总指定范围内服务端报告的空洞、已知零和其他状态。
- `create_integrity_manifest` 和 `verify_integrity_manifest`：生成及检查分块 CRC32 清单。CRC32 可检测意外损坏，但不提供防篡改保证。
- `RangeSet`：校验、排序和合并范围，并提供并集、交集、差集操作。
- `CachedClient`：为稳定的只读镜像提供容量受限的 LRU 读取缓存。缓存不会并发请求；通过该客户端执行写入、TRIM 和写零时，会清除重叠缓存行。
- `ClientConfig::read_at_retry`：在稳定的只读导出发生传输故障时重连并重试读取，不会重试修改操作。

增量复制要求调用方保证本地镜像确实对应比较所用的基线。操作中途发生 I/O 错误时，目标可能只完成部分更新；该接口不提供原子替换或自动基线验证。文件服务端也要求调用方确保底层文件不会被其他程序并发改写。内存后端的数据在进程退出后丢失。

## 持续集成与本地联调

GitHub Actions 会在推送、拉取请求和手动触发时运行以下流程：更新依赖、检查、构建、测试、格式检查，并运行 QEMU 互操作脚本。CI 工作流位于 `.github/workflows/ci.yml`，状态显示在本页顶部。

在 Linux 或 WSL 安装 `qemu-utils` 后，可在本地逐项运行：

```sh
bash scripts/qemu-interop.sh
bash scripts/qemu-server-interop.sh
bash scripts/qemu-file-server-interop.sh
bash scripts/qemu-export-interop.sh
bash scripts/qemu-large-offset-interop.sh
bash scripts/qemu-sparse-export-interop.sh
```

这些脚本验证客户端连接 QEMU、QEMU 连接内存与文件服务端、完整和稀疏导出的字节一致性，以及 4 GiB 以上偏移。脚本会创建临时镜像并使用本机端口 `11089` 至 `11094`；端口被占用时，请先释放相应端口。

## 许可证

项目使用 Apache-2.0 许可证，网络实现依赖 `moonbitlang/async`。NBD 协议参考[官方规范](https://github.com/NetworkBlockDevice/nbd/blob/master/doc/proto.md)，QEMU 仅作为互操作测试工具。
