// SPDX-License-Identifier: AGPL-3.0-only
// The volume-channel mapping was contributed by XiAn-JackMa in 飞Car #103.
import AVFoundation
import MediaPlayer
import UIKit

@MainActor
final class HandlebarBluetoothControl {
    enum Mapping: Int, CaseIterable {
        case navigation = 0
        case siriHome = 2
        case custom = 3

        var title: String {
            switch self {
            case .navigation: CWL("经典")
            case .siriHome: CWL("Siri＋主页")
            case .custom: CWL("自定义")
            }
        }
    }

    enum Gesture: String, CaseIterable {
        case up, down, doubleUp, doubleDown

        var title: String {
            switch self {
            case .up: CWL("音量＋")
            case .down: CWL("音量－")
            case .doubleUp: CWL("双击音量＋")
            case .doubleDown: CWL("双击音量－")
            }
        }
    }

    struct Actions: Equatable {
        var values: [Gesture: CarPlayControl]
        static let navigation = Self(values: [.up: .knobPrevious, .down: .knobNext, .doubleUp: .select, .doubleDown: .back])
        static let siriHome = Self(values: [.up: .siri, .down: .home])
        static let confirmBack = Self(values: [.up: .select, .down: .back])
    }

    var onControl: ((CarPlayControl) -> Void)?
    var onLog: ((String) -> Void)?

    private struct VolumeWrite {
        let id = UUID()
        let from: Float
        let target: Float

        func matches(from old: Float, to new: Float) -> Bool {
            (target > from) == (new > old) && abs(new - target) < 0.022
        }
    }

    private let audio = AVAudioSession.sharedInstance()
    private var routeID: String?
    private var observationID = UUID()
    private var volumeView: MPVolumeView?
    private var anchor: Float?
    private var volumeWrite: VolumeWrite?
    private let boundaryStep: Float = 0.125
    private var volumeObservation: NSKeyValueObservation?
    private var siriProbe: Timer?
    private var siriProbeDeadline: TimeInterval = 0
    private var lastVolumeSample: Float?
    private var lastAudioState: String?
    private var actions: Actions = .navigation
    private var pendingVolumeTap: (id: UUID, up: Bool, work: DispatchWorkItem)?

