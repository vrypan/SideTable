import Foundation

/// A bounded, passive terminal screen. Control functions can only change cells;
/// OSC/DCS strings, device queries and unsupported functions have no side effects.
public struct TerminalScreen: Sendable, Equatable {
    public static let columns = 80
    public static let rows = 40
    public struct Style: Sendable, Equatable {
        public var foreground: UInt32? = nil
        public var background: UInt32? = nil
        public var bold = false
        public var faint = false
        public var italic = false
        public var underline = false
        public var inverse = false
        public var hidden = false
        public var strike = false
        public init() {}
    }
    public struct Cell: Sendable, Equatable {
        public var text = " "
        public var style = Style()
        public var continuation = false
        public init() {}
    }
    public private(set) var cells = Array(repeating: Cell(), count: columns * rows)
    public private(set) var row = 0
    public private(set) var column = 0
    public private(set) var usedRows = 1
    private var style = Style()
    private var savedRow = 0
    private var savedColumn = 0
    private var top = 0
    private var bottom = rows - 1
    private enum Mode: Equatable { case text, escape, intermediate, csi, string, stringEscape }
    private var mode = Mode.text
    private var parameters = ""
    public init() {}
    public var plainText: String {
        (0..<usedRows).map { r in
            let line = cells[(r * Self.columns)..<((r + 1) * Self.columns)].filter { !$0.continuation }.map(\.text).joined()
            return String(line.reversed().drop(while: { $0 == " " }).reversed())
        }.joined(separator: "\n")
    }
    public mutating func feed(_ text: String) {
        for scalar in text.unicodeScalars { consume(scalar) }
    }
    private mutating func consume(_ scalar: UnicodeScalar) {
        let n = scalar.value
        if mode == .string || mode == .stringEscape {
            if n == 7 || n == 0x9c || (mode == .stringEscape && n == 92) { mode = .text }
            else { mode = n == 27 ? .stringEscape : .string }
            return
        }
        if n == 27 { mode = .escape; parameters = ""; return }
        if n == 0x18 || n == 0x1a { mode = .text; return }
        switch mode {
        case .escape:
            switch n {
            case 91: mode = .csi; parameters = ""
            case 93, 80, 88, 94, 95: mode = .string
            case 0x20...0x2f: mode = .intermediate
            case 55: savedRow = row; savedColumn = column; mode = .text
            case 56: row = savedRow; column = savedColumn; mode = .text
            case 68: lineFeed(); mode = .text
            case 69: column = 0; lineFeed(); mode = .text
            case 77: row = max(top, row - 1); mode = .text
            case 99: self = TerminalScreen()
            default: mode = .text
            }
        case .intermediate:
            if (0x30...0x7e).contains(n) { mode = .text }
        case .csi:
            if (0x40...0x7e).contains(n) { execute(scalar); mode = .text }
            else if parameters.utf8.count < 256 { parameters.unicodeScalars.append(scalar) }
            else { mode = .intermediate }
        case .text:
            switch n {
            case 0x9b: mode = .csi; parameters = ""
            case 0x90, 0x98, 0x9d, 0x9e, 0x9f: mode = .string
            case 13: column = 0
            case 10, 11, 12: column = 0; lineFeed()
            case 8: column = max(0, min(column, Self.columns - 1) - 1)
            case 9: column = min(Self.columns - 1, (column / 8 + 1) * 8)
            case 0...31, 0x7f...0x9f: break
            default: put(scalar)
            }
        case .string, .stringEscape: break
        }
    }
    private mutating func lineFeed() {
        if row == bottom {
            let width = Self.columns
            cells.replaceSubrange((top * width)..<(bottom * width), with: cells[((top + 1) * width)..<((bottom + 1) * width)])
            cells.replaceSubrange((bottom * width)..<((bottom + 1) * width), with: Array(repeating: Cell(), count: width))
        } else { row = min(Self.rows - 1, row + 1) }
        usedRows = max(usedRows, row + 1)
    }
    private mutating func put(_ scalar: UnicodeScalar) {
        let category = scalar.properties.generalCategory
        if category == .nonspacingMark || category == .enclosingMark || scalar.value == 0x200d {
            if column > 0 {
                var i = row * Self.columns + min(column - 1, Self.columns - 1)
                if cells[i].continuation { i = max(row * Self.columns, i - 1) }
                if cells[i].text.unicodeScalars.count < 32 { cells[i].text.unicodeScalars.append(scalar) }
            }
            return
        }
        if category == .format { return }
        let n = scalar.value
        let wide = (0x1100...0x115f).contains(n) || (0x2e80...0xa4cf).contains(n) ||
            (0xac00...0xd7a3).contains(n) || (0xf900...0xfaff).contains(n) ||
            (0xfe10...0xfe6f).contains(n) || (0xff01...0xff60).contains(n) ||
            (0x1f300...0x1faff).contains(n) || (0x20000...0x3ffff).contains(n)
        let width = wide ? 2 : 1
        if column + width > Self.columns { column = 0; lineFeed() }
        let i = row * Self.columns + column
        if cells[i].continuation && column > 0 { cells[i - 1] = Cell() }
        if column < Self.columns - 1 && cells[i + 1].continuation { cells[i + 1] = Cell() }
        cells[i] = Cell(); cells[i].text = String(scalar); cells[i].style = style
        if wide { cells[i + 1] = Cell(); cells[i + 1].text = ""; cells[i + 1].continuation = true; cells[i + 1].style = style }
        column += width; usedRows = max(usedRows, row + 1)
    }
    private mutating func erase(_ range: Range<Int>) {
        for i in range { cells[i] = Cell(); cells[i].style = style }
    }
    private mutating func execute(_ final: UnicodeScalar) {
        // Private modes and intermediate sequences are deliberately ignored.
        guard parameters.unicodeScalars.allSatisfy({ (48...57).contains($0.value) || $0 == ";" }) else { return }
        let p = parameters.split(separator: ";", omittingEmptySubsequences: false).map { min(Int($0) ?? 0, 10000) }
        func arg(_ i: Int, _ fallback: Int = 1) -> Int { i < p.count && p[i] > 0 ? p[i] : fallback }
        let count = arg(0), x = min(column, Self.columns - 1), start = row * Self.columns
        switch final {
        case "A": row = max(0, row - count)
        case "B", "e": row = min(Self.rows - 1, row + count)
        case "C", "a": column = min(Self.columns - 1, x + count)
        case "D": column = max(0, x - count)
        case "E": row = min(Self.rows - 1, row + count); column = 0
        case "F": row = max(0, row - count); column = 0
        case "G", "`": column = min(Self.columns - 1, count - 1)
        case "d": row = min(Self.rows - 1, count - 1)
        case "H", "f": row = min(Self.rows - 1, count - 1); column = min(Self.columns - 1, arg(1) - 1)
        case "K":
            switch p.first ?? 0 {
            case 0: erase((start + x)..<(start + Self.columns))
            case 1: erase(start..<(start + x + 1))
            case 2: erase(start..<(start + Self.columns))
            default: break
            }
        case "J":
            switch p.first ?? 0 {
            case 0: erase((start + x)..<cells.count)
            case 1: erase(0..<(start + x + 1))
            case 2, 3: erase(0..<cells.count)
            default: break
            }
        case "X": erase((start + x)..<min(start + Self.columns, start + x + count))
        case "s": savedRow = row; savedColumn = column
        case "u": row = savedRow; column = savedColumn
        case "r":
            let first = min(Self.rows - 1, count - 1), last = min(Self.rows - 1, arg(1, Self.rows) - 1)
            if first < last { top = first; bottom = last; row = 0; column = 0 }
        case "m": rendition(p)
        default: break
        }
    }
    private mutating func rendition(_ codes: [Int]) {
        var i = 0
        while i < codes.count {
            let code = codes[i]
            switch code {
            case 0: style = Style()
            case 1: style.bold = true
            case 2: style.faint = true
            case 3: style.italic = true
            case 4: style.underline = true
            case 7: style.inverse = true
            case 8: style.hidden = true
            case 9: style.strike = true
            case 22: style.bold = false; style.faint = false
            case 23: style.italic = false
            case 24: style.underline = false
            case 27: style.inverse = false
            case 28: style.hidden = false
            case 29: style.strike = false
            case 30...37: style.foreground = Self.color(code - 30)
            case 40...47: style.background = Self.color(code - 40)
            case 90...97: style.foreground = Self.color(code - 90 + 8)
            case 100...107: style.background = Self.color(code - 100 + 8)
            case 39: style.foreground = nil
            case 49: style.background = nil
            case 38, 48:
                var color: UInt32?
                if i + 2 < codes.count && codes[i + 1] == 5 {
                    color = Self.color(codes[i + 2]); i += 2
                } else if i + 4 < codes.count && codes[i + 1] == 2 {
                    let rgb = codes[(i + 2)...(i + 4)].map { UInt32(min(255, $0)) }
                    color = rgb[0] << 16 | rgb[1] << 8 | rgb[2]; i += 4
                }
                if let color { if code == 38 { style.foreground = color } else { style.background = color } }
            default: break
            }
            i += 1
        }
    }
    public static func color(_ index: Int) -> UInt32? {
        let palette: [UInt32] = [0x171717, 0xcc5555, 0x55bb55, 0xcdcd55, 0x6688cc, 0xbb66bb, 0x55bbbb, 0xdddddd,
                                 0x777777, 0xff7777, 0x88ee88, 0xffff88, 0x88aaff, 0xee88ee, 0x88eeee, 0xffffff]
        if (0..<16).contains(index) { return palette[index] }
        if (16..<232).contains(index) {
            let v = index - 16, levels: [UInt32] = [0, 95, 135, 175, 215, 255]
            return levels[v / 36] << 16 | levels[(v / 6) % 6] << 8 | levels[v % 6]
        }
        if (232..<256).contains(index) { let v = UInt32(8 + (index - 232) * 10); return v << 16 | v << 8 | v }
        return nil
    }
}
