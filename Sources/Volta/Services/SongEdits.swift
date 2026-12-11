import Foundation
import Combine
import os

// MARK: - Model

/// A personal edit of one song: speed (varispeed, so pitch moves with it,
/// like sped-up and slowed edits), a bass shelf and reverb.
/// A neutral edit leaves the decoded audio untouched.
struct SongEdit: Codable, Equatable, Sendable {
    /// Playback rate. 0.5...1.5, 1 = original.
    var speed: Double = 1
    /// Low-shelf boost at 100 Hz in dB. 0...12.
    var bassDB: Double = 0
    /// Reverb wet amount. 0...1.
    var reverb: Double = 0
    /// Reverb room size. 0...1.
    var room: Double = 0.7

    static let neutral = SongEdit()

    static let speedRange: ClosedRange<Double> = 0.5...1.5
    static let bassRange: ClosedRange<Double> = 0...12

    var changesSpeed: Bool { abs(speed - 1) >= 0.005 }
    var needsDSP: Bool { bassDB >= 0.05 || reverb >= 0.005 }
    var isNeutral: Bool { !changesSpeed && !needsDSP }

    func clamped() -> SongEdit {
        SongEdit(
            speed: min(Self.speedRange.upperBound, max(Self.speedRange.lowerBound, speed.isFinite ? speed : 1)),
            bassDB: min(Self.bassRange.upperBound, max(0, bassDB.isFinite ? bassDB : 0)),
            reverb: min(1, max(0, reverb.isFinite ? reverb : 0)),
            room: min(1, max(0, room.isFinite ? room : 0.7))
        )
    }
}

struct SongEditPreset: Identifiable {
    let id: String
    let title: String
    let edit: SongEdit

    static let all: [SongEditPreset] = [
        SongEditPreset(id: "slowed", title: "Slowed + reverb",
                       edit: SongEdit(speed: 0.85, bassDB: 3, reverb: 0.35, room: 0.85)),
        SongEditPreset(id: "spedup", title: "Sped up",
                       edit: SongEdit(speed: 1.25, bassDB: 0, reverb: 0, room: 0.7)),
        SongEditPreset(id: "bass", title: "Bass boost",
                       edit: SongEdit(speed: 1, bassDB: 6, reverb: 0, room: 0.7)),
        SongEditPreset(id: "hall", title: "Hall",
                       edit: SongEdit(speed: 1, bassDB: 0, reverb: 0.3, room: 0.95)),
    ]
}

// MARK: - Store

/// Edits are saved per song: once you edit a song, it always plays your
/// version until you reset it.
@MainActor
final class SongEditStore: ObservableObject {
    static let shared = SongEditStore()

    @Published private(set) var edits: [String: SongEdit] = [:]
    @Published private(set) var currentSongID: String?

    private var cancellables: Set<AnyCancellable> = []
    private var saveTask: Task<Void, Never>?

    private var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Volta", isDirectory: true)
            .appendingPathComponent("song_edits.json")
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: SongEdit].self, from: data) {
            edits = decoded.filter { !$0.value.isNeutral }
        }
        SongEditDSPState.shared.setWantsTap(edits.values.contains(where: \.needsDSP))
    }

    /// Call once at launch; follows the playing song.
    func attach(to player: AudioPlayer) {
        guard cancellables.isEmpty else { return }
        player.$currentSong
            .map { $0?.id }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player] id in
                guard let self, let player else { return }
                self.currentSongID = id
                self.apply(to: player)
            }
            .store(in: &cancellables)
    }

    var currentEdit: SongEdit {
        currentSongID.flatMap { edits[$0] } ?? .neutral
    }

    func edit(for songID: String) -> SongEdit? { edits[songID] }

    func setCurrentEdit(_ edit: SongEdit) {
        guard let id = currentSongID else { return }
        let value = edit.clamped()
        let previousWantsTap = SongEditDSPState.shared.wantsTap
        if value.isNeutral {
            edits.removeValue(forKey: id)
        } else {
            edits[id] = value
        }
        let wantsTap = edits.values.contains(where: \.needsDSP)
        SongEditDSPState.shared.setWantsTap(wantsTap)
        apply(to: AppState.shared.audioPlayer)
        if wantsTap != previousWantsTap {
            // Rebuild the current item's audio pipeline so the effect stage
            // is inserted (or removed). The EQ uses the same path.
            NotificationCenter.default.post(name: .equalizerToggled, object: nil)
        }
        scheduleSave()
    }

    func resetCurrent() { setCurrentEdit(.neutral) }

    private func apply(to player: AudioPlayer) {
        let edit = currentEdit
        SongEditDSPState.shared.set(edit)
        player.applySongEditSpeed(edit.speed)
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = edits
        let url = fileURL
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Shared state read on the audio thread

final class SongEditDSPState: @unchecked Sendable {
    static let shared = SongEditDSPState()

    struct Snapshot {
        var bassDB: Double = 0
        var reverb: Double = 0
        var room: Double = 0.7
        var generation: UInt64 = 0
    }

    private var lock = os_unfair_lock_s()
    private var value = Snapshot()
    private var _wantsTap = false

    func set(_ edit: SongEdit) {
        os_unfair_lock_lock(&lock)
        if value.bassDB != edit.bassDB || value.reverb != edit.reverb || value.room != edit.room {
            value.bassDB = edit.bassDB
            value.reverb = edit.reverb
            value.room = edit.room
            value.generation &+= 1
        }
        os_unfair_lock_unlock(&lock)
    }

    func snapshot() -> Snapshot {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return value
    }

    /// True while any saved song uses bass or reverb, so new player items
    /// get the effect stage up front and an edited song never starts dry.
    var wantsTap: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _wantsTap
    }

    func setWantsTap(_ wants: Bool) {
        os_unfair_lock_lock(&lock)
        _wantsTap = wants
        os_unfair_lock_unlock(&lock)
    }
}

