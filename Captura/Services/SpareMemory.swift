import CoreImage
import Foundation

/// What was needed for a picture of the whole screen stays with the app when
/// the picture is gone: macOS only takes it back when it runs out of memory.
/// Captura is open for weeks and busy for seconds, so it gives it back itself.
enum SpareMemory {
    /// One for the whole app: each has its own store of pictures and programs
    /// for the graphics chip. Nothing is made twice from the same picture, so
    /// it keeps no steps in between.
    static let coreImage = CIContext(options: [.cacheIntermediates: false, .name: "Captura"])

    private static let queue = DispatchQueue(label: "dev.arthurmachado.Captura.memory", qos: .utility)
    private static var next: DispatchWorkItem?

    /// Call it when something large has closed. Waits a moment, because the
    /// last pictures of a window go after the window, and people often take
    /// the next screenshot right away.
    @MainActor
    static func giveBackSoon(after seconds: Double = 2) {
        next?.cancel()
        let work = DispatchWorkItem { giveBack() }
        next = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    static func giveBack() {
        coreImage.clearCaches()
        // Everything that is free in every zone. Takes a few milliseconds, and
        // not on the main thread.
        malloc_zone_pressure_relief(nil, 0)
    }
}
