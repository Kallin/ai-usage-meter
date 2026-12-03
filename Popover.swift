import Charts
import SwiftUI

private struct PlotPoint {
    let at: Date
    let value: Double
    let run: Int
}

private struct HistoryChart: View {
    let samples: [Sample]
    let end: Date
    let days: Int
    @Environment(\.colorScheme) private var scheme

    // Keep the trace open across missing readings. At a reset, draw the drop
    // at its observed time; never interpolate a downward slope across the gap.
    private func points(from start: Date) -> [PlotPoint] {
        var result: [PlotPoint] = []
        var previous: Sample?
        var run = 0
        for sample in samples where sample.asOf <= end {
            guard let value = sample.usedPercent else {
                previous = nil
                run += 1
                continue
            }
            if sample.asOf >= start {
                if let last = previous, let old = last.usedPercent {
                    if last.asOf < start {
                        let fraction = start.timeIntervalSince(last.asOf) / sample.asOf.timeIntervalSince(last.asOf)
                        let entry = last.segment == sample.segment ? old + fraction * (value - old) : old
                        result.append(PlotPoint(at: start, value: entry, run: run))
                    }
                    if last.segment != sample.segment {
                        result.append(PlotPoint(at: sample.asOf, value: old, run: run))
                    }
                }
                result.append(PlotPoint(at: sample.asOf, value: value, run: run))
            }
            previous = sample
        }
        return result
    }

    var body: some View {
        let theme = Theme(scheme)
        let start = end.addingTimeInterval(Double(-days * 86400))
        let trace = points(from: start)
        ZStack {
            Chart {
                ForEach([0, 50, 100], id: \.self) { y in
                    RuleMark(y: .value("Percent used", y))
                        .lineStyle(StrokeStyle(lineWidth: 0.6, dash: y == 50 ? [2, 3] : []))
                        .foregroundStyle(theme.line)
                }
                ForEach(trace.indices, id: \.self) { i in
                    let point = trace[i]
                    LineMark(x: .value("Reading", point.at), y: .value("Used", point.value),
                             series: .value("Run", point.run))
                        .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(theme.chartGradient)
                        .alignsMarkStylesWithPlotArea()
                    if i == trace.count - 1 || (i == 0 || trace[i-1].run != point.run) {
                        PointMark(x: .value("Reading", point.at), y: .value("Used", point.value))
                            .symbolSize(12).foregroundStyle(theme.usage(point.value))
                    }
                }
            }
            .chartXScale(domain: start...end, range: .plotDimension(padding: 2))
            .chartYScale(domain: 0...100, range: .plotDimension(padding: 0))
            .chartXAxis {
                AxisMarks(values: [start, end]) { tick in
                    let atEnd = tick.index == 1
                    AxisValueLabel(anchor: atEnd ? .topTrailing : .topLeading) {
                        Text(atEnd ? "Now" : (days == 1 ? "24h ago" : "7d ago"))
                            .font(.system(size: 10)).foregroundStyle(theme.secondary)
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: [0, 100]) { tick in
                    AxisValueLabel {
                        Text(tick.as(Int.self) == 100 ? "100%" : "0")
                            .font(.system(size: 9)).foregroundStyle(theme.secondary)
                    }
                }
            }
            .chartLegend(.hidden)
            if trace.isEmpty {
                Text("No readings").font(.caption).foregroundStyle(theme.secondary)
                    .padding(.horizontal, 4).background(theme.card)
            }
        }
        .accessibilityLabel("Percent used over the past \(days) days")
    }
}

private struct AllowanceView: View {
    let row: Pool
    let featured: Bool
    let samples: [Sample]
    let now, refresh: Date
    let days: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let t = Theme(scheme)
        let color = t.usage(row.usedPercent)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 22) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(row.name).font(.system(size: 13, weight: .semibold))
                        if let alert = row.alertLabel {
                            Text(alert).font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 4).background(t.track, in: Capsule())
                        }
                        Spacer(minLength: 0)
                        Text(row.percentText).font(.system(size: 17, weight: .semibold))
                            .monospacedDigit().foregroundStyle(color)
                    }
                    GeometryReader { geo in
                        Capsule().fill(t.track)
                        if let used = row.usedPercent {
                            Capsule().fill(color).frame(width: geo.size.width * used / 100)
                        } else {
                            Capsule().strokeBorder(color, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        }
                    }.frame(height: 4)
                    Text(row.resetText(now) + "  ·  " + row.ageText(now))
                        .font(.system(size: 11)).foregroundStyle(t.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HistoryChart(samples: samples, end: refresh, days: days).frame(width: 150, height: 48)
            }
            Text([row.rateText, row.projectionWindowHours == 24 ? row.forecastPace : nil,
                  featured ? nil : row.projection(now, since: refresh)].compactMap { $0 }.joined(separator: "  ·  "))
                .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
            if let note = row.note {
                Text(note).font(.system(size: 11)).foregroundStyle(t.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(t.ink)
    }
}

private struct ProviderCard: View {
    let provider: String
    let rows: [Pool]
    let snapshot: Snapshot
    let firstRisk: Pool?
    let icon: NSImage?
    let now: Date
    let days: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let t = Theme(scheme)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProviderIcon(provider: provider, image: icon, size: 21)
                Text(provider).font(.system(size: 15, weight: .bold))
            }
            if let risk = firstRisk, let reason = risk.atRiskReason {
                let message = "\(risk.name) · \(reason)"
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").accessibilityLabel("At risk")
                    Text(message).lineLimit(1).minimumScaleFactor(0.85)
                }
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(t.track, in: RoundedRectangle(cornerRadius: 5))
                .help(message)
            }
            ForEach(rows.indices, id: \.self) { index in
                if index != 0 { Rectangle().fill(t.line).frame(height: 0.6) }
                let row = rows[index]
                AllowanceView(row: row, featured: row.pool == firstRisk?.pool && row.window == firstRisk?.window,
                              samples: snapshot.samples(for: row),
                              now: now, refresh: snapshot.refreshedAt, days: days)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(t.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(t.line, lineWidth: 0.8))
    }
}

