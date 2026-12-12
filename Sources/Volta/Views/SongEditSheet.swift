import SwiftUI

/// Edit the playing song: speed, bass and reverb. Changes play live and are
/// saved for this song, so it keeps playing your version until you reset it.
struct SongEditSheet: View {
    @ObservedObject private var store = SongEditStore.shared
    @Environment(\.dismiss) private var dismiss
    let songTitle: String

    private var edit: SongEdit { store.currentEdit }

    private func binding(_ keyPath: WritableKeyPath<SongEdit, Double>) -> Binding<Double> {
        Binding(
            get: { store.currentEdit[keyPath: keyPath] },
            set: { value in
                var next = store.currentEdit
                next[keyPath: keyPath] = value
                store.setCurrentEdit(next)
            }
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    presets

                    control(
                        title: "Speed",
                        value: speedLabel,
                        slider: Slider(value: binding(\.speed), in: SongEdit.speedRange, step: 0.01)
                    )

                    control(
                        title: "Bass",
                        value: bassLabel,
                        slider: Slider(value: binding(\.bassDB), in: SongEdit.bassRange, step: 0.5)
                    )

                    control(
                        title: "Distortion",
                        value: edit.distortion < 0.005 ? "Off" : "\(Int((edit.distortion * 100).rounded()))%",
                        slider: Slider(value: binding(\.distortion), in: 0...1, step: 0.01)
                    )

                    control(
                        title: "Reverb",
                        value: edit.reverb < 0.005 ? "Off" : "\(Int((edit.reverb * 100).rounded()))%",
                        slider: Slider(value: binding(\.reverb), in: 0...1, step: 0.01)
                    )

                    if edit.reverb >= 0.005 {
                        control(
                            title: "Room",
                            value: "\(Int((edit.room * 100).rounded()))%",
                            slider: Slider(value: binding(\.room), in: 0...1, step: 0.01)
                        )
                    }

                    Text("Saved for this song. Speed changes pitch with it, like sped-up and slowed edits. Bass past +12 dB is thick and saturated. Distortion hard-clips the song, from a little crunch to crushed. With everything off, the file plays untouched.")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .navigationTitle(songTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Reset") { store.resetCurrent() }
                        .disabled(edit.isNeutral)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .tint(Theme.accent)
        .presentationDetents([.medium, .large])
        .preferredColorScheme(Theme.colorScheme)
    }

    private var bassLabel: String {
        if edit.bassDB < 0.05 { return "Off" }
        let db = String(format: "+%.1f dB", edit.bassDB)
        return edit.bassDB > SongEdit.cleanBassMax + 0.05 ? db + ", heavy" : db
    }

    private var speedLabel: String {
        guard edit.changesSpeed else { return "1.00x" }
        let semitones = 12 * log2(edit.speed)
        return String(format: "%.2fx, %+.1f st", edit.speed, semitones)
    }

    private var presets: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Presets")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.secondaryText)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    ForEach(SongEditPreset.all) { preset in
                        Button(preset.title) {
                            store.setCurrentEdit(preset.edit)
                        }
                        .font(.body.weight(edit == preset.edit ? .semibold : .regular))
                        .foregroundStyle(edit == preset.edit ? Theme.accent : Theme.primaryText)
                    }
                }
            }
        }
    }

    private func control(title: String, value: String, slider: Slider<EmptyView, EmptyView>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.primaryText)
                Spacer()
                Text(value)
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(Theme.secondaryText)
            }
            slider
        }
    }
}

/// Shows under a playlist's or album's buttons when some of its songs have
/// edits, with a way to put them all back to the untouched file.
struct SongEditsResetRow: View {
    let songs: [Song]
    /// "playlist" or "album".
    let scope: String

    @ObservedObject private var store = SongEditStore.shared
    @State private var confirming = false

    var body: some View {
        let count = store.editedCount(in: songs.map(\.id))
        if count > 0 {
            HStack(spacing: 12) {
                Text(count == 1 ? "1 song here has edits" : "\(count) songs here have edits")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
                Spacer()
                Button("Reset edits") { confirming = true }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.accent)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
            .confirmationDialog(
                count == 1
                    ? "Reset the edit on 1 song in this \(scope)?"
                    : "Reset the edits on \(count) songs in this \(scope)?",
                isPresented: $confirming,
                titleVisibility: .visible
            ) {
                Button(count == 1 ? "Reset 1 song" : "Reset \(count) songs", role: .destructive) {
                    store.reset(songIDs: songs.map(\.id))
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Speed, bass and reverb go back to off. The songs play untouched again.")
            }
        }
    }
}

/// Settings row: remove every saved song edit.
struct SongEditsResetAllRow: View {
    @ObservedObject private var store = SongEditStore.shared
    @State private var confirming = false

    var body: some View {
        let count = store.edits.count
        Button {
            confirming = true
        } label: {
            HStack {
                Label("Reset all song edits", systemImage: "arrow.uturn.backward")
                Spacer()
                Text(count == 0 ? "None" : "\(count)")
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .foregroundStyle(count == 0 ? Theme.secondaryText : Theme.primaryText)
        .disabled(count == 0)
        .alert(
            count == 1 ? "Reset the edit on 1 song?" : "Reset the edits on \(count) songs?",
            isPresented: $confirming
        ) {
            Button("Reset", role: .destructive) { store.resetAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every song goes back to the untouched file: no speed change, bass or reverb.")
        }
    }
}
