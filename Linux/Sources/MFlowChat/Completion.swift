/// The beginning of an emoji name or a mention in front of the cursor, such as ":smi" or "@le", by the rules of the Mac app.
package struct Completion: Equatable {
    package enum Kind { case emoji, mention }
    package let kind: Kind
    package let query: String
    /// How many characters (Unicode scalars) belong to it, including the colons or the @.
    package let length: Int
    /// The name of an emoji is complete, as in ":smile:".
    package let isClosed: Bool

    /// What can follow the cursor and still belong to the same name.
    package static func isName(_ character: Character) -> Bool { character.isLetter || character.isNumber || "_-".contains(character) }

    package init?(before cursor: String) {
        func isName(_ character: Character) -> Bool { Self.isName(character) || "+.".contains(character) }
        var text = cursor[...]
        isClosed = text.last == ":" && text.dropLast().last.map(isName) == true
        if isClosed { text.removeLast() }
        let name = String(text.reversed().prefix(while: isName).reversed())
        text.removeLast(name.count)
        switch text.popLast() {
        // One letter is more often a typed face such as :D or :p.
        case ":" where name.count >= 2 && !name.contains("."): kind = .emoji
        case "@" where !isClosed && !name.contains("+"): kind = .mention
        default: return nil
        }
        if let last = text.last, !last.isWhitespace, !"([{\"'“‘>*".contains(last) { return nil }
        // Names in code and in the address of a link stay as they are.
        guard text.count(where: { $0 == "`" }).isMultiple(of: 2), !text.hasSuffix("](") else { return nil }
        query = name
        length = name.unicodeScalars.count + (isClosed ? 2 : 1)
    }
}
