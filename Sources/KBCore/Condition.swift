import Foundation
import KBProtocol

/// `loss<0.3`, `resnet50.val/acc>=0.9`, `step>=500` 같은 대기 조건.
public struct Condition: Sendable, Equatable {
    public var src: String?
    public var key: String
    public var op: String
    public var value: Double

    public init(_ text: String) throws {
        let pattern = /^\s*(?:(.+)\.)?([^\s.<>=]+)\s*(<=|>=|==|<|>)\s*([-+]?[\d.]+(?:[eE][-+]?\d+)?)\s*$/
        guard let m = try? pattern.wholeMatch(in: text), let value = Double(m.4) else {
            throw KBError(tr("Cannot read condition: \(text) (e.g. loss<0.3, resnet50.val/acc>=0.9, step>=500)", "조건을 읽을 수 없습니다: \(text) (예: loss<0.3, resnet50.val/acc>=0.9, step>=500)"))
        }
        src = m.1.map(String.init); key = String(m.2); op = String(m.3); self.value = value
    }

    public func matches(_ record: LogRecord) -> Bool {
        guard record.type == "metric", src == nil || src == record.src else { return false }
        let actual = record.data[key]?.doubleValue ?? (key == "step" ? record.step.map(Double.init) : nil)
        guard let actual else { return false }
        return switch op {
        case "<": actual < value
        case "<=": actual <= value
        case ">": actual > value
        case ">=": actual >= value
        default: actual == value
        }
    }
}
