import Charts
import SwiftUI

private struct PlotPoint {
    let at: Date
    let value: Double
    let run: Int
}

private struct ScrubPoint {
    let at: Date
    let value: Double
    let projected: Bool
}

private final class ChartHover: ObservableObject {
    @Published var date: Date?
}

private struct UsageChart: View {
    let row: Pool
    let samples: [Sample]
    let refresh: Date
    let range: ChartRange
    @StateObject private var hover = ChartHover()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timeZone) private var timeZone

    // Keep the trace open across missing readings. At a reset, draw the drop
    // at its observed time; never interpolate a downward slope across the gap.
    private func points(from start: Date, to end: Date, currentSegmentOnly: Bool) -> [PlotPoint] {
        let latestSegment: Int? = currentSegmentOnly
            ? samples.last(where: { $0.asOf <= end && $0.asOf >= start && $0.usedPercent != nil })?.segment
            : nil
        var result: [PlotPoint] = []
        var previous: Sample?
        var run = 0
        for sample in samples where sample.asOf <= end {
            guard let value = sample.usedPercent else {
                previous = nil
                run += 1
                continue
            }
            if let latestSegment, sample.segment != latestSegment {
                previous = sample
                continue
            }
            if sample.asOf >= start {
                if let last = previous, let old = last.usedPercent {
                    if last.asOf < start {
                        if last.segment == sample.segment {
                            let span = sample.asOf.timeIntervalSince(last.asOf)
                            if span > 0 {
                                let fraction = start.timeIntervalSince(last.asOf) / span
                                let entry = old + fraction * (value - old)
                                result.append(PlotPoint(at: start, value: entry, run: run))
                            }
                        } else if !currentSegmentOnly {
                            result.append(PlotPoint(at: start, value: old, run: run))
                        }
                    }
                    if last.segment != sample.segment && !currentSegmentOnly {
                        result.append(PlotPoint(at: sample.asOf, value: old, run: run))
                    }
                }
                result.append(PlotPoint(at: sample.asOf, value: value, run: run))
            }
            previous = sample
        }
        return result
    }

    private func projectionSegment(
        anchor: PlotPoint,
        domainEnd: Date,
        theme: Theme
    ) -> (points: [PlotPoint], color: Color, hitsLimit: Bool)? {
        guard row.state != "out", let rate = row.projectionRatePph, domainEnd > anchor.at else { return nil }
        if rate <= 0 {
            let endPt = PlotPoint(at: domainEnd, value: anchor.value, run: -2)
            return ([anchor, endPt], theme.usage(anchor.value).opacity(0.65), false)
        }
        let depleteAt: Date
        if let eta = row.runsOutInSeconds {
            depleteAt = refresh.addingTimeInterval(max(0, eta))
        } else {
            let hoursLeft = max(0, 100 - anchor.value) / rate
            depleteAt = anchor.at.addingTimeInterval(hoursLeft * 3600)
        }
        if depleteAt < domainEnd {
            let hitAt = max(anchor.at, depleteAt)
            let hitPt = PlotPoint(at: hitAt, value: 100, run: -2)
            return ([anchor, hitPt], theme.usage(100), true)
        } else {
            let hours = domainEnd.timeIntervalSince(anchor.at) / 3600
            let endValue = min(100, max(anchor.value, anchor.value + rate * hours))
            let endPt = PlotPoint(at: domainEnd, value: endValue, run: -2)
            return ([anchor, endPt], theme.usage(endValue), false)
        }
    }

    private func scrubTarget(
        for date: Date,
        trace: [PlotPoint],
        projection: (points: [PlotPoint], color: Color, hitsLimit: Bool)?
    ) -> ScrubPoint? {
        if let projection, projection.points.count == 2 {
            let p0 = projection.points[0]
            let p1 = projection.points[1]
            if date > p0.at {
                let span = p1.at.timeIntervalSince(p0.at)
                if span > 0 {
                    let clamped = min(date, p1.at)
                    let frac = clamped.timeIntervalSince(p0.at) / span
                    let val = p0.value + frac * (p1.value - p0.value)
                    return ScrubPoint(at: clamped, value: val, projected: true)
                }
            }
        }
        guard let nearest = trace.min(by: {
            abs($0.at.timeIntervalSince(date)) < abs($1.at.timeIntervalSince(date))
        }) else { return nil }
        return ScrubPoint(at: nearest.at, value: nearest.value, projected: false)
    }

    private func scrubTimeText(_ date: Date) -> String {
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: timeZone))
        if range == .day || (range == .period && row.window == "five hour") {
            return time
        }
        let day = date.formatted(Date.FormatStyle(timeZone: timeZone).weekday(.abbreviated))
        return "\(day) \(time)"
    }

    var body: some View {
        let theme = Theme(scheme)
        let windowSpan = row.windowDuration ?? 86400
        let hasFutureReset = range == .period && (row.resetsAt.map { $0 > refresh } ?? false)
        let domainEnd: Date = hasFutureReset ? row.resetsAt! : refresh
        let domainStart: Date = {
            switch range {
            case .period:
                if hasFutureReset {
                    return min(refresh, domainEnd.addingTimeInterval(-windowSpan))
                }
                return refresh.addingTimeInterval(-windowSpan)
            case .day:
                return refresh.addingTimeInterval(-86400)
            case .week:
                return refresh.addingTimeInterval(-7 * 86400)
            }
        }()

        let rawTrace = points(from: domainStart, to: refresh, currentSegmentOnly: hasFutureReset)
        let trace: [PlotPoint] = {
            if !rawTrace.isEmpty { return rawTrace }
            if let used = row.usedPercent {
                let at = min(max(row.asOf ?? refresh, domainStart), refresh)
                return [PlotPoint(at: at, value: used, run: 0)]
            }
            return []
        }()

        let projection = hasFutureReset
            ? trace.last.flatMap { projectionSegment(anchor: $0, domainEnd: domainEnd, theme: theme) }
            : nil
        let scrubbed = hover.date.flatMap { scrubTarget(for: $0, trace: trace, projection: projection) }

        let totalSpan = max(1, domainEnd.timeIntervalSince(domainStart))
        let nowFraction = refresh.timeIntervalSince(domainStart) / totalSpan
        let showNowLabel = hasFutureReset && nowFraction >= 0.20 && nowFraction <= 0.80
        let xTicks: [Date] = showNowLabel ? [domainStart, refresh, domainEnd] : [domainStart, domainEnd]

        let startLabel: String = {
            switch range {
            case .period:
                if hasFutureReset { return "Start" }
                return row.window == "five hour" ? "5h ago" : "7d ago"
            case .day:
                return "24h ago"
            case .week:
                return "7d ago"
            }
        }()
        let endLabel = hasFutureReset ? "Reset" : "Now"

        ZStack(alignment: .top) {
            Chart {
                ForEach([0, 50, 100], id: \.self) { y in
                    RuleMark(y: .value("Percent used", y))
                        .lineStyle(StrokeStyle(lineWidth: 0.6, dash: y == 50 ? [2, 3] : []))
                        .foregroundStyle(theme.line)
                }

                if hasFutureReset {
                    LineMark(x: .value("Time", domainStart), y: .value("Used", 0.0),
                             series: .value("Series", "EvenPace"))
                        .lineStyle(StrokeStyle(lineWidth: 0.9, dash: [2, 3]))
                        .foregroundStyle(theme.secondary.opacity(0.42))
                    LineMark(x: .value("Time", domainEnd), y: .value("Used", 100.0),
                             series: .value("Series", "EvenPace"))
                        .lineStyle(StrokeStyle(lineWidth: 0.9, dash: [2, 3]))
                        .foregroundStyle(theme.secondary.opacity(0.42))

                    RuleMark(x: .value("Now", refresh))
                        .lineStyle(StrokeStyle(lineWidth: 0.9, dash: [2, 2]))
                        .foregroundStyle(theme.secondary.opacity(0.55))
                }

                ForEach(trace.indices, id: \.self) { i in
                    let point = trace[i]
                    AreaMark(x: .value("Time", point.at), y: .value("Used", point.value),
                             series: .value("Series", "Area-\(point.run)"))
                        .foregroundStyle(theme.areaGradient)
                    LineMark(x: .value("Time", point.at), y: .value("Used", point.value),
                             series: .value("Series", "Run-\(point.run)"))
                        .lineStyle(StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(theme.chartGradient)
                        .alignsMarkStylesWithPlotArea()
                    if i == trace.count - 1 || i == 0 || trace[i - 1].run != point.run {
                        PointMark(x: .value("Time", point.at), y: .value("Used", point.value))
                            .symbolSize(16)
                            .foregroundStyle(theme.usage(point.value))
                    }
                }

                if let projection {
                    ForEach(projection.points.indices, id: \.self) { i in
                        let pt = projection.points[i]
                        LineMark(x: .value("Time", pt.at), y: .value("Used", pt.value),
                                 series: .value("Series", "Projection"))
                            .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [4, 3]))
                            .foregroundStyle(projection.color)
                    }
                    if let target = projection.points.last {
                        PointMark(x: .value("Time", target.at), y: .value("Used", target.value))
                            .symbolSize(projection.hitsLimit ? 24 : 12)
                            .foregroundStyle(projection.color)
                    }
                }

                if let scrubbed {
                    RuleMark(x: .value("Hover", scrubbed.at))
                        .lineStyle(StrokeStyle(lineWidth: 1.0))
                        .foregroundStyle(theme.ink.opacity(0.45))
                    PointMark(x: .value("Hover", scrubbed.at), y: .value("Used", scrubbed.value))
                        .symbolSize(48)
                        .foregroundStyle(theme.card)
                    PointMark(x: .value("Hover", scrubbed.at), y: .value("Used", scrubbed.value))
                        .symbolSize(24)
                        .foregroundStyle(theme.usage(scrubbed.value))
                }
            }
            .chartXScale(domain: domainStart...domainEnd, range: .plotDimension(padding: 3))
            .chartYScale(domain: 0...100, range: .plotDimension(padding: 2))
            .chartXAxis {
                AxisMarks(values: xTicks) { tick in
                    let isStart = tick.index == 0
                    let isEnd = tick.index == xTicks.count - 1
                    let anchor: UnitPoint = isStart ? .topLeading : (isEnd ? .topTrailing : .top)
                    let label = isStart ? startLabel : (isEnd ? endLabel : "Now")
                    AxisValueLabel(anchor: anchor) {
                        Text(label)
                            .font(.system(size: 9.5, weight: (!isStart && !isEnd) ? .medium : .regular))
                            .foregroundStyle(theme.secondary)
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: [0, 100]) { tick in
                    AxisValueLabel {
                        Text(tick.as(Int.self) == 100 ? "100%" : "0")
                            .font(.system(size: 9))
                            .foregroundStyle(theme.secondary)
                    }
                }
            }
            .chartLegend(.hidden)
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle()
                        .fill(.clear)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                let plot = geo[proxy.plotAreaFrame]
                                let x = location.x - plot.origin.x
                                if x >= 0 && x <= plot.width, let date: Date = proxy.value(atX: x) {
                                    hover.date = date
                                } else {
                                    hover.date = nil
                                }
                            case .ended:
                                hover.date = nil
                            }
                        }
                }
            }

            if let scrubbed {
                let pct = scrubbed.value.formatted(.number.precision(.fractionLength(0...1)))
                let prefix = scrubbed.projected ? "~" : ""
                Text("\(scrubTimeText(scrubbed.at)) · \(prefix)\(pct)%")
                    .font(.system(size: 9.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(theme.ink)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.card.opacity(0.95), in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.line, lineWidth: 0.7))
                    .offset(y: -4)
                    .allowsHitTesting(false)
            } else if trace.isEmpty {
                Text("No readings")
                    .font(.caption)
                    .foregroundStyle(theme.secondary)
                    .padding(.horizontal, 5)
                    .background(theme.card)
                    .frame(maxHeight: .infinity)
            }
        }
        .accessibilityLabel("Percent used chart (\(range.rawValue))")
    }
}

