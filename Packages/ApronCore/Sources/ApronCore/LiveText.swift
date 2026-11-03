import Foundation

/// Incremental WHATWG UTF-8 decoding without BOM removal. Partial sequences stay
/// buffered across network chunks; malformed input becomes replacement scalars.
public struct LiveUTF8Decoder: Sendable {
    private var value: UInt32 = 0
    private var remaining = 0
    private var lower: UInt8 = 0x80
    private var upper: UInt8 = 0xbf
    public init() {}
    public mutating func decode(_ data: Data, final: Bool = false) -> String {
        var result = String.UnicodeScalarView()
        for byte in data {
            if remaining > 0 {
                if byte >= lower && byte <= upper {
                    lower = 0x80; upper = 0xbf
                    value = (value << 6) | UInt32(byte & 0x3f); remaining -= 1
                    if remaining == 0 { result.append(UnicodeScalar(value)!) }
                    continue
                }
                remaining = 0; lower = 0x80; upper = 0xbf
                result.append("\u{fffd}")
            }
            switch byte {
            case 0...0x7f: result.append(UnicodeScalar(byte))
            case 0xc2...0xdf: remaining = 1; value = UInt32(byte & 0x1f)
            case 0xe0...0xef:
                remaining = 2; value = UInt32(byte & 0xf)
                if byte == 0xe0 { lower = 0xa0 }; if byte == 0xed { upper = 0x9f }
            case 0xf0...0xf4:
                remaining = 3; value = UInt32(byte & 7)
                if byte == 0xf0 { lower = 0x90 }; if byte == 0xf4 { upper = 0x8f }
            default: result.append("\u{fffd}")
            }
        }
        if final && remaining > 0 { result.append("\u{fffd}"); remaining = 0; lower = 0x80; upper = 0xbf }
        return String(result)
    }
}

public struct AppendText: Sendable {
    public private(set) var text = ""
    public private(set) var byteCount = 0
    public init() {}
    /// Returns false before exceeding the local retained-text bound.
    public mutating func feed(_ input: String, limit: Int = 1_048_576) -> Bool {
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 8:
                if let last = text.unicodeScalars.popLast() { byteCount -= last.utf8.count }
            case 12: text = ""; byteCount = 0
            default:
                guard byteCount + scalar.utf8.count <= limit else { return false }
                text.unicodeScalars.append(scalar); byteCount += scalar.utf8.count
            }
        }
        return true
    }
}
