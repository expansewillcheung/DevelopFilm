import SwiftUI

struct FilmPanel: View {
    let session: EditSession

    private static let groups: [(title: String, films: [FilmProfile])] = {
        let f = FilmCatalog.films
        return [
            (title: "彩色负片", films: f.filter { !$0.positive && $0.usage != "cine" }),
            (title: "反转片", films: f.filter(\.positive)),
            (title: "电影卷", films: f.filter { !$0.positive && $0.usage == "cine" }),
        ].filter { !$0.films.isEmpty }
    }()
    private static let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    var body: some View {
        if let picks = session.report?.films, !picks.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("为这张照片推荐", systemImage: "sparkles").font(.headline)
                ForEach(Array(picks.prefix(3).enumerated()), id: \.offset) { _, p in pick(p) }
            }
            Divider()
        }
        if session.edit.film != nil { controls }
        Toggle(isOn: Binding { session.edit.film == nil } set: { if $0 { session.update("film") { $0.film = nil }; session.endGesture() } }) {
            Label("不使用胶片", systemImage: "circle.slash").frame(maxWidth: .infinity, minHeight: 24)
        }
        .toggleStyle(.button)
        if let look = session.edit.film, look.output != .print || look.push != 0 {
            caption("下面的小图都是原冲后印相 (反转片为直接观看) 的样子, 选用后仍按当前的成片方式与冲洗")
        }
        ForEach(Self.groups, id: \.title) { g in
            Text(g.title).font(.headline).padding(.top, 6)
            LazyVGrid(columns: Self.columns, spacing: 12) {
                ForEach(g.films) { card($0) }
            }
        }
    }

    // MARK: 推荐

    private func pick(_ p: AutoAdjust.FilmPick) -> some View {
        Button {
            guard let f = FilmCatalog.films.first(where: { $0.id == p.film }) else { return }
            session.chooseFilm(f, pick: p)
        } label: {
            HStack(spacing: 10) {
                Rectangle().fill(.quaternary)
                    .overlay { if let i = session.pickPreviews[p.film] { Image(decorative: i, scale: 1).resizable().scaledToFill() } }
                    .frame(width: 64, height: 48).clipShape(.rect(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(FilmCatalog.name(p.film)).fontWeight(.medium).lineLimit(1)
                    Text(p.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(isSelected(p.film) ? AnyShapeStyle(Color.accentColor.opacity(0.25)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: .rect(cornerRadius: 10))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected(p.film) ? .isSelected : [])
    }

    // MARK: 卡片

    private func isSelected(_ id: String) -> Bool { session.edit.film?.film == id }

    private func card(_ f: FilmProfile) -> some View {
        Button { session.chooseFilm(f) } label: {
            VStack(alignment: .leading, spacing: 5) {
                preview(f.id)
                    .frame(maxWidth: .infinity)
                    .aspectRatio(3 / 2, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay { if isSelected(f.id) { RoundedRectangle(cornerRadius: 8).strokeBorder(.tint, lineWidth: 3) } }
                Text(f.name).font(.caption).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(f.name)
        .accessibilityAddTraits(isSelected(f.id) ? .isSelected : [])
    }

    private func preview(_ id: String) -> some View {
        Rectangle().fill(.quaternary).overlay {
            if let i = session.filmPreviews[id] {
                Image(decorative: i, scale: 1).resizable().scaledToFill()
            }
        }
        .clipped()
    }

    // MARK: 参数

    @ViewBuilder private var controls: some View {
        let look = session.edit.film ?? .init()
        let profile = FilmCatalog.profile(look.film)
        let positive = profile?.positive ?? false
        // 反转片与观片台没有印相或反相这一步, 对应的参数不起作用
        let hasPrint = look.output == .print && look.paper != nil, hasScan = look.output == .scan && !positive
        Text(FilmCatalog.name(look.film)).font(.title3.bold())
        Picker("成片方式", selection: field(\.output)) {
            Text(positive ? "直接观看" : "印相").tag(Edit.FilmLook.Output.print)
            Text("扫描").tag(Edit.FilmLook.Output.scan)
            Text("观片台").tag(Edit.FilmLook.Output.lightbox)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 6)
        .help("观片台: 在灯箱上直接看底片")
        if look.output == .scan {
            Picker("扫描仪", selection: field(\.scanner)) {
                ForEach(FilmCatalog.scanners) { Text($0.name).tag($0.id) }
            }
            .padding(.horizontal, 6)
            if positive {
                caption("反转片扫描后颜色与直接观看相同, 只有暗部深度与清晰度随扫描仪变化")
            } else if let note = FilmCatalog.scanners.first(where: { $0.id == look.scanner })?.note, !note.isEmpty { caption(note) }
        }
        if !positive, look.output == .print {
            Picker("相纸", selection: field(\.paper)) {
                ForEach(FilmCatalog.papers) { Text($0.name).tag(String?.some($0.id)) }
            }
            .padding(.horizontal, 6)
        }
        row("胶片强度", \.amount, 0...100, neutral: 100)
        row("胶片曝光", \.filmEV, -3...4, format: .ev)
        if let profile, profile.pushRange != 0...0 {
            row(profile.pushRange.lowerBound < 0 ? "冲洗 (减冲 − / 推冲 +)" : "冲洗 (推冲)", \.push, profile.pushRange, format: .ev)
            if let note = profile.pushNote, !note.isEmpty { caption(note) }
        }
        if hasPrint || hasScan {
            row(hasScan ? "扫描曝光" : "相纸曝光", \.printEV, -2...2, format: .ev)
            row(hasScan ? "扫描反差" : "印相反差", \.contrast, 0.6...1.6, neutral: 1, format: .ev)
        }
        PanelSection("滤色与质感", isModified: isTuned(look)) {
            session.update("filmReset") { e in
                guard let old = e.film else { return }
                var d = Edit.FilmLook()
                (d.film, d.paper, d.filmEV, d.printEV, d.contrast, d.amount) = (old.film, old.paper, old.filmEV, old.printEV, old.contrast, old.amount)
                (d.output, d.scanner, d.push) = (old.output, old.scanner, old.push)
                e.film = d
            }
            session.endGesture()
        } content: {
            if hasPrint || hasScan {
                row(hasScan ? "品红校色" : "品红滤色", \.magenta, -40...40)
                row(hasScan ? "黄校色" : "黄滤色", \.yellow, -40...40)
            }
            row("偶联剂 (色彩分离)", \.couplers, 0...2, neutral: 1, format: .ev)
            row("颗粒", \.grain, 0...3, neutral: 1, format: .ev)
            row("光晕", \.halation, 0...5, neutral: 1, format: .ev)
            Picker("底片画幅", selection: field(\.format)) {
                Text("135").tag(Float(36))
                Text("6×6").tag(Float(56))
                Text("6×9").tag(Float(84))
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 6)
            .help("画幅越大, 颗粒与光晕越细")
        }
    }

    private func isTuned(_ l: Edit.FilmLook) -> Bool {
        let d = Edit.FilmLook()
        return (l.magenta, l.yellow, l.couplers, l.grain, l.halation, l.format) != (d.magenta, d.yellow, d.couplers, d.grain, d.halation, d.format) || l.emulsion != d.emulsion
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6)
    }
    private func field<V>(_ path: WritableKeyPath<Edit.FilmLook, V>) -> Binding<V> {
        Binding { (session.edit.film ?? .init())[keyPath: path] } set: { v in
            session.update("film\(path.hashValue)") { $0.film?[keyPath: path] = v }
        }
    }
    private func row(_ title: String, _ path: WritableKeyPath<Edit.FilmLook, Float>, _ range: ClosedRange<Float>, neutral: Float = 0,
                     format: FloatingPointFormatStyle<Float> = .number.precision(.fractionLength(0))) -> some View {
        SliderRow(title, value: field(path), range: range, neutral: neutral, format: format)
    }
}
