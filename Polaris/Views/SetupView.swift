import SwiftUI

/// Shown once, to a new install: Polaris works with nothing set, and each optional key says
/// what it adds and where to get it. The same sections as Settings' "Your own keys and server"
/// page, where all of it can change.
struct SetupView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneClose) private var paneClose
    @Environment(AlertStore.self) private var alerts
    @FocusState private var editing: String?
    @State private var serverDraft = AlertServerDraft()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            FractalStar(size: 28)
                            Text("Welcome to Polaris").font(.title2.weight(.semibold)).foregroundStyle(Theme.ink)
                        }
                        // Where the same items live afterwards, by the same name.
                        Text("Everything here is optional. It's in Settings too, under \(ConnectionSections.title).")
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                    .padding(.vertical, 4)
                }

                ConnectionSections(draft: serverDraft, focus: $editing)

                Section {
                    // The one primary action, filled in the tint.
                    Button(action: start) {
                        HStack {
                            Text("Start using Polaris").fontWeight(.semibold)
                            if serverDraft.working { ProgressView() }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.tint)
                    .disabled(serverDraft.working)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
            }
            .listSectionSpacing(.compact)
            .navigationTitle("Set up")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Skip") { dismiss(or: paneClose) } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", role: .confirm, action: start).disabled(serverDraft.working)
                }
            }
            .keepsSheetWhenUnfolded(editing != nil)
        }
    }

    /// An alerts server typed in full is applied (and the step stays open if that fails);
    /// one half typed is dropped. Keys are saved as they are typed.
    private func start() {
        editing = nil
        guard serverDraft.isCompleteChange(from: alerts) else { return dismiss(or: paneClose) }
        Task {
            if await serverDraft.apply(to: alerts), serverDraft.note == nil { dismiss(or: paneClose) }
        }
    }
}
