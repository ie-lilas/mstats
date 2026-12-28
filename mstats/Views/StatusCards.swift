import AppKit
import SwiftUI

extension StatusSection {
    var title: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .memory: return "内存"
        case .network: return "网络"
        case .power: return "功率"
        }
    }

    var symbol: String {
        switch self {
        case .cpu: return "cpu"
        case .gpu: return "display"
        case .memory: return "memorychip"
        case .network: return "network"
        case .power: return "bolt.fill"
        }
    }
}

func percentage(_ value: Double?) -> String {
    value.map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
}

private func watts(_ value: Double?) -> String {
    value.map { String(format: "%.2f W", $0) } ?? "—"
}

func gigabytes(_ value: Double?) -> String {
    value.map { String(format: "%.2f GB", $0 / 1_073_741_824) } ?? "—"
}

extension MemoryBandwidth {
    var formatted: String {
        func rate(_ value: Double?) -> String {
            value.map { String(format: "%.1f", $0) } ?? "—"
        }
        return "读 \(rate(read)) / 写 \(rate(write)) / 总 \(rate(total)) GB/s"
    }

    var help: String {
        let source = estimated
            ? "按各内存控制器在不同带宽档位的停留时间估算，最低档按零计算，轻载时可能偏低。"
            : "按本次采样间隔内的读写字节数换算。"
        return source + (read == nil || write == nil ? "系统未提供的方向显示为「—」。" : "总带宽按未取整的读写数值相加。")
    }
}

private func degrees(_ value: Double?) -> String {
    value.map { "\(Int($0.rounded()))°C" } ?? "—"
}

private struct MenuMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .menu
        view.state = .active
        view.blendingMode = .behindWindow
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct CardSurface: ViewModifier {
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let rim = LinearGradient(colors: [.white.opacity(0.26), .white.opacity(0.025), .white.opacity(0.26)],
                                 startPoint: .top, endPoint: .bottom)
        let glint = Gradient(colors: [.white.opacity(0.055), .clear])
        return content.background {
            if reduceTransparency {
                shape.fill(Color(nsColor: .windowBackgroundColor))
            } else if #available(macOS 26, *) {
                // A container around the sidebar composites its glass over the labels and controls.
                GlassEffectContainer(spacing: 0) {
                    Color.clear
                        .glassEffect(contrast == .increased ? .regular : .clear, in: shape)
                }
                .overlay {
                    if contrast == .standard {
                        // Tone the native rim along with the glass so the two highlights do not stack.
                        shape.fill(Color(white: scheme == .dark ? 0.20 : 0.69).opacity(0.80))
                            .blendMode(.luminosity)
                    }
                }
                .allowsHitTesting(false)
            } else {
                MenuMaterial().clipShape(shape)
            }
        }
        .overlay {
            VStack(spacing: 0) {
                LinearGradient(gradient: glint, startPoint: .top, endPoint: .bottom).frame(height: 6)
                Spacer(minLength: 0)
                LinearGradient(gradient: glint, startPoint: .bottom, endPoint: .top).frame(height: 6)
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(rim, lineWidth: 0.8) }
            .allowsHitTesting(false)
        }
    }
}

// Animate the detail and settings heights together, including interrupted transitions.
struct CardHeights: VectorArithmetic {
    private var sizes = SIMD8<Double>.zero

    subscript(_ section: StatusSection) -> CGFloat {
        get { sizes[section.rawValue] }
        set { sizes[section.rawValue] = newValue }
    }

    static func showing(_ section: StatusSection, height: CGFloat) -> Self {
        var target = Self.zero
        target[section] = height
        return target
    }

    var settings: CGFloat {
        get { sizes[StatusSection.allCases.count] }
        set { sizes[StatusSection.allCases.count] = newValue }
    }

