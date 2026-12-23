import MaclovingOnboarding
import SwiftUI

/// First-run pages. Drafted with the rewrite; the owner reviews light and dark screenshots of every
/// page before any release.
enum OnboardingContent {
    @OnboardingBuilder
    static func pages() -> [OnboardingPage] {
        OnboardingPage.welcome(
            title: "Welcome to Maestro PDF",
            message: "Read, mark up, fill, sign and reorganize PDFs on your Mac. Nothing leaves your computer.",
            items: [
                OnboardingItem(symbol: "text.bubble", title: "Comment and mark up", detail: "Notes, highlights, drawings and stamps."),
                OnboardingItem(symbol: "signature", title: "Fill and sign", detail: "Forms, your signature and digital IDs."),
                OnboardingItem(symbol: "square.grid.2x2", title: "Organize pages", detail: "Rotate, reorder, combine and split."),
            ]
        )
        OnboardingPage.features(
            title: "Find any tool",
            items: [
                OnboardingItem(symbol: "square.grid.2x2", title: "All tools", detail: "Every tool, grouped on the left. Pin favourites to Home."),
                OnboardingItem(symbol: "sidebar.right", title: "Panels", detail: "Comments, pages, bookmarks and fields open from the rail on the right."),
                OnboardingItem(symbol: "magnifyingglass", title: "Find tools and commands", detail: "Press ⌘K and type what you want to do."),
            ]
        )
        OnboardingPage.done(
            title: "You’re ready",
            items: [
                OnboardingItem(symbol: "doc.badge.plus", title: "Open a PDF", detail: "From Home, with ⌘O, or by dropping it onto the window."),
                OnboardingItem(symbol: "questionmark.circle", title: "See this again", detail: "Help › Welcome to Maestro PDF."),
            ],
            finishTitle: "Open Maestro PDF"
        )
    }
}

#if DEBUG
extension OnboardingContent {
    /// Every page in light and dark, as the owner reviews them.
    @MainActor static func writeSnapshots(to directory: URL) throws -> [URL] {
        try MaclovingOnboarding.writeSnapshots(to: directory, pages: pages)
    }
}
#endif
