import Foundation

public enum ArgumentTokenizer {
    /// Splits a command-line argument string into tokens, respecting single quotes,
    /// double quotes, and backslash escapes outside single quotes.
    public static func split(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var isEscaping = false
        var hasToken = false

        for ch in input {
            if isEscaping {
                current.append(ch)
                isEscaping = false
                hasToken = true
                continue
            }

            if ch == "\\" && !inSingleQuote {
                isEscaping = true
                hasToken = true
                continue
            }

            if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
                hasToken = true
                continue
            }

            if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
                hasToken = true
                continue
            }

            if ch.isWhitespace && !inSingleQuote && !inDoubleQuote {
                if hasToken {
                    result.append(current)
                    current = ""
                    hasToken = false
                }
                continue
            }

            current.append(ch)
            hasToken = true
        }

        if isEscaping {
            current.append("\\")
        }

        if hasToken {
            result.append(current)
        }

        return result
    }
}