// MARK: - DSP

/// Bass shelf and reverb on 32-bit float PCM inside the player's audio tap.
/// With no bass and no reverb it returns without touching the samples.
final class SongEditDSP {
    private var sampleRate: Double = 44_100
    private var generation: UInt64 = .max

    // Bass: RBJ low shelf, 100 Hz, slope 1. Double state keeps low-frequency
    // precision. Headroom is taken before the shelf so loud masters don't clip.
    private var bassActive = false
    private var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    private var headroom: Float = 1
    private var bx1 = [Double](repeating: 0, count: 2)
    private var bx2 = [Double](repeating: 0, count: 2)
    private var by1 = [Double](repeating: 0, count: 2)
    private var by2 = [Double](repeating: 0, count: 2)

    // Reverb: Freeverb (Jezar's public-domain design), 8 combs and 4 allpasses
    // per side, tunings scaled to the sample rate.
    private var reverbActive = false
    private var wet: Float = 0
    private var dry: Float = 1
    private var currentWet: Float = 0
    private var currentDry: Float = 1
    private var feedback: Float = 0.84
    private let damp: Float = 0.2
    private var combs: [[Float]] = []
    private var combIndex: [Int] = []
    private var combStore: [Float] = []
    private var allpasses: [[Float]] = []
    private var allpassIndex: [Int] = []
    private var reverbTail = 0

    private static let combTuning = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
    private static let allpassTuning = [556, 441, 341, 225]
    private static let stereoSpread = 23

