import SwiftUI

struct CropPanel: View {
    let session: EditSession
    @State private var portrait = false

    private static let ratios: [(String, CGFloat)] = [("1:1", 1), ("5:4", 5 / 4), ("4:3", 4 / 3), ("3:2", 3 / 2), ("16:9", 16 / 9), ("65:24", 65 / 24)]
    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    private var original: CGFloat {
        let f = session.geometry.frame
        return f.width / f.height
    }

    var body: some View {
        SliderRow("拉直", value: Binding { session.edit.crop.angle } set: { session.setAngle($0) }, range: -45...45, format: .one)
            .disabled(!session.hasSource)
        HStack {
            Button("向左旋转", systemImage: "rotate.left") { session.rotate(clockwise: false) }
            Button("向右旋转", systemImage: "rotate.right") { session.rotate() }
            Button("水平翻转", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") { session.flip() }
        }
        .labelStyle(.iconOnly)
        .controlSize(.large)
        .frame(maxWidth: .infinity)
        Divider()
        HStack {
            Text("比例").font(.headline)
            Spacer()
            Picker("方向", selection: $portrait) {
                Image(systemName: "rectangle").accessibilityLabel("横向").tag(false)
                Image(systemName: "rectangle.portrait").accessibilityLabel("竖向").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        LazyVGrid(columns: Self.columns, spacing: 8) {
            ratio("自由", nil)
            ratio("原始", original)
            ForEach(Self.ratios, id: \.0) { r in ratio(portrait ? flipped(r.0) : r.0, portrait ? 1 / r.1 : r.1) }
        }
        // 换照片、旋转后跟着变; 已选比例时以它的方向为准
        .onChange(of: original < 1, initial: true) { _, tall in
            if let a = session.cropAspect, abs(a - 1) > 0.001 { portrait = a < 1 } else { portrait = tall }
        }
        .onChange(of: portrait) { if let a = session.cropAspect, abs(a - 1) > 0.001, (a < 1) != portrait { session.setAspect(1 / a) } }
        Divider()
        Button { session.resetCrop() } label: { Text("复位裁剪").frame(maxWidth: .infinity) }
            .controlSize(.large)
            .disabled(session.edit.crop == .init())
    }

    private func flipped(_ s: String) -> String { s.split(separator: ":").reversed().joined(separator: ":") }

    private func ratio(_ title: String, _ value: CGFloat?) -> some View {
        let selected = value == nil ? session.cropAspect == nil : session.cropAspect.map { abs($0 - value!) < 0.001 } ?? false
        return Toggle(isOn: Binding { selected } set: { _ in session.setAspect(value) }) {
            Text(title).frame(maxWidth: .infinity, minHeight: 24)
        }
        .toggleStyle(.button)
    }
}
