# 资源占用测试

后台刷新和实时面板的采样数据见[实测结果](Results.md)。

[Performance.swift](Performance.swift) 单独编译运行，不会随应用打包。它调用项目中的界面和采集代码。请在已登录的 Mac 桌面会话中，从项目根目录执行。需要 Xcode 和 Apple 芯片版 Rust。

```sh
export PATH="$HOME/.cargo/bin:$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin:$PATH"
mkdir -p build
cargo build --manifest-path Backend/Cargo.toml --target-dir build/BenchRust \
  --release --offline --locked
xcrun swiftc -Osize -whole-module-optimization -swift-version 5 \
  -target arm64-apple-macos12.0 -parse-as-library -lIOReport \
  -framework IOKit -framework SystemConfiguration \
  -import-objc-header Backend/include/mstats.h \
  -L build/BenchRust/release -lmstats_core \
  mstats/StatusModel.swift mstats/FanControl.swift mstats/Views/*.swift \
  mstats/Monitoring/*.swift Shared/*.swift Benchmarks/Performance.swift \
  -o build/Performance
```

## 实时面板

每个场景单独启动一个进程，预热 2.5 秒后开始计时。第二个参数是观测秒数。

```sh
for mode in idle mixed overview 4
do
  build/Performance "$mode" 30
done
```

| 模式 | 场景 |
| --- | --- |
| `idle` | 面板关闭，五项均每秒采集 |
| `mixed` | 面板关闭，CPU、GPU、内存、网络、功率分别每 1、2、3、1、5 秒采集 |
| `overview` | 菜单打开，卡片全部收起 |
| `0`、`1`、`2`、`3`、`4` | 依次对应 CPU、GPU、内存、网络、功率详情 |

每行 `LIVE` 依次输出模式、时长、CPU 占单核的百分比、采样期平均物理内存占用、起始物理内存占用、五个模块的更新次数和面板高度。CPU 用 `getrusage` 的用户时间和系统时间之和除以实际时长。内存使用 `ri_phys_footprint`，单位为 MiB。

测试时网速绘制到内存图像，面板在桌面后方打开。实际菜单栏合成、显示器数量、系统缓存和网络流量会影响结果。模式 `3` 会在下一次刷新时通过 ipify 查询公网 IP。功率详情只读风扇，测试程序不设置转速。
