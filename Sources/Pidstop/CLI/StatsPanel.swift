import Foundation

/// The TUI's "System" dialog: live meters, CPU/GPU history and one small graph per core
/// (like Activity Monitor's CPU history window).
struct StatsPanel {
    let history: SystemHistory
    let info: SystemInfo

    /// Seconds between samples — the graphs' x axis.
    static let interval = 1.0

    enum Colors {
        /// green → yellow → orange → red
        static let heat = [78, 114, 150, 186, 222, 215, 209, 203]
        /// teal → blue → violet → pink
        static let gpu = [73, 74, 75, 111, 147, 183, 219, 213]
        static let memory = [67, 68, 69, 75, 81, 117, 153, 189]
        static let app = 75, wired = 215, compressed = 177
    }

    enum CoreMode: Equatable {
        case graphs(height: Int)     // one small history graph per core
        case bars                    // one meter line per core (small terminals)
        case hidden
    }

    struct Layout {
        var graphHeight: Int
        var cores: CoreMode
        var rows: Int                // rows of the core grid
        var perRow: Int
        var height: Int
    }

    // MARK: Layout

    /// Picks the richest layout that fits into `maxHeight` rows.
    func layout(width: Int, maxHeight: Int) -> Layout {
        let cores = max(1, info.coreKinds.count)
        let gridWidth = width - 6 - 4

        func grid(cell: Int, gap: Int) -> (rows: Int, perRow: Int) {
            let perRowMax = max(1, (gridWidth + gap) / (cell + gap))
            let rows = (cores + perRowMax - 1) / perRowMax
            return (rows, (cores + rows - 1) / rows)
        }
        let graphGrid = grid(cell: 14, gap: 2)
        let barGrid = grid(cell: 24, gap: 3)

        func make(_ graph: Int, _ mode: CoreMode) -> Layout {
            var h = 2 + 1 + 4 + 1 + (graph + 2) + 1      // borders, padding, meters, gap, history boxes, padding
            var g = graphGrid
            switch mode {
            case .graphs(let core): h += 1 + 2 + g.rows * (1 + core) + (g.rows - 1)
            case .bars: g = barGrid; h += 1 + 2 + g.rows
            case .hidden: break
            }
            return Layout(graphHeight: graph, cores: mode, rows: g.rows, perRow: g.perRow, height: h)
        }
        var candidates: [Layout] = [(8, 3), (7, 3), (6, 3), (6, 2), (5, 2), (4, 2), (4, 1), (3, 1)].map { make($0.0, .graphs(height: $0.1)) }
        if barGrid.rows <= 5 { candidates += [8, 6, 5, 4, 3, 2].map { make($0, .bars) } }
        candidates += [10, 8, 6, 4, 3, 2].map { make($0, .hidden) }
        if let fit = candidates.first(where: { $0.height <= maxHeight }) { return fit }
        var smallest = make(2, .hidden)
        smallest.height = min(maxHeight, smallest.height)
        return smallest
    }

    // MARK: Drawing

    func draw(_ c: inout Canvas, _ r: Rect, _ layout: Layout) {
        c.fill(r, bg: Pal.modalBg)
        var title = Line()
        title.add("System", .fg(Pal.accent, bold: true))
        var caption = Line()
        var facts = [info.chip, info.coreKinds.count == 1 ? "1 core" : "\(info.coreKinds.count) cores"]
        if let g = info.gpuCores { facts.append(g == 1 ? "1 GPU core" : "\(g) GPU cores") }
        facts.append(Self.gigabytes(info.memory, digits: 0))
        caption.add(facts.joined(separator: " · "), .fg(Pal.muted))
        c.box(r, color: Pal.border + 3, title: title, caption: caption)
        drawBottomBorder(&c, r)

        let x0 = r.x + 3, iw = r.w - 6, bottom = r.y + r.h - 1
        guard let s = history.latest, !s.cores.isEmpty else {
            c.text(x0, r.y + 2, "Measuring …", .fg(Pal.muted))
            return
        }

        var y = r.y + 2
        drawMeters(&c, x: x0, y: y, width: iw, s)
        y += 5

        // history boxes
        let boxH = layout.graphHeight + 2
        guard y + boxH <= bottom else { return }
        let gpuSeries = s.gpu != nil
        let cpuValues = history.series(\.cpu)
        if iw >= 76 {
            let leftW = (iw - 2) / 2
            drawHistory(&c, Rect(x: x0, y: y, w: leftW, h: boxH), name: "CPU", value: s.cpu, values: cpuValues, colors: Colors.heat)
            let right = Rect(x: x0 + leftW + 2, y: y, w: iw - leftW - 2, h: boxH)
            if gpuSeries {
                drawHistory(&c, right, name: "GPU", value: s.gpu ?? 0, values: history.series { $0.gpu ?? 0 }, colors: Colors.gpu)
            } else {
                drawHistory(&c, right, name: "Memory", value: s.memory.fraction, values: history.series(\.memory.fraction), colors: Colors.memory)
            }
        } else {
            drawHistory(&c, Rect(x: x0, y: y, w: iw, h: boxH), name: "CPU", value: s.cpu, values: cpuValues, colors: Colors.heat)
        }
        y += boxH + 1

        switch layout.cores {
        case .graphs(let coreH):
            let h = 2 + layout.rows * (1 + coreH) + (layout.rows - 1)
            guard y + h <= bottom else { return }
            drawCores(&c, Rect(x: x0, y: y, w: iw, h: h), s, layout: layout, graphHeight: coreH)
        case .bars:
            let h = 2 + layout.rows
            guard y + h <= bottom else { return }
            drawCores(&c, Rect(x: x0, y: y, w: iw, h: h), s, layout: layout, graphHeight: nil)
        case .hidden:
            break
        }
    }

