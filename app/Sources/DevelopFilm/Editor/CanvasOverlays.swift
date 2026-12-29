import SwiftUI

/// 画布上的手柄。坐标都经 EditSession 的 Geometry 换算, 与渲染像素一致。
struct CanvasOverlays: View {
    @Bindable var session: EditSession
    static let space = "canvas"

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            if session.isEditing, session.sourceSize != .zero {
                switch session.tab {
                case .crop: CropOverlay(session: session)
                case .adjust: if let i = session.edit.masks.firstIndex(where: { $0.id == session.selectedMask }) { MaskOverlay(session: session, index: i) }
                case .portrait: if session.tool == .heal { SpotOverlay(session: session) }
                case .light: LightOverlay(session: session)
                case .film: EmptyView()
                }
                if session.tool != .pan, let p = session.pointer {
                    let r = session.viewRadius(session.tool == .heal ? session.healRadius : session.brushRadius)
                    ContrastRing().frame(width: r * 2, height: r * 2).position(p).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
        .coordinateSpace(.named(Self.space))
        .clipped()
    }
}

/// 黑白双描边, 任何背景上都看得清
private struct ContrastRing: View {
    var body: some View {
        Circle().stroke(.black.opacity(0.5), lineWidth: 3).overlay { Circle().stroke(.white, lineWidth: 1.5) }
    }
}

/// 可拖动的圆形手柄, 命中区 32pt
private struct Handle: View {
    let label: String
    let position: CGPoint
    var isActive = true
    let move: (CGPoint) -> Void
    let end: () -> Void

    var body: some View {
        Circle()
            .fill(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.white))
            .stroke(.white, lineWidth: 2)
            .shadow(radius: 2)
            .frame(width: 14, height: 14)
            .frame(width: 32, height: 32)
            .contentShape(.circle)
            .pointerStyle(.grabIdle)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(CanvasOverlays.space)).onChanged { move($0.location) }.onEnded { _ in end() })
            .position(position)
            .accessibilityLabel(label)
            .accessibilityAdjustableAction { d in
                move(CGPoint(x: position.x, y: position.y + (d == .increment ? -10 : 10)))
                end()
            }
    }
}

// MARK: 局部蒙版

private struct MaskOverlay: View {
    let session: EditSession
    let index: Int

    var body: some View {
        let m = session.edit.masks[index]
        let a = CGPoint(x: CGFloat(m.ax), y: CGFloat(m.ay))
        let b = CGPoint(x: CGFloat(m.bx), y: CGFloat(m.by))
        switch m.kind {
        case .linear:
            let (p, q) = (session.toView(source: a), session.toView(source: b))
            Path { path in
                path.move(to: p)
                path.addLine(to: q)
                // 两端的垂线表示过渡的起止
                let d = CGPoint(x: q.x - p.x, y: q.y - p.y)
                let l = max(1, hypot(d.x, d.y))
                let n = CGPoint(x: -d.y / l * 60, y: d.x / l * 60)
                for c in [p, q] {
                    path.move(to: CGPoint(x: c.x - n.x, y: c.y - n.y))
                    path.addLine(to: CGPoint(x: c.x + n.x, y: c.y + n.y))
                }
            }
            .stroke(.white, lineWidth: 1.5).shadow(color: .black, radius: 1).allowsHitTesting(false)
            Handle(label: "渐变起点", position: p, isActive: false) { v in set { ($0.ax, $0.ay) = uv(v) } } end: { session.endGesture() }
            Handle(label: "渐变终点", position: q) { v in set { ($0.bx, $0.by) = uv(v) } } end: { session.endGesture() }
        case .radial:
            Path { path in
                path.addLines((0..<72).map { i in
                    let t = CGFloat(i) / 72 * 2 * .pi
                    return session.toView(source: CGPoint(x: a.x + cos(t) * b.x, y: a.y + sin(t) * b.y))
                })
                path.closeSubpath()
            }
            .stroke(.white, lineWidth: 1.5).shadow(color: .black, radius: 1).allowsHitTesting(false)
            Handle(label: "径向中心", position: session.toView(source: a), isActive: false) { v in set { ($0.ax, $0.ay) = uv(v) } } end: { session.endGesture() }
            Handle(label: "水平半径", position: session.toView(source: CGPoint(x: a.x + b.x, y: a.y))) { v in
                set { $0.bx = max(0.01, abs(uv(v).0 - $0.ax)) }
            } end: { session.endGesture() }
            Handle(label: "垂直半径", position: session.toView(source: CGPoint(x: a.x, y: a.y + b.y))) { v in
                set { $0.by = max(0.01, abs(uv(v).1 - $0.ay)) }
            } end: { session.endGesture() }
        default: EmptyView()
        }
    }

