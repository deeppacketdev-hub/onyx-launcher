import Foundation

extension String {
    /// Several times cheaper than Foundation's `contains`, which matters for a check on every line of game output.
    /// Composed and decomposed letters do not match each other. Game output is composed, so that is fine.
    func containsBytes(_ needle: String) -> Bool {
        var haystack = self
        var needle = needle
        if needle.isEmpty { return true }
        return haystack.withUTF8 { hay in
            needle.withUTF8 { pattern in
                guard pattern.count <= hay.count, let first = pattern.first,
                      let hayBase = hay.baseAddress, let patternBase = pattern.baseAddress else { return false }
                var index = 0
                let last = hay.count - pattern.count
                while index <= last {
                    if hay[index] == first && memcmp(hayBase + index, patternBase, pattern.count) == 0 {
                        return true
                    }
                    index += 1
                }
                return false
            }
        }
    }
}
