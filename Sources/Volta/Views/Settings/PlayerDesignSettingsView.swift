import SwiftUI

/// Settings > Appearance > Player design: the layout of the full player and
/// a few things about how it looks.
struct PlayerDesignSettingsView: View {
    @AppStorage(PlayerDesign.storageKey) private var designRaw = PlayerDesign.defaultDesign.rawValue
    @AppStorage(PlayerCoverCorners.storageKey) private var cornersRaw = PlayerCoverCorners.defaultCorners.rawValue
    @AppStorage(PlayerTextSize.storageKey) private var textSizeRaw = PlayerTextSize.defaultSize.rawValue
    @AppStorage(PlayerLookSettings.accentFromCoverKey) private var accentFromCover = false
    @AppStorage(PlayerLookSettings.thickScrubberKey) private var thickScrubber = false
    @AppStorage(LockScreenCover.settingKey) private var lockScreenFullCover = true
    @AppStorage(AppleMotionCover.settingKey) private var lockScreenMotionCover = true

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            List {
                Section {
                    ForEach(PlayerDesign.allCases) { design in
                        Button {
                            designRaw = design.rawValue
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(design.title)
                                        .font(.body)
                                        .foregroundStyle(Theme.primaryText)
                                    Text(design.summary)
                                        .font(.footnote)
                                        .foregroundStyle(Theme.secondaryText)
                                }
                                Spacer(minLength: 8)
                                if designRaw == design.rawValue {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Design")
                } footer: {
                    Text("Applies to the full player on iPhone in portrait. Tap the cover or the queue line to move between the player, the queue and lyrics in any design.")
                }
                .listRowBackground(Theme.secondaryBackground)

                Section {
                    Picker("Cover corners", selection: $cornersRaw) {
                        ForEach(PlayerCoverCorners.allCases) { corners in
                            Text(corners.title).tag(corners.rawValue)
                        }
                    }
                    .tint(Theme.accent)
                    Picker("Text size", selection: $textSizeRaw) {
                        ForEach(PlayerTextSize.allCases) { size in
                            Text(size.title).tag(size.rawValue)
                        }
                    }
                    .tint(Theme.accent)
                    Toggle("Accent colour from the cover", isOn: $accentFromCover)
                        .tint(Theme.accent)
                    Toggle("Thick progress bar", isOn: $thickScrubber)
                        .tint(Theme.accent)
                } header: {
                    Text("Look")
                } footer: {
                    Text("Cover corners apply to Classic. With the accent from the cover off, the player uses your app accent.")
                }
                .listRowBackground(Theme.secondaryBackground)

                Section {
                    Toggle("Full cover on the lock screen", isOn: $lockScreenFullCover)
                        .tint(Theme.accent)
                    if lockScreenFullCover {
                        Toggle("Apple Music motion covers", isOn: $lockScreenMotionCover)
                            .tint(Theme.accent)
                    }
                } header: {
                    Text("Lock screen")
                } footer: {
                    Text("On iOS 26 and later, the cover fills the lock screen while music plays. iOS only allows this through its animated artwork slot, so Volta hands it a still video of the cover, cropped at the sides to fill the height. With motion covers on, Volta looks the album up on Apple Music (it sends the song title and artist to Apple's search) and uses Apple's tall animated cover when there is one, 10 to 20 MB per album. Low Power Mode and older iOS versions show the normal square cover; tap it to enlarge. Takes effect from the next song.")
                }
                .listRowBackground(Theme.secondaryBackground)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
        }
        .navigationTitle("Player design")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(Theme.colorScheme)
    }
}
