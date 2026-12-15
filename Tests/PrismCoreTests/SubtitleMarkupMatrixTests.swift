import Testing
import Foundation
@testable import PrismCore

/// The converter half of the subtitle-markup matrix (package u1, 1.8): what `TextSubtitleConverter` makes of the
/// markup that real SubRip / ASS / WebVTT payloads carry. The other half (converter text -> what the overlay draws)
/// is in the app's Kit (`CueTextTests`), whose fixture rows name the row of this table they continue from; the
/// Kit cannot import PrismCore, so the two halves meet in the matrix harness (`tools/subs-matrix/run.sh`).
///
/// The rules this table pins:
///  - the tags WebVTT knows (`i b u v c lang ruby rt`) stay; `<font>`, `<span>`, `<s>`, `<strike>`, `<del>`,
///    `<center>`, `<p>`, `<div>`, `<a>`, `<big>`, `<small>` are dropped with their words kept; `<br>` is a line
///    break; `<em>` is `<i>`, `<strong>` is `<b>`;
///  - everything else that merely looks like a tag (`<Tom>`, `<3`, `a < b`) is visible text, escaped as `&lt;`;
///  - a bare `&` becomes `&amp;`, a real reference passes through (WebVTT needs them; the overlay decodes them);
///  - in an ASS-style `{...}` block only a block that has no closing brace stays text; the blocks that close are
///    translated, so one stray `{` no longer leaves a whole cue (and its `{\an8}`) raw.
@Suite("Subtitle markup matrix (converter half)")
struct SubtitleMarkupMatrixTests {

    struct Row: Sendable, CustomTestStringConvertible {
        let label: String
        let kind: TextSubtitleConverter.Kind
        let payload: String
        let text: String
        var alignment: Int? = nil
        var playResolution: TextSubtitleConverter.PlayResolution? = nil
        var testDescription: String { label }
    }

    /// An ASS block of Matroska (`S_TEXT/ASS`): ReadOrder,Layer,Style,Name,ML,MR,MV,Effect,Text.
    private static func ass(_ text: String) -> String { "0,0,Default,,0,0,0,,\(text)" }