    private func drawBottomBorder(_ c: inout Canvas, _ r: Rect) {
        let y = r.y + r.h - 1
        var left = Line()
        left.add(" ")
        left.add("esc", .fg(Pal.accent, bold: true))
        left.add(" close ", .fg(Pal.muted))
        c.line(r.x + 2, y, left, max: left.width)

        guard let s = history.latest else { return }
        var right = Line()
        right.add(" Load ", .fg(Pal.muted))
        right.add(s.load.map { Self.decimal($0, digits: 1) }.joined(separator: " · "), .fg(Pal.text))
        if let boot = info.bootTime {
            right.add("   Uptime ", .fg(Pal.muted))
            right.add(Format.uptimeShort(since: boot), .fg(Pal.text))
        }
        right.add(" ")
        if r.w > left.width + right.width + 8 { c.lineRight(r.x + r.w - 2, y, right) }
    }

    private func drawMeters(_ c: inout Canvas, x: Int, y: Int, width: Int, _ s: SystemSample) {
        let labelW = 10, valueW = 9
        let infoW = width >= 96 ? 39 : (width >= 72 ? 30 : 0)
        let legend = infoW >= 32
        let meterW = max(6, width - labelW - valueW - (infoW > 0 ? infoW + 3 : 0))
        let infoX = x + labelW + meterW + valueW + 3

        func row(_ dy: Int, _ label: String, value: String, valueColor: Int, info: Line, meter: (inout Canvas, Int, Int) -> Void) {
            c.text(x, y + dy, label, .fg(255, bold: true))
            meter(&c, x + labelW, y + dy)
            c.text(x + labelW + meterW + valueW - value.count, y + dy, value, .fg(valueColor, bold: true))
            if infoW > 0 { c.line(infoX, y + dy, info, max: infoW) }
        }

        // CPU
        var cpuInfo = Line()
        cpuInfo.add("User ", .fg(Pal.muted))
        cpuInfo.add(Self.percent(s.cpuUser), .fg(Pal.text))
        cpuInfo.add("   System ", .fg(Pal.muted))
        cpuInfo.add(Self.percent(s.cpuSystem), .fg(Pal.text))
        row(0, "CPU", value: Self.percent(s.cpu), valueColor: Self.color(Colors.heat, s.cpu), info: cpuInfo) { c, mx, my in
            c.meter(mx, my, width: meterW, fraction: s.cpu, colors: Colors.heat)
        }

        // GPU
        var gpuInfo = Line()
        if let mem = s.gpuMemory {
            gpuInfo.add(Self.gigabytes(mem, digits: 1), .fg(Pal.text))
            gpuInfo.add(" GPU memory", .fg(Pal.muted))
        }
        if let gpu = s.gpu {
            row(1, "GPU", value: Self.percent(gpu), valueColor: Self.color(Colors.gpu, gpu), info: gpuInfo) { c, mx, my in
                c.meter(mx, my, width: meterW, fraction: gpu, colors: Colors.gpu)
            }
        } else {
            row(1, "GPU", value: "–", valueColor: Pal.muted, info: gpuInfo) { c, mx, my in
                c.text(mx, my, "usage not available", .fg(Pal.muted), max: meterW)
            }
        }

        // Memory, stacked like Activity Monitor: app · wired · compressed
        let m = s.memory
        let total = Double(max(1, m.total))
        let pressure: (String, Int) = m.pressure >= 4 ? ("critical", Pal.red) : (m.pressure >= 2 ? ("elevated", Pal.yellow) : ("normal", Pal.green))
        var memInfo = Line()
        memInfo.add("of \(Self.gigabytes(m.total, digits: 0))", .fg(Pal.muted))
        if legend {
            memInfo.add("   ")
            memInfo.add("App", .fg(Colors.app))
            memInfo.add(" · ", .fg(Pal.faint))
            memInfo.add("Wired", .fg(Colors.wired))
            memInfo.add(" · ", .fg(Pal.faint))
            memInfo.add("Compr.", .fg(Colors.compressed))
        }
        row(2, "Memory", value: Self.gigabytes(m.used, digits: 1), valueColor: pressure.1, info: memInfo) { c, mx, my in
            c.stackedMeter(mx, my, width: meterW, segments: [
                (Double(m.app) / total, Colors.app), (Double(m.wired) / total, Colors.wired), (Double(m.compressed) / total, Colors.compressed),
            ])
        }

        // Network + memory pressure
        var pressureInfo = Line()
        pressureInfo.add(legend ? "Memory pressure " : "Pressure ", .fg(Pal.muted))
        pressureInfo.add(pressure.0, .fg(pressure.1, bold: m.pressure >= 2))
        if m.swapUsed > 0 {
            pressureInfo.add(legend ? "   Swap " : "  Swap ", .fg(Pal.muted))
            pressureInfo.add(Self.gigabytes(m.swapUsed, digits: 1), .fg(Pal.text))
        }
        c.text(x, y + 3, "Network", .fg(255, bold: true))
        var net = Line()
        net.add("↓ ", .fg(Pal.teal, bold: true))
        net.add(Self.rate(s.netIn).padded(12), .fg(Pal.text))
        net.add("↑ ", .fg(Pal.purple, bold: true))
        net.add(Self.rate(s.netOut), .fg(Pal.text))
        c.line(x + labelW, y + 3, net, max: meterW + valueW)
        if infoW > 0 { c.line(infoX, y + 3, pressureInfo, max: infoW) }
    }

