import Foundation

/// Every camera control and capture that has a short animated explanation.
enum Explainer: String, CaseIterable, Identifiable, Sendable {
    case vfxLock, shutter, iso, whiteBalance, focus, aperture, frameRate, logAndLooks
    case bothCameras, stabilization, tracking, hdri, scan3D, previz, cleanPlate, lensCalibration
    case cameraInUse, heat, lighterSetup

    var id: String { rawValue }

    var title: String {
        switch self {
        case .vfxLock: "Lock for VFX"
        case .shutter: "Shutter"
        case .iso: "ISO"
        case .whiteBalance: "White Balance"
        case .focus: "Focus"
        case .aperture: "Aperture"
        case .frameRate: "Frame Rate"
        case .logAndLooks: "Log and Looks"
        case .bothCameras: "Both Cameras"
        case .stabilization: "Stabilization"
        case .tracking: "Tracking"
        case .hdri: "HDRI"
        case .scan3D: "3D Scan"
        case .previz: "Previz"
        case .cleanPlate: "Clean Plate"
        case .lensCalibration: "Lens Calibration"
        case .cameraInUse: "Camera in Use"
        case .heat: "Heat"
        case .lighterSetup: "Lighter Setup"
        }
    }

    var caption: String {
        switch self {
        case .vfxLock: "Holds brightness, focus and color steady for the whole take."
        case .shutter: "The wider the shutter angle, the more movement blurs."
        case .iso: "Higher numbers brighten a dark scene, but add grain."
        case .whiteBalance: "Match it to the light you’re in, so white looks white."
        case .focus: "Sets the distance that looks sharp. Turn on Focus Peaking to outline it."
        case .aperture: "A wider opening lets in more light and blurs the background."
        case .frameRate: "Pictures per second: 24 for a film look, 60 for slow motion."
        case .logAndLooks: "The file stays flat to keep detail. A look only changes the screen."
        case .bothCameras: "Films front and back together, with depth where your phone has it."
        case .stabilization: "Smooths shaky hands by cropping in. Leave it off for 3D tracking."
        case .tracking: "Records your phone’s path, so 3D objects you add stay in place."
        case .hdri: "Captures the light all around, so 3D objects you add match the room."
        case .scan3D: "Models the room and its light, so 3D objects can land and cast shadows."
        case .previz: "Pins markers to the floor to plan shots and measure distances."
        case .cleanPlate: "The same shot with nobody in it, for erasing people or things later."
        case .lensCalibration: "Measures how your lens bends straight lines, so 3D fits the picture."
        case .cameraInUse: "One app at a time gets the camera. It comes back when the other app lets\u{00A0}go."
        case .heat: "A hot iPhone turns things off to cool down, then brings them back."
        case .lighterSetup: "When the chosen setup won’t run, Witness films with a lighter one."
        }
    }
}