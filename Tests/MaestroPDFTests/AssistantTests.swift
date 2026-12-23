import Foundation
import Testing
@testable import MaestroPDF

@MainActor
struct AssistantTests {
    private let pages: [Assistant.PageText] = [
        .init(page: 1, text: "Introduction to the specimen and its typography."),
        .init(page: 2, text: "Invoice total due: 4,200 euros by March 3."),
        .init(page: 3, text: "Typography notes: ligatures, small capitals and kerning."),
    ]

    @Test func picksThePagesAboutTheQuestion() {
        let chosen = Assistant.relevant(pages, to: "What is the invoice total?", budget: 6_000)
        #expect(chosen.first?.page == 2)
        #expect(!chosen.contains { $0.page == 1 && !$0.text.contains("invoice") } || chosen.count < pages.count)
    }

    @Test func fallsBackToTheFirstPagesWhenNothingMatches() {
        let chosen = Assistant.relevant(pages, to: "zebra", budget: 6_000)
        #expect(chosen.map(\.page) == [1, 2, 3])
    }

    @Test func staysWithinTheBudget() {
        let long = (1...40).map { Assistant.PageText(page: $0, text: String(repeating: "invoice word ", count: 400)) }
        let chosen = Assistant.relevant(long, to: "invoice", budget: 6_000)
        #expect(chosen.reduce(0) { $0 + $1.text.count } <= 6_000 + 1_500)
    }

    @Test func chunksKeepPageOrderAndSize() {
        let long = (1...10).map { Assistant.PageText(page: $0, text: String(repeating: "a", count: 1_000)) }
        let chunks = Assistant.chunks(long, size: 3_000)
        #expect(chunks.flatMap { $0.map(\.page) } == Array(1...10))
        #expect(chunks.allSatisfy { $0.reduce(0) { $0 + $1.text.count } <= 3_000 })
    }

    @Test func citationsBecomePageLinks() {
        let text = Assistant.linked("The total is 4,200 euros [p. 2], see also [pp. 3, 5].")
        let links = text.runs.compactMap(\.link)
        #expect(links == [URL(string: "maestro-page://2"), URL(string: "maestro-page://3")])
        #expect(String(text.characters) == "The total is 4,200 euros [p. 2], see also [pp. 3, 5].")
    }
}
