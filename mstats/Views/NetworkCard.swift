import SwiftUI

struct NetworkSummary: View {
    @ObservedObject var speeds: NetworkSpeeds

    var body: some View {
        let up = speeds.rates.up.text
        let down = speeds.rates.down.text
        Text("\(dot(.red)) \(up)  \(dot(.blue)) \(down)")
            .minimumScaleFactor(0.67)
            .accessibilityLabel("上传 \(up)，下载 \(down)")
    }

    private func dot(_ color: Color) -> Text {
        Text(Image(systemName: "circle.fill"))
            .font(.system(size: 6))
            .baselineOffset(2)
            .foregroundColor(color)
    }
}

private struct NetworkTotals: View {
    @ObservedObject var meter: NetworkMeter

    var body: some View {
        HStack(spacing: 0) {
            total("总上传", .red, meter.totals.upload)
            Divider().frame(height: 25)
            total("总下载", .blue, meter.totals.download)
            RoundButton(title: "清零总上传和总下载，重新统计", symbol: "arrow.clockwise", action: meter.clearTotals)
                .background(.primary.opacity(0.04), in: Circle())
        }
    }

    private func total(_ title: String, _ color: Color, _ bytes: Int64) -> some View {
        VStack(spacing: CardSpacing.caption) {
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            }
            Text(Traffic.amount(bytes))
                .font(.system(size: 13, weight: .semibold))
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .help("从启动或上次清零起，按主网卡实际收发的字节数累计")
    }
}

private extension NetworkDetails.Status {
    var color: Color {
        switch self {
        case .disconnected: return .gray
        case .connected: return .orange
        case .online: return .green
        }
    }
}

struct NetworkCard: View {
    let model: StatusModel
    @State private var interface: String?
    @State private var details = NetworkDetails()

    var body: some View {
        let info = details.info
        let status = details.status(interface: interface)
        VStack(spacing: CardSpacing.row) {
            NetworkTotals(meter: model.network.meter)
            Divider()
            HStack(spacing: 6) {
                Text("网络状态").foregroundStyle(.secondary)
                Spacer()
                Circle().fill(status.color).frame(width: 7, height: 7)
                Text(status.rawValue).fontWeight(.semibold)
            }
            .accessibilityElement(children: .combine)
            Divider()
            field("接口", details.interfaceName(interface))
            field("接口状态", info.map { $0.enabled ? "已启用" : "已停用" })
            field("物理地址", info?.mac)
            field("链路速度", info?.megabits.map { String(format: "%.0f Mbps", $0) })
            field("DNS 服务器", info?.dns)
            Divider()
            field("本地 IP", info?.localIP)
            field("公网 IP", details.publicIP)
        }
        .onReceive(model.network.$details) { snapshot in
            if model.expanded == .network {
                interface = model.network.reading.interface
                details = snapshot
            }
        }
    }

    private func field(_ name: String, _ value: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(name).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 2)
            Text(value.flatMap { $0.isEmpty ? nil : $0 } ?? "—")
                .fontWeight(.semibold)
                .multilineTextAlignment(.trailing)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}
