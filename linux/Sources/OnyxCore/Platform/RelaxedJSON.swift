import Foundation

/// `JSONSerialization` has no `.json5Allowed` on Linux, but mod authors write `fabric.mod.json` and `mcmod.info` by
/// hand, often with comments and trailing commas. Strict JSON is tried first, then the text without those.
enum RelaxedJSON {
    static func object(with data: Data) throws -> Any {
        do {
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            guard let text = String(data: data, encoding: .utf8) else { throw error }
            let cleaned = relaxed(text)
            guard cleaned != text else { throw error }
            return try JSONSerialization.jsonObject(with: Data(cleaned.utf8), options: [.fragmentsAllowed])
        }
    }

    /// Drops `//` and `/* */` comments and trailing commas. Strings stay as they are, so a URL keeps its `//`.
    static func relaxed(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var index = 0
        var inString = false
        var escaped = false
        while index < scalars.count {
            let scalar = scalars[index]
            if inString {
                out.append(scalar)
                if escaped {
                    escaped = false
                } else if scalar == "\\" {
                    escaped = true
                } else if scalar == "\"" {
                    inString = false
                }
                index += 1
                continue
            }
            let next: Unicode.Scalar? = index + 1 < scalars.count ? scalars[index + 1] : nil
            switch scalar {
            case "\"":
                inString = true
                out.append(scalar)
                index += 1
            case "/" where next == "/":
                index += 2
                while index < scalars.count, scalars[index] != "\n" { index += 1 }
            case "/" where next == "*":
                index += 2
                while index < scalars.count, !(scalars[index] == "*" && index + 1 < scalars.count && scalars[index + 1] == "/") {
                    index += 1
                }
                index = min(index + 2, scalars.count)
            case "}", "]":
                // There can be whitespace after a trailing comma, so look back past it
                var end = out.endIndex
                while end > out.startIndex {
                    let previous = out.index(before: end)
                    if out[previous].properties.isWhitespace {
                        end = previous
                        continue
                    }
                    if out[previous] == "," { out.remove(at: previous) }
                    break
                }
                out.append(scalar)
                index += 1
            default:
                out.append(scalar)
                index += 1
            }
        }
        return String(out)
    }
}
