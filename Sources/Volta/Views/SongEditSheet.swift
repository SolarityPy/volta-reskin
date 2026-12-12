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

                    Text("Saved for this song. Speed changes pitch with it, like sped-up and slowed edits. Bass past +12 dB is distorted on purpose. With everything off, the file plays untouched.")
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
        return edit.bassDB > SongEdit.cleanBassMax + 0.05 ? db + ", distorted" : db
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
