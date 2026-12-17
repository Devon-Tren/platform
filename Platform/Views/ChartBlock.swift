import AppKit
import Charts
import SwiftUI

/// A chart an AI put in its reply: a ```chart block of JSON, or a Mermaid `pie`.
struct ChartSpec: Hashable {
    enum Kind: String { case bar, line, area, pie }
    struct Series: Hashable { var name: String; var values: [Double] }

    var type: Kind
    var title: String?
    var unit: String?
    var labels: [String]
    var series: [Series]

    /// Lenient: accepts the documented shape and the usual variants (Chart.js-style `datasets`,
    /// `data: [{label, value}]`, numbers as strings).
    static func parse(_ json: String) -> ChartSpec? {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func number(_ any: Any?) -> Double? {
            if let d = any as? Double { return d }
            if let i = any as? Int { return Double(i) }
            if let s = any as? String { return Double(s.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " %$"))) }
            return nil
        }
        let rawType = ((root["type"] as? String) ?? (root["kind"] as? String) ?? "bar").lowercased()
        let type: Kind = switch rawType {
        case "line", "scatter", "point": .line
        case "area": .area
        case "pie", "donut", "doughnut": .pie
        default: .bar
        }
        let title = (root["title"] as? String)?.trimmingCharacters(in: .whitespaces)
        let unit = (root["unit"] as? String) ?? (root["yLabel"] as? String) ?? (root["y"] as? String)
        var labels = ((root["labels"] ?? root["categories"] ?? root["x"]) as? [Any])?.map { "\($0)" } ?? []
        var series: [Series] = []
        if let list = (root["series"] ?? root["datasets"]) as? [[String: Any]] {
            for (i, s) in list.enumerated() {
                let values = ((s["values"] ?? s["data"]) as? [Any])?.compactMap(number) ?? []
                guard !values.isEmpty else { continue }
                series.append(Series(name: (s["name"] as? String) ?? (s["label"] as? String) ?? "Series \(i + 1)", values: values))
            }
        } else if let points = root["data"] as? [[String: Any]] {
            labels = points.map { "\($0["label"] ?? $0["x"] ?? $0["name"] ?? "")" }
            series = [Series(name: title ?? "Value", values: points.map { number($0["value"] ?? $0["y"]) ?? 0 })]
        } else if let values = (root["values"] as? [Any])?.compactMap(number) {
            series = [Series(name: title ?? "Value", values: values)]
        }
        guard !series.isEmpty else { return nil }
        let length = series.map(\.values.count).max() ?? 0
        if labels.count < length { labels += (labels.count..<length).map { "\($0 + 1)" } }
        return ChartSpec(type: type, title: title?.isEmpty == true ? nil : title, unit: unit, labels: Array(labels.prefix(length)), series: series)
    }
}

/// Six categorical hues, checked for colour-blind separation and at least 3:1 contrast on every surface the default
/// theme draws (islands and cards). Assigned in this order and never cycled: more series fold into "Other".
enum ChartPalette {
    static let colors: [Color] = [0x9887EF, 0x00A888, 0xE76624, 0x338CED, 0xE24D8B, 0x7FA834].map { Color(hex: $0) }
    static let other = Color(hex: 0x7A8A90)
}

struct ChartBlock: View {
    let spec: ChartSpec?
    let source: String
    var kind = "chart"
    @State private var showSource = false
    @State private var showTable = false

    init(source: String) {
        self.source = source
        spec = ChartSpec.parse(source)
    }

    init(spec: ChartSpec, source: String, kind: String) {
        self.spec = spec
        self.source = source
        self.kind = kind
    }

