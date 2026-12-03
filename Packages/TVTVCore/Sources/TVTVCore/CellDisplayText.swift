import Foundation

public enum CellDisplayText {
    /// Keep text shaping proportional to the width for long, simple cells.
    /// Leave extra ASCII glyphs so the renderer still chooses the ellipsis
    /// and layout. Tabs, paragraph breaks, and non-ASCII can affect shaping
    /// or direction beyond the visible prefix, so use the full text for them.
    /// This is presentation-only; the grid retains the original cell value.
    public static func prefix(_ text: String, width: CGFloat, asciiAdvance: CGFloat) -> String {
        let bytes = text.utf8
        let overscan = 8
        guard width.isFinite, width > 0, asciiAdvance > 0 else { return text }
        let visibleGlyphs = (width / asciiAdvance).rounded(.up)

        func visiblePrefix(_ bytes: UnsafeBufferPointer<UInt8>) -> String? {
            guard visibleGlyphs < CGFloat(bytes.count - overscan) else { return nil }
            let firstHidden = Int(visibleGlyphs)
            let end = firstHidden + overscan
            // If the cutoff is inside a long run of spaces, a shortened
            // string can appear to end there and lose AppKit's ellipsis.
            guard bytes[firstHidden..<end].contains(where: { $0 != 0x20 }),
                  bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7e }) else { return nil }
            return String(decoding: bytes.prefix(end), as: UTF8.self)
        }
        // Native UTF-8 strings are generally contiguous. Leave foreign
        // backing storage alone rather than flattening it for a cell draw.
        return (bytes.withContiguousStorageIfAvailable(visiblePrefix) ?? nil) ?? text
    }
}
