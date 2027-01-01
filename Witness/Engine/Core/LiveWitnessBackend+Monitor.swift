import Foundation
import os

extension LiveWitnessBackend {
    /// Warm the cache for the current feed, or the simulated camera before the first frame.
    var monitorSpace: ColorDescriptor.Space {
        if let frame = store.frameHub.latestPrimary() { return frame.color.space }
        switch store.activeCamera.colour {
        case .normal: return .rec709
        case .hlg: return .hlgBT2020
        case .log: return .appleLog
        case .log2: return .appleLog2
        }
    }
}

extension LiveFrameHub {
    // The hub carries one cube, but the primary and secondary renderers can see different
    // encodings. Keep the source per hub, independent of a user-controlled .cube TITLE.
    private struct Selection: Sendable {
        weak var hub: LiveFrameHub?
        let look: BuiltInLook
    }
    private static let selections = OSAllocatedUnfairLock(initialState: [Selection]())

    func setMonitorLUT(_ lut: CubeLUT?, source: LUTLibrary.Source = .missing) {
        Self.selections.withLock { selections in
            selections.removeAll { $0.hub == nil || $0.hub === self }
            if case .builtIn(let look) = source {
                selections.append(Selection(hub: self, look: look))
            }
            setLUT(lut)
        }
    }

    /// Called on the render queue only when the selection or the frame encoding changes.
    func monitorLUT(for space: ColorDescriptor.Space) -> CubeLUT? {
        let (look, lut) = Self.selections.withLock { selections in
            (selections.first { $0.hub === self }?.look, currentLUT().0)
        }
        return look?.cube(for: space) ?? lut
    }
}

extension Setup.Screen {
    func monitorLook(lutTitle: String? = nil) -> [String: Any] {
        if look == .customLUT {
            switch LUTLibrary.resolve(filename: customLUT) {
            case .builtIn(let builtIn):
                return ["kind": "builtin", "id": builtIn.id, "name": builtIn.name, "baked": false]
            case .imported(let file):
                if let lutTitle {
                    return ["kind": "custom", "file": file, "name": lutTitle, "baked": false]
                }
            case .missing: break
            }
        }
        let shader: PreviewLook = look == .customLUT ? .rec709 : look
        return ["kind": "shader", "id": shader.rawValue, "name": shader.label, "baked": false]
    }
}
