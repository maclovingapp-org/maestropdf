import SwiftUI

/// Help › Acknowledgements: the open-source parts Maestro PDF ships, with the notices their
/// licences ask to travel with the app.
struct AcknowledgementsView: View {
    struct Entry: Identifiable {
        let id: String
        let name: String
        let use: String
        let notice: String
        var links: [(title: String, url: URL)] = []
        /// A licence text shipped in the app bundle (`Acknowledgements/<file>.txt`), and its name.
        var licenceFile: String? = nil
        var licenceName = String(localized: "SIL Open Font License 1.1")
    }

    static let entries: [Entry] = [
        Entry(
            id: "uniffi", name: "UniFFI",
            use: String(localized: "Connects the app to its PDF engine."),
            notice: String(localized: "UniFFI is made by Mozilla and its contributors. This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. Maestro PDF uses UniFFI unmodified."),
            links: [
                (String(localized: "Source code"), URL(string: "https://github.com/mozilla/uniffi-rs")!),
                (String(localized: "Mozilla Public License 2.0"), URL(string: "https://mozilla.org/MPL/2.0/")!),
            ]),
        Entry(
            id: "zopfli", name: "Zopfli",
            use: String(localized: "The strongest lossless compression, in Optimize’s Maximum setting."),
            notice: "Copyright 2011 Google Inc. Licensed under the Apache License, Version 2.0. The Rust port is by the zopfli-rs contributors under the same licence.",
            links: [
                (String(localized: "Source code"), URL(string: "https://github.com/zopfli-rs/zopfli")!),
                (String(localized: "Apache License 2.0"), URL(string: "https://www.apache.org/licenses/LICENSE-2.0")!),
            ],
            licenceFile: "Apache-2.0", licenceName: String(localized: "Apache License 2.0")),
        Entry(
            id: "jakarta", name: "Plus Jakarta Sans",
            use: String(localized: "The app’s interface font."),
            notice: "Copyright 2020 The Plus Jakarta Sans Project Authors (https://github.com/tokotype/PlusJakartaSans)",
            licenceFile: "OFL-PlusJakartaSans"),
        Entry(
            id: "lucide", name: "Lucide",
            use: String(localized: "The app’s icons."),
            notice: "Copyright (c) Lucide Icons and Contributors. Portions are Copyright (c) Cole Bemis (Feather).",
            links: [(String(localized: "Source code"), URL(string: "https://github.com/lucide-icons/lucide")!)],
            licenceFile: "ISC-Lucide", licenceName: String(localized: "ISC License")),
        Entry(
            id: "inter", name: "Inter",
            use: String(localized: "Text the app draws into PDFs."),
            notice: "Copyright (c) 2016 The Inter Project Authors (https://github.com/rsms/inter)",
            licenceFile: "OFL-Inter"),
        Entry(
            id: "dancing", name: "Dancing Script",
            use: String(localized: "Typed signatures."),
            notice: "Copyright 2016 The Dancing Script Project Authors (https://github.com/googlefonts/DancingScript), with Reserved Font Name ‘Dancing Script’.",
            licenceFile: "OFL-DancingScript"),
    ]

    static func licenceText(_ file: String) -> String? {
        guard let url = Bundle.main.url(forResource: file, withExtension: "txt", subdirectory: "Acknowledgements")
            ?? Bundle.main.url(forResource: file, withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Maestro PDF includes the following open-source software.")
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                ForEach(Self.entries) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.name).font(Typography.title).accessibilityAddTraits(.isHeader)
                        Text(entry.use).font(Typography.body).foregroundStyle(.secondary)
                        Text(entry.notice).font(Typography.body).textSelection(.enabled)
                        if !entry.links.isEmpty {
                            HStack(spacing: 14) {
                                ForEach(entry.links, id: \.url) { link in Link(link.title, destination: link.url) }
                            }
                            .font(Typography.body)
                        }
                        if let file = entry.licenceFile, let text = Self.licenceText(file) {
                            DisclosureGroup(entry.licenceName) {
                                Text(text)
                                    .font(Typography.secondary.monospaced())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.top, 6)
                            }
                            .font(Typography.body)
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 480, idealWidth: 560, minHeight: 360, idealHeight: 560)
        .background(Palette.window)
    }
}
