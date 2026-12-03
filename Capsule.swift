import SwiftUI

struct MeterCapsule: View {
    let pools: [Pool]
    let icons: [String: NSImage]
    let compact: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        HStack(spacing: compact ? 5 : 6) {
            ForEach(providers, id: \.self) { provider in
                let rows = pools.filter { $0.provider == provider }
                let worst = rows.max {
                    ($0.state == "out" ? 1 : 0, $0.usedPercent ?? -1) <
                    ($1.state == "out" ? 1 : 0, $1.usedPercent ?? -1)
                }
                let used = worst?.usedPercent
                let rate = rows.filter { $0.state != "out" }.compactMap(\.burnRatePph).max() ?? 0
                let strength = rate >= 10 ? 3 : rate >= 3 ? 2 : rate > 0 ? 1 : 0
                if provider != providers.first {
                    Rectangle().fill(theme.line).frame(width: 1, height: 10)
                }
                HStack(spacing: 3) {
                    ZStack {
                        Circle().strokeBorder(theme.track, lineWidth: 2)
                        if let used {
                            Circle().inset(by: 1).trim(from: 0, to: used / 100)
                                .stroke(theme.usage(used), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            if used == 0 {
                                Circle().fill(theme.usage(0)).frame(width: 2, height: 2).offset(y: -8)
                            }
                        } else {
                            Circle().inset(by: 1).stroke(theme.usage(nil), style: StrokeStyle(lineWidth: 2, dash: [2, 2]))
                        }
                        ProviderIcon(provider: provider, image: icons[provider], size: 12)
                    }.frame(width: 18, height: 18)
                    if !compact {
                        Text(worst?.percentText ?? "?")
                            .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(theme.usage(used))
                        if strength > 0 {
                            HStack(alignment: .bottom, spacing: 1) {
                                ForEach(1...strength, id: \.self) { index in
                                    Capsule().fill(theme.secondary).frame(width: 2, height: CGFloat(2 + 2 * index))
                                }
                            }.accessibilityLabel("Recent usage, level \(strength)")
                        }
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