    private func uv(_ p: CGPoint) -> (Float, Float) {
        let s = session.toSource(p)
        return (Float(s.x), Float(s.y))
    }
    private func set(_ change: (inout Edit.LocalMask) -> Void) {
        session.update("maskHandle") { if $0.masks.indices.contains(index) { change(&$0.masks[index]) } }
    }
}

// MARK: 祛瑕

private struct SpotOverlay: View {
    let session: EditSession

    var body: some View {
        ForEach(Array(session.edit.spots.enumerated()), id: \.offset) { i, s in
            let target = session.toView(source: CGPoint(x: CGFloat(s.x), y: CGFloat(s.y)))
            let from = session.toView(source: CGPoint(x: CGFloat(s.sourceX), y: CGFloat(s.sourceY)))
            let r = max(6, session.viewRadius(s.radius))
            let selected = session.selectedSpot == i
            if selected {
                Path { $0.move(to: from); $0.addLine(to: target) }
                    .stroke(.white, style: StrokeStyle(lineWidth: 1, dash: [3, 3])).allowsHitTesting(false)
                ring(r, from, dashed: true).accessibilityLabel("祛瑕取样 \(i + 1)")
                    .gesture(drag(i) { ($0.sourceX, $0.sourceY) = $1 })
            }
            ring(r, target, dashed: false)
                .opacity(selected ? 1 : 0.55)
                .accessibilityLabel("祛瑕点 \(i + 1)")
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                .gesture(drag(i) { ($0.x, $0.y) = $1 })
                .onTapGesture { session.selectedSpot = i }
        }
    }

    private func ring(_ r: CGFloat, _ p: CGPoint, dashed: Bool) -> some View {
        Circle()
            .stroke(.white, style: StrokeStyle(lineWidth: 1.5, dash: dashed ? [4, 3] : []))
            .shadow(color: .black, radius: 1)
            .frame(width: r * 2, height: r * 2)
            .contentShape(.circle)
            .position(p)
    }

    private func drag(_ i: Int, _ set: @escaping (inout Edit.Spot, (Float, Float)) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(CanvasOverlays.space)).onChanged { g in
            session.selectedSpot = i
            let p = session.toSource(g.location)
            session.update("spotMove") { if $0.spots.indices.contains(i) { set(&$0.spots[i], (Float(p.x), Float(p.y))) } }
        }.onEnded { _ in session.endGesture() }
    }
}

// MARK: 裁剪

private struct CropOverlay: View {
    let session: EditSession
    @State private var start: CGRect?

    private var rect: CGRect {
        let (c, r) = (session.edit.crop, session.imageRect)
        return CGRect(x: r.minX + CGFloat(c.x) * r.width, y: r.minY + CGFloat(c.y) * r.height, width: CGFloat(c.w) * r.width, height: CGFloat(c.h) * r.height)
    }

    var body: some View {
        let r = rect
        // 框外压暗
        Path { $0.addRect(session.imageRect.insetBy(dx: -1, dy: -1)); $0.addRect(r) }
            .fill(.black.opacity(0.55), style: FillStyle(eoFill: true)).allowsHitTesting(false)
        Path { p in
            for i in 1...2 {
                let (x, y) = (r.minX + r.width * CGFloat(i) / 3, r.minY + r.height * CGFloat(i) / 3)
                p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
                p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
            }
        }
        .stroke(.white.opacity(0.55), lineWidth: 0.75).allowsHitTesting(false)
        Rectangle().stroke(.white, lineWidth: 1.5)
            .contentShape(.rect)
            .frame(width: r.width, height: r.height)
            .pointerStyle(.grabIdle)
            .gesture(drag(0, 0))
            .position(x: r.midX, y: r.midY)
            .accessibilityLabel("裁剪框")
        ForEach(Edge.allCases, id: \.self) { e in edge(e, r) }
        ForEach(0..<4, id: \.self) { i in corner(i % 2 == 0 ? -1 : 1, i < 2 ? -1 : 1, r) }
    }

