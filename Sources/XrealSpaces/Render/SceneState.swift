import Metal
import simd
import XrealSpacesCore

/// One screen to draw: where it is, which captured texture it shows, and how visible it is.
struct SceneScreen {
    var placement: ScreenPlacement
    /// Index into the renderer's `ScreenSource` (capture order).
    var textureIndex: Int
    /// 0 = invisible (see-through on the glasses), 1 = fully shown.
    var alpha: Float = 1
    /// Content aspect (height / width) to use until the live capture reports its own.
    var aspect: Double = 9.0 / 16
}

/// A piece of chrome drawn from a distance field on a flat quad facing the viewer.
struct SceneChrome {
    enum Shape { case fill(radius: Float), outline(radius: Float), cornerArc(side: Int) }
    var placement: ScreenPlacement
    /// Height / width of the quad.
    var aspect: Double
    var shape: Shape
    var color: SIMD4<Float>
}

/// A UI panel (glass toolbar, window list) drawn from a premultiplied BGRA texture.
struct ScenePanel {
    var placement: ScreenPlacement
    var aspect: Double
    var texture: MTLTexture
    /// Corner radius as a fraction of the width.
    var radius: Float
}

/// Everything the renderer draws in one frame (built on the main thread, read on the render thread).
struct SceneState {
    var screens: [SceneScreen] = []
    /// Arrange layer: slot ghosts and item chrome (behind the panels), panels, and the pointer dot (on top).
    var chrome: [SceneChrome] = []
    var panels: [ScenePanel] = []
    var pointerDot: SceneChrome?
    /// The Mac pointer, drawn by us on the item it is over (captures leave it out).
    var macPointer: ScenePanel?
    var showHandles = false
    var hover: SpaceHit = .none
    var dragging = false
    /// The space pointer's direction (degrees, yaw right +, pitch up +), when it is outside the screens.
    var cursor: (yaw: Double, pitch: Double)?
    /// World-locked reference grid (preview / simulator only — never on the glasses).
    var roomGrid = false
    /// Head pose to use instead of the tracker (preview window, simulator playback).
    var headOverride: simd_quatd?
    /// Rotation applied to everything that is anchored by our tracking (simulator: where the glasses
    /// actually put the image, i.e. true head × rendered head⁻¹).
    var anchorRotation = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    /// Viewer camera override (overview): view matrix and vertical field of view in degrees.
    var cameraView: simd_float4x4?
    var cameraFOV: Double = 60
    /// Draw the glasses' field of view from this head pose (overview camera).
    var headMarker: simd_quatd?
}
