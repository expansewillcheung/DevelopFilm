import SwiftUI

/// 帮助 › 键盘快捷键
struct ShortcutsView: View {
    private let groups: [(String, [(String, String)])] = [
        ("浏览", [("预览 / 返回", "空格"), ("打开编辑", "回车"), ("返回网格", "Esc"), ("前后翻页", "← →"), ("放大 / 缩小缩略图", "⌘+ / ⌘−")]),
        ("选片", [("选中 / 淘汰 / 清除", "P / X / U"), ("评分 / 清除评分", "1–5 / 0"), ("收藏", "F"), ("连拍只留这张", "K"), ("并排对比 / 放大脸部", "G / Z"), ("上一组 / 下一组", "↑ ↓"), ("进入选片模式", "⇧⌘K"), ("接受全部 AI 建议", "⇧⌘Y")]),
        ("修图", [("编辑 / 完成", "⌘D"), ("自动调整", "⌘E"), ("自动美颜", "⇧⌘B"), ("对比原图", "⌘\\"), ("拷贝 / 粘贴编辑", "⇧⌘C / ⇧⌘V"), ("还原编辑", "⌥⌘R"), ("撤销 / 重做", "⌘Z / ⇧⌘Z")]),
        ("文件", [("导入", "⇧⌘I"), ("导出", "⇧⌘E"), ("在访达中显示", "⇧⌘R"), ("移到废纸篓", "⌘⌫")]),
    ]

    var body: some View {
        Form {
            ForEach(groups, id: \.0) { g in
                Section(g.0) {
                    ForEach(g.1, id: \.0) { r in LabeledContent(r.0) { Text(r.1).monospaced() } }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420, height: 640)
    }
}