    var body: some View {
        if let spec {
            let folded = Self.fold(spec)
            VisualFrame(kind: kind == "chart" ? "\(spec.type.rawValue) chart" : kind, source: source, showSource: $showSource,
                        image: {
                            let r = ImageRenderer(content: ChartBody(spec: folded).frame(width: 640).padding(16).background(Palette.raised))
                            r.scale = 2
                            return r.nsImage
                        }) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        if let title = spec.title { Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text) }
                        Spacer()
                        Button(showTable ? "Chart" : "Table") { showTable.toggle() }
                            .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Palette.textMuted)
                    }
                    if showTable { DataTable(spec: spec) } else { ChartBody(spec: folded) }
                }
                .padding(14)
            }
        } else {
            CodeBlock(language: "chart", code: source, note: "couldn't read this chart")
        }
    }

    /// Past six series (or pie slices), the rest fold into "Other" so no hue is ever reused.
    static func fold(_ spec: ChartSpec) -> ChartSpec {
        var s = spec
        let limit = ChartPalette.colors.count
        if spec.type == .pie, let values = spec.series.first?.values, values.count > limit {
            let ranked = values.enumerated().sorted { $0.element > $1.element }
            let keep = Set(ranked.prefix(limit - 1).map(\.offset))
            var labels: [String] = []
            var kept: [Double] = []
            var other = 0.0
            for (i, v) in values.enumerated() {
                if keep.contains(i) { labels.append(i < spec.labels.count ? spec.labels[i] : "\(i + 1)"); kept.append(v) } else { other += v }
            }
            s.labels = labels + ["Other"]
            s.series = [ChartSpec.Series(name: spec.series[0].name, values: kept + [other])]
        } else if spec.series.count > limit {
            let rest = spec.series.dropFirst(limit - 1)
            let length = rest.map(\.values.count).max() ?? 0
            let summed = (0..<length).map { i in rest.reduce(0) { $0 + (i < $1.values.count ? $1.values[i] : 0) } }
            s.series = Array(spec.series.prefix(limit - 1)) + [ChartSpec.Series(name: "Other", values: summed)]
        }
        return s
    }
}

private struct ChartPoint: Identifiable {
    let id: Int
    let label: String
    let index: Int
    let series: String
    let value: Double
}

private struct ChartBody: View {
    let spec: ChartSpec
    @State private var hovered: String?

    private var points: [ChartPoint] {
        var out: [ChartPoint] = []
        for s in spec.series {
            for (i, v) in s.values.enumerated() where i < spec.labels.count {
                out.append(ChartPoint(id: out.count, label: spec.labels[i], index: i, series: s.name, value: v))
            }
        }
        return out
    }

    private var seriesNames: [String] { spec.series.map(\.name) }
    private var colors: [Color] { seriesNames.indices.map { seriesNames[$0] == "Other" ? ChartPalette.other : ChartPalette.colors[$0 % ChartPalette.colors.count] } }

    var body: some View {
        if spec.type == .pie { pie } else { cartesian }
    }

