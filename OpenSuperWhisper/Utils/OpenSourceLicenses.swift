import AppKit

/// Notices required by the licenses of the open-source code LiteScribe uses.
@MainActor
enum OpenSourceLicenses {
    static let text = """
    LiteScribe includes open-source software:

    OpenSuperWhisper — MIT License, Copyright (c) 2024 OpenSuperWhisper
    whisper.cpp — MIT License, Copyright (c) 2023-2026 The ggml authors
    GRDB.swift — MIT License, Copyright (C) 2015-2025 Gwendal Roué
    KeyboardShortcuts — MIT License, Copyright (c) Sindre Sorhus
    FluidAudio — Apache License 2.0 (FluidInference)
    autocorrect — MIT License, Copyright (c) 2020 Jason Lee

    Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions: The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
    """

    static func show() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Open-Source Licenses")
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 440, height: 260)
        if let textView = scroll.documentView as? NSTextView {
            textView.string = text
            textView.isEditable = false
            textView.font = .systemFont(ofSize: 11)
            textView.textContainerInset = NSSize(width: 6, height: 6)
        }
        alert.accessoryView = scroll
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }
}
