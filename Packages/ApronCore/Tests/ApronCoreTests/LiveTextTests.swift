import Foundation
import Testing
@testable import ApronCore

@Test func streamingUTF8DecodesEveryChunkBoundaryWithoutStrippingBOM() {
    let bytes = Array("\u{feff}Hello 🌍 e\u{301} 中文".utf8) + [0xe0, 0x80, 0x80, 0xf4, 0x90, 0x80, 0x80, 0xf0, 0x9f]
    let expected = String(decoding: bytes, as: UTF8.self)
    for boundary in 0...bytes.count {
        var decoder = LiveUTF8Decoder()
        let first = decoder.decode(Data(bytes[..<boundary]))
        #expect(first + decoder.decode(Data(bytes[boundary...]), final: true) == expected)
    }
    var decoder = LiveUTF8Decoder()
    let output = bytes.map { decoder.decode(Data([$0])) }.joined() + decoder.decode(Data(), final: true)
    #expect(output == expected)
}

@Test func appendEditsUnicodeScalarsAndNeverTheMessagePrefix() {
    var append = AppendText()
    let first = append.feed("e\u{301}\u{8}"); #expect(first)
    #expect(append.text == "e")
    let second = append.feed("🌍\u{8}!\u{c}new\u{8}xt"); #expect(second)
    #expect("prefix:" + append.text == "prefix:next")
    #expect(append.byteCount == append.text.utf8.count)
    let bounded = append.feed("12345", limit: 8); #expect(!bounded)
    #expect(append.text == "next1234")
}

@Test func terminalProgressColorsAndCursorUpdates() {
    var screen = TerminalScreen()
    screen.feed("Loading 10%\r\u{1b}[32mDone\u{1b}[0m\u{1b}[K\nnext\u{8}T\t!")
    #expect(screen.plainText == "Done\nnexT    !")
    #expect(screen.cells[0].style.foreground == TerminalScreen.color(2))
    #expect(screen.cells[80].style.foreground == nil)
    screen.feed("\u{1b}[29;41HS\u{1b}[77GN\u{1b}[33d\u{8}C")
    #expect(screen.cells[28 * 80 + 40].text == "S")
    #expect(screen.cells[28 * 80 + 76].text == "N")
    #expect(screen.cells[32 * 80 + 76].text == "C")
}

@Test func terminalControlSequencesSurviveChunksAndCannotEscapeTheScreen() {
    let input = "before\u{1b}]52;c;secret\u{7}\u{1b}]0;window title\u{1b}\\\u{1b}Pprivate\u{1b}\\\u{1b}(B\u{1b}[?25l\u{1b}[31mred\u{1b}[0m"
    var whole = TerminalScreen(); whole.feed(input)
    #expect(whole.plainText == "beforered")
    for boundary in 0...input.utf8.count {
        let bytes = Array(input.utf8)
        var decoder = LiveUTF8Decoder(), chunks = TerminalScreen()
        chunks.feed(decoder.decode(Data(bytes[..<boundary])))
        chunks.feed(decoder.decode(Data(bytes[boundary...]), final: true))
        #expect(chunks == whole)
    }
}

@Test func terminalScreenBoundsScrollingAndTrueColor() {
    var screen = TerminalScreen()
    screen.feed("\u{1b}[38;2;1;2;3;48;5;196;1;4mX")
    #expect(screen.cells[0].style.foreground == 0x010203)
    #expect(screen.cells[0].style.background == 0xff0000)
    #expect(screen.cells[0].style.bold && screen.cells[0].style.underline)
    screen.feed("\u{1b}[0m\u{1b}[9999;9999HZ\nlast")
    #expect(screen.cells.count == 3200)
    #expect(screen.cells[38 * 80 + 79].text == "Z")
    #expect(screen.cells[39 * 80].text == "l")
    screen.feed("\u{1b}[2J\u{1b}[H界e\u{301}")
    #expect(screen.cells[0].text == "界" && screen.cells[1].continuation)
    #expect(screen.cells[2].text == "e\u{301}")
    #expect(!screen.plainText.contains("last"))
}
