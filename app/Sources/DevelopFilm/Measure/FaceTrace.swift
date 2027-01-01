import Foundation

/// 测量工具的旁路记录: 平时 current 为空, 对分析没有任何影响。
final class FaceTrace: @unchecked Sendable {
    @TaskLocal static var current: FaceTrace?

    /// 实际走的检测器。没有神经引擎或 Vision 出错时退回 Core Image, 两者表现不同
    enum Path: String { case vision, classic }

    /// 套用阈值之前的测量值。经典检测器没有这些值
    struct Raw: Sendable {
        /// 度
        var yaw: Double, pitch: Double
        /// 眼部纵横比与眼宽 (像素), 依次为画面左、右; 没有关键点时为空
        var ratios: [Float] = [], widths: [Float] = []
        /// 瞳孔偏离眼睛中心的距离 / 眼宽; 没有瞳孔关键点时为空
        var drift: Double?

        /// 与 FaceAnalyzer.make 的取法一致: 侧脸只看较大的眼睛, 否则取平均
        var ratio: Float? {
            guard ratios.count == 2, widths.count == 2 else { return nil }
            return abs(yaw) > 30 ? ratios[widths[0] > widths[1] ? 0 : 1] : (ratios[0] + ratios[1]) / 2
        }
        /// 与 FaceAnalyzer.gazeScore 的合成角度一致
        var turn: Double { hypot(yaw, pitch * 0.8) }
    }

    private(set) var path: Path?
    /// 检测器给出的脸数, 以及按上限截断后的脸数
    private(set) var found = 0, kept = 0
    /// 与 PhotoAnalyzer.analyze 输出的 faces 顺序一致
    var faces: [FaceAnalyzer.Result] = []

    func note(_ p: Path, found n: Int, limit: Int) { (path, found, kept) = (p, n, min(n, limit)) }
}