    func prepare(sampleRate: Double) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 44_100
        let scale = self.sampleRate / 44_100
        combs = []
        for side in 0..<2 {
            for tuning in Self.combTuning {
                let length = max(1, Int(Double(tuning + side * Self.stereoSpread) * scale))
                combs.append([Float](repeating: 0, count: length))
            }
        }
        combIndex = [Int](repeating: 0, count: combs.count)
        combStore = [Float](repeating: 0, count: combs.count)
        allpasses = []
        for side in 0..<2 {
            for tuning in Self.allpassTuning {
                let length = max(1, Int(Double(tuning + side * Self.stereoSpread) * scale))
                allpasses.append([Float](repeating: 0, count: length))
            }
        }
        allpassIndex = [Int](repeating: 0, count: allpasses.count)
        generation = .max
        reset()
    }

    func reset() {
        for i in 0..<2 { bx1[i] = 0; bx2[i] = 0; by1[i] = 0; by2[i] = 0 }
        for i in combs.indices {
            for j in combs[i].indices { combs[i][j] = 0 }
            combStore[i] = 0
            combIndex[i] = 0
        }
        for i in allpasses.indices {
            for j in allpasses[i].indices { allpasses[i][j] = 0 }
            allpassIndex[i] = 0
        }
        reverbTail = 0
    }

    private func configure(_ settings: SongEditDSPState.Snapshot) {
        generation = settings.generation

        bassActive = settings.bassDB >= 0.05
        if bassActive {
            let gain = settings.bassDB
            let a = pow(10, gain / 40)
            let w0 = 2 * Double.pi * 100 / sampleRate
            let cosw = cos(w0)
            let sinw = sin(w0)
            let slope = 1.0
            let alpha = sinw / 2 * sqrt((a + 1 / a) * (1 / slope - 1) + 2)
            let sqrtA2alpha = 2 * sqrt(a) * alpha
            let n0 = a * ((a + 1) - (a - 1) * cosw + sqrtA2alpha)
            let n1 = 2 * a * ((a - 1) - (a + 1) * cosw)
            let n2 = a * ((a + 1) - (a - 1) * cosw - sqrtA2alpha)
            let d0 = (a + 1) + (a - 1) * cosw + sqrtA2alpha
            let d1 = -2 * ((a - 1) + (a + 1) * cosw)
            let d2 = (a + 1) + (a - 1) * cosw - sqrtA2alpha
            b0 = n0 / d0; b1 = n1 / d0; b2 = n2 / d0
            a1 = d1 / d0; a2 = d2 / d0
            // Most of the boost lands below 100 Hz; take back 60% of it.
            headroom = Float(pow(10, -gain * 0.6 / 20))
        } else {
            headroom = 1
        }

        let mix = Float(settings.reverb)
        let wasActive = reverbActive
        reverbActive = mix >= 0.005
        wet = mix * 1.1
        dry = 1 - 0.45 * mix
        feedback = Float(0.7 + 0.28 * settings.room)
        if reverbActive && !wasActive {
            currentWet = 0
            currentDry = 1
        }
    }

    /// `left`/`right` may be the same pointer for mono.
    func process(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        stride: Int,
        frames: Int
    ) {
        let settings = SongEditDSPState.shared.snapshot()
        if settings.generation != generation { configure(settings) }

        // Let the tail ring out after reverb is switched off.
        let reverbRunning = reverbActive || reverbTail > 0
        guard bassActive || reverbRunning, frames > 0, !combs.isEmpty else { return }
        let isMono = left == right

        if bassActive {
            for frame in 0..<frames {
                let index = frame * stride
                let xl = Double(left[index] * headroom)
                let yl = b0 * xl + b1 * bx1[0] + b2 * bx2[0] - a1 * by1[0] - a2 * by2[0]
                bx2[0] = bx1[0]; bx1[0] = xl; by2[0] = by1[0]; by1[0] = yl
                left[index] = Float(yl)
                if !isMono {
                    let xr = Double(right[index] * headroom)
                    let yr = b0 * xr + b1 * bx1[1] + b2 * bx2[1] - a1 * by1[1] - a2 * by2[1]
                    bx2[1] = bx1[1]; bx1[1] = xr; by2[1] = by1[1]; by1[1] = yr
                    right[index] = Float(yr)
                }
            }
        }

        if reverbRunning {
            let targetWet: Float = reverbActive ? wet : 0
            let targetDry: Float = reverbActive ? dry : 1
            // Ramp the mix across the buffer so slider moves don't click.
            let wetStep = (targetWet - currentWet) / Float(frames)
            let dryStep = (targetDry - currentDry) / Float(frames)
            let combCount = Self.combTuning.count
            let allpassCount = Self.allpassTuning.count
            let fb = feedback
            let damp1 = damp
            let damp2 = 1 - damp

            for frame in 0..<frames {
                let index = frame * stride
                let inL = left[index]
                let inR = isMono ? inL : right[index]
                let input = (inL + inR) * 0.015

                var outL: Float = 0
                var outR: Float = 0
                for c in 0..<combCount {
                    outL += comb(c, input: input, feedback: fb, damp1: damp1, damp2: damp2)
                    outR += comb(c + combCount, input: input, feedback: fb, damp1: damp1, damp2: damp2)
                }
                for a in 0..<allpassCount {
                    outL = allpass(a, input: outL)
                    outR = allpass(a + allpassCount, input: outR)
                }

                currentWet += wetStep
                currentDry += dryStep
                let l = inL * currentDry + outL * currentWet
                let r = inR * currentDry + outR * currentWet
                if isMono {
                    left[index] = (l + r) * 0.5
                } else {
                    left[index] = l
                    right[index] = r
                }
            }
            currentWet = targetWet
            currentDry = targetDry
            if reverbActive {
                reverbTail = Int(sampleRate * 4)
            } else {
                reverbTail = max(0, reverbTail - frames)
            }
        }

        if bassActive || reverbRunning {
            softLimit(left, stride: stride, frames: frames)
            if !isMono { softLimit(right, stride: stride, frames: frames) }
        }
    }

    @inline(__always)
    private func comb(_ i: Int, input: Float, feedback: Float, damp1: Float, damp2: Float) -> Float {
        let idx = combIndex[i]
        let output = combs[i][idx]
        combStore[i] = output * damp2 + combStore[i] * damp1
        combs[i][idx] = input + combStore[i] * feedback
        let next = idx + 1
        combIndex[i] = next >= combs[i].count ? 0 : next
        return output
    }

    @inline(__always)
    private func allpass(_ i: Int, input: Float) -> Float {
        let idx = allpassIndex[i]
        let buffered = allpasses[i][idx]
        let output = buffered - input
        allpasses[i][idx] = input + buffered * 0.5
        let next = idx + 1
        allpassIndex[i] = next >= allpasses[i].count ? 0 : next
        return output
    }

    /// Transparent below 0.9 full scale, then a smooth knee up to 1.0.
    private func softLimit(_ samples: UnsafeMutablePointer<Float>, stride: Int, frames: Int) {
        for frame in 0..<frames {
            let index = frame * stride
            let x = samples[index]
            let magnitude = abs(x)
            guard magnitude > 0.9 else { continue }
            let limited = 0.9 + 0.1 * tanh((magnitude - 0.9) / 0.1)
            samples[index] = x < 0 ? -limited : limited
        }
    }
}