    var total: CGFloat { sizes.sum() }
    var reveals: Self {
        var state = Self.zero
        for section in StatusSection.allCases where self[section] > 0 {
            state[section] = 1
        }
        return state
    }
    static let zero = CardHeights()
    static func + (lhs: Self, rhs: Self) -> Self { Self(sizes: lhs.sizes + rhs.sizes) }
    static func - (lhs: Self, rhs: Self) -> Self { Self(sizes: lhs.sizes - rhs.sizes) }
    mutating func scale(by rhs: Double) { sizes *= rhs }
    var magnitudeSquared: Double { (sizes * sizes).sum() }
}

private struct SidebarStack<Content: View>: View, Animatable {
    var animatableData: AnimatablePair<CardHeights, CardHeights>
    var content: (CardHeights, CardHeights) -> Content

    var body: some View {
        // Lay out the cards at each interpolated height instead of animating every label independently.
        content(animatableData.first, animatableData.second).transaction { $0.animation = nil }
    }
}

private struct PanelSize: Equatable {
    let height: CGFloat
    let settled: Bool
}

struct StatusCards: View {
    static let width: CGFloat = 312
    private static let headerHeight: CGFloat = 40
    private static let spacing: CGFloat = 11
    private static let inset: CGFloat = 8
    private static let footerPadding: CGFloat = 4
    static let collapsedHeight = CGFloat(StatusSection.allCases.count) * (headerHeight + spacing)
        + inset * 2 + footerPadding + RoundButton.diameter
    let onHeight: (CGFloat, Bool) -> Void
    let model: StatusModel
    let settings: RefreshSettings
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presented = false
    @State private var hovered: StatusSection?
    @State private var dimensions = CardHeights.zero
    @State private var selected = PanelSelection.overview

    private var motion: Animation? {
        reduceMotion ? nil : .timingCurve(0.32, 0, 0.22, 1, duration: 0.25)
    }

    var body: some View {
        let height = Self.collapsedHeight + dimensions.total
        GeometryReader { _ in
            SidebarStack(animatableData: AnimatablePair(dimensions, dimensions.reveals)) { heights, reveals in
                let size = PanelSize(height: height, settled: heights == dimensions)
                return VStack(spacing: Self.spacing) {
                    ForEach(StatusSection.allCases) { section in
                        self.card(section, height: heights[section], reveal: reveals[section])
                    }
                    VStack(spacing: 0) {
                        if heights.settings > 0 {
                            let progress = heights.settings / (SettingsCard.height + Self.spacing)
                            SettingsCard(settings: settings)
                                .fixedSize(horizontal: false, vertical: true)
                                .opacity(progress)
                                .frame(height: SettingsCard.height * progress, alignment: .top)
                                .clipped()
                                .contentShape(Rectangle())
                                .modifier(CardSurface(radius: 20))
                                .padding(.bottom, Self.spacing * progress)
                                .allowsHitTesting(selected == .settings)
                                .accessibilityHidden(selected != .settings)
                        }
                        footer
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, Self.inset)
                .frame(width: Self.width)
                .fixedSize(horizontal: false, vertical: true)
                .task(id: size) { onHeight(size.height, size.settled) }
            }
        }
        .opacity(presented ? 1 : 0)
        .offset(x: presented ? 0 : 16)
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { presented = true }
        }
        .onReceive(model.$selection) { selection in
            selected = selection
            switch selection {
            case .overview:
                move(to: .zero)
            case .settings:
                var target = CardHeights.zero
                target.settings = SettingsCard.height + Self.spacing
                move(to: target)
            case .module:
                break // The selected detail reports its current size before the transition.
            }
        }
        .onExitCommand(perform: self.dismiss)
        .font(.system(size: 12, weight: .medium))
        .lineLimit(1)
        .monospacedDigit()
    }

    private func move(to target: CardHeights) {
        if target != dimensions {
            withAnimation(motion) { dimensions = target }
        }
    }

