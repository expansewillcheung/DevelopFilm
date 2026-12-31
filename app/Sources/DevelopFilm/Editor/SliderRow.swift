import SwiftUI

/// 编辑滑块: 整行可点, 双击标题复位, 数值可直接输入, 聚焦后方向键微调 (按住 Shift 加大步长)。
struct SliderRow: View {
    private let title: String
    @Binding private var value: Float
    private let range: ClosedRange<Float>
    private let neutral: Float
    private let format: FloatingPointFormatStyle<Float>
    @FocusState private var isFocused: Bool
    @FocusState private var isTyping: Bool
    /// 创建时的取值。界面只读它: 在 body 里读 binding 会订阅整个编辑模型, 任何滑块一动全部重算
    private let current: Float
    private var owner: ObjectIdentifier?

    init(_ title: String, value: Binding<Float>, range: ClosedRange<Float>, neutral: Float = 0,
         format: FloatingPointFormatStyle<Float> = .number.precision(.fractionLength(0))) {
        self.title = title
        _value = value
        current = value.wrappedValue
        self.range = range
        self.neutral = neutral
        self.format = format
    }

    private var isModified: Bool { abs(current - neutral) > 1e-4 }
    private var step: Float { (range.upperBound - range.lowerBound) / 100 }
    private var clamped: Binding<Float> {
        Binding { current } set: { set($0) }
    }
    private func set(_ v: Float) {
        guard v.isFinite else { return }
        value = min(max(v, range.lowerBound), range.upperBound)
    }
    private func nudge(_ n: Float) { set(value + n * step) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .foregroundStyle(isModified ? .primary : .secondary)
                    .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                    .contentShape(.rect)
                    .onTapGesture(count: 2) { value = neutral }
                    .help("双击复位")
                    .accessibilityHidden(true)
                TextField(title, value: clamped, format: format)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .foregroundStyle(isModified ? .primary : .secondary)
                    .frame(width: 56)
                    .focused($isTyping)
                    .onSubmit { // 回车后离开输入框, 单键快捷键与 ⌘Z 才不会被它接走
                        isTyping = false
                        Task { isFocused = true }
                    }
            }
            Slider(value: clamped, in: range, neutralValue: min(max(neutral, range.lowerBound), range.upperBound)) {
                Text(title)
            } onEditingChanged: { editing in
                if editing { isFocused = true } else { EditSession.current?.endGesture() }
            }
            .labelsHidden()
            .controlSize(.small)
            .accessibilityValue(Text(current.formatted(format)))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: nudge(1)
                case .decrement: nudge(-1)
                @unknown default: break
                }
            }
            .accessibilityAction(named: "复位") { value = neutral }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .contentShape(.rect)
        .background(isFocused ? AnyShapeStyle(.quaternary.opacity(0.6)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
        .focusable(true, interactions: .edit)
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            nudge((press.key == .rightArrow ? 1 : -1) * (press.modifiers.contains(.shift) ? 5 : 1))
            return .handled
        }
        .contextMenu { Button("复位", systemImage: "arrow.counterclockwise") { value = neutral } }
    }
}

extension SliderRow: Equatable {
    nonisolated static func == (a: SliderRow, b: SliderRow) -> Bool {
        a.owner != nil && a.owner == b.owner && a.title == b.title && a.current == b.current && a.range == b.range && a.neutral == b.neutral
    }
    /// 数值未变时跳过更新。`owner` 是绑定背后的对象, 换了照片必须重建。
    func skippingUnchanged(owner: AnyObject) -> some View {
        var row = self
        row.owner = ObjectIdentifier(owner)
        return row.equatable()
    }
}

extension FloatingPointFormatStyle<Float> {
    static var ev: Self { .init().precision(.fractionLength(2)) }
    static var one: Self { .init().precision(.fractionLength(1)) }
}

/// 检查器里可折叠的一组控件; 展开状态会记住, 有改动时显示圆点与复位按钮。
struct PanelSection<Content: View>: View {
    private let title: String
    private let isModified: Bool
    private let reset: () -> Void
    @AppStorage private var isOpen: Bool
    private let content: () -> Content

    init(_ title: String, open: Bool = false, isModified: Bool = false, reset: @escaping () -> Void = {}, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.isModified = isModified
        self.reset = reset
        self.content = content
        _isOpen = AppStorage(wrappedValue: open, "editor.section.\(title)")
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            VStack(alignment: .leading, spacing: 4) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
                .padding(.bottom, 4)
        } label: {
            HStack(spacing: 6) {
                Text(title).font(.headline)
                if isModified {
                    Circle().fill(.tint).frame(width: 6, height: 6).accessibilityLabel("已修改")
                }
                Spacer()
                if isModified {
                    Button("复位\(title)", systemImage: "arrow.counterclockwise", action: reset)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("复位\(title)")
                }
            }
            .frame(minHeight: 28)
            .contentShape(.rect)
            .onTapGesture { withAnimation(.snappy) { isOpen.toggle() } }
        }
        Divider()
    }
}
