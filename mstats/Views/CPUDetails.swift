import SwiftUI

struct Meter: View {
    let segments: [(Color, Double)]

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                ForEach(segments.indices, id: \.self) { index in
                    segments[index].0
                        .frame(width: geometry.size.width * segments[index].1)
                }
            }
            .frame(width: geometry.size.width, alignment: .leading)
            .background(.primary.opacity(0.13))
            .clipShape(Capsule())
        }
        .frame(height: 8)
    }
}

private struct Bars: Shape {
    let heights: [Double]?
    let indices: Range<Int>
    let count: Int

    func path(in rect: CGRect) -> Path {
        let gap = min(2.5, rect.width / CGFloat(count) * 0.28)
        let width = (rect.width + gap) / CGFloat(count) - gap
        var path = Path()
        for index in indices {
            let load = heights?[index] ?? 1
            if load == 0 { continue }
            let x = CGFloat(index) * (width + gap)
            let height = rect.height * load
            let radius = min(width, height) / 2
            path.addRoundedRect(in: CGRect(x: x, y: rect.maxY - height, width: width, height: height),
                                cornerSize: CGSize(width: radius, height: radius))
        }
        return path
    }
}

struct CPUDetails: View {
    let data: StatusReadings

    var body: some View {
        VStack(spacing: CardSpacing.row) {
            Meter(segments: [(.red, data.cpu?.systemLoad ?? 0), (.blue, data.cpu?.userLoad ?? 0)])
                .accessibilityLabel("CPU 总占用")
                .accessibilityValue(percentage(data.cpu?.totalUsage))
            self.coreBars
            let percentages = data.cpu?.usagePercentages
            HStack(spacing: 0) {
                metric("系统", percentages?.system, .red, alignment: .leading)
                metric("用户", percentages?.user, .blue, alignment: .center)
                metric("空闲", percentages?.idle, .gray, alignment: .trailing)
            }
            if !data.groups.isEmpty {
                Divider()
                ForEach(data.groups, id: \.type) { group in
                    coreRow(group)
                }
            }
        }
    }

    private var coreBars: some View {
        let loads = data.cpu?.usagePerCore ?? []
        return ZStack {
            if loads.isEmpty {
                Text("正在采集核心占用…").font(.caption).foregroundStyle(.secondary)
            } else {
                Bars(heights: nil, indices: loads.indices, count: loads.count)
                    .fill(.primary.opacity(0.13))
                if data.groups.isEmpty {
                    Bars(heights: loads, indices: loads.indices, count: loads.count).fill(.blue)
                } else {
                    ForEach(data.groups, id: \.type) { group in
                        Bars(heights: loads, indices: group.indices, count: loads.count).fill(group.color)
                    }
                }
            }
        }
        .frame(height: 54)
        .accessibilityRepresentation {
            ForEach(loads.indices, id: \.self) { i in
                Text("每核心负载 \(i + 1)").accessibilityValue(percentage(loads[i]))
            }
        }
    }

    private func metric(_ label: String, _ value: Int?, _ color: Color, alignment: Alignment) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).foregroundStyle(.secondary)
            Text(value.map { "\($0)%" } ?? "—").fontWeight(.semibold)
        }
        .minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity, alignment: alignment)
        .accessibilityElement(children: .combine)
    }

    private func coreRow(_ group: CPUCoreGroup) -> some View {
        HStack(spacing: 7) {
            Circle().fill(group.color).frame(width: 7, height: 7)
            Text(group.name)
            Text("×\(group.indices.count)")
                .foregroundStyle(.secondary)
                .accessibilityLabel("\(group.indices.count) 个")
            Spacer()
            Text(percentage(group.usage)).fontWeight(.semibold)
            Text(group.frequency.map(CPUCoreGroup.formatted) ?? "—")
                .fontWeight(.semibold)
                .frame(width: 92, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

private extension CPUCoreGroup {
    var name: String {
        switch self.type {
        case .super: return "超级核心"
        case .performance: return "性能核心"
        case .efficiency: return "能效核心"
        }
    }

    var color: Color {
        switch self.type {
        case .super: return .orange
        case .performance: return .indigo
        case .efficiency: return .teal
        }
    }
}
