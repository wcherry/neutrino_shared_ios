// iOS-only: see BrandComponents.swift.
#if os(iOS)

import SwiftUI

// MARK: - Scrolling when it has to

/// Centres its content, and lets it scroll once it no longer fits: at the largest text sizes, or
/// with the keyboard up. A column between two `Spacer`s pushes its button off the screen instead.
public struct CenteredScrollView<Content: View>: View {

    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        GeometryReader { proxy in
            ScrollView {
                content
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
    }
}

// MARK: - Codes

extension View {

    /// Reads a code out character by character. As a word or a number it can't be copied down or compared.
    ///
    /// The code is the *value*: a label alone would replace the text, and VoiceOver would never say it.
    func accessibleCode(_ name: String, _ code: String) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityValue(Text(code).speechSpellsOutCharacters())
            .accessibilityAddTraits(.isStaticText)
    }
}

// MARK: - Names in lists

public extension View {

    /// `lineLimit`, except at the accessibility text sizes, where one line holds a few letters and "Attach…"
    /// could be any of several files.
    func lineLimitUnlessLarge(_ limit: Int) -> some View { modifier(LineLimitUnlessLarge(limit: limit)) }
}

private struct LineLimitUnlessLarge: ViewModifier {
    let limit: Int
    @Environment(\.dynamicTypeSize) private var size

    func body(content: Content) -> some View { content.lineLimit(size.isAccessibilitySize ? nil : limit) }
}

// MARK: - Announcements

enum Announcement {

    /// Says something that appeared away from the VoiceOver cursor. Late enough not to be cut off by
    /// what the button that caused it says about itself.
    static func post(_ message: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }
}

#endif
