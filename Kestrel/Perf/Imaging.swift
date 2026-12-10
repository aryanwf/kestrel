import CoreImage

enum Imaging {
    /// One Core Image context for every crop and downscale (one set of GPU resources instead of four).
    /// Frames are never rendered per frame: only crops that are kept, scene frames on request and lock references.
    static let context = CIContext(options: [.cacheIntermediates: false])
}
