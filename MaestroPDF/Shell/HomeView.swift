import SwiftUI

/// Home (no document open). The Home area registers the full version as the "home" workspace;
/// this is the shell's fallback.
struct HomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Welcome to Maestro PDF").font(Typography.hero)
                Text("Read, mark up, fill, sign and organize PDFs on your Mac.")
                    .font(Typography.body).foregroundStyle(.secondary)
                PillButton(title: String(localized: "Open File…"), symbol: "folder", isPrimary: true) { model.openDialog() }
                    .padding(.top, 8)
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