    static let rows: [Row] = [
        // SubRip (Matroska S_TEXT/UTF8)
        Row(label: "srt plain", kind: .subrip, payload: "Hello world", text: "Hello world"),
        Row(label: "srt <i>", kind: .subrip, payload: "Hello <i>world</i>", text: "Hello <i>world</i>"),
        Row(label: "srt <b><u>", kind: .subrip, payload: "<b>Bold</b> and <u>under</u>", text: "<b>Bold</b> and <u>under</u>"),
        Row(label: "srt <I> upper", kind: .subrip, payload: "<I>Upper</I>", text: "<I>Upper</I>"),
        Row(label: "srt <font color>", kind: .subrip, payload: "<font color=\"#ffff00\">Yellow</font> text", text: "Yellow text"),
        Row(label: "srt <font face size>", kind: .subrip, payload: "<font face=\"Arial\" size=\"20\">Arial</font>", text: "Arial"),
        Row(label: "srt <font><i> nested", kind: .subrip, payload: "<font color=red><i>Red italic</i></font>", text: "<i>Red italic</i>"),
        Row(label: "srt {\\an8}", kind: .subrip, payload: "{\\an8}Top text", text: "Top text", alignment: 8),
        Row(label: "srt {\\an8}<i>", kind: .subrip, payload: "{\\an8}<i>Top italic</i>", text: "<i>Top italic</i>", alignment: 8),
        // The block that never closes stays text, and there is nothing to place.
        Row(label: "srt {\\an8 without }", kind: .subrip, payload: "{\\an8Top text", text: "{\\an8Top text"),
        // THE RED CASE of u1: one stray `{` after a good block used to leave the whole line raw.
        Row(label: "srt {\\an8} + stray {", kind: .subrip, payload: "{\\an8}Top { text", text: "Top { text", alignment: 8),
        Row(label: "srt {\\an8} + stray }", kind: .subrip, payload: "{\\an8}Top } text", text: "Top } text", alignment: 8),
        Row(label: "srt {comment w/o backslash}", kind: .subrip, payload: "{piano music} Hello", text: "Hello"),
        Row(label: "srt {\\i1}..{\\i0}", kind: .subrip, payload: "{\\i1}Italic{\\i0} normal", text: "<i>Italic</i> normal"),
        Row(label: "srt {\\c&HFFFF&} colour", kind: .subrip, payload: "{\\c&H00FFFF&}Colour text", text: "Colour text"),
        Row(label: "srt <br>", kind: .subrip, payload: "Line one<br>Line two", text: "Line one\nLine two"),
        Row(label: "srt <br />", kind: .subrip, payload: "Line one<br />Line two", text: "Line one\nLine two"),
        Row(label: "srt <span>", kind: .subrip, payload: "<span style=\"color:red\">Span</span> text", text: "Span text"),
        Row(label: "srt <em>/<strong>", kind: .subrip, payload: "<em>Em</em> <strong>Strong</strong>", text: "<i>Em</i> <b>Strong</b>"),
        Row(label: "srt <s> / <strike>", kind: .subrip, payload: "<s>S</s> <strike>Strike</strike>", text: "S Strike"),
        Row(label: "srt <center>/<p>", kind: .subrip, payload: "<center>Center</center><p>Para</p>", text: "CenterPara"),
        Row(label: "srt <a href>", kind: .subrip, payload: "<a href=\"http://x.y\">Link</a>", text: "Link"),
        Row(label: "srt <Name> angle names", kind: .subrip, payload: "<Tom> I'm here", text: "&lt;Tom> I'm here"),
        Row(label: "srt <3 / a < b > c", kind: .subrip, payload: "I <3 you; a < b > c", text: "I &lt;3 you; a &lt; b > c"),
        // F15-F18 of the Android matrix (the same inputs).
        Row(label: "F15 a < b", kind: .subrip, payload: "a < b", text: "a &lt; b"),
        Row(label: "F16 <3", kind: .subrip, payload: "<3", text: "&lt;3"),
        Row(label: "F17 I <3 you", kind: .subrip, payload: "I <3 you", text: "I &lt;3 you"),
        Row(label: "F18 a <", kind: .subrip, payload: "a <", text: "a &lt;"),
        Row(label: "srt &amp; (valid entity)", kind: .subrip, payload: "Tom &amp; Jerry", text: "Tom &amp; Jerry"),
        Row(label: "srt & (bare)", kind: .subrip, payload: "Tom & Jerry", text: "Tom &amp; Jerry"),
        Row(label: "srt &quot; &#39; &nbsp;", kind: .subrip, payload: "&quot;q&quot; it&#39;s&nbsp;ok", text: "&quot;q&quot; it&#39;s&nbsp;ok"),
        Row(label: "srt &lt;i&gt; (pre-escaped tags)", kind: .subrip, payload: "&lt;i&gt;escaped&lt;/i&gt;", text: "&lt;i&gt;escaped&lt;/i&gt;"),
        Row(label: "srt <i> unclosed", kind: .subrip, payload: "<i>unclosed italic", text: "<i>unclosed italic"),
        Row(label: "srt </i> stray", kind: .subrip, payload: "stray</i> close", text: "stray</i> close"),
        Row(label: "srt multi-line <i>", kind: .subrip, payload: "<i>Line one\nLine two</i>", text: "<i>Line one\nLine two</i>"),
        Row(label: "srt \\N literal", kind: .subrip, payload: "One\\NTwo", text: "One\nTwo"),
        Row(label: "srt <v Roger>/<c.yellow>", kind: .subrip, payload: "<v Roger>Hi</v> <c.yellow>y</c>", text: "<v Roger>Hi</v> <c.yellow>y</c>"),
        Row(label: "srt <i attr>", kind: .subrip, payload: "<i class=\"x\">Attr</i>", text: "<i class=\"x\">Attr</i>"),
        Row(label: "srt --> inside", kind: .subrip, payload: "a --> b", text: "a --&gt; b"),
        // ASS (Matroska S_TEXT/ASS)
        Row(label: "ass {\\an8}", kind: .ass, payload: ass("{\\an8}Top"), text: "Top", alignment: 8),
        Row(label: "ass {\\pos} 1920x1080", kind: .ass, payload: ass("{\\pos(960,100)}Positioned"), text: "Positioned", alignment: 2,
            playResolution: .init(width: 1920, height: 1080)),
        Row(label: "ass drawing {\\p1}", kind: .ass, payload: ass("{\\p1}m 0 0 l 100 0 100 100{\\p0}"), text: "m 0 0 l 100 0 100 100"),
        Row(label: "ass \\h hard space", kind: .ass, payload: ass("a\\hb"), text: "a b"),
        Row(label: "ass {\\i1}", kind: .ass, payload: ass("{\\i1}Italic{\\i0} normal\\Nsecond"), text: "<i>Italic</i> normal\nsecond"),
        Row(label: "ass {\\c} colour {\\b1}", kind: .ass, payload: ass("{\\c&H00FFFF&\\b1}Bold coloured{\\r} plain"), text: "<b>Bold coloured</b> plain"),
        Row(label: "ass karaoke {\\k20}", kind: .ass, payload: ass("{\\k20}ka{\\k30}ra{\\k40}oke"), text: "karaoke"),
        Row(label: "ass <i> html inside ASS", kind: .ass, payload: ass("<i>html in ass</i>"), text: "<i>html in ass</i>"),
        Row(label: "ass stray { after a block", kind: .ass, payload: ass("{\\an8}Top { text"), text: "Top { text", alignment: 8),
        Row(label: "ass <br> inside ASS", kind: .ass, payload: ass("one<br>two"), text: "one\ntwo"),
        // WebVTT payload (S_TEXT/WEBVTT)
        Row(label: "vtt <c.yellow><i>", kind: .webvtt, payload: "<c.yellow>Yellow</c> <i>it</i>", text: "<c.yellow>Yellow</c> <i>it</i>"),
        Row(label: "vtt <00:00:01.000> timestamp", kind: .webvtt, payload: "Hello <00:00:01.000>world", text: "Hello &lt;00:00:01.000>world"),
    ]

