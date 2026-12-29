import AppKit
import SwiftUI

struct FanControls: View {
    let fans: [Fan]
    @ObservedObject var control: FanControl

    var body: some View {
        VStack(spacing: CardSpacing.row) {
            if fans.isEmpty {
                Text("未检测到风扇").foregroundStyle(.secondary)
            }
            ForEach(fans) { fan in
                HStack(spacing: 6) {
                    Image(systemName: "fanblades.fill").frame(width: 14).foregroundStyle(.secondary)
                    Text(fan.name).foregroundStyle(.secondary)
                    Spacer(minLength: 2)
                    HStack(spacing: 4) {
                        Text(String(fan.rpm))
                        Text("/ \(fan.maximumRPM.map(String.init) ?? "—") RPM")
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 12, weight: .semibold))
                    if let fraction = fan.speedFraction {
                        Text(percentage(fraction))
                            .fontWeight(.semibold)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                .minimumScaleFactor(0.8)
                .help("当前转速 / 最大转速，百分比表示当前转速占最大转速的比例")
                .accessibilityElement(children: .combine)
            }
            if fans.contains(where: { $0.range != nil }) {
                if control.registering {
                    Text("正在注册风扇服务…").foregroundStyle(.secondary)
                } else {
                    accessControls
                }
                if let error = control.error {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(nil)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            control.refresh()
        }
    }

    @ViewBuilder private var accessControls: some View {
        switch control.access {
        case .enabled:
            ForEach(fans) { fan in
                FanRow(fan: fan, control: control)
            }
            if control.needsRepair {
                Button("重新注册风扇服务") { control.authorize() }
            }
        case .unregistered:
            Button("启用风扇控制") { control.authorize() }
        case .approval:
            Button("前往系统设置允许风扇控制") { control.authorize() }
        case .unsupported:
            Text("风扇控制需要 macOS 13 或更高版本").foregroundStyle(.secondary)
        case .unsigned:
            Text("风扇控制需要为应用和辅助程序签名").foregroundStyle(.secondary)
        }
    }
}

private struct FanRow: View {
    enum Mode { case automatic, manual, fullSpeed }
    let fan: Fan
    @ObservedObject var control: FanControl

    private var mode: Mode {
        guard let target = control.target(for: fan) else { return .automatic }
        return target == fan.range?.upperBound ? .fullSpeed : .manual
    }

    var body: some View {
        VStack(spacing: 6) {
            if let range = fan.range {
                HStack(spacing: 8) {
                    Text(fan.name)
                    Spacer(minLength: 2)
                    if control.isPending(fan) { ProgressView().controlSize(.small) }
                    Picker("风扇模式", selection: Binding(get: { mode }, set: { selection in
                        // Publish the pending state after the segmented picker finishes its update.
                        DispatchQueue.main.async { choose(selection, in: range) }
                    })) {
                        Text("自动").tag(Mode.automatic)
                        Text("手动").tag(Mode.manual)
                        Text("全速").tag(Mode.fullSpeed)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                }
                if mode == .manual, let rpm = control.target(for: fan) {
                    let manual = Fan.manualRange(in: range)
                    if manual.lowerBound < manual.upperBound {
                        FanSpeedSlider(name: fan.name, range: manual, rpm: control.pendingRPM(for: fan) ?? rpm) {
                            control.set(fan, rpm: $0)
                        }
                    } else {
                        HStack {
                            Text("目标转速").foregroundStyle(.secondary)
                            Spacer()
                            Text("\(String(rpm)) RPM")
                        }
                    }
                }
            }
        }
        .disabled(control.isPending(fan))
    }

    private func choose(_ mode: Mode, in range: ClosedRange<Int>) {
        switch mode {
        case .automatic: control.set(fan, rpm: nil)
        case .manual: control.set(fan, rpm: fan.manualSpeed(in: range))
        case .fullSpeed: control.set(fan, rpm: range.upperBound)
        }
    }
}

// Map the thumb center, not its leading edge, to the hardware's manual range.
struct FanSliderScale {
    static let thumb: CGFloat = 18
    let range: ClosedRange<Int>
    let width: CGFloat
    private var span: CGFloat { CGFloat(range.upperBound - range.lowerBound) }
    private var travel: CGFloat { width - Self.thumb }

    func center(_ rpm: Int) -> CGFloat {
        Self.thumb / 2 + travel * CGFloat(rpm - range.lowerBound) / span
    }

    func target(start: CGFloat, end: CGFloat, rpm: Int) -> Int {
        let offset = start - center(rpm)
        let grab = abs(offset) <= Self.thumb / 2 ? offset : 0
        let fraction = min(1, max(0, (end - grab - Self.thumb / 2) / travel))
        return range.lowerBound + Int((fraction * span).rounded())
    }
}

struct FanSpeedSlider: View {
    let name: String
    let range: ClosedRange<Int>
    let rpm: Int
    let commit: (Int) -> Void
    @GestureState private var preview: Int?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let value = preview ?? rpm
        HStack(spacing: 10) {
            GeometryReader { proxy in
                let scale = FanSliderScale(range: range, width: proxy.size.width)
                let center = scale.center(value)
                ZStack(alignment: .leading) {
                    Capsule().fill(scheme == .dark ? .white.opacity(0.16) : .black.opacity(0.16))
                        .frame(height: 4)
                    Capsule().fill(.white)
                        .frame(width: center, height: 4)
                    Capsule().fill(.white)
                        .frame(width: FanSliderScale.thumb, height: 14)
                        .shadow(color: .black.opacity(0.15), radius: 1.5, y: 0.5)
                        .offset(x: center - FanSliderScale.thumb / 2)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($preview) { drag, value, _ in
                        value = scale.target(start: drag.startLocation.x, end: drag.location.x, rpm: rpm)
                    }
                    .onEnded { drag in
                        let target = scale.target(start: drag.startLocation.x, end: drag.location.x, rpm: rpm)
                        if target != rpm { commit(target) }
                    })
            }
            .frame(minWidth: 36, minHeight: 22, maxHeight: 22)
            Text("\(String(value)) RPM")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .frame(width: 63, alignment: .trailing)
        }
        .background(FanSliderKeys(step: step))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name)目标转速")
        .accessibilityValue("\(String(value)) RPM")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(1)
            case .decrement: step(-1)
            @unknown default: break
            }
        }
    }

    private func step(_ delta: Int) {
        if range.contains(rpm + delta) { commit(rpm + delta) }
    }
}

// Keep keyboard input separate from the visible slider so it never acquires a focus ring.
private struct FanSliderKeys: NSViewRepresentable {
    let step: (Int) -> Void

    final class KeyView: NSView {
        var step: ((Int) -> Void)?
        override var acceptsFirstResponder: Bool { step != nil }
        override func keyDown(with event: NSEvent) {
            switch event.specialKey {
            case .leftArrow, .downArrow: step?(-1)
            case .rightArrow, .upArrow: step?(1)
            default: super.keyDown(with: event)
            }
        }
    }

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        view.focusRingType = .none
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.step = context.environment.isEnabled ? step : nil
    }
}
