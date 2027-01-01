import SwiftUI

/// 画布上的灯光手柄。灯可以在画面外, 手柄则停在画布边缘, 总能抓到。
struct LightOverlay: View {
    let session: EditSession

    var body: some View {
        let lights = Array(session.edit.lighting.lights.enumerated())
        // 选中的画在最上面, 重叠时也能抓到
        ForEach(lights.filter { $0.element.id != session.selectedLight }, id: \.element.id) { i, l in light(i + 1, l, false) }
        ForEach(lights.filter { $0.element.id == session.selectedLight }, id: \.element.id) { i, l in light(i + 1, l, true) }
    }

    @ViewBuilder private func light(_ number: Int, _ l: Edit.Light, _ selected: Bool) -> some View {
        let p = session.toView(source: CGPoint(x: CGFloat(l.x), y: CGFloat(l.y)))
        let shown = reachable(p)
        if l.kind == .directional {
            Direction(from: shown, vector: direction(p), length: selected ? 64 : 44).opacity(l.isOn ? 1 : 0.4)
        } else if selected {
            // 半径以原图高度为单位, 画面变换只含等比缩放与旋转, 所以仍是圆
            let d = session.viewRadius(Float(l.radius * session.sourceSize.height / max(session.sourceSize.width, session.sourceSize.height, 1))) * 2
            Circle().stroke(.black.opacity(0.4), lineWidth: 2.5)
                .overlay { Circle().stroke(.white, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])) }
                .frame(width: d, height: d).position(p).allowsHitTesting(false).accessibilityHidden(true)
        }
        LightHandle(label: "\(l.kind.title) \(number)", value: l.isOn ? "强度 \(Int(l.intensity))" : "已关闭", symbol: l.kind.symbol,
                    tint: session.edit.monochrome ? .white : l.tint, position: shown, actual: p, isSelected: selected, isOn: l.isOn) {
            session.selectedLight = l.id
        } move: { v in
            session.updateLight(l.id, "position") { $0.place(at: session.toSource(v)) }
        } end: { session.endGesture() }
    }

    /// 手柄在画布内的位置; 画布外的靠边停放, 并避开底部居中的浮动按钮
    private func reachable(_ p: CGPoint) -> CGPoint {
        let (v, m) = (session.viewSize, CGFloat(20))
        var q = CGPoint(x: min(max(p.x, m), max(m, v.width - m)), y: min(max(p.y, m), max(m, v.height - m)))
        if p.y > v.height, abs(q.x - v.width / 2) < 110 { q.y = max(m, v.height - 66) }
        return q
    }

    /// 平行光从手柄位置射向原图中心; 正好在中心时没有方向
    private func direction(_ p: CGPoint) -> CGVector? {
        let c = session.toView(source: CGPoint(x: 0.5, y: 0.5))
        let (dx, dy) = (c.x - p.x, c.y - p.y)
        let n = hypot(dx, dy)
        return n > 1 ? CGVector(dx: dx / n, dy: dy / n) : nil
    }
}

/// 从手柄边缘伸出的箭头, 表示光照方向
private struct Direction: View {
    let from: CGPoint
    let vector: CGVector?
    let length: CGFloat

    var body: some View {
        if let d = vector {
            let path = Path { p in
                func at(_ along: CGFloat, _ side: CGFloat) -> CGPoint { CGPoint(x: from.x + d.dx * along - d.dy * side, y: from.y + d.dy * along + d.dx * side) }
                p.move(to: at(18, 0))
                p.addLine(to: at(length, 0))
                p.move(to: at(length - 8, 6))
                p.addLine(to: at(length, 0))
                p.addLine(to: at(length - 8, -6))
            }
            path.stroke(.black.opacity(0.5), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                .overlay { path.stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)) }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// 可拖动的灯, 命中区 36pt
private struct LightHandle: View {
    let label: String
    let value: String
    let symbol: String
    let tint: Color
    let position: CGPoint
    /// 灯的真实位置, 可能在画布外
    let actual: CGPoint
    let isSelected: Bool
    let isOn: Bool
    let select: () -> Void
    let move: (CGPoint) -> Void
    let end: () -> Void
    @State private var start: CGPoint?

    var body: some View {
        let side: CGFloat = isSelected ? 30 : 24
        Image(systemName: symbol)
            .font(.system(size: isSelected ? 15 : 12))
            .foregroundStyle(isOn ? tint : .gray)
            .frame(width: side, height: side)
            .background { Circle().fill(.black.opacity(0.6)) }
            .overlay { Circle().stroke(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.white), lineWidth: isSelected ? 3 : 1.5) }
            .shadow(radius: 2)
            .opacity(isOn || isSelected ? 1 : 0.6)
            .frame(width: 36, height: 36)
            .contentShape(.circle)
            .pointerStyle(.grabIdle)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(CanvasOverlays.space)).onChanged { g in
                let s = start ?? position
                if start == nil { start = s; select() }
                move(CGPoint(x: s.x + g.translation.width, y: s.y + g.translation.height))
            }.onEnded { _ in start = nil; end() })
            .onTapGesture(perform: select)
            .position(position)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, select)
            .accessibilityAdjustableAction { d in nudge(0, d == .increment ? -10 : 10) }
            .accessibilityAction(named: "左移") { nudge(-10, 0) }
            .accessibilityAction(named: "右移") { nudge(10, 0) }
    }

    private func nudge(_ x: CGFloat, _ y: CGFloat) {
        move(CGPoint(x: actual.x + x, y: actual.y + y))
        end()
    }
}