struct MeterPanel: View {
    let snapshot: Snapshot?
    let now: Date
    let icons: [String: NSImage]
    let reading: Bool
    let error: String?
    let fullHeight: Bool
    @Binding var compact: Bool
    @Binding var days: Int
    let refresh, copy, quit: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timeZone) private var timeZone

    private func action(_ label: String, _ symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 29, height: 27)
                .background(Theme(scheme).card, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme(scheme).line, lineWidth: 0.7))
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }

    private var header: some View {
        let t = Theme(scheme)
        return VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("AI Usage Meter").font(.system(size: 23, weight: .bold))
                    if reading {
                        Text("Refreshing…").font(.caption)
                    } else if let snapshot {
                        let format = Date.FormatStyle(date: .omitted, time: .shortened, timeZone: timeZone)
                        Text("Updated " + snapshot.refreshedAt.formatted(format)).font(.caption)
                            .foregroundStyle(t.secondary)
                    }
                }
                Spacer()
                HStack(spacing: 5) {
                    action("Refresh now", "arrow.clockwise", perform: refresh)
                    action("Copy as text", "doc.on.doc", perform: copy)
                    action("Quit", "power", perform: quit)
                }
            }
            HStack(spacing: 7) {
                Text("History").font(.system(size: 12, weight: .medium))
                HStack(spacing: 1) {
                    ForEach([1, 7], id: \.self) { span in
                        Button {
                            days = span
                        } label: {
                            Text(span == 1 ? "24 hours" : "7 days")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(days == span ? t.card : t.secondary)
                                .padding(.horizontal, 8).frame(height: 21)
                                .background(days == span ? t.ink : .clear, in: RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain).accessibilityAddTraits(days == span ? .isSelected : [])
                    }
                }.padding(2).background(t.track, in: RoundedRectangle(cornerRadius: 7))
                Spacer()
                Button {
                    compact.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text("Compact menu bar").font(.system(size: 11))
                        Capsule().fill(compact ? t.ink : t.track)
                            .frame(width: 25, height: 15)
                            .overlay(alignment: compact ? .trailing : .leading) {
                                Circle().fill(t.card).frame(width: 11, height: 11).padding(2)
                            }
                            .overlay(Capsule().strokeBorder(t.secondary, lineWidth: 0.7))
                    }
                }.buttonStyle(.plain).accessibilityValue(compact ? "On" : "Off")
            }
        }.padding(.horizontal, 15).padding(.top, 13).padding(.bottom, 10)
    }

    private var cards: some View {
        VStack(spacing: 9) {
            if let error {
                Text(error).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let snapshot {
                let risks = snapshot.risks
                let order = (risks.map(\.provider) + providers).reduce(into: [String]()) { names, name in
                    if !names.contains(name) { names.append(name) }
                }
                ForEach(order, id: \.self) { provider in
                    let rows = snapshot.pools.filter { $0.provider == provider }
                    if !rows.isEmpty {
                        ProviderCard(provider: provider, rows: rows, snapshot: snapshot,
                                     firstRisk: risks.first { $0.provider == provider },
                                     icon: icons[provider], now: now, days: days)
                    }
                }
            }
        }.padding(.horizontal, 12).padding(.bottom, 12)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if fullHeight {
                cards
            } else {
                ScrollView { cards }
            }
        }.frame(width: 510).foregroundStyle(Theme(scheme).ink).background(Theme(scheme).base)
    }
}
