import Foundation

/// Every sentence the liveview control surface shows a photographer —
/// popover titles and notes, capability verdicts, tooltips, menu titles.
/// Kept in one table so a unit test can refuse opcodes, hex codes and
/// lab-notebook language before they reach the screen. Log lines and the
/// log column's own tooltips are not user copy and do not live here.
public enum UserCopy {
    public static let shutterStepTitle = "SHUTTER — step control"
    public static let shutterStepNote = "Over Wi-Fi this camera changes the shutter only in steps; each press moves one step. An A after the value means the camera is choosing the shutter itself — steps still apply."
    public static let apertureStepTitle = "APERTURE — step or set"
    public static let apertureStepNote = "Aperture can be changed from here only while the camera is offering it. With the aperture ring at A the camera meters it itself and overrides both steps and direct values."
    public static let evStepTitle = "EXPOSURE COMP — step control"
    public static let evStepNote = "A direct value is accepted and then restored by the camera about a second later, even with the dial at C. Stepping is the change that holds."
    public static let noteSharpnessRefused = "This camera refuses sharpness changes over Wi-Fi at every value. Set it on the camera."
    public static let noteLiveviewZoom = "The camera does not offer liveview zoom over Wi-Fi. Use the app's 2.5× crop instead."
    public static let noteNotOffered = "The camera is not offering this control right now: a change is accepted and then dropped. It may appear after a mode change — use Refresh capabilities."
    public static let noteReadOnly = "The camera reports this as read-only right now."
    public static let noteSingleValue = "The camera offers exactly one value right now, so there is nothing to change."
    public static let noteExposureProgramSuffix = " (the camera decides this from its aperture ring and shutter dial, not from here)"
    public static let helpAELock = "AE lock — hold the exposure; press again to release"
    public static let helpAFLock = "AF lock — hold focus; press again to release"
    public static let helpMovie = "Start / stop movie recording (⌘R)"
    public static let helpUnverifiedBadge = "Sent, but the camera did not confirm it"
    public static let bulbSectionTitle = "Bulb exposure (shutter dial at B)"
    public static let noteExposureAperture = "The camera is offering aperture right now; exposure compensation is not available in this state."
    public static let noteExposureEV = "The camera is metering aperture itself and offering exposure compensation instead; aperture changes are dropped until that changes."
    public static let noteExposureUnknown = "The camera is in an exposure state this app has not seen before."

    public static let all: [String] = [
        shutterStepTitle, shutterStepNote, apertureStepTitle, apertureStepNote, evStepTitle, evStepNote,
        noteSharpnessRefused, noteLiveviewZoom, noteNotOffered, noteReadOnly, noteSingleValue,
        noteExposureProgramSuffix, noteExposureAperture, noteExposureEV, noteExposureUnknown, helpAELock, helpAFLock, helpMovie, helpUnverifiedBadge, bulbSectionTitle,
    ]
}