    private func card(_ section: StatusSection, height: CGFloat, reveal: CGFloat) -> some View {
        let expanded = selected == .module(section)
        return VStack(spacing: 0) {
            header(section, expanded: expanded, reveal: reveal)
            VStack(spacing: 0) {
                if expanded || height > 0 {
                    details(section, expanded: expanded) { height in
                        if model.expanded == section {
                            move(to: .showing(section, height: height))
                        }
                    }
                }
            }
            .opacity(reveal)
            .allowsHitTesting(expanded)
            .accessibilityHidden(!expanded)
            .frame(maxWidth: .infinity)
            .frame(height: max(0, height), alignment: .top)
            .clipped()
            .contentShape(Rectangle())
        }
        .frame(maxWidth: .infinity)
        .modifier(CardSurface(radius: 20))
    }

    @ViewBuilder private func details(_ section: StatusSection, expanded: Bool,
                                      measured: @escaping (CGFloat) -> Void) -> some View {
        if section == .network {
            NetworkCard(model: model)
                .modifier(DetailLayout(ready: expanded, measured: measured))
        } else {
            CardDetails(section: section, card: model[section], fans: model.fans, expanded: expanded, measured: measured)
        }
    }

    private func header(_ section: StatusSection, expanded: Bool, reveal: CGFloat) -> some View {
        Button {
            model.toggle(section)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: section.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 17)
                Text(section.title)
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize()
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(180 * reveal))
                Spacer(minLength: 3)
                Group {
                    if section == .network {
                        NetworkSummary(speeds: model.network.speeds)
                    } else {
                        CardSummary(section: section, card: model[section])
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .minimumScaleFactor(0.75)
            }
            .padding(.horizontal, 16)
            .frame(height: Self.headerHeight)
            .contentShape(Rectangle())
            .background(.primary.opacity(self.hovered == section ? 0.035 : 0), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "收起" : "展开")
        .onHover { over in self.hovered = over ? section : nil }
    }

    private var footer: some View {
        HStack(spacing: 7) {
            Spacer()
            RoundButton(title: "打开活动监视器", symbol: "chart.bar.fill") {
                dismiss()
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                    NSWorkspace.shared.open(url)
                }
            }
            .modifier(CardSurface(radius: RoundButton.diameter / 2))
            RoundButton(title: selected == .settings ? "收起设置" : "打开设置",
                        symbol: "gearshape", action: model.toggleSettings)
                .background(.primary.opacity(selected == .settings ? 0.13 : 0), in: Circle())
                .modifier(CardSurface(radius: RoundButton.diameter / 2))
        }
        .padding(.top, Self.footerPadding)
    }
}

// Only reading labels and the open details depend on hardware samples.
// Keep the glass surfaces, buttons and accordion layout outside that update.
private extension StatusOverview {
    var systemTemperature: String {
        (estimatedTemperature ? "≈" : "") + degrees(temperature)
    }

    var systemTemperatureHelp: String {
        if temperature == nil { return "暂时无法读取整机温度" }
        return estimatedTemperature ? "整机温度估算，取 CPU 和 GPU 当前温度的较高值" : "整机温度取自主板传感器"
    }

    var powerHelp: String {
        if usesComponentTotal { return "整机读数缺失或低于分项之和，显示已测组件的功耗合计" }
        if usesDCInput { return "整机功耗取自直流输入" }
        return systemWatts == nil ? "暂时无法读取整机功耗" : "整机功耗取自系统总功率传感器"
    }
}

private struct CardSummary: View {
    let section: StatusSection
    @ObservedObject var card: CardModel

    var body: some View {
        let data = card.readings
        switch section {
        case .cpu: Text(percentage(data.overview.cpuUsage))
        case .gpu: Text(percentage(data.overview.gpuUsage))
        case .memory: Text(percentage(data.overview.memoryUsage))
        case .network: EmptyView()
        case .power:
            HStack(spacing: 7) {
                Text("总计").fontWeight(.medium).foregroundStyle(.secondary)
                Text(watts(data.overview.systemWatts))
            }
            .help(data.overview.powerHelp)
        }
    }
}

