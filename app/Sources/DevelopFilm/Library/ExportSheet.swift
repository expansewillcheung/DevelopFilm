import SwiftUI

struct ExportSheet: View {
    private let ids: [Int64]
    @Environment(\.dismiss) private var dismiss
    @State private var options = ExportOptions.saved
    @State private var limitsSize: Bool
    @State private var edge: Int
    @AppStorage("export.folder") private var folderPath = URL.picturesDirectory.path
    @State private var picking = false
    @State private var progress: (done: Int, total: Int)?
    @State private var failures: [ExportFailure]?
    @State private var cancelled = false
    @State private var reduced = 0
    @State private var canWrite = true
    /// 导出前的检查结果; nil = 还没查完
    @State private var oversized: Int?
    @State private var located: (all: Int, raw: Int)?
    @State private var askRaw = false
    @State private var task: Task<Void, Never>?

    init(ids: [Int64]) {
        self.ids = ids
        let o = ExportOptions.saved
        _limitsSize = State(initialValue: o.longEdge != nil)
        _edge = State(initialValue: o.longEdge ?? 2048)
    }

    private var folder: URL { URL(filePath: folderPath, directoryHint: .isDirectory) }
    /// 导出开始后以当时的张数为准, 不随选区变化
    private var count: Int { progress?.total ?? ids.count }
    private var isOriginal: Bool { options.format == .original }
    private var longEdge: Int? { limitsSize && !isOriginal ? max(64, edge) : nil }

