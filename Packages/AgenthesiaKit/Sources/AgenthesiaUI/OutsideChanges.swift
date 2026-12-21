import SwiftUI

/// The same repository-relative paths are visible before Merge, Create and Push.
struct OutsideChanges: View {
    let folder: String?
    let paths: [String]

    var body: some View {
        if let folder, !paths.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Label("Includes changes outside \(folder)", systemImage: "folder")
                    .font(.subheadline.weight(.semibold))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(paths.indices, id: \.self) { index in
                            Text(verbatim: paths[index]).font(.callout.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                .frame(maxHeight: 112)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }
}