    private var cartesian: some View {
        VStack(alignment: .leading, spacing: 10) {
            Chart {
                ForEach(points) { p in marks(p) }
                if let hovered { hoverRule(hovered) }
            }
            .chartForegroundStyleScale(domain: seriesNames, range: colors)
            .chartLegend(.hidden)
            .chartXAxis {
                AxisMarks { _ in
                    AxisValueLabel().font(.system(size: 10.5)).foregroundStyle(Palette.textMuted)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 1)).foregroundStyle(Color.white.opacity(0.06))
                    AxisValueLabel {
                        if let v = value.as(Double.self) { Text(ChartFormat.compact(v)) }
                    }
                    .font(.system(size: 10.5)).foregroundStyle(Palette.textMuted)
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                guard let plot = proxy.plotFrame else { return }
                                let x = location.x - geo[plot].origin.x
                                hovered = proxy.value(atX: x, as: String.self)
                            case .ended:
                                hovered = nil
                            }
                        }
                }
            }
            .frame(height: 220)
            .padding(.top, hovered == nil ? 0 : 0)
            if seriesNames.count > 1 { legend(values: nil) }
            if let unit = spec.unit, !unit.isEmpty {
                Text(unit).font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
            }
        }
    }

    private var unitName: String { spec.unit ?? "Value" }

    @ChartContentBuilder private func marks(_ p: ChartPoint) -> some ChartContent {
        switch spec.type {
        case .line:
            lineMarks(p)
        case .area:
            AreaMark(x: .value("Label", p.label), y: .value(unitName, p.value), stacking: .standard)
                .foregroundStyle(by: .value("Series", p.series))
                .interpolationMethod(.monotone)
                .opacity(0.88)
        default:
            barMark(p)
        }
    }

    @ChartContentBuilder private func lineMarks(_ p: ChartPoint) -> some ChartContent {
        LineMark(x: .value("Label", p.label), y: .value(unitName, p.value))
            .foregroundStyle(by: .value("Series", p.series))
            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            .interpolationMethod(.monotone)
        PointMark(x: .value("Label", p.label), y: .value(unitName, p.value))
            .foregroundStyle(by: .value("Series", p.series))
            .symbolSize(hovered == p.label ? 90 : 52)
    }

    private func barMark(_ p: ChartPoint) -> some ChartContent {
        let width: MarkDimension = .ratio(seriesNames.count > 1 ? 0.8 : 0.6)
        let dimmed = hovered != nil && hovered != p.label
        return BarMark(x: .value("Label", p.label), y: .value(unitName, p.value), width: width)
            .foregroundStyle(by: .value("Series", p.series))
            .position(by: .value("Series", p.series))
            .cornerRadius(3, style: .continuous)
            .opacity(dimmed ? 0.55 : 1)
    }

    private func hoverRule(_ label: String) -> some ChartContent {
        RuleMark(x: .value("Label", label))
            .foregroundStyle(Color.white.opacity(0.18))
            .lineStyle(StrokeStyle(lineWidth: 1))
            .annotation(position: .top, spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                tooltip(for: label)
            }
    }

    private func tooltip(for label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.text)
            ForEach(Array(spec.series.enumerated()), id: \.offset) { i, s in
                if let index = spec.labels.firstIndex(of: label), index < s.values.count {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2).fill(colors[i]).frame(width: 8, height: 8)
                        Text(s.name).font(.system(size: 11)).foregroundStyle(Palette.textMuted)
                        Spacer(minLength: 8)
                        Text(ChartFormat.full(s.values[index], unit: spec.unit)).font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(Palette.text)
                    }
                }
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .frame(minWidth: 140)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
    }

    private var pie: some View {
        let values = spec.series.first?.values ?? []
        let total = max(values.reduce(0, +), .leastNonzeroMagnitude)
        let slices = values.enumerated().map { ChartPoint(id: $0.offset, label: $0.offset < spec.labels.count ? spec.labels[$0.offset] : "\($0.offset + 1)",
                                                          index: $0.offset, series: "", value: $0.element) }
        let names = slices.map(\.label)
        let sliceColors = names.indices.map { names[$0] == "Other" ? ChartPalette.other : ChartPalette.colors[$0 % ChartPalette.colors.count] }
        return HStack(alignment: .center, spacing: 22) {
            Chart(slices) { s in
                SectorMark(angle: .value("Value", s.value), innerRadius: .ratio(0.58), angularInset: 1.5)
                    .cornerRadius(3)
                    .foregroundStyle(by: .value("Label", s.label))
            }
            .chartForegroundStyleScale(domain: names, range: sliceColors)
            .chartLegend(.hidden)
            .frame(width: 170, height: 170)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(slices.enumerated()), id: \.offset) { i, s in
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2).fill(sliceColors[i]).frame(width: 10, height: 10)
                        Text(s.label).font(.system(size: 12)).foregroundStyle(Palette.text).lineLimit(1)
                        Spacer(minLength: 10)
                        Text(ChartFormat.full(s.value, unit: spec.unit)).font(.system(size: 12).monospacedDigit()).foregroundStyle(Palette.textMuted)
                        Text(String(format: "%.0f%%", s.value / total * 100)).font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(Palette.text).frame(width: 40, alignment: .trailing)
                    }
                }
            }
            .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func legend(values: [Double]?) -> some View {
        HStack(spacing: 14) {
            ForEach(Array(seriesNames.enumerated()), id: \.offset) { i, name in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(colors[i]).frame(width: 10, height: 10)
                    Text(name).font(.system(size: 11.5)).foregroundStyle(Palette.textMuted)
                }
            }
        }
    }
}

/// The numbers behind a chart, for reading exact values and for anyone who can't tell the colours apart.
private struct DataTable: View {
    let spec: ChartSpec

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
            GridRow {
                Text("").gridColumnAlignment(.leading)
                ForEach(spec.series, id: \.name) { s in
                    Text(s.name).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Palette.text).gridColumnAlignment(.trailing)
                }
            }
            ForEach(Array(spec.labels.enumerated()), id: \.offset) { i, label in
                GridRow {
                    Text(label).font(.system(size: 11.5)).foregroundStyle(Palette.textMuted)
                    ForEach(spec.series, id: \.name) { s in
                        Text(i < s.values.count ? ChartFormat.full(s.values[i], unit: spec.unit) : "—")
                            .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Palette.text)
                    }
                }
            }
        }
        .textSelection(.enabled)
    }
}

enum ChartFormat {
    static func compact(_ v: Double) -> String {
        let a = abs(v)
        if a >= 1_000_000_000 { return trim(v / 1_000_000_000) + "B" }
        if a >= 1_000_000 { return trim(v / 1_000_000) + "M" }
        if a >= 10_000 { return trim(v / 1_000) + "k" }
        return trim(v)
    }

    static func full(_ v: Double, unit: String?) -> String {
        let number = v.rounded() == v ? Int(v).formatted(.number) : v.formatted(.number.precision(.fractionLength(0...2)))
        guard let unit, !unit.isEmpty, unit.count <= 4 else { return number }
        return unit == "%" ? number + "%" : number + " " + unit
    }

    private static func trim(_ v: Double) -> String {
        v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v)
    }
}