private struct MetricCell: View {
    let label: String
    let value: String
    var detail: String? = nil
    var valueColor: Color? = nil
    var muted: Bool = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let t = Theme(scheme)
        VStack(alignment: .leading, spacing: 1.5) {
            Text(label)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(t.muted)
                .textCase(.uppercase)
            Text(value)
                .font(.system(size: 12, weight: muted ? .medium : .semibold))
                .monospacedDigit()
                .foregroundStyle(valueColor ?? (muted ? t.secondary : t.ink))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            if let detail {
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(valueColor?.opacity(0.85) ?? t.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AllowanceView: View {
    let row: Pool
    let samples: [Sample]
    let now, refresh: Date
    let range: ChartRange
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        let t = Theme(scheme)
        let resetPassed = row.isResetPassed(at: now)
        let color = row.displayColor(theme: t, at: now)
        let forecast = row.forecastSummary(now, since: refresh)
        let hourly = row.shortHourlyBurn
        let elapsed = row.elapsedFraction(at: now)
        let alert = row.effectiveAlertLabel(at: now)
        let isOut = !resetPassed && row.state == "out"
        let isUrgent = !resetPassed && (forecast.urgent || row.atRisk == true)
        let stale = row.isStale(at: now)

        VStack(alignment: .leading, spacing: 7) {
            // Header: pool name, alert pill, reading age, and percentage
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(row.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
                if let alert {
                    Text(alert)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(isOut ? t.alertFg : t.warnFg)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(isOut ? t.alertBg : t.warnBg, in: Capsule())
                } else if resetPassed {
                    Text("Reset")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(t.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(t.track, in: Capsule())
                }
                Spacer(minLength: 4)
                Text(row.shortAge(now))
                    .font(.system(size: 10, weight: stale ? .semibold : .regular))
                    .foregroundStyle(stale ? t.warnFg : t.muted)
                    .monospacedDigit()
                Text(row.percentText)
                    .font(.system(size: 18, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }

            // Full-width progress bar with subtle current-period elapsed marker
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    if let used = row.usedPercent {
                        Capsule().fill(t.track)
                        Capsule()
                            .fill(color.opacity(resetPassed ? 0.55 : 1.0))
                            .frame(width: max(used > 0 ? 4 : 0, geo.size.width * min(100, max(0, used)) / 100))
                    } else {
                        Capsule()
                            .strokeBorder(t.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }
                    if let elapsed {
                        let x = min(geo.size.width - 4, max(0, geo.size.width * elapsed - 2))
                        ZStack {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(t.card)
                                .frame(width: 4, height: 11)
                            RoundedRectangle(cornerRadius: 1)
                                .fill(t.ink.opacity(0.75))
                                .frame(width: 2, height: 9)
                        }
                        .offset(x: x)
                    }
                }
            }
            .frame(height: 5)

            // Structured 2x2 metrics on the left + larger trend chart on the right
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 10) {
                        MetricCell(
                            label: "Resets",
                            value: row.shortReset(now),
                            detail: row.resetClock(timeZone: timeZone),
                            muted: row.resetsAt == nil || resetPassed
                        )
                        MetricCell(
                            label: "Forecast",
                            value: forecast.value,
                            detail: forecast.detail,
                            valueColor: isUrgent ? (isOut || row.runsOutBeforeReset == true ? t.alertFg : t.warnFg) : nil,
                            muted: !isUrgent && (forecast.value == "Holding steady" || forecast.value == "Need history" || forecast.value == "Stale reading" || forecast.value == "Unavailable" || forecast.value == "Reset passed")
                        )
                    }
                    HStack(alignment: .top, spacing: 10) {
                        MetricCell(
                            label: "Last hour",
                            value: hourly.value,
                            muted: hourly.muted
                        )
                        if let weeklyPace = row.shortWeeklyPace {
                            MetricCell(
                                label: "24h pace",
                                value: weeklyPace.value,
                                muted: weeklyPace.muted
                            )
                        } else {
                            MetricCell(
                                label: "Period",
                                value: elapsed.map { "\(Int(($0 * 100).rounded()))% elapsed" } ?? (resetPassed ? "Reset passed" : "Not started"),
                                muted: true
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                UsageChart(row: row, samples: samples, refresh: refresh, range: range)
                    .frame(width: 215, height: 74)
            }

            if let note = row.formattedNote(timeZone: timeZone) {
                Text(note)
                    .font(.system(size: 10.5))
                    .foregroundStyle(t.secondary)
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
    let range: ChartRange
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        let t = Theme(scheme)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProviderIcon(provider: provider, image: icon, size: 22)
                Text(provider).font(.system(size: 15.5, weight: .bold))
            }
            if let risk = firstRisk {
                let message = risk.bannerMessage(now, since: snapshot.refreshedAt, timeZone: timeZone)
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(t.alertFg)
                        .padding(.top, 1)
                        .accessibilityLabel("At risk")
                    Text(message)
                        .foregroundStyle(t.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 11.5, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(t.alertBg, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(t.alertBorder, lineWidth: 0.6))
            }
            ForEach(rows.indices, id: \.self) { index in
                if index != 0 { Rectangle().fill(t.line).frame(height: 0.6) }
                let row = rows[index]
                AllowanceView(
                    row: row,
                    samples: snapshot.samples(for: row),
                    now: now,
                    refresh: snapshot.refreshedAt,
                    range: range
                )
            }
        }
        .padding(14)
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
    let panelWidth: CGFloat
    let columns: Int
    var topInset: CGFloat = 0
    @Binding var compact: Bool
    @Binding var range: ChartRange
    @Binding var alertsEnabled: Bool
    let refresh, copy, quit: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timeZone) private var timeZone

    private func action(_ label: String, _ symbol: String, active: Bool = false, perform: @escaping () -> Void) -> some View {
        let t = Theme(scheme)
        return Button(action: perform) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(active ? t.ink : t.secondary)
                .frame(width: 29, height: 27)
                .background(active ? t.track : t.card, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(t.line, lineWidth: 0.7))
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
    }

    private var rangePicker: some View {
        let t = Theme(scheme)
        return HStack(spacing: 1) {
            ForEach(ChartRange.allCases) { option in
                Button {
                    range = option
                } label: {
                    Text(option.rawValue)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(range == option ? t.card : t.secondary)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(range == option ? t.ink : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(range == option ? .isSelected : [])
            }
        }
        .padding(2)
        .background(t.track, in: RoundedRectangle(cornerRadius: 7))
    }

    private var compactToggle: some View {
        let t = Theme(scheme)
        return Button {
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
        }
        .buttonStyle(.plain)
        .accessibilityValue(compact ? "On" : "Off")
    }

    private var periodLegend: some View {
        let t = Theme(scheme)
        return HStack(spacing: 10) {
            HStack(spacing: 4) {
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 4))
                    p.addLine(to: CGPoint(x: 14, y: 4))
                }
                .stroke(t.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1.1, dash: [2, 2]))
                .frame(width: 14, height: 8)
                Text("Even pace")
            }
            HStack(spacing: 4) {
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 4))
                    p.addLine(to: CGPoint(x: 14, y: 4))
                }
                .stroke(t.secondary.opacity(0.85), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [4, 2.5]))
                .frame(width: 14, height: 8)
                Text("Projected")
            }
        }
        .font(.system(size: 10))
        .foregroundStyle(t.muted)
    }

    private var header: some View {
        let t = Theme(scheme)
        let titleBlock = VStack(alignment: .leading, spacing: 2) {
            Text("AI Usage Meter").font(.system(size: 20, weight: .bold))
            if reading {
                Text("Refreshing…").font(.caption).foregroundStyle(t.secondary)
            } else if let snapshot {
                let format = Date.FormatStyle(date: .omitted, time: .shortened, timeZone: timeZone)
                Text("Updated " + snapshot.refreshedAt.formatted(format))
                    .font(.caption)
                    .foregroundStyle(t.secondary)
            }
        }
        let buttons = HStack(spacing: 5) {
            action(alertsEnabled ? "Usage notifications: On" : "Usage notifications: Off",
                   alertsEnabled ? "bell.fill" : "bell.slash",
                   active: alertsEnabled) {
                alertsEnabled.toggle()
            }
            action("Refresh now (⌘R)", "arrow.clockwise", perform: refresh)
            action("Copy as text", "doc.on.doc", perform: copy)
            action("Quit", "power", perform: quit)
        }
        return Group {
            if columns > 1 {
                HStack(spacing: 14) {
                    titleBlock
                    Spacer(minLength: 10)
                    if range == .period {
                        periodLegend
                    }
                    rangePicker
                    compactToggle
                    buttons
                }
            } else {
                VStack(spacing: 10) {
                    HStack {
                        titleBlock
                        Spacer()
                        buttons
                    }
                    HStack(spacing: 8) {
                        rangePicker
                        Spacer()
                        compactToggle
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12 + topInset)
        .padding(.bottom, 10)
    }

    private func activeRisks(in snapshot: Snapshot) -> [Pool] {
        snapshot.risks.filter { !$0.isResetPassed(at: now) }
    }

    private func orderedProviders(in snapshot: Snapshot) -> (shown: [String], hidden: [String]) {
        let vis = visibleProviders(in: snapshot.pools)
        let riskOrder = activeRisks(in: snapshot).map(\.provider)
        let ordered = (riskOrder + vis.shown).reduce(into: [String]()) { names, name in
            if vis.shown.contains(name) && !names.contains(name) { names.append(name) }
        }
        return (ordered, vis.hidden)
    }

    private func splitIntoTwoColumns(_ order: [String], snapshot: Snapshot, risks: [Pool]) -> ([String], [String]) {
        func weight(_ provider: String) -> Int {
            let count = snapshot.pools.filter { $0.provider == provider }.count
            let hasBanner = risks.contains { $0.provider == provider }
            return count * 12 + 5 + (hasBanner ? 4 : 0)
        }
        guard let first = order.first else { return ([], []) }
        let rest = Array(order.dropFirst())
        let firstW = weight(first)
        if rest.count <= 8 {
            var bestMask = 0
            var bestDiff = Int.max
            let limit = 1 << rest.count
            for mask in 0..<limit {
                var leftW = firstW
                var rightW = 0
                for i in 0..<rest.count {
                    if (mask & (1 << i)) != 0 { leftW += weight(rest[i]) }
                    else { rightW += weight(rest[i]) }
                }
                guard rightW > 0 else { continue }
                let diff = abs(leftW - rightW)
                if diff < bestDiff {
                    bestDiff = diff
                    bestMask = mask
                }
            }
            var left = [first]
            var right: [String] = []
            for i in 0..<rest.count {
                if (bestMask & (1 << i)) != 0 { left.append(rest[i]) }
                else { right.append(rest[i]) }
            }
            return (left, right)
        }
        var left = [first]
        var right: [String] = []
        var leftW = firstW
        var rightW = 0
        for provider in rest {
            let w = weight(provider)
            if leftW <= rightW {
                left.append(provider)
                leftW += w
            } else {
                right.append(provider)
                rightW += w
            }
        }
        return (left, right)
    }

    @ViewBuilder
    private func card(for provider: String, snapshot: Snapshot, risks: [Pool]) -> some View {
        let rows = snapshot.pools.filter { $0.provider == provider }
        ProviderCard(
            provider: provider,
            rows: rows,
            snapshot: snapshot,
            firstRisk: risks.first { $0.provider == provider },
            icon: icons[provider],
            now: now,
            range: range
        )
    }

    private var cards: some View {
        let t = Theme(scheme)
        return VStack(spacing: 10) {
            if let error {
                Text(error).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let snapshot {
                let risks = activeRisks(in: snapshot)
                let (order, hidden) = orderedProviders(in: snapshot)
                if columns > 1 && order.count >= 2 {
                    let (left, right) = splitIntoTwoColumns(order, snapshot: snapshot, risks: risks)
                    HStack(alignment: .top, spacing: 10) {
                        VStack(spacing: 10) {
                            ForEach(left, id: \.self) { provider in
                                card(for: provider, snapshot: snapshot, risks: risks)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        VStack(spacing: 10) {
                            ForEach(right, id: \.self) { provider in
                                card(for: provider, snapshot: snapshot, risks: risks)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    ForEach(order, id: \.self) { provider in
                        card(for: provider, snapshot: snapshot, risks: risks)
                    }
                }
                if !hidden.isEmpty {
                    Text("Not installed: " + hidden.joined(separator: ", "))
                        .font(.system(size: 10.5))
                        .foregroundStyle(t.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if fullHeight {
                cards
            } else {
                ScrollView { cards }
            }
        }
        .frame(width: panelWidth)
        .foregroundStyle(Theme(scheme).ink)
        .background(Theme(scheme).base)
    }
}
