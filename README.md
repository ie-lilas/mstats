![mstats](docs/cover.png)

# mstats

用 Swift 和 Rust 编写的 Apple 芯片 Mac 菜单栏监视器。平时只显示网速，点一下就能查看 CPU、GPU、内存、网络和功耗。

**[下载 mstats 1.1.2](https://github.com/ie-lilas/mstats/releases/download/v1.1.2/mstats-1.1.2-macos-arm64.zip)** · [版本说明与校验值](https://github.com/ie-lilas/mstats/releases/latest) · [从源码构建](docs/guide.md#开发)

支持 macOS 12 及以上版本。解压后将 `mstats.app` 拖到「应用程序」并打开。发布包使用本地签名，未经 Apple 公证。

## 界面预览

<p align="center">
  <img src="docs/cpu.png" width="32%" align="top" alt="CPU 核心负载、频率和温度">
  <img src="docs/memory.png" width="32%" align="top" alt="内存占用、压力和读写带宽">
  <img src="docs/power.png" width="32%" align="top" alt="整机功耗、温度和风扇转速">
</p>

<details>
<summary>查看 GPU、网络和刷新设置</summary>

<p align="center">
  <img src="docs/gpu.png" width="32%" align="top" alt="GPU 和 ANE 占用、显存和功耗">
  <img src="docs/network.png" width="32%" align="top" alt="累计流量、网卡与示例 IP 地址">
  <img src="docs/settings.png" width="32%" align="top" alt="五个模块独立设置刷新间隔">
</p>
</details>

## 后台资源占用

点齿轮可为每个模块单独选择刷新间隔。想让网速保持实时，可以把网络设为 1 秒，其余模块设为 3 秒或 5 秒。

| 刷新间隔 | 单核 CPU 占用 | 物理内存 |
| --- | ---: | ---: |
| 1 秒 | 2.81% | 12.23 MiB |
| 2 秒 | 1.62% | 11.82 MiB |
| 3 秒 | 1.07% | 12.28 MiB |
| 5 秒 | 0.69% | 11.52 MiB |

在 Apple M5 Ultra、96 GB 内存、macOS 27.3.1 上使用独立测试程序测量。面板关闭，五项使用相同间隔。每组测 3 次，每次 30 秒，取中位数。[完整数据与测试方法](Benchmarks/Results.md)

## 使用提示

- 菜单栏上排是上传，下排是下载。右键可退出。
- 仅展开网络卡片时通过 [ipify](https://www.ipify.org/) 查询公网 IP。点击流量旁的刷新按钮可清零。
- 查看风扇转速无需授权。调速需要 macOS 13 及以上版本，并允许 mstats 在后台运行。

[使用与开发指南](docs/guide.md) · [数据来源](docs/guide.md#采集范围) · 基于 [Stats](https://github.com/exelban/stats) 开发 · [MIT 许可证](LICENSE)
