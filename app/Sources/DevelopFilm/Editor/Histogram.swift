import SwiftUI

/// RGB 直方图, 附溢出提示与曝光诊断
struct HistogramView: View {
    let session: EditSession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Canvas { context, size in
                guard let bins = session.histogram, bins.count >= 1024 else { return }
                // 忽略首尾两格, 避免死黑或溢出把其余部分压扁
                let peak = sqrt(Double((0..<4).flatMap { bins[($0 * 256 + 2)..<($0 * 256 + 254)] }.max() ?? 1))
                guard peak > 0 else { return }
                context.blendMode = .plusLighter
                for (c, color) in [Color.red, .green, .blue].enumerated() {
                    var p = Path()
                    p.move(to: CGPoint(x: 0, y: size.height))
                    for i in 0..<256 {
                        let v = min(1, sqrt(Double(bins[c * 256 + i])) / peak)
                        p.addLine(to: CGPoint(x: CGFloat(i) / 255 * size.width, y: size.height * (1 - v)))
                    }
                    p.addLine(to: CGPoint(x: size.width, y: size.height))
                    context.fill(p, with: .color(color.opacity(0.6)))
                }
            }
            .frame(height: 76)
            .background(.black.opacity(0.75), in: .rect(cornerRadius: 8))
            .clipShape(.rect(cornerRadius: 8))
            .accessibilityElement()
            .accessibilityLabel("直方图")
            .accessibilityValue(clipping ?? "没有明显溢出")
            if let clipping {
                Label(clipping, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
            }
            if let r = session.report {
                Text("原片: " + r.notes.joined(separator: " · ") + String(format: " · 光比 %.1f 档", Double(r.range)))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// 当前画面 (含编辑) 的溢出情况
    private var clipping: String? {
        guard let b = session.histogram, b.count >= 1024 else { return nil }
        let total = max(1, b[768..<1024].reduce(0.0) { $0 + Double($1) })
        let high = (0..<3).map { Double(b[$0 * 256 + 255]) }.max()! / total
        let low = Double(b[768]) / total
        var s: [String] = []
        if high > 0.005 { s.append(String(format: "高光溢出 %.1f%%", high * 100)) }
        if low > 0.005 { s.append(String(format: "暗部死黑 %.1f%%", low * 100)) }
        return s.isEmpty ? nil : s.joined(separator: " · ")
    }
}
