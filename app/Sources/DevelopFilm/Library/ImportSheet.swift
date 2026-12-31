import SwiftUI
import UniformTypeIdentifiers

struct ImportSheet: View {
    @Bindable private var store = LibraryStore.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage("import.mode") private var savedMode = Importer.Mode.reference.rawValue
    @State private var urls: [URL] = []
    @State private var volumes: [Volume] = []
    @State private var picking = false
    @State private var targeted = false
    @State private var progress: ImportProgress?
    @State private var result: ImportResult?
    @State private var restored = false
    @State private var task: Task<Void, Never>?

    private struct Volume: Identifiable { let url: URL, name: String, isCamera: Bool; var id: URL { url } }

    private var mode: Importer.Mode { Importer.Mode(rawValue: savedMode) ?? .reference }
    private var fromRemovable: Bool { urls.contains { u in volumes.contains { u.path.hasPrefix($0.url.path) } } }

    var body: some View {
        NavigationStack {
            Group {
                if let result { finished(result) } else if task != nil { running } else { setup }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("导入照片")
            .toolbar {
                if result == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { if let task { task.cancel() } else { dismiss() } }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("导入", action: start).disabled(urls.isEmpty || task != nil)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                }
            }
        }
        .frame(width: 520, height: 500)
        .interactiveDismissDisabled(task != nil && result == nil)
        .fileImporter(isPresented: $picking, allowedContentTypes: Importer.supportedTypes, allowsMultipleSelection: true) { r in
            switch r {
            case .success(let picked): add(picked)
            case .failure(let error): store.present(error)
            }
        }
        .onAppear {
            volumes = Self.removableVolumes()
            add(store.pendingImport)
            store.pendingImport = []
        }
    }

    private var setup: some View {
        Form {
            Section("来源") {
                ForEach(volumes) { v in
                    Toggle(isOn: Binding { urls.contains(v.url) } set: { $0 ? add([v.url]) : urls.removeAll { $0 == v.url } }) {
                        Label(v.isCamera ? "\(v.name) (相机存储卡)" : v.name, systemImage: v.isCamera ? "sdcard" : "externaldrive")
                    }
                }
                ForEach(urls.filter { u in !volumes.contains { $0.url == u } }, id: \.self) { u in
                    HStack {
                        Label(u.lastPathComponent, systemImage: u.hasDirectoryPath ? "folder" : "photo").lineLimit(1).help(u.path)
                        Spacer()
                        Button("移除", systemImage: "xmark.circle.fill") { urls.removeAll { $0 == u } }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                Button("选择照片或文件夹…", systemImage: "plus") { picking = true }
                    .frame(maxWidth: .infinity, minHeight: urls.isEmpty ? 70 : 28)
                    .overlay {
                        RoundedRectangle(cornerRadius: 8).strokeBorder(targeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                            .allowsHitTesting(false)
                    }
                    .dropDestination(for: URL.self) { items, _ in add(items); return true } isTargeted: { targeted = $0 }
            }
            Section {
                Picker("方式", selection: $savedMode) {
                    Text("保留在原位置").tag(Importer.Mode.reference.rawValue)
                    Text("复制到图库文件夹").tag(Importer.Mode.copy.rawValue)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(mode == .copy ? "照片会复制到「图片/DevelopFilm」, 按拍摄日期整理。" : "图库只记录照片的位置, 不占用额外空间。请勿移动或删除原文件。")
                    if mode == .reference, fromRemovable {
                        Label("来源是可移除磁盘, 推出后照片将无法打开, 建议选择复制。", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    Text("RAW 与同名 JPEG 都会入库, 默认合并成一张显示; 已导入过的照片自动跳过。原文件不会被修改。")
                }
                .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var running: some View {
        VStack(spacing: 14) {
            if let p = progress, p.total > 0 {
                ProgressView(value: Double(p.done), total: Double(p.total)) { Text("正在导入 \(p.done) / \(p.total)").monospacedDigit() }
                Text(p.current).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            } else {
                ProgressView("正在查找照片…")
            }
        }
        .padding(40)
    }

    private func finished(_ r: ImportResult) -> some View {
        VStack(spacing: 14) {
            Image(systemName: r.failed.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 44)).foregroundStyle(r.failed.isEmpty ? .green : .orange).accessibilityHidden(true)
            Text("已导入 \(r.added) 张照片").font(.title2.bold())
            if r.skipped > r.trashed.count { Text("跳过 \(r.skipped - r.trashed.count) 张已在图库中的照片").foregroundStyle(.secondary) }
            if !r.trashed.isEmpty {
                Text(restored ? "已从应用的废纸篓恢复 \(r.trashed.count) 张照片" : "另有 \(r.trashed.count) 张在应用的废纸篓里, 没有重新导入").foregroundStyle(.secondary)
                if !restored { Button("恢复这些照片") { restore(r.trashed) } }
            }
            if !r.failed.isEmpty {
                Text("\(r.failed.count) 个文件未能导入:")
                List(r.failed, id: \.self) { Text($0).font(.callout).textSelection(.enabled) }.frame(maxHeight: 180)
            }
            if r.added > 0 {
                Button("查看这些照片") { store.sidebar = .scope(.batch(r.batch)); dismiss() }
            }
        }
        .padding(30)
    }

    private func add(_ new: [URL]) { for u in new where !urls.contains(u) { urls.append(u) } }

    private func start() {
        let (urls, mode) = (urls, mode)
        progress = nil
        task = Task {
            do {
                let r = try await Importer.shared.importItems(urls, mode: mode) { progress = $0 }
                result = r
                if r.added > 0 { AnalysisQueue.shared.start() }
            } catch is CancellationError {
                dismiss()
            } catch {
                dismiss()
                store.present(error)
            }
            task = nil
            await store.reload()
        }
    }

    private func restore(_ ids: [Int64]) {
        Task {
            do {
                try await store.restoreImported(ids)
                restored = true
            } catch {
                dismiss()
                store.present(error)
            }
        }
    }

    private static func removableVolumes() -> [Volume] {
        let keys: Set<URLResourceKey> = [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey, .volumeLocalizedNameKey]
        return (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []).compactMap { u in
            guard let v = try? u.resourceValues(forKeys: keys), v.volumeIsRemovable == true || v.volumeIsEjectable == true || v.volumeIsInternal == false else { return nil }
            guard u.path != "/" else { return nil }
            return Volume(url: u, name: v.volumeLocalizedName ?? u.lastPathComponent, isCamera: FileManager.default.fileExists(atPath: u.appending(path: "DCIM").path))
        }
    }
}
