import Foundation

/// Recognizable SQL in both Swift literals and linked string tables. A lone
/// keyword or a table name is not enough to identify a statement.
enum SQLText {
    enum Kind: String, Encodable { case statement, fragment }

    static func recognize(_ text: String) -> Kind? {
        let range = NSRange(text.startIndex..., in: text)
        if statement.firstMatch(in: text, range: range) != nil { return .statement }
        if fragment.firstMatch(in: text, range: range) != nil { return .fragment }
        return nil
    }

    private static let statement = try! NSRegularExpression(pattern: #"""
        \b (?:
            select \s+ [^;]+? \s+ from \b | with \s+ recursive \b
          | (?:insert (?:\s+ or \s+ \w+)? | replace) \s+ into \b
          | delete \s+ from \b | update \s+ \S+ \s+ set \b
          | (?:create|alter|drop) \s+ (?:(?:virtual|unique|temp|temporary) \s+)? (?:index|table|view|trigger) \b
          | pragma \s+ \w+
        )
        """#, options: [.caseInsensitive, .allowCommentsAndWhitespace])

    private static let fragment = try! NSRegularExpression(pattern: #"""
        ^\s* (?: where \s+ | (?:(?:left|inner)\s+)?join \s+ \S+ \s+ (?: \w+\s+ )? (?:on|using|as)\b
                | (?:order|group) \s+ by \s+ | (?:and|or) \s+ (?:\? \s*$ | \w+ \s* [!=<>])
                | limit \s+ (?:\?|:\w+|\d)
                | using \s+ (?:fts\d|rtree)\b | substr \s*\( )
        | \b (?: is \s+ (?:not \s+)?null \b | not \s+ in \s* \( | match \s+ [':]
                | bm25 \s* \( | exists \s* \( \s* select \b )
        | (?:\w|\?) \s* (?:=|<>|!=) \s* (?:\?|:\w+|new\.|old\.)
        | \? \s+ as \s+ \?
        """#, options: [.caseInsensitive, .allowCommentsAndWhitespace])
}