    @Test("The matrix: payload -> converter text and placement", arguments: rows)
    func matrix(_ row: Row) throws {
        let converted = try #require(
            TextSubtitleConverter.convert(Data(row.payload.utf8), kind: row.kind, playResolution: row.playResolution),
            "no cue for \(row.label)"
        )
        #expect(converted.text == row.text, "text of \(row.label)")
        #expect(converted.placement?.alignment == row.alignment, "placement of \(row.label)")
    }

    @Test("The matrix table is whole: the 45 rows of the harness (tools/subs-matrix/main.swift) plus F15-F18 and the two u1 rows, each label once")
    func tableIsWhole() {
        let labels = Self.rows.map(\.label)
        #expect(Set(labels).count == labels.count)
        // 45 harness rows + 4 (F15-F18) + 2 (`ass stray {`, `ass <br>`); the `<3 / a < b > c` row of the harness stays too.
        #expect(Self.rows.count == 51)
        #expect(Self.rows.contains { $0.label == "srt {\\an8} + stray {" })
        #expect(Self.rows.contains { $0.label == "F18 a <" })
    }

    // MARK: - The rules by name

    @Test("<br> in every spelling is a line break, also inside a styled run")
    func breakTagSpellings() {
        func text(_ payload: String) -> String? { TextSubtitleConverter.cueText(from: Data(payload.utf8), kind: .subrip) }
        #expect(text("a<br>b") == "a\nb")
        #expect(text("a<BR>b") == "a\nb")
        #expect(text("a<br/>b") == "a\nb")
        #expect(text("a<br />b") == "a\nb")
        #expect(text("<i>a<br>b</i>") == "<i>a\nb</i>")
        // Two in a row are one break: a blank line would end the cue.
        #expect(text("a<br><br>b") == "a\nb")
        // A closing `</br>` carries no break of its own and is not shown either.
        #expect(text("a</br>b") == "ab")
    }

    @Test("<em> is italic and <strong> is bold, attributes dropped, in both directions")
    func emphasisTagsAreMapped() {
        func text(_ payload: String) -> String? { TextSubtitleConverter.cueText(from: Data(payload.utf8), kind: .subrip) }
        #expect(text("<em>a</em>") == "<i>a</i>")
        #expect(text("<EM class=\"x\">a</EM>") == "<i>a</i>")
        #expect(text("<strong>a</strong>") == "<b>a</b>")
        #expect(text("<strong id=\"y\">a</strong>") == "<b>a</b>")
    }

    @Test("The HTML tags with no WebVTT meaning are dropped, their words stay")
    func htmlTagsAreDropped() {
        func text(_ payload: String) -> String? { TextSubtitleConverter.cueText(from: Data(payload.utf8), kind: .subrip) }
        for name in ["span", "s", "strike", "del", "center", "p", "div", "a", "big", "small", "font"] {
            #expect(text("x <\(name) q=\"1\">in</\(name)> y") == "x in y", "<\(name)>")
        }
    }

    @Test("A name that only STARTS like a known tag is text, and so is an unknown tag")
    func lookAlikesStayVisible() {
        func text(_ payload: String) -> String? { TextSubtitleConverter.cueText(from: Data(payload.utf8), kind: .subrip) }
        #expect(text("a <a-b> c") == "a &lt;a-b> c")
        #expect(text("a <br2> c") == "a &lt;br2> c")
        #expect(text("a <pre> c") == "a &lt;pre> c")
        #expect(text("<Tom> hi") == "&lt;Tom> hi")
        #expect(text("<strongest>x") == "&lt;strongest>x")
    }

    @Test("Tom & Jerry, a < b and an entity stay what they are for WebVTT: &amp; and &lt;, a real reference unchanged")
    func ampersandAndLessThan() {
        func text(_ payload: String) -> String? { TextSubtitleConverter.cueText(from: Data(payload.utf8), kind: .subrip) }
        #expect(text("Tom & Jerry") == "Tom &amp; Jerry")
        #expect(text("a < b") == "a &lt; b")
        #expect(text("a &lt; b") == "a &lt; b", "an `&lt;` that is already in the source is valid WebVTT and is left alone")
        #expect(text("&amp;lt;") == "&amp;lt;", "no second pass over a reference")
    }

    @Test("An unclosed brace after a good block: only the broken block stays text (the red case of u1)")
    func strayBraceAfterAGoodBlock() throws {
        let converted = try #require(TextSubtitleConverter.convert(Data("{\\an8}Top { text".utf8), kind: .subrip, playResolution: nil))
        #expect(converted.text == "Top { text")
        #expect(converted.placement?.alignment == 8)
        // A stray brace BEFORE the good block: the first `{` has a `}` after it, so the block runs from there to the
        // first `}` (the rule of libass): its words are a comment, the second block still places the cue.
        let before = try #require(TextSubtitleConverter.convert(Data("a { b {\\an8}c".utf8), kind: .subrip, playResolution: nil))
        #expect(before.placement?.alignment == 8)
        #expect(before.text == "a c")
    }

    @Test("Braces with no closing brace at all leave the line as it is")
    func noClosingBraceAtAll() throws {
        let one = try #require(TextSubtitleConverter.convert(Data("{\\an8Top text".utf8), kind: .subrip, playResolution: nil))
        #expect(one.text == "{\\an8Top text")
        #expect(one.placement == nil)
        let two = try #require(TextSubtitleConverter.convert(Data("a { b { c".utf8), kind: .subrip, playResolution: nil))
        #expect(two.text == "a { b { c")
        #expect(two.placement == nil)
        // The precondition of the rows above: the unbalanced line really has no `}` (else it would prove nothing).
        #expect(!"{\\an8Top text".contains("}") && !"a { b { c".contains("}"))
    }

    @Test("A stray closing brace is text, whether or not a good block came before it")
    func strayClosingBrace() throws {
        let alone = try #require(TextSubtitleConverter.convert(Data("a } b".utf8), kind: .subrip, playResolution: nil))
        #expect(alone.text == "a } b")
        let after = try #require(TextSubtitleConverter.convert(Data("{\\i1}a{\\i0} } b".utf8), kind: .subrip, playResolution: nil))
        #expect(after.text == "<i>a</i> } b")
    }

    @Test("Dropping a tag can never put `-->` together out of the text around it")
    func droppedTagCannotComposeAnArrow() {
        func text(_ payload: String) -> String? { TextSubtitleConverter.cueText(from: Data(payload.utf8), kind: .subrip) }
        // `--`, a dropped tag, `>`: the words around the tag would meet and be the one sequence that ends a cue.
        for payload in ["--<span>>", "-<font>->", "--<s></s>>", "-<a>-<a>>", "--<br>>"] {
            let result = text(payload)
            #expect(result?.contains("-->") == false, "\(payload) -> \(result.debugDescription)")
        }
        // Precondition: the same sequence without the dropped tag IS rewritten (so the check above can fail).
        #expect(text("-->") == "--&gt;")
        #expect(text("--<span>>") == "--&gt;")
    }

    @Test("What the converter makes of the new rules is still a valid cue: no blank line, no `-->`")
    func resultIsWebVTTSafe() {
        let inputs = ["a<br><br><br>b", "<br>a", "a<br>", "<br>", "<p><br></p>", "{\\an8}<br>x { y", "x<br> <br>y"]
        for input in inputs {
            let converted = TextSubtitleConverter.convert(Data(input.utf8), kind: .subrip, playResolution: nil)
            guard let text = converted?.text else { continue }
            #expect(!text.contains("\n\n") && !text.hasPrefix("\n") && !text.hasSuffix("\n") && !text.contains("-->"), "\(input) -> \(text.debugDescription)")
        }
        // Precondition: a break that is only a break leaves no cue at all (an empty cue is not emitted).
        #expect(TextSubtitleConverter.convert(Data("<br>".utf8), kind: .subrip, playResolution: nil) == nil)
        #expect(TextSubtitleConverter.cueText(from: Data("a<br>".utf8), kind: .subrip) == "a")
    }
}
