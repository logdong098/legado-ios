import Foundation
import MetricKit

final class AppDiagnostics: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = AppDiagnostics()

    func start() {
        MXMetricManager.shared.add(self)
        DiagnosticLog.shared.record(category: "应用", message: "启动 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for crash in payload.crashDiagnostics ?? [] {
                var head: [String] = []
                if let type = crash.exceptionType { head.append("exceptionType=\(type)") }
                if let code = crash.exceptionCode { head.append("code=\(code)") }
                if let signal = crash.signal { head.append("signal=\(signal)") }
                if let reason = crash.terminationReason { head.append("reason=\(reason)") }
                let stack = Self.compactStack(crash.jsonRepresentation())
                DiagnosticLog.shared.record(.error, category: "系统诊断", message: "崩溃诊断：\(head.joined(separator: " "))\n\(stack)")
            }
            for hang in payload.hangDiagnostics ?? [] {
                let stack = Self.compactStack(hang.jsonRepresentation())
                DiagnosticLog.shared.record(.warning, category: "系统诊断", message: "卡顿诊断：\(hang.hangDuration)\n\(stack)")
            }
        }
    }

    /// 日志单条上限 2048 字符，原始 JSON 调用栈嵌套很深会被截断。只取出错线程，按「库名+偏移」按 MetricKit 嵌套顺序逐行展开。
    static func compactStack(_ json: Data) -> String {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return "" }
        let payload = (root["callStackTree"] as? [String: Any]) ?? (root["diagnosticPayload"] as? [String: Any])?["callStackTree"] as? [String: Any]
        guard let stacks = payload?["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return "" }
        let stack = stacks.first { $0["threadAttributed"] as? Bool == true } ?? stacks[0]
        var lines: [String] = []
        var frame = (stack["callStackRootFrames"] as? [[String: Any]])?.first
        while let current = frame, lines.count < 40 {
            let name = (current["binaryName"] as? String) ?? String((current["binaryUUID"] as? String ?? "?").prefix(8))
            let offset = (current["offsetIntoBinaryTextSegment"] as? Int).map { String(format: "0x%x", $0) } ?? "?"
            lines.append("\(name)+\(offset)")
            frame = (current["subFrames"] as? [[String: Any]])?.first
        }
        return lines.joined(separator: "\n")
    }
}
