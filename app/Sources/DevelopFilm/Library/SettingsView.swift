import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("通用", systemImage: "gearshape") { GeneralSettings() }
            Tab("选片与 AI", systemImage: "sparkles") { AISettings() }
            Tab("存储", systemImage: "internaldrive") { StorageSettings() }
            Tab("RAW", systemImage: "camera.aperture") { RawSettings() }
        }
        .frame(width: 540, height: 420)
    }
}

private struct GeneralSettings: View {
    @Bindable private var store = LibraryStore.shared
    @AppStorage("import.mode") private var mode = Importer.Mode.reference.rawValue
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Picker("默认导入方式", selection: $mode) {
                Text("保留在原位置").tag(Importer.Mode.reference.rawValue)
                Text("复制到照片文件夹").tag(Importer.Mode.copy.rawValue)
            }
            Toggle("标记后自动前往下一张", isOn: $store.autoAdvance)
            Button("查看全部快捷键 (⌘/)") { openWindow(id: "shortcuts") }
        }
        .formStyle(.grouped)
    }
}

private struct AISettings: View {
    private var store: LibraryStore { .shared }
    @State private var queue = AnalysisQueue.shared
    @State private var confirm = false

    var body: some View {
        Form {
            Section {
                StrictnessSlider()
            } footer: {
                Text("越严格, 建议淘汰的照片越多。只影响建议, 不会改动你的手动标记。").font(.callout).foregroundStyle(.secondary)
            }
            Section("分析") {
                let status = AnalysisStatus(store.counts, live: queue.isRunning ? queue.pending : nil, paused: queue.isPaused)
                LabeledContent("状态", value: status.text)
                ForEach(status.notes, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary) }
                Toggle("暂停后台分析", isOn: $queue.isPaused)
                Button("重新分析全部照片…") { confirm = true }
                    .confirmationDialog("重新分析全部照片?", isPresented: $confirm) {
                        Button("重新分析") {
                            store.perform {
                                try await Catalog.shared.resetAnalysis()
                                AnalysisQueue.shared.start()
                            }
                        }
                    } message: { Text("手动标记、评分、编辑与人物姓名不受影响。照片较多时需要一段时间。") }
                Button("重新分组人物") { store.change { try await Catalog.shared.recluster() } }
                FaceModelNotice()
            }
            Text("所有分析都在这台 Mac 上完成, 照片不会上传。").font(.callout).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

private struct StorageSettings: View {
    @State private var backups: [URL] = []
    @State private var restoring: URL?
    @State private var usage: UInt64?
    @State private var budget = Double(ThumbnailService.shared.budget) / 1e9
    @State private var database: Int64 = 0
    @State private var busy: String?
    @State private var message = ""
    @State private var failed = false

    var body: some View {
        Form {
            Section("缓存") {
                LabeledContent("已使用") {
                    if let usage { Text(Int64(usage), format: .byteCount(style: .file)) } else { ProgressView().controlSize(.small) }
                }
                Slider(value: $budget, in: 1...50, step: 1) { Text("上限 \(Int(budget)) GB").monospacedDigit() } onEditingChanged: { editing in
                    guard !editing else { return }
                    ThumbnailService.shared.budget = UInt64(budget * 1e9)
                    Task { await refresh() }
                }
                Button("清理缓存") {
                    run("正在清理…") {
                        let freed = await ThumbnailService.shared.clear()
                        RawDecoder.shared.trimCaches()
                        Renderer.shared.trimCaches()
                        message = "已释放 \(Int64(freed).formatted(.byteCount(style: .file)))。"
                    }
                }
                Text("缩略图与预览会在需要时重新生成, 原文件与编辑不受影响。").font(.callout).foregroundStyle(.secondary)
            }
            Section("图库数据库") {
                LabeledContent("大小") { Text(database, format: .byteCount(style: .file)) }
                Button("压缩数据库") {
                    run("正在压缩…") {
                        let before = database
                        try await Catalog.shared.compact()
                        await refresh()
                        message = "已完成, 释放 \(max(0, before - database).formatted(.byteCount(style: .file)))。"
                    }
                }
                LabeledContent("最近备份") { Text(backups.first.flatMap(LibraryBackup.date)?.formatted(date: .abbreviated, time: .shortened) ?? "还没有") }
                Button("立即备份") { run("正在备份…") { try await LibraryBackup.make(); message = "已备份。" } }
                Menu("从备份恢复") {
                    ForEach(backups, id: \.self) { b in Button(LibraryBackup.date(of: b)?.formatted() ?? b.lastPathComponent) { restoring = b } }
                }
                .fixedSize()
                .disabled(backups.isEmpty)
                Text("每天自动备份一次, 保留最近 4 天与最近 4 周的备份。备份包含编辑、评分、人物与相簿, 不含照片原文件。").font(.callout).foregroundStyle(.secondary)
                Button("在访达中显示数据文件夹") { NSWorkspace.shared.activateFileViewerSelecting([Catalog.supportDirectory]) }
                    .help("存放图库数据库与备份, 不含照片原文件")
            }
        }
        .formStyle(.grouped)
        .disabled(busy != nil)
        .safeAreaInset(edge: .bottom, spacing: 0) { status } // 固定在底部, 不用滚动就能看到结果
        .task { await refresh() }
        .alert("恢复到这份备份?", isPresented: present($restoring), presenting: restoring) { b in
            Button("恢复并退出") {
                do { try LibraryBackup.scheduleRestore(b); NSApp.terminate(nil) } catch { fail(error) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("DevelopFilm 会退出, 重新打开后生效。当前图库会改名保留, 不会删除。") }
    }

    @ViewBuilder private var status: some View {
        if busy != nil || !message.isEmpty {
            HStack {
                if let busy {
                    ProgressView().controlSize(.small)
                    Text(busy)
                } else if failed {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled)
                } else {
                    Text(message).foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .frame(maxWidth: .infinity)
            .padding(10)
            .background(.bar)
        }
    }

    private func fail(_ error: Error) { (message, failed) = ("失败: \(error.localizedDescription)", true) }

    private func run(_ title: String, _ work: @escaping @MainActor () async throws -> Void) {
        busy = title
        (message, failed) = ("", false)
        Task {
            do { try await work() } catch { fail(error) }
            await refresh()
            busy = nil
        }
    }

    private func refresh() async {
        backups = LibraryBackup.list()
        usage = await ThumbnailService.shared.usage()
        let files = (try? FileManager.default.contentsOfDirectory(at: Catalog.supportDirectory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        // 只算数据库及其 -wal/-shm, 不含 LUT 等子目录
        database = files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

private struct RawSettings: View {
    @State private var status = RawDecoder.rawResourcesStatus
    @State private var progress: Double?
    @State private var error = ""

    var body: some View {
        Form {
            Section("Apple RAW 9") {
                LabeledContent("模型资源") { statusLabel }
                if let progress {
                    ProgressView(value: progress) { Text("正在下载 \(Int(progress * 100))%").monospacedDigit() }
                } else {
                    Button("下载全部机型资源", action: download)
                }
                if !error.isEmpty { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled) }
                Text("RAW 9 用神经网络去马赛克与降噪, 每种机型需要从 Apple 下载一次模型。没有模型或机型不支持时, 自动使用系统中可用的最高版本。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            // 状态由解码器在后台更新, 页面打开时每秒看一眼
            while !Task.isCancelled {
                status = RawDecoder.rawResourcesStatus
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @ViewBuilder private var statusLabel: some View {
        switch status {
        case .ready: Label("已就绪", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .downloading: Label("下载中", systemImage: "arrow.down.circle")
        case .unavailable(let why): Label(why, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .unknown: Text("首次打开 RAW 时检查").foregroundStyle(.secondary)
        }
    }

    private func download() {
        error = ""
        progress = 0
        Task {
            do {
                try await RawDecoder.shared.downloadRawResources { p in Task { @MainActor in if progress != nil { progress = p } } }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
            progress = nil
            status = RawDecoder.rawResourcesStatus
        }
    }
}
