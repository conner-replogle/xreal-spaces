import AppKit
import Metal

/// The Mac's current pointer (arrow, text beam, hand, …) as a texture, so it can be drawn in the space
/// directly instead of coming through the captures (no capture delay, no flicker between items).
@MainActor
final class PointerImage {
    private let device: MTLDevice
    private var key = ""
    private var lastCheck = 0.0
    private(set) var texture: MTLTexture?
    /// Size and hot spot in points (the hot spot from the top-left).
    private(set) var size = CGSize(width: 17, height: 23)
    private(set) var hotSpot = CGPoint(x: 4, y: 4)

    init(device: MTLDevice) { self.device = device }

    /// Picks up shape changes (checked at most every 0.1 s).
    func refresh() {
        let now = CACurrentMediaTime()
        guard texture == nil || now - lastCheck > 0.1 else { return }
        lastCheck = now
        let cursor = NSCursor.currentSystem ?? NSCursor.arrow
        let img = cursor.image
        let k = "\(img.size.width)x\(img.size.height)@\(cursor.hotSpot.x),\(cursor.hotSpot.y)"
        guard k != key || texture == nil else { return }
        key = k
        size = img.size
        hotSpot = cursor.hotSpot
        texture = Self.paint(img, device: device, scale: 3)
    }

    /// Rasterised into a premultiplied BGRA texture (rows top to bottom).
    private static func paint(_ img: NSImage, device: MTLDevice, scale: CGFloat) -> MTLTexture? {
        let w = max(1, Int(img.size.width * scale)), h = max(1, Int(img.size.height * scale))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        img.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = ctx.data else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: d) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
        return tex
    }
}