enum CardSpacing {
    static let row: CGFloat = 8
    static let caption: CGFloat = 3
}

private struct DetailLayout: ViewModifier {
    let ready: Bool
    let measured: (CGFloat) -> Void

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 16)
            .padding(.bottom, 15)
            .padding(.top, 2)
            .fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { proxy in
                if ready {
                    Color.clear.task(id: proxy.size.height) { measured(proxy.size.height) }
                }
            })
    }
}

private struct CardDetails: View {
    let section: StatusSection
    @ObservedObject var card: CardModel
    let fans: FanControl
    let expanded: Bool
    let measured: (CGFloat) -> Void
    private var data: StatusReadings { card.readings }

    var body: some View {
        content.modifier(DetailLayout(ready: expanded, measured: measured))
    }

    @ViewBuilder private var content: some View {
        switch section {
        case .cpu:
            VStack(spacing: CardSpacing.row) {
                CPUDetails(data: data)
                Divider()
                thermalRow(data.temperatures.cpu, data.power.cpu)
            }
        case .gpu:
            VStack(spacing: CardSpacing.row) {
                Meter(segments: [(.gpuAccent, data.overview.gpuUsage ?? 0)])
                    .accessibilityLabel("GPU 总占用率")
                    .accessibilityValue(percentage(data.overview.gpuUsage))
                row("ANE 占用率", percentage(data.gpu?.aneUtilization))
                    .help(data.gpu?.aneHelp ?? "正在采集神经网络引擎读数")
                Meter(segments: [(.mint, data.gpu?.aneUtilization ?? 0)])
                    .accessibilityHidden(true)
                Divider()
                row("显存占用", gigabytes(data.gpu?.memory))
                row("GPU 频率", data.gpu?.frequencyMHz.map { String(format: "%.0f MHz", $0) } ?? "—")
                Divider()
                thermalRow(data.temperatures.gpu, data.power.gpuAndANE)
                    .help("GPU 温度与 GPU、ANE 的实时合计功耗")
            }
        case .memory:
            memoryDetails
        case .network: EmptyView()
        case .power:
            powerDetails
        }
    }

    private func thermalRow(_ temperature: Double?, _ power: Double?) -> some View {
        HStack(spacing: 12) {
            row("温度", degrees(temperature), icon: "thermometer")
                .frame(width: 118)
            Divider().frame(height: 14)
            row("功耗", watts(power), icon: "bolt.fill")
        }
    }

    private var powerDetails: some View {
        let shares = data.power.componentShares(of: data.overview.systemWatts)
        return VStack(spacing: CardSpacing.row) {
            Meter(segments: [(.blue, shares?.cpu ?? 0), (.gpuAccent, shares?.gpu ?? 0),
                             (.mint, shares?.memory ?? 0), (.orange, shares?.ane ?? 0)])
                .help("CPU、GPU、内存和 ANE 占整机总功耗的比例，剩余部分为系统其他功耗")
                .accessibilityHidden(true)
            HStack(spacing: 12) {
                VStack(spacing: CardSpacing.row) {
                    component("CPU", .blue, data.power.cpu, shares?.cpu)
                    component("内存", .mint, data.power.memory, shares?.memory)
                }
                Divider().padding(.vertical, 2)
                VStack(spacing: CardSpacing.row) {
                    component("GPU", .gpuAccent, data.power.gpu, shares?.gpu)
                    component("ANE", .orange, data.power.ane, shares?.ane)
                }
            }
            HStack(spacing: 6) {
                Circle().fill(.primary.opacity(0.27)).frame(width: 7, height: 7)
                Text("系统其他")
                if let share = shares?.other {
                    Text(String(format: "%.1f%%", share * 100)).foregroundStyle(.secondary)
                }
                Spacer()
                Text(watts(data.power.other)).fontWeight(.semibold)
            }
            .accessibilityElement(children: .combine)
            .help("整机总功耗减去已测得的 CPU、GPU、内存和 ANE 功耗")
            Divider()
            HStack(spacing: 0) {
                temperature("整机", data.overview.systemTemperature)
                    .help(data.overview.systemTemperatureHelp)
                temperature("CPU", degrees(data.temperatures.cpu))
                temperature("GPU", degrees(data.temperatures.gpu))
                temperature("内存", degrees(data.temperatures.memory))
            }
            Divider()
            row("开机时间", data.timing.map { PowerTiming.duration($0.uptime) } ?? "—", icon: "clock")
            if let battery = data.timing?.battery {
                row(battery.onBattery ? "使用电池时间" : "使用交流电时间",
                    battery.sourceDuration.map(PowerTiming.duration) ?? "—",
                    icon: battery.onBattery ? "battery.75" : "powerplug")
                    .help(battery.onBattery ? "从上次断开交流电源开始计算" : "从上次接入交流电源开始计算")
                if battery.onBattery {
                    row("预计剩余时间", battery.remaining.map(PowerTiming.duration) ?? "估算中", icon: "hourglass")
                }
            }
            if data.timing != nil {
                Divider()
                FanControls(fans: data.fans, control: fans)
            }
        }
    }