    private func drawHistory(_ c: inout Canvas, _ r: Rect, name: String, value: Double, values: [Double], colors: [Int]) {
        var title = Line()
        title.add(name, .fg(255, bold: true))
        let span = Int(Double((r.w - 2) * 2) * Self.interval)
        title.add(span >= 120 ? " · \(span / 60) min" : " · \(span) s", .fg(Pal.muted))
        var caption = Line()
        caption.add(Self.percent(value), .fg(Self.color(colors, value), bold: true))
        c.box(r, color: Pal.border, title: title, caption: caption)
        c.graph(Rect(x: r.x + 1, y: r.y + 1, w: r.w - 2, h: r.h - 2), values: values, colors: colors)
    }

    /// `graphHeight` nil → compact meter lines instead of graphs.
    private func drawCores(_ c: inout Canvas, _ r: Rect, _ s: SystemSample, layout: Layout, graphHeight: Int?) {
        var title = Line()
        title.add("Cores", .fg(255, bold: true))
        var caption = Line()
        if info.performanceCores > 0 {
            caption.add("\(info.performanceCores) performance", .fg(Pal.accent))
            caption.add(" · ", .fg(Pal.muted))
            caption.add("\(info.efficiencyCores) efficiency", .fg(Pal.teal))
        }
        c.box(r, color: Pal.border, title: title, caption: caption)

        let innerX = r.x + 2, innerW = r.w - 4
        let gap = graphHeight == nil ? 3 : 2
        let cellW = (innerW - (layout.perRow - 1) * gap) / layout.perRow
        for (i, core) in s.cores.enumerated() {
            let row = i / layout.perRow, col = i % layout.perRow
            let x = innerX + col * (cellW + gap)
            let y = r.y + 1 + row * ((graphHeight ?? -1) + 2)
            guard y + (graphHeight ?? 0) < r.y + r.h - 1 else { break }
            let kind = i < info.coreKinds.count ? info.coreKinds[i] : .unknown
            c.text(x, y, info.coreLabel(i), .fg(kind == .efficiency ? Pal.teal : Pal.accent, bold: true))
            let pct = Self.percent(core.total)
            c.text(x + cellW - pct.count, y, pct, .fg(Self.color(Colors.heat, core.total)))
            if let graphHeight {
                c.graph(Rect(x: x, y: y + 1, w: cellW, h: graphHeight), values: history.core(i), colors: Colors.heat)
            } else {
                c.meter(x + 4, y, width: max(4, cellW - 4 - 7), fraction: core.total, colors: Colors.heat)
            }
        }
    }

