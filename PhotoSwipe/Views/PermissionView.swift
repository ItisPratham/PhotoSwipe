import SwiftUI

/// Shown for every access state that isn't full access: undetermined (to
/// request), limited (the user picked selected photos), and denied/restricted.
/// Bulk cleaning needs the whole library, so limited access is still a stop —
/// but it gets its own copy, since the user made a deliberate choice and the
/// way out is Full Access in Settings.
struct PermissionView: View {
    let state: PhotoLibraryService.AccessState
    let onRequest: () async -> Void

    /// Everything except a first-time ask is resolved in Settings.
    private var needsSettings: Bool { state != .undetermined }

    var body: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "photo.stack")
                .font(.system(size: 56))
                .foregroundStyle(.tint)

            Text(state == .limited ? "You chose selected photos" : "Full photo access needed")
                .font(.title2.bold())
                .multilineTextAlignment(.center)

            Text(explanation)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Spacer()

            Button(action: primaryAction) {
                Text(needsSettings ? "Open Settings" : "Allow Photo Access")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
        }
    }

    private var explanation: String {
        switch state {
        case .limited:
            return "PhotoSwipe can only see the photos you picked. Finding duplicates, the biggest files, the people in your photos, and searching all have to look at the whole library, so PhotoSwipe needs Full Access. Choose Full Access in Settings — everything is processed on your phone, and your photos never leave your device."
        case .blocked:
            return "PhotoSwipe needs full access to your library to let you swipe through and delete photos. Please enable Full Access in Settings."
        case .undetermined, .authorized:
            return "PhotoSwipe lets you swipe through your library to clear out photos you no longer want. Grant full access to get started. Your photos never leave your device."
        }
    }

    private func primaryAction() {
        if needsSettings {
            openSettings()
        } else {
            Task { await onRequest() }
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

#Preview("Undetermined") {
    PermissionView(state: .undetermined, onRequest: {})
}

#Preview("Limited") {
    PermissionView(state: .limited, onRequest: {})
}

#Preview("Blocked") {
    PermissionView(state: .blocked, onRequest: {})
}