    private func edge(_ e: Edge, _ r: CGRect) -> some View {
        let vertical = e == .leading || e == .trailing
        let (dx, dy): (Int, Int) = switch e {
        case .leading: (-1, 0)
        case .trailing: (1, 0)
        case .top: (0, -1)
        case .bottom: (0, 1)
        }
        let position: FrameResizePosition = switch e {
        case .leading: .leading
        case .trailing: .trailing
        case .top: .top
        case .bottom: .bottom
        }
        return Capsule().fill(.white)
            .frame(width: vertical ? 4 : 28, height: vertical ? 28 : 4)
            .frame(width: vertical ? 20 : max(20, r.width - 40), height: vertical ? max(20, r.height - 40) : 20)
            .contentShape(.rect)
            .pointerStyle(.frameResize(position: position))
            .gesture(drag(dx, dy))
            .position(x: r.midX + CGFloat(dx) * r.width / 2, y: r.midY + CGFloat(dy) * r.height / 2)
            .accessibilityHidden(true)
    }

    private func corner(_ dx: Int, _ dy: Int, _ r: CGRect) -> some View {
        let position: FrameResizePosition = dy < 0 ? (dx < 0 ? .topLeading : .topTrailing) : (dx < 0 ? .bottomLeading : .bottomTrailing)
        return Path { p in
            let c = CGPoint(x: 20, y: 20)
            p.move(to: CGPoint(x: c.x - CGFloat(dx) * 18, y: c.y))
            p.addLine(to: c)
            p.addLine(to: CGPoint(x: c.x, y: c.y - CGFloat(dy) * 18))
        }
        .stroke(.white, style: StrokeStyle(lineWidth: 4, lineJoin: .round))
        .frame(width: 40, height: 40)
        .contentShape(.rect)
        .pointerStyle(.frameResize(position: position))
        .gesture(drag(dx, dy))
        .position(x: r.midX + CGFloat(dx) * r.width / 2, y: r.midY + CGFloat(dy) * r.height / 2)
        .accessibilityHidden(true)
    }

    private func drag(_ dx: Int, _ dy: Int) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(CanvasOverlays.space)).onChanged { g in
            let c = session.edit.crop
            let s = start ?? CGRect(x: CGFloat(c.x), y: CGFloat(c.y), width: CGFloat(c.w), height: CGFloat(c.h))
            start = s
            let r = session.imageRect
            let f = session.geometry.frame
            let d = CGSize(width: g.translation.width / r.width, height: g.translation.height / r.height)
            session.setCropRect(Self.resized(s, dx, dy, d, aspect: session.cropAspect.map { $0 * f.height / f.width }))
        }.onEnded { _ in
            start = nil
            session.endGesture()
        }
    }

    /// 归一化坐标下拖动裁剪框; dx/dy 指明被拖的边, 对侧不动。aspect 为归一化宽高比。
    static func resized(_ s: CGRect, _ dx: Int, _ dy: Int, _ d: CGSize, aspect: CGFloat?) -> CGRect {
        let least: CGFloat = 0.04
        if dx == 0, dy == 0 {
            return CGRect(x: min(max(s.minX + d.width, 0), 1 - s.width), y: min(max(s.minY + d.height, 0), 1 - s.height), width: s.width, height: s.height)
        }
        // 各方向可用的最大尺寸 (不拖的方向以中心为锚)
        let roomW = dx < 0 ? s.maxX : dx > 0 ? 1 - s.minX : 2 * min(s.midX, 1 - s.midX)
        let roomH = dy < 0 ? s.maxY : dy > 0 ? 1 - s.minY : 2 * min(s.midY, 1 - s.midY)
        var w = dx == 0 ? s.width : min(max(s.width + CGFloat(dx) * d.width, least), roomW)
        var h = dy == 0 ? s.height : min(max(s.height + CGFloat(dy) * d.height, least), roomH)
        if let a = aspect {
            if dx == 0 { w = h * a } else if dy == 0 { h = w / a } else if w / a > h { h = w / a } else { w = h * a }
            let k = min(1, roomW / w, roomH / h)
            w *= k; h *= k
        }
        let x = dx < 0 ? s.maxX - w : dx > 0 ? s.minX : s.midX - w / 2
        let y = dy < 0 ? s.maxY - h : dy > 0 ? s.minY : s.midY - h / 2
        return CGRect(x: x, y: y, width: w, height: h)
    }
}
