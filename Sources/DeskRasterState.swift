import Foundation

/// The displayed bitmap and the request currently allowed to replace it.
struct DeskRasterState {
    private(set) var raster: DeskRaster?
    private(set) var key: DeskRenderKey?
    private(set) var failed = false
    var failureMessage: String? { failed ? "描画できません" : nil }

    func displayedRaster(for request: DeskRenderKey?) -> DeskRaster? {
        guard let request, request.tabID == key?.tabID else { return nil }
        return raster
    }
    mutating func begin(_ next: DeskRenderKey?) {
        if next == nil || next?.tabID != key?.tabID { raster = nil }
        key = next
        failed = false
    }

    mutating func complete(_ next: DeskRaster?, for request: DeskRenderKey) {
        guard key == request else { return }
        raster = next
        failed = next == nil
    }

    mutating func disappear(zoom: Bool) {
        guard zoom else { return }
        self = Self()
    }
}

/// A requested revision can differ from the revision returned by capture.
/// Keep the displayed key while the next request runs or fails.
struct DeskCapturedState {
    var requested: DeskImageKey?
    var displayed: DeskImageKey?
    var failed = false
    var requestSerial = 0
    var displayedSerial = 0
    var finishedSerial = 0
    var retryCount = 0
}
