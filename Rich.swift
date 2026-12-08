import SwiftUI

// Shows descriptions that contain Markdown or HTML formatting.
func rich(_ raw: String) -> AttributedString {
    var s = raw
    let swaps = [("(?i)<br\\s*/?>", "\n"), ("(?i)</p>", "\n\n"), ("(?i)<li[^>]*>", "\n• "), ("(?i)</?(b|strong)>", "**"),
                 ("(?i)</?(i|em)>", "*"), ("<[^>]+>", ""), ("(?m)^#{1,6}\\s*(.+)$", "**$1**"), ("&nbsp;", " "),
                 ("&quot;", "\""), ("&#39;|&apos;", "’"), ("&amp;", "&"), ("\n{3,}", "\n\n")]
    for (pattern, value) in swaps { s = s.replacingOccurrences(of: pattern, with: value, options: .regularExpression) }
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    return (try? AttributedString(markdown: s, options: options)) ?? AttributedString(s)
}
