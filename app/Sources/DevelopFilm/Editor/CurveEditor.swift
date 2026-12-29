import CDFCore
import SwiftUI

/// 点击加点, 拖动调整, 双击删除。曲线形状由 Rust 核心计算, 与渲染完全一致。
struct CurveEditor: View {
    let session: EditSession
    @State private var channel = Channel.all
    @State private var dragged: Int?

    enum Channel: String, CaseIterable, Identifiable {
        case all = "RGB", r = "红", g = "绿", b = "蓝"
        var id: Self { self }
        var path: WritableKeyPath<Edit, [Edit.CurvePoint]> {
            switch self {
            case .all: \.curve
            case .r: \.curveR
            case .g: \.curveG
            case .b: \.curveB
            }
        }
        var color: Color {
            switch self {
            case .all: .primary
            case .r: .red
            case .g: .green
            case .b: .blue
            }
        }
        var histogramRow: Int {
            switch self {
            case .all: 3
            case .r: 0
            case .g: 1
            case .b: 2
            }
        }
    }

    private static let ends = [Edit.CurvePoint(x: 0, y: 0), Edit.CurvePoint(x: 1, y: 1)]
    private var points: [Edit.CurvePoint] {
        let p = session.edit[keyPath: channel.path]
        return p.count < 2 ? Self.ends : p
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("通道", selection: $channel) {
                ForEach(Channel.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            GeometryReader { g in
                let size = g.size
                ZStack {
                    Canvas { c, s in draw(&c, s) }
                        .contentShape(.rect)
                        .gesture(add(size))
                    ForEach(points.indices, id: \.self) { i in handle(i, size) }
                }
                .coordinateSpace(.named("curve"))
            }
            .aspectRatio(1, contentMode: .fit)
            .padding(8) // 端点手柄不被裁掉
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
            Text("点击加点, 双击删除").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func draw(_ c: inout GraphicsContext, _ s: CGSize) {
        if let b = session.histogram, b.count >= 1024 {
            let row = b[(channel.histogramRow * 256)..<((channel.histogramRow + 1) * 256)]
            let peak = sqrt(Double(row.dropFirst(2).dropLast(2).max() ?? 1))
            if peak > 0 {
                var p = Path()
                p.move(to: CGPoint(x: 0, y: s.height))
                for (i, v) in row.enumerated() {
                    p.addLine(to: CGPoint(x: CGFloat(i) / 255 * s.width, y: s.height * (1 - 0.9 * min(1, sqrt(Double(v)) / peak))))
                }
                p.addLine(to: CGPoint(x: s.width, y: s.height))
                c.fill(p, with: .color(channel.color.opacity(0.15)))
            }
        }
        var grid = Path()
        for i in 0...4 {
            let t = CGFloat(i) / 4
            grid.move(to: CGPoint(x: t * s.width, y: 0)); grid.addLine(to: CGPoint(x: t * s.width, y: s.height))
            grid.move(to: CGPoint(x: 0, y: t * s.height)); grid.addLine(to: CGPoint(x: s.width, y: t * s.height))
        }
        c.stroke(grid, with: .color(.secondary.opacity(0.3)), lineWidth: 0.5)
        let flat = points.flatMap { [$0.x, $0.y] }
        var out = [Float](repeating: 0, count: 128)
        df_curve(flat, UInt32(points.count), &out, 128)
        var line = Path()
        line.addLines(out.enumerated().map { CGPoint(x: CGFloat($0.offset) / 127 * s.width, y: s.height * (1 - CGFloat(min(max($0.element, 0), 1)))) })
        c.stroke(line, with: .color(channel.color), lineWidth: 2)
    }

    private func add(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0).onChanged { g in
            if let i = dragged { return move(i, g.location, size) }
            let x = Float(min(max(g.startLocation.x / size.width, 0), 1))
            var p = points
            let i = p.firstIndex { $0.x > x } ?? p.count
            // 贴着已有点时不再新增
            if p.contains(where: { abs($0.x - x) < 0.025 }) { return }
            p.insert(.init(x: x, y: Float(min(max(1 - g.startLocation.y / size.height, 0), 1))), at: i)
            write(p)
            dragged = i
        }.onEnded { _ in finish() }
    }

    private func handle(_ i: Int, _ size: CGSize) -> some View {
        let p = points[i]
        let at = CGPoint(x: CGFloat(p.x) * size.width, y: CGFloat(1 - p.y) * size.height)
        return Circle()
            .fill(channel.color)
            .stroke(.background, lineWidth: 1.5)
            .frame(width: 11, height: 11)
            .frame(width: 26, height: 26)
            .contentShape(.circle)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("curve")).onChanged { move(i, $0.location, size) }.onEnded { _ in finish() })
            .simultaneousGesture(TapGesture(count: 2).onEnded { remove(i) })
            .position(at)
            .accessibilityLabel("曲线点 \(i + 1)")
            .accessibilityValue("输入 \(Int(p.x * 100)), 输出 \(Int(p.y * 100))")
            .accessibilityAdjustableAction { d in
                move(i, CGPoint(x: at.x, y: at.y + (d == .increment ? -0.02 : 0.02) * size.height), size)
                finish()
            }
            .accessibilityAction(named: "删除") { remove(i) }
    }

    private func move(_ i: Int, _ l: CGPoint, _ size: CGSize) {
        var p = points
        guard p.indices.contains(i) else { return }
        let lo = i == 0 ? 0 : p[i - 1].x + 0.02
        let hi = i == p.count - 1 ? 1 : p[i + 1].x - 0.02
        p[i].x = min(max(Float(l.x / size.width), lo), max(lo, hi))
        p[i].y = Float(min(max(1 - l.y / size.height, 0), 1))
        write(p)
    }

    private func remove(_ i: Int) {
        var p = points
        guard p.count > 2, i > 0, i < p.count - 1 else { return }
        p.remove(at: i)
        write(p)
        finish()
    }

    private func write(_ p: [Edit.CurvePoint]) {
        session.update("curve\(channel.rawValue)") { $0[keyPath: channel.path] = p == Self.ends ? [] : p }
    }
    private func finish() { dragged = nil; session.endGesture() }
}