    private func component(_ name: String, _ color: Color, _ power: Double?, _ share: Double?) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(name)
            Spacer(minLength: 0)
            Text(watts(power)).fontWeight(.semibold).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .help(share.map { String(format: "占整机功耗 %.1f%%", $0 * 100) } ?? "等待功耗读数")
    }

    private func temperature(_ label: String, _ value: String) -> some View {
        VStack(spacing: CardSpacing.caption) {
            Text(label).foregroundStyle(.secondary).font(.system(size: 11, weight: .medium))
            Text(value).fontWeight(.semibold)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var memoryDetails: some View {
        let ram = data.memory
        return VStack(spacing: CardSpacing.row) {
            Meter(segments: [
                (.blue, ram.map { $0.app / $0.total } ?? 0),
                (.orange, ram.map { $0.wired / $0.total } ?? 0),
                (.red, ram.map { $0.compressed / $0.total } ?? 0)
            ])
            .accessibilityHidden(true)
            allocation("App 内存", .blue, \.app)
            allocation("联动内存", .orange, \.wired)
            allocation("压缩内存", .red, \.compressed)
            allocation("可用内存", .gray, \.free)
            Divider()
            row("SWAP 内存", "\(gigabytes(ram?.swapUsed)) / \(gigabytes(ram?.swapTotal))")
                .help("已使用的交换空间 / 交换空间总量")
            row("内存压力", ram?.pressurePercentage.map { "\($0)%" } ?? "—")
            row("内存带宽", ram?.bandwidth?.formatted ?? "—")
                .help(ram?.bandwidth?.help ?? "正在采集读取和写入带宽")
            Divider()
            thermalRow(data.temperatures.memory, data.power.memory)
        }
    }

    private func allocation(_ name: String, _ color: Color, _ key: KeyPath<MemoryReading, Double>) -> some View {
        let ram = data.memory
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(name)
            Spacer()
            Text(gigabytes(ram?[keyPath: key])).fontWeight(.semibold)
            Text(percentage(ram.map { $0[keyPath: key] / $0.total }))
                .foregroundStyle(.secondary).frame(width: 46, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private func row(_ label: String, _ value: String, icon: String? = nil) -> some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon).foregroundStyle(.secondary).frame(width: 14)
            }
            Text(label).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 2)
            Text(value).fontWeight(.semibold).minimumScaleFactor(0.78)
        }
        .accessibilityElement(children: .combine)
    }
}

private extension Color {
    static let gpuAccent = Color(red: 0.61, green: 0.56, blue: 1)
}

struct RoundButton: View {
    static let diameter: CGFloat = 26
    let title: String
    let symbol: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: Self.diameter, height: Self.diameter)
                .background(.primary.opacity(hovered ? 0.05 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(Text(title))
        .help(title)
    }
}