    func update(volume: Bool, actions: Actions, restoreVolume: Bool, host: UIView) {
        if self.actions != actions {
            pendingVolumeTap?.work.cancel()
            pendingVolumeTap = nil
            self.actions = actions
        }
        guard volume else { stop(); return }
        let outputs = audio.currentRoute.outputs
        let route = outputs.first { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP }
        if route == nil, siriProbe != nil {
            clearVolumeRestore()
            logSiriAudioState()
            return
        }
        if routeID != route?.uid {
            if siriProbe != nil {
                clearVolumeRestore()
                pendingVolumeTap?.work.cancel()
                pendingVolumeTap = nil
                lastVolumeSample = audio.outputVolume
            } else {
                stop()
            }
            routeID = route?.uid
        }
        guard routeID != nil else { return }

        if volumeObservation == nil {
            let observationID = UUID()
            self.observationID = observationID
            volumeObservation = audio.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
                guard let old = change.oldValue, let new = change.newValue, abs(new - old) > 0.004 else { return }
                DispatchQueue.main.async {
                    guard let self, self.observationID == observationID,
                          self.hasCurrentRoute || self.siriProbe != nil else { return }
                    if self.siriProbe != nil {
                        // Polling and KVO can report the same change. Sample the live value once.
                        self.logSiriAudioState()
                        self.sampleSiriVolume(source: "KVO")
                    } else {
                        self.volumeChanged(from: old, to: new)
                    }
                }
            }
        }
        guard restoreVolume else {
            clearVolumeRestore()
            return
        }
        if volumeView == nil {
            let view = MPVolumeView(frame: CGRect(x: -300, y: -300, width: 120, height: 30))
            view.showsRouteButton = false
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
            host.addSubview(view)
            volumeView = view
        }
        if anchor == nil {
            let current = audio.outputVolume
            anchor = interiorVolume(current)
            if let anchor, anchor != current { restore(to: anchor) }
        }
    }

    /// Retain the already-enabled Bluetooth listener through Siri's temporary audio changes.
    func siriRequested() {
        guard volumeObservation != nil, hasCurrentRoute else { return }
        siriProbeDeadline = ProcessInfo.processInfo.systemUptime + 15
        lastVolumeSample = audio.outputVolume
        lastAudioState = nil
        logSiriAudioState()
        guard siriProbe == nil else { return }
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.pollSiriVolume()
        }
        siriProbe = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func pollSiriVolume() {
        guard ProcessInfo.processInfo.systemUptime < siriProbeDeadline else {
            endSiriProbe()
            if !hasCurrentRoute { stop() }
            return
        }
        logSiriAudioState()
        sampleSiriVolume(source: "采样")
    }

    private func endSiriProbe() {
        siriProbe?.invalidate()
        siriProbe = nil
        lastAudioState = nil
        lastVolumeSample = nil
    }

    private func logSiriAudioState() {
        let route = audio.currentRoute
        let output = route.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        let input = route.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        let state = "输出=\(output) 输入=\(input) 类别=\(audio.category.rawValue) 模式=\(audio.mode.rawValue)"
        guard state != lastAudioState else { return }
        lastAudioState = state
        let volume = audio.outputVolume
        lastVolumeSample = volume
        onLog?("Siri 车把音频：\(state)，音量 \(volumePercent(volume))%")
    }

    private func sampleSiriVolume(source: String) {
        let current = audio.outputVolume
        guard let old = lastVolumeSample else { lastVolumeSample = current; return }
        guard abs(current - old) > 0.004 else { return }
        lastVolumeSample = current
        // On the transient route, don't rewrite Siri's volume or dispatch unrelated controls.
        if !hasCurrentRoute {
            onLog?("Siri 车把音量变化（\(source)）：\(volumePercent(old))% → \(volumePercent(current))%，临时路由")
            let control = actions.values[current > old ? .up : .down]
            if control == .home || control == .back, let control { onControl?(control) }
            return
        }
        if volumeWrite?.matches(from: old, to: current) != true {
            onLog?("Siri 车把音量变化（\(source)）：\(volumePercent(old))% → \(volumePercent(current))%")
        }
        volumeChanged(from: old, to: current)
    }

    private func volumePercent(_ value: Float) -> Int {
        Int((100 * value).rounded())
    }

    func stop() {
        endSiriProbe()
        routeID = nil
        observationID = UUID()
        clearVolumeRestore()
        volumeObservation?.invalidate()
        volumeObservation = nil
        pendingVolumeTap?.work.cancel()
        pendingVolumeTap = nil
    }

    private var hasCurrentRoute: Bool {
        guard let routeID else { return false }
        return audio.currentRoute.outputs.contains { $0.uid == routeID }
    }

    private func clearVolumeRestore() {
        anchor = nil
        volumeWrite = nil
        volumeView?.removeFromSuperview()
        volumeView = nil
    }

    private func interiorVolume(_ value: Float) -> Float {
        if value <= 0.004 { return boundaryStep }
        if value >= 0.996 { return 1 - boundaryStep }
        return value
    }

    private func volumeChanged(from old: Float, to new: Float) {
        if let write = volumeWrite, write.matches(from: old, to: new) {
            anchor = new
            volumeWrite = nil
            return
        }
        if let anchor { restore(to: anchor) }
        handleVolumeTap(up: new > old)
    }

    private func restore(to target: Float) {
        let current = audio.outputVolume
        guard abs(current - target) > 0.004 else { return }
        let write = VolumeWrite(from: current, target: target)
        volumeWrite = write
        if !tds_set_system_volume(target) {
            writeThroughVolumeView(target)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self, self.hasCurrentRoute, self.volumeWrite?.id == write.id else { return }
            if abs(self.audio.outputVolume - target) >= 0.022 {
                self.writeThroughVolumeView(target)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self] in
                guard let self, self.volumeWrite?.id == write.id else { return }
                self.volumeWrite = nil
                if abs(self.audio.outputVolume - target) >= 0.022 {
                    self.onLog?("车把音量键：系统未应用音量拨回")
                }
            }
        }
    }

    private func writeThroughVolumeView(_ target: Float) {
        guard let volumeView, let slider = findSlider(in: volumeView) else { return }
        slider.setValue(target, animated: false)
        slider.sendActions(for: .touchUpInside)
    }

    private func findSlider(in view: UIView) -> UISlider? {
        (view as? UISlider) ?? view.subviews.lazy.compactMap { self.findSlider(in: $0) }.first
    }

    private func handleVolumeTap(up: Bool) {
        let single = actions.values[up ? .up : .down]
        let double = actions.values[up ? .doubleUp : .doubleDown]
        if let previous = pendingVolumeTap {
            previous.work.cancel()
            pendingVolumeTap = nil
            if previous.up == up, let double {
                onControl?(double)
                return
            }
            if let previousSingle = actions.values[previous.up ? .up : .down] { onControl?(previousSingle) }
        }
        guard double != nil else {
            if let single { onControl?(single) }
            return
        }
        let id = UUID()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pendingVolumeTap?.id == id else { return }
            self.pendingVolumeTap = nil
            if self.hasCurrentRoute, let single { self.onControl?(single) }
        }
        pendingVolumeTap = (id, up, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }
}
