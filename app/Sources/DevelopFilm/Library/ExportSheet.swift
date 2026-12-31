import SwiftUI

struct ExportSheet: View {
    private let ids: [Int64]
    @Environment(\.dismiss) private var dismiss
    @State private var options = ExportSheet.savedOptions()
    @State private var limitsSize: Bool
    @State private var edge: Int
    @AppStorage("export.folder") private var folderPath = URL.picturesDirectory.path
    @State private var picking = false
    @State private var progress: (done: Int, total: Int)?
    @State private var failures: [ExportFailure]?
    @State private var cancelled = false
    @State private var reduced = 0
    @State private var canWrite = true
    @State private var task: Task<Void, Never>?

    init(ids: [Int64]) {
        self.ids = ids
        let o = Self.savedOptions()
        _limitsSize = State(initialValue: o.longEdge != nil)
        _edge = State(initialValue: o.longEdge ?? 2048)
    }

    private var folder: URL { URL(filePath: folderPath, directoryHint: .isDirectory) }
    /// 导出开始后以当时的张数为准, 不随选区变化
    private var count: Int { progress?.total ?? ids.count }
    private var isOriginal: Bool { options.format == .original }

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
                    ToolbarItem(placement: .confirmationAction) { Button("导出", action: start).disabled(ids.isEmpty || task != nil || !canWrite) }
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

    private var form: some View {
        Form {
            Section("预设") {
                HStack {
                    preset("分享", ExportOptions(format: .jpeg, quality: 0.85, longEdge: 2048, colorSpace: .sRGB))
                    preset("高质量", ExportOptions(format: .heif, quality: 0.95, longEdge: nil, colorSpace: .displayP3))
                    preset("印刷 / 归档", ExportOptions(format: .tiff16, quality: 1, longEdge: nil, colorSpace: .displayP3, keepLocation: true))
                        .help("无压缩损失, 并保留拍摄地点")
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
                    Text("原样拷贝源文件, 不包含任何编辑效果; 文件里的拍摄信息与地点 (GPS) 也会一并保留。").font(.callout).foregroundStyle(.secondary)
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
            if cancelled || failures.count < count {
                Button("在访达中显示") { NSWorkspace.shared.open(folder) }.disabled(!canWrite)
            } else {
                // 只在一张都没导出时提供, 否则再导一次会多出重复的文件
                Button("返回修改", action: back)
            }
        }
        .padding(30)
        // 回车由「完成」处理, Esc 也关闭
        .background { Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
    }

    private func summary(_ failures: [ExportFailure]) -> String {
        if cancelled { return "已停止导出, 完成的照片已保留" + (failures.isEmpty ? "" : ", \(failures.count) 张失败") }
        return failures.isEmpty ? "已导出 \(count) 张照片" : "已导出 \(count - failures.count) 张, \(failures.count) 张失败"
    }

    private func back() {
        (failures, progress) = (nil, nil)
        (cancelled, reduced) = (false, 0)
        checkFolder()
    }

    private func checkFolder() { canWrite = FileManager.default.isWritableFile(atPath: folder.path(percentEncoded: false)) }

    private func start() {
        // 数值框在失去焦点时才写回, 先让它提交刚输入的长边
        NSApp.keyWindow?.makeFirstResponder(nil)
        if limitsSize, !isOriginal, edge < 64 { return NSSound.beep() }
        var o = options
        o.longEdge = limitsSize && !isOriginal ? max(64, edge) : nil
        if !o.keepMetadata { o.keepLocation = false }
        if let data = try? JSONEncoder().encode(o) { UserDefaults.standard.set(data, forKey: "export.options") }
        let folder = folder
        progress = (0, ids.count)
        task = Task {
            await EditSession.current?.flush()?.value // 先落库未保存的编辑
            checkFolder()
            guard canWrite else { (progress, task, cancelled) = (nil, nil, false); return } // 回到表单, 那里有说明
            let f = await Exporter.shared.export(ids, options: o, to: folder) { done, total in
                if !cancelled { progress = (done, total) }
            }
            reduced = await Exporter.oversized(ids, o)
            checkFolder()
            failures = f
            task = nil
        }
    }

    private static func savedOptions() -> ExportOptions {
        UserDefaults.standard.data(forKey: "export.options").flatMap { try? JSONDecoder().decode(ExportOptions.self, from: $0) } ?? ExportOptions()
    }
}
