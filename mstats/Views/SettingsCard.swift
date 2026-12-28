import SwiftUI

struct SettingsCard: View {
    private static let headerHeight: CGFloat = 40
    private static let pickerHeight: CGFloat = 20
    private static let rowHeight = pickerHeight + CardSpacing.row
    private static let bottomPadding: CGFloat = 12
    static let height = headerHeight + CGFloat(StatusSection.allCases.count) * rowHeight + bottomPadding

    @ObservedObject var settings: RefreshSettings

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "gearshape")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 17)
                Text("刷新频率").font(.system(size: 13, weight: .semibold))
                Spacer()
                RoundButton(title: "恢复默认，每秒刷新一次", symbol: "arrow.clockwise") {
                    settings.intervals = RefreshIntervals()
                }
                .background(.primary.opacity(0.03), in: Circle())
                .disabled(settings.intervals == RefreshIntervals())
            }
            .padding(.leading, 16)
            .padding(.trailing, 7)
            .frame(height: Self.headerHeight)
            ForEach(StatusSection.allCases) { section in
                HStack(spacing: 7) {
                    Image(systemName: section.symbol)
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 17)
                        .foregroundStyle(.secondary)
                    Text(section.title)
                    Spacer()
                    Picker(section.title + " 刷新频率", selection: $settings.intervals[section]) {
                        ForEach(RefreshInterval.allCases, id: \.self) { interval in
                            Text("\(interval.rawValue)s").tag(interval)
                                .accessibilityLabel(interval.label)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .fixedSize()
                    .help(section == .network ? "同时调整菜单栏网速和网络卡片的刷新间隔" : "调整该项的后台刷新间隔")
                }
                .padding(.horizontal, 16)
                .frame(height: Self.rowHeight)
            }
        }
        .padding(.bottom, Self.bottomPadding)
    }
}
