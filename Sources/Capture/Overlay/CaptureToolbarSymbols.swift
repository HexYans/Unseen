import AppKit

/// Monochrome artwork for the capture toolbar, in a common 24-point coordinate space.
enum CaptureToolbarSymbols {
    // Undo uses the native macOS return arrow and therefore has no custom artwork.
    private static let shapes: [String: String] = [
        "arrow.up.and.down.square": #"<path d="M5.2 3.2V20.8 M2.6 6L5.2 3.2L7.8 6 M2.6 18L5.2 20.8L7.8 18 M11 5.2H20.5 M11 12H18.7 M11 18.8H20.5"/>"#,
        "arrow.up.right": #"<path d="M4.3 19.7L19.1 4.9 M7.9 4.9H19.1V16.1"/>"#,
        "checkmark": #"<path d="M3.4 12.8L9.1 18.1L20.6 5.9"/>"#,
        "circle": #"<path d="M20.6 12A8.6 8.6 0 1 1 3.4 12A8.6 8.6 0 1 1 20.6 12Z"/>"#,
        "hand.raised": #"<path d="M12 2.8V21.2 M8.9 6L12 2.8L15.1 6 M8.9 18L12 21.2L15.1 18 M2.8 12H21.2 M6 8.9L2.8 12L6 15.1 M18 8.9L21.2 12L18 15.1"/>"#,
        "highlighter": #"<path d="M6.3 14.1L15.2 4.2Q16.1 3.2 17.1 4.1L20.1 6.8Q21.1 7.7 20.2 8.7L11.3 18.6Z M6.8 14.9L4 18.4L7.3 19.6L10.2 17.8 M2.8 21H12.3 M12.7 7.1L17.6 11.5"/>"#,
        "line.diagonal": #"<path d="M4 20L20 4"/>"#,
        "note.text": #"<path d="M6.1 3.6H17.9Q20.1 3.6 20.1 5.8V14.9L14.7 20.4H6.1Q3.9 20.4 3.9 18.2V5.8Q3.9 3.6 6.1 3.6Z M20.1 14.9H15.2V19.9 M7.7 8.3H16.2 M7.7 12H13"/>"#,
        "number.circle": #"<path d="M9.9 3.4L7.4 20.6 M16.5 3.4L14 20.6 M4 8.7H20.4 M3.4 15.3H19.8"/>"#,
        "pin": #"<path d="M7.1 3.6H16.9 M8.6 3.6L9.3 10.4L5.8 14.5H18.2L14.7 10.4L15.4 3.6 M12 14.5V21.1"/>"#,
        "questionmark": #"<path d="M7.2 8.2C7.4 5.5 9.2 3.9 12.1 3.9C15 3.9 16.9 5.5 16.9 8.3C16.9 10.7 15.1 11.9 13.6 13C12.2 14.1 11.8 14.9 11.8 16.4 M11.8 20V20.1"/>"#,
        "record.circle": #"""
            <path d="M20.8 12A8.8 8.8 0 1 1 3.2 12A8.8 8.8 0 1 1 20.8 12Z M15.6 12A3.6 3.6 0 1 1 8.4 12A3.6 3.6 0 1 1 15.6 12Z"/>
            <circle cx="12" cy="12" r="3.2" stroke="none" fill="white"/>
            """#,
        "rectangle": #"<path d="M5.0 4.7H19Q21.4 4.7 21.4 7.1V16.9Q21.4 19.3 19 19.3H5Q2.6 19.3 2.6 16.9V7.1Q2.6 4.7 5 4.7Z"/>"#,
        "scribble": #"<path d="M4.1 15.9L15.7 4.3Q16.9 3.1 18.1 4.3L19.8 6Q21 7.2 19.8 8.4L8.2 20L3.2 21Z M13.7 6.3L17.8 10.4"/>"#,
        "square.and.arrow.down": #"<path d="M12 2.9V15.4 M7.7 11.1L12 15.4L16.3 11.1 M3.2 14.7V18.8Q3.2 20.7 5.1 20.7H18.9Q20.8 20.7 20.8 18.8V14.7"/>"#,
        "squareshape.split.2x2": #"""
            <path d="M5 3.6H19Q20.4 3.6 20.4 5V19Q20.4 20.4 19 20.4H5Q3.6 20.4 3.6 19V5Q3.6 3.6 5 3.6Z M12 3.6V20.4 M3.6 12H20.4"/>
            <path d="M4.1 4.1H12V12H4.1Z M12 12H19.9V19.9H12Z" stroke="none" fill="white"/>
            """#,
        "text.cursor": #"<path d="M3.9 7.8V4H20.1V7.8 M12 4V20 M8.9 20H15.1"/>"#,
        "text.viewfinder": #"<path d="M3.5 8.1V4H7.9 M16.1 4H20.5V8.1 M20.5 15.9V20H16.1 M7.9 20H3.5V15.9 M8.4 15.8L12 7.7L15.6 15.8 M9.8 13.1H14.2"/>"#,
        "theatermasks": #"<path d="M20.4 12A8.4 8.4 0 1 1 3.6 12A8.4 8.4 0 1 1 20.4 12Z M8.5 9.9V10.6 M15.5 9.9V10.6 M8.3 14Q12 18.3 15.7 14"/>"#,
        "xmark": #"<path d="M4.8 4.8L19.2 19.2 M19.2 4.8L4.8 19.2"/>"#,
    ]

    @MainActor
    static func image(for symbol: String) -> NSImage? {
        guard let shape = shapes[symbol] else { return nil }
        let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24"
                 fill="none" stroke="white" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
              \(shape)
            </svg>
            """
        return NSImage(data: Data(svg.utf8))
    }
}
