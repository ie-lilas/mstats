![mstats](docs/cover.png)

# mstats

为 Apple 芯片 Mac 设计的轻量菜单栏监视器。平时只显示实时网速，单击即可查看 CPU、GPU、内存、网络和整机功耗。

支持 macOS 12 及以上版本，界面为简体中文。使用 Swift、AppKit 和 SwiftUI 构建界面，Rust 负责硬件采集、流量计算和风扇调节。

[使用说明](#使用) · [采集方式](#采集范围) · [从源码构建](#开发) · [性能测试](Benchmarks/README.md) · [MIT 许可证](LICENSE)

<p align="center">
  <img src="docs/cpu.png" width="31%" align="top" alt="CPU 核心负载与频率">
  <img src="docs/memory.png" width="31%" align="top" alt="内存占用与读写带宽">
  <img src="docs/power.png" width="31%" align="top" alt="功耗分布、温度与风扇">
</p>

## 使用

菜单栏上排显示上传速度，下排显示下载速度。上传时圆点为红色，下载时为蓝色。网速为零时，菜单栏和网络卡片均显示 `0 B/s`，菜单栏对应方向的圆点变白。鼠标悬停时显示应用名 mstats。

单击菜单栏网速，在当前显示器的右上角展开面板。再点一次、点到面板外或按 Esc 均可收起。右键点网速或按住 Control 点按，网速图标下方会弹出菜单，选择「退出 mstats」即可退出。面板打开时也可以按 ⌘Q 退出。

点卡片标题展开详情，右上角保持固定，同时只展开一张。面板的整个矩形范围都能接收点击。点读数、图表、卡片间隙或底部空白时，面板保持打开，点击也不会传到后面的窗口。开启系统的「减弱动态效果」后，面板直接切换。底部左侧的柱形图按钮打开「活动监视器」，右侧的齿轮按钮在功率卡片下方展开「刷新频率」设置。再点齿轮或展开任一模块可收起设置。

CPU、GPU、内存、网络、功率可分别设为每 1、2、3 或 5 秒刷新一次。旧版设置的 10、30 和 60 秒会自动改为 5 秒，其他间隔保持不变。修改会立即保存。网络的设置也适用于菜单栏网速。点设置右上角的圆形刷新按钮可将所有模块改回每秒一次。修改单个模块时，其余模块继续按原定时间采样。

macOS 26 及以上使用系统的透明液态玻璃材质，卡片和底部按钮会透出桌面颜色。开启「降低透明度」后使用不透明背景。旧系统使用菜单模糊材质。

| 卡片 | 收起时 | 展开后 |
| --- | --- | --- |
| CPU | 总占用率 | 系统和用户占用条、按类型排列的核心柱状图、系统与用户及空闲占比、各类核心的数量、占用率和频率，CPU 温度与实时功耗 |
| GPU | 总占用率 | GPU 和 ANE 占用率及进度条、显存、频率、GPU 温度与实时功耗 |
| 内存 | 内存占用率 | 各类内存用量与占比、交换空间、压力、读写和总带宽、温度与实时功耗 |
| 网络 | 上传和下载速度 | 总上传、总下载、流量清零按钮、连接状态、接口类型和名称、物理地址、链路速度、DNS、本地和公网 IP |
| 功率 | 整机实时总功率 | CPU、GPU、内存、ANE 和系统其他功耗，各部件温度、开机时长与风扇控制 |

网络卡片中的「总上传」和「总下载」从启动或上次清零起累计。点击这行右侧的圆形刷新按钮，两项立即清零并从点击时刻重新计数。当前网速、刷新间隔和卡片展开状态保持不变。收起菜单不会清零，退出后不保存累计值。

功率卡片标题中的「总计」是整机功耗。展开后，第一排为 CPU 和 GPU，第二排左侧为内存，右侧为 ANE。彩条表示各项占比，悬停可查看具体百分比。「系统其他」为总计扣除上述已测组件后的剩余功耗。GPU 卡片合并展示 GPU 与 ANE，功率卡片分开显示，两边都只计算一次。下方显示整机、CPU、GPU 和内存温度，以及开机时长。配有内置电池的机型还会显示当前供电时长，使用电池时显示预计剩余续航。每只风扇单独一行，显示当前转速、最大转速和两者的比值，下方可以设定转速。

## 采集范围

- 启动后，五个模块各自按设定的频率在后台更新。点击菜单栏、展开、收起或切换卡片只显示最近一次读数，不触发额外采样。休眠时暂停采集，唤醒后重新建立基准。
- 只保留当前读数、流量总量和计算下一次所需的计数，不记录历史曲线。CPU 占用率、频率、能耗和内存带宽等需要两次计数。首次间隔结束前，暂时没有数据的项目显示「—」。
- CPU 和 GPU 频率显示本次采样间隔内运行时间最长的活跃频档。各项温度跟随对应模块的刷新间隔更新。多传感器部件显示当前最高温度。
- 供电状态和时长与[活动监视器的「能耗」面板](https://support.apple.com/zh-cn/guide/activity-monitor/actmntr43697/mac)采用相同口径。有内置电池的机型会按功率模块的刷新间隔从 macOS 读取当前连续使用交流电或电池的时长。电源切换后系统记录暂未更新时显示「—」。
- 网络卡片的标题始终显示上传和下载速度。「接口」一行将网卡类型和名称放在一起，如「以太网 (en0)」。只在网络卡片展开期间，按网络刷新间隔通过 [ipify](https://www.ipify.org/) 查询公网 IP，查询地址为 `https://api64.ipify.org`。上次请求尚未返回时跳过本次查询，收起时立即取消。无可用接口时显示「未连接」，接口已连接时显示「已连接」，取得公网 IP 后显示「已联网」。
- 网速和流量使用十进制 Byte 单位。总量取主网卡的实际收发字节增量。切换接口、重新连接或唤醒后保留总量，用下一次有效计数作为新的基准。内存容量按 1 GB 等于 2³⁰ 字节显示。内存压力取系统可用内存等级的补数。内存明细中的百分比以物理内存总量为分母。交换空间显示已用量和总量。
- ANE 占用率参考 [mactop 的估算方法](https://github.com/metaspartan/mactop/blob/d4220426062691a8a4cb2170fbb099475c5da7a4/internal/app/metrics.go#L201-L326)。优先用本次采样的 ANE 功耗除以 8 W，上限为 100%。功耗计数有效时，空闲显示 0%。没有有效功耗计数时，依次尝试活跃时长占比和带宽占比。带宽参考值至少为 4 GB/s，观测值超过本次采集期间峰值的 103% 时更新峰值。只获得通电状态时不将其当作满载。ANE 和内存带宽直接显示数值，将鼠标停在对应行可查看数据来源。
- 整机温度优先取主板传感器，缺失时取 CPU 和 GPU 两者中的较高温度并标注「≈」。
- 功率计算参考 [mactop 的分项与总计](https://github.com/metaspartan/mactop/blob/d4220426062691a8a4cb2170fbb099475c5da7a4/internal/app/metrics.go#L136-L152)。整机优先读取 PSTR，缺失时尝试 PDTR 和 PD0R。直流输入有可能包含电池充电功耗。详情采集时，若整机读数缺失或低于已测组件之和，按组件之和显示总计。首帧仅有内存功耗时等待其他读数。GPU SRAM 单独上报时计入 GPU。macOS 27 使用 CLPC 时优先累加各芯粒的 [PZD 内存功耗](https://github.com/metaspartan/mactop/blob/d4220426062691a8a4cb2170fbb099475c5da7a4/internal/app/ioreport.m#L1049-L1079)，不与内存能耗计数相加。各项使用未取整的数值计算，显示时保留两位小数。
- 内存带宽跟随内存模块刷新，按「读 / 写 / 总」显示，单位为 GB/s，保留一位小数。读写速率优先使用两次采样之间各自的字节增量，除以实际间隔秒数和 10⁹。无法读取时，参考 [mactop 的带宽计算](https://github.com/metaspartan/mactop/blob/d4220426062691a8a4cb2170fbb099475c5da7a4/internal/app/ioreport.m#L1080-L1112)，按本次采样内各档位的停留时间换算带宽。各控制器的读取、写入速率分别汇总，总带宽取两者未取整的数值之和，不重复加入合计通道。硬件只提供合计时，读和写显示「—」。最低档包含空闲状态，按零处理，轻负载时可能低估。此方法无需后台压力测试或历史记录。
- 频率、功耗、温度和供电时间依赖系统提供的 IOReport、SMC 和 libsystemstats 数据，具体项目因芯片和系统版本而异。

## 开发

使用 Xcode 26 或更高版本和 Apple 芯片原生 Rust 工具链（Rust 1.85 以上，含 Cargo）。

```sh
git clone https://github.com/ie-lilas/mstats.git
cd mstats
```

打开 `mstats.xcodeproj`，选择 `mstats` 方案。⌘R 运行，⌘U 执行 Swift 测试。应用仅构建 arm64，最低运行系统为 macOS 12。测试目标需要 macOS 14 或更高版本。

Xcode 的 `RustBackend` 目标通过[构建脚本](Backend/build.sh)离线构建两个静态库，无第三方 Rust 依赖。默认查找 `~/.cargo/bin`、`~/.rustup/toolchains/stable-aarch64-apple-darwin/bin` 和 `/opt/homebrew/bin`。其他安装位置可通过 `RUST_TOOLCHAIN_BIN` 指定。增删后端源文件时同步更新 [Xcode 输入文件列表](Backend/Sources.xcfilelist)。

```sh
export PATH="$HOME/.cargo/bin:$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin:$PATH"
cargo test --locked --offline --all-features --manifest-path Backend/Cargo.toml
xcodebuild -project mstats.xcodeproj -scheme mstats -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/Xcode build
```

构建产物位于 `build/Xcode/Build/Products/Release/mstats.app`。为兼容已有的刷新设置和风扇服务，mstats 沿用应用标识 `local.macstat`，首次运行时也会读取早期版本 `local.mtop.macstat` 的刷新设置。复测资源占用的步骤见[性能测试](Benchmarks/README.md)。

主程序通过 [mstats.h](Backend/include/mstats.h) 调用 Rust 采集器。[darwin.c](Backend/src/darwin.c) 使用系统 SDK 的 Mach 和网卡结构体。硬件模块共用一个定时器，同一时刻到期的模块共享传感器读数。界面、定时调度、网络请求及辅助程序授权保留在 Swift 侧。风扇写入接口只链接到辅助程序。

### 风扇控制

查看转速无需授权。切换模式需要 macOS 13 或更高版本和风扇辅助程序。自行构建时，给 mstats 和 FanHelper 两个目标选择同一个代码签名证书。默认的临时签名没有证书，只能查看转速。

在「功率」卡片中点击「启用风扇控制」，按系统提示授权。辅助程序只接受签名和应用标识均匹配的请求，按硬件转速范围执行调节。每只风扇可以单独选择自动、手动或全速。手动模式下，拖动滑块可预览右侧的目标转速，松手后提交一次。收起面板保留已设定的模式。选择自动、应用退出或休眠时会请求交还系统控制。

更新版本时保持主程序和辅助程序的签名身份一致，安装到「应用程序」后再启动。若系统提示需要批准，在「系统设置 → 通用 → 登录项与扩展」中允许 mstats 后台运行。连接超时后，可在功率卡片中重新注册服务。

在 macOS 13 及以上，已授权的辅助程序可用下面的命令只读检查。测试前先在应用里切回自动再退出 mstats，避免占用同一条控制连接。

```sh
/Applications/mstats.app/Contents/MacOS/mstats --check-fan-service
```

## 来源与许可

mstats 基于 [exelban/stats](https://github.com/exelban/stats) 二次开发，采用 [MIT 许可证](LICENSE)，保留原作者的版权声明。功耗计数器参考 [Stats 的 macOS 27 讨论](https://github.com/exelban/stats/issues/3741)，内存带宽的通道说明见 [SiliconScope](https://github.com/kennss/SiliconScope/blob/main/docs/ioreport-channels.md)。