    var body: some View {
        NavigationStack {
            Group {
                if let failures { finished(failures) } else if let progress { running(progress) } else { form }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("导出 \(count) 张照片")
            .toolbar {
                if failures == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { if let task { cancelled = true; task.cancel() } else { dismiss() } }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("导出", action: begin).disabled(ids.isEmpty || task != nil || !canWrite || (isOriginal && !options.keepLocation && located == nil)) }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                }
            }
        }
        .frame(width: 500, height: 560)
        .interactiveDismissDisabled(task != nil && failures == nil)
        .onChange(of: folderPath, initial: true) { checkFolder() }
        // 接上硬盘, 或在访达里建好文件夹再回来
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in checkFolder() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in checkFolder() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { r in
            if case .success(let u) = r, let f = u.first { folderPath = f.path }
        }
    }

    private struct SizeKey: Hashable { let edge: Int?, original: Bool }

    private var form: some View {
        Form {
            Section("预设") {
                HStack {
                    ForEach(ExportOptions.presets, id: \.title) { preset($0.title, $0.options) }
                }
            }
            Section("格式") {
                Picker("文件格式", selection: $options.format) { ForEach(ExportOptions.Format.allCases) { Text($0.title).tag($0) } }
                if options.format.hasQuality {
                    Slider(value: $options.quality, in: 0.3...1) { Text("质量 \(Int((options.quality * 100).rounded()))%").monospacedDigit() }
                        .accessibilityValue("\(Int(options.quality * 100))%")
                }
                if options.format == .heif { Toggle("10 位色深", isOn: $options.bitDepth10) }
                if isOriginal {
                    Text("原样拷贝源文件, 不包含任何编辑效果; 拍摄信息与机身序列号会保留。合并显示的 RAW + JPEG 会一起导出。").font(.callout).foregroundStyle(.secondary)
                    Toggle("保留拍摄地点", isOn: $options.keepLocation)
                    Text(locationNote).font(.callout).foregroundStyle(.secondary)
                } else {
                    Picker("色彩空间", selection: $options.colorSpace) { ForEach(ExportOptions.Space.allCases) { Text($0.title).tag($0) } }
                }
            }
            if !isOriginal {
                Section("尺寸") {
                    Toggle("限制长边", isOn: $limitsSize)
                    if limitsSize {
                        HStack {
                            TextField("长边像素", value: $edge, format: .number.grouping(.never))
                            Menu("常用") { ForEach([1080, 1600, 2048, 3000, 4096, 6000], id: \.self) { n in Button("\(String(n)) 像素") { edge = n } } }.fixedSize()
                        }
                        if edge < 64 { Text("长边至少 64 像素。").font(.callout).foregroundStyle(.red) }
                    }
                    if let oversized, oversized > 0 { Text("\(oversized) 张超过 \(String(ImageSupport.maxEdge)) 像素, 会缩小到长边 \(String(ImageSupport.maxEdge)) 像素导出。").font(.callout).foregroundStyle(.secondary) }
                }
                Section("信息") {
                    Toggle("保留拍摄信息 (EXIF)", isOn: $options.keepMetadata)
                    Toggle("保留拍摄地点", isOn: $options.keepLocation).disabled(!options.keepMetadata)
                    if options.keepLocation, options.keepMetadata { Text("导出的文件会带有拍摄地点 (GPS)。对外分享前请确认。").font(.callout).foregroundStyle(.secondary) }
                }
            }
            Section("存储") {
                LabeledContent("位置") {
                    HStack {
                        Text(folder.lastPathComponent).lineLimit(1).truncationMode(.middle).help(folderPath)
                        Button("选择…") { picking = true }
                    }
                }
                if !canWrite { Text("找不到这个文件夹, 或没有写入权限。请重新选择。").font(.callout).foregroundStyle(.red) }
                TextField("文件名后缀", text: $options.suffix, prompt: Text("例如 -web"))
                Text("同名文件会自动加序号, 不会覆盖已有文件。").font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .task(id: SizeKey(edge: longEdge, original: isOriginal)) {
            var o = options
            o.longEdge = longEdge
            oversized = nil
            let n = await Exporter.oversized(ids, o)
            if !Task.isCancelled { oversized = n }
        }
        .task(id: isOriginal) {
            guard isOriginal, located == nil else { return }
            let n = await Exporter.located(ids)
            if !Task.isCancelled { located = n }
        }
        .confirmationDialog("\(located?.raw ?? 0) 张 RAW 带有拍摄地点", isPresented: $askRaw) {
            Button("仍带地点导出") { start(rawWithLocation: true) }
            Button("跳过这些") { start() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("RAW 里的地点无法安全去除。其余文件会去掉地点后导出。")
        }
    }

    private var locationNote: String {
        guard let n = located else { return "正在检查哪些照片带有拍摄地点…" }
        if n.all == 0 { return "没有发现带拍摄地点的照片。" }
        if options.keepLocation { return "\(n.all) 张带有拍摄地点 (GPS 或地名), 会随文件导出。对外分享前请确认。" }
        return "\(n.all) 张带有拍摄地点。" + (n.raw > 0 ? "其中 \(n.raw) 张在 RAW 里, 无法安全去除, 导出时会先询问; 其余会去掉。" : "导出的文件会去掉地点, 画面不重新压缩。")
    }

    private func preset(_ title: String, _ o: ExportOptions) -> some View {
        Button(title) {
            let suffix = options.suffix
            options = o
            options.suffix = suffix
            limitsSize = o.longEdge != nil
            if let e = o.longEdge { edge = e }
        }
        .frame(maxWidth: .infinity)
    }

    private func running(_ p: (done: Int, total: Int)) -> some View {
        ProgressView(value: Double(p.done), total: Double(max(p.total, 1))) {
            Text(cancelled ? "正在停止…" : "正在导出 \(min(p.done + 1, p.total)) / \(p.total)").monospacedDigit()
        }
        .padding(50)
    }

    private func finished(_ failures: [ExportFailure]) -> some View {
        VStack(spacing: 14) {
            Image(systemName: failures.isEmpty && !cancelled ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 44)).foregroundStyle(failures.isEmpty && !cancelled ? .green : .orange).accessibilityHidden(true)
            Text(summary(failures)).font(.title2.bold())
            if reduced > 0 { Text("其中 \(reduced) 张超过 \(String(ImageSupport.maxEdge)) 像素, 已缩小到长边 \(String(ImageSupport.maxEdge)) 像素导出。").foregroundStyle(.secondary).multilineTextAlignment(.center) }
            if !failures.isEmpty {
                List(failures, id: \.self) { f in
                    VStack(alignment: .leading) { Text(f.name).bold(); Text(f.reason).font(.callout).foregroundStyle(.secondary) }.textSelection(.enabled)
                }
            }
            HStack {
                Button("在访达中显示") { NSWorkspace.shared.open(folder) }.disabled(!canWrite)
                // 有照片已完整导出时不提供, 否则再导一次会多出重复的文件
                if !cancelled, failures.count >= count { Button("返回修改", action: back) }
            }
        }
        .padding(30)
        // 回车由「完成」处理, Esc 也关闭
        .background { Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
    }

    private func summary(_ failures: [ExportFailure]) -> String {
        if cancelled { return "已停止导出, 完成的照片已保留" + (failures.isEmpty ? "" : ", \(failures.count) 张没有完整导出") }
        return failures.isEmpty ? "已导出 \(count) 张照片" : "已导出 \(count - failures.count) 张, \(failures.count) 张没有完整导出"
    }

    private func back() {
        (failures, progress) = (nil, nil)
        (cancelled, reduced) = (false, 0)
        checkFolder()
    }

    private func checkFolder() { canWrite = FileManager.default.isWritableFile(atPath: folder.path(percentEncoded: false)) }

    private func begin() {
        if isOriginal, !options.keepLocation, let located, located.raw > 0 { askRaw = true } else { start() }
    }

    private func start(rawWithLocation: Bool = false) {
        // 数值框在失去焦点时才写回, 先让它提交刚输入的长边
        NSApp.keyWindow?.makeFirstResponder(nil)
        if limitsSize, !isOriginal, edge < 64 { return NSSound.beep() }
        var o = options
        o.longEdge = longEdge
        o.rawWithLocation = rawWithLocation
        if !isOriginal, !o.keepMetadata { o.keepLocation = false }
        ExportOptions.saved = o
        let folder = folder
        progress = (0, ids.count)
        task = Task {
            await EditSession.current?.flush()?.value // 先落库未保存的编辑
            await EditSession.waitForSaves() // 刚离开的那张可能还没写完
            checkFolder()
            guard canWrite else { (progress, task, cancelled) = (nil, nil, false); return } // 回到表单, 那里有说明
            let f = await Exporter.shared.export(ids, options: o, to: folder) { done, total in
                if !cancelled { progress = (done, total) }
            }
            reduced = cancelled ? 0 : await Exporter.oversized(ids, o) // 中途停下时不知道其中几张已导出
            checkFolder()
            failures = f
            task = nil
        }
    }
}
