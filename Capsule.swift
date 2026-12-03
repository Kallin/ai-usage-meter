import SwiftUI

private struct PoolGauge: View {
    let row: Pool?
    let provider: String
    let icon: NSImage?
    let sharedIcon, compact: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let t = Theme(scheme)
        let used = row?.usedPercent
        let diameter: CGFloat = sharedIcon ? 15 : 18
        HStack(spacing: 2) {
            ZStack {
                Circle().strokeBorder(t.track, lineWidth: 2)
                if let used {
                    Circle().inset(by: 1).trim(from: 0, to: used / 100)
                        .stroke(t.usage(used), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    if used == 0 {
                        Circle().fill(t.usage(0)).frame(width: 2, height: 2).offset(y: 1 - diameter / 2)
                    }
                } else {
                    Circle().inset(by: 1).stroke(t.usage(nil), style: StrokeStyle(lineWidth: 2, dash: [2, 2]))
                }
                if sharedIcon, let row {
                    Text(String(row.pool.prefix(1)).uppercased())
                        .font(.system(size: 8, weight: .bold)).foregroundStyle(t.ink)
                } else {
                    ProviderIcon(provider: provider, image: icon, size: 12)
                }
            }.frame(width: diameter, height: diameter)
            .overlay(alignment: .topTrailing) {
                if let row, let label = row.alertLabel {
                    Image(systemName: row.state == "out" ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 9, weight: .bold)).foregroundStyle(t.ink)
                        .background(t.card, in: Circle()).offset(x: 7, y: -1)
                        .accessibilityLabel(label)
                }
            }
            .padding(.trailing, row?.alertLabel == nil ? 0 : 6)
            if !compact {
                Text(row?.percentText ?? "?")
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(t.usage(used))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([provider, row?.name, row?.percentText, row?.alertLabel, row?.atRiskReason]
            .compactMap { $0 }.joined(separator: ", "))
    }
}

struct MeterCapsule: View {
    let pools: [Pool]
    let icons: [String: NSImage]
    let compact: Bool
    @Environment(\.colorScheme) private var scheme

    private func gauges(_ rows: [Pool]) -> [Pool] {
        let selected = rows.filter { $0.menuSlot != nil }.sorted { $0.menuSlot! < $1.menuSlot! }
        if !selected.isEmpty { return selected }
        // Older preview snapshots predate menu slots.
        let worst = rows.max {
            ($0.state == "out" ? 1 : 0, $0.usedPercent ?? -1) <
            ($1.state == "out" ? 1 : 0, $1.usedPercent ?? -1)
        }
        return worst.map { [$0] } ?? []
    }

    var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: 3) {
            ForEach(providers, id: \.self) { provider in
                let rows = pools.filter { $0.provider == provider }
                let selected = gauges(rows)
                let shared = provider == "Claude" && selected.first?.window == "weekly"
                let rate = rows.filter { $0.state != "out" }.compactMap(\.burnRatePph).max() ?? 0
                let strength = rate >= 10 ? 3 : rate >= 3 ? 2 : rate > 0 ? 1 : 0
                if provider != providers.first {
                    Rectangle().fill(theme.line).frame(width: 1, height: 10)
                }
                HStack(spacing: 3) {
                    if shared {
                        ProviderIcon(provider: provider, image: icons[provider], size: 13)
                        if rows.contains(where: { $0.atRisk == true }) && !selected.contains(where: { $0.atRisk == true }) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9)).foregroundStyle(theme.ink)
                                .accessibilityLabel("Another Claude window is at risk")
                        }
                    }
                    if selected.isEmpty {
                        PoolGauge(row: nil, provider: provider, icon: icons[provider], sharedIcon: false, compact: compact)
                    }
                    ForEach(selected.indices, id: \.self) { i in
                        PoolGauge(row: selected[i], provider: provider, icon: icons[provider],
                                  sharedIcon: shared, compact: compact)
                    }
                    if !compact && strength > 0 {
                        HStack(alignment: .bottom, spacing: 1) {
                            ForEach(1...strength, id: \.self) { index in
                                Capsule().fill(theme.secondary).frame(width: 2, height: CGFloat(2 + 2 * index))
                            }
                        }.accessibilityLabel("Recent usage, level \(strength)")
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 21)
        .background(theme.card, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.line, lineWidth: 1))
        .fixedSize()
    }
}