    // MARK: Formatting

    static func color(_ colors: [Int], _ fraction: Double) -> Int {
        colors[max(0, min(colors.count - 1, Int(fraction * Double(colors.count))))]
    }

    static func percent(_ v: Double) -> String { "\(Int((max(0, v) * 100).rounded()))%" }

    static func decimal(_ v: Double, digits: Int) -> String {
        String(format: "%.\(digits)f", v)
    }

    static func gigabytes(_ bytes: UInt64, digits: Int) -> String {
        decimal(Double(bytes) / 1_073_741_824, digits: digits) + " GB"
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        let b = max(0, bytesPerSecond)
        if b < 1024 { return "\(Int(b)) B/s" }
        if b < 1_048_576 { return "\(Int((b / 1024).rounded())) KB/s" }
        return decimal(b / 1_048_576, digits: b < 10 * 1_048_576 ? 1 : 0) + " MB/s"
    }
}

// MARK: - Canvas: meters and graphs

extension Canvas {
    /// Thin bar: "━━━━━━╸─────", colored along a gradient by position.
    mutating func meter(_ x: Int, _ y: Int, width: Int, fraction: Double, colors: [Int]) {
        let filled = max(0, min(1, fraction)) * Double(width)
        for i in 0..<width {
            let color = colors[min(colors.count - 1, i * colors.count / max(1, width))]
            if Double(i) + 1 <= filled {
                put(x + i, y, "━", .fg(color))
            } else if Double(i) + 0.5 <= filled {
                put(x + i, y, "╸", .fg(color))
            } else {
                put(x + i, y, "─", .fg(Pal.faint - 2))
            }
        }
    }

    /// Bar made of consecutive colored parts (fractions of the full width).
    mutating func stackedMeter(_ x: Int, _ y: Int, width: Int, segments: [(Double, Int)]) {
        var bounds: [(Double, Int)] = []
        var acc = 0.0
        for (fraction, color) in segments {
            acc += max(0, fraction)
            bounds.append((min(1, acc) * Double(width), color))
        }
        for i in 0..<width {
            let mid = Double(i) + 0.5
            if let part = bounds.first(where: { mid <= $0.0 }) {
                put(x + i, y, "━", .fg(part.1))
            } else {
                put(x + i, y, "─", .fg(Pal.faint - 2))
            }
        }
    }

    /// Filled area graph from braille dots: two samples per cell, four levels per row,
    /// newest sample on the right. Rows are colored bottom → top along `colors`.
    mutating func graph(_ r: Rect, values: [Double], colors: [Int]) {
        guard r.w > 0, r.h > 0 else { return }
        let levels = r.h * 4
        let needed = r.w * 2
        let recent = Array(values.suffix(needed))
        let offset = needed - recent.count
        let leftDots: [UInt32] = [0x40, 0x04, 0x02, 0x01]    // bottom → top
        let rightDots: [UInt32] = [0x80, 0x20, 0x10, 0x08]

        /// Filled dots for sample `i`; -1 when there is no sample yet.
        func dots(_ i: Int) -> Int {
            let j = i - offset
            guard j >= 0 else { return -1 }
            let v = max(0, min(1, recent[j]))
            return v < 0.005 ? 0 : max(1, Int((v * Double(levels)).rounded()))
        }

        for cx in 0..<r.w {
            let a = dots(cx * 2), b = dots(cx * 2 + 1)
            for row in 0..<r.h {                       // 0 = bottom row
                var bits: UInt32 = 0
                for k in 0..<max(0, min(4, a - row * 4)) { bits |= leftDots[k] }
                for k in 0..<max(0, min(4, b - row * 4)) { bits |= rightDots[k] }
                let y = r.y + r.h - 1 - row
                if bits == 0 {
                    // faint baseline where there is data, so an idle graph still reads as one
                    if row == 0, a >= 0 || b >= 0 { put(r.x + cx, y, "⣀", .fg(Pal.faint - 2)) }
                    continue
                }
                let t = r.h == 1 ? 0 : Double(row) / Double(r.h - 1)
                let color = colors[min(colors.count - 1, Int((t * Double(colors.count - 1)).rounded()))]
                put(r.x + cx, y, Character(UnicodeScalar(0x2800 + bits)!), .fg(color))
            }
        }
    }
}
