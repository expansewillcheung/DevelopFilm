import Foundation
import Metal
import ObjectiveC

/// 单元测试与性能基准共用的环境准备。不依赖应用代码, 所以能原样叠加到旧版本上做对照。
public enum Harness {
    public struct Unsafe: LocalizedError {
        public let errorDescription: String?
    }

    /// 仓库根目录 (app/Tests/TestHarness/Harness.swift 往上四级)
    public static let root: URL = {
        var u = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { u.deleteLastPathComponent() }
        return u
    }()

    /// 必须在碰到任何应用代码之前调用。环境不隔离时抛错, 绝不去读写真实图库与照片。
    public static func prepare() throws { if let e = failure { throw e } }

    private static let failure: Unsafe? = {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["DEVELOPFILM_HOME"], !home.isEmpty else {
            return Unsafe(errorDescription: "没有设置 DEVELOPFILM_HOME。请用 scripts/test.sh 或 scripts/bench.sh 运行, 以免碰到真实图库")
        }
        // 「复制导入」写到「图片」文件夹, 个人文件夹也必须换掉
        let base = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        guard URL.picturesDirectory.resolvingSymlinksInPath().path.hasPrefix(base) else {
            return Unsafe(errorDescription: "「图片」文件夹仍指向 \(URL.picturesDirectory.path)。请用 scripts/test.sh 运行")
        }
        guard useBuiltShaders() else { return Unsafe(errorDescription: "找不到 build/shaders/default.metallib, 请用 scripts/test.sh 运行") }
        return nil
    }()

    /// 测试进程不是 App 包, makeDefaultLibrary() 找不到着色器。这里让它返回脚本编译好的那份, 产品代码不用为测试改动。
    private static func useBuiltShaders() -> Bool {
        let url = root.appending(path: "build/shaders/default.metallib")
        guard let device = MTLCreateSystemDefaultDevice(), let library = try? device.makeLibrary(URL: url),
              let method = class_getInstanceMethod(object_getClass(device), NSSelectorFromString("newDefaultLibrary")) else { return false }
        let block: @convention(block) (AnyObject) -> Unmanaged<AnyObject> = { _ in Unmanaged.passRetained(library as AnyObject) } // new… 返回 +1
        method_setImplementation(method, imp_implementationWithBlock(block))
        return device.makeDefaultLibrary() != nil
    }
}
