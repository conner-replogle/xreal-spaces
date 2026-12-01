import AppKit
import Metal
import simd
import XrealSpacesCore

/// An open window offered by the "Add Window" picker.
struct PickerWindow: Equatable {
    var windowID: CGWindowID
    var pid: pid_t
    var binding: WindowBinding
    var size: CGSize
}

/// The arrange layer's glass panels, visionOS style: a toolbar floating below where you looked when you
/// entered (Add Window, Add Screen, Template, Recenter) and, when asked for, a window picker above it.
/// Panels are painted with AppKit (system font, SF Symbols) into premultiplied BGRA textures and drawn as
/// flat quads facing the viewer; re-painted only when their content or hover changes.
@MainActor
final class ArrangeUI {
    enum Element: Equatable { case button(Int), row(Int), panel }
    enum Action { case addWindow(PickerWindow), addScreen, nextTemplate, recenter }

    private let device: MTLDevice
    var onAction: ((Action) -> Void)?
    /// Supplies the open windows when the picker opens.
    var listWindows: () -> [PickerWindow] = { [] }
    var templateName = "3×3 Grid"

    private(set) var hover: Element?
    private var anchor = (yaw: 0.0, pitch: -18.0)
    private var pickerOpen = false
    private var windows: [PickerWindow] = []

    private var toolbarTex: (key: String, tex: MTLTexture, aspect: Double)?
    private var pickerTex: (key: String, tex: MTLTexture, aspect: Double)?
    private(set) lazy var closeIcon: MTLTexture? = paint(size: CGSize(width: 96, height: 96)) { ctx, r in
        NSColor(white: 0.18, alpha: 0.92).setFill()
        NSBezierPath(ovalIn: r).fill()
        let p = NSBezierPath()
        p.lineWidth = 7
        p.lineCapStyle = .round
        let i = r.insetBy(dx: 33, dy: 33)
        p.move(to: CGPoint(x: i.minX, y: i.minY)); p.line(to: CGPoint(x: i.maxX, y: i.maxY))
        p.move(to: CGPoint(x: i.minX, y: i.maxY)); p.line(to: CGPoint(x: i.maxX, y: i.minY))
        NSColor(white: 0.95, alpha: 1).setStroke()
        p.stroke()
    }?.tex

    static let toolbarWidthDegrees = 30.0, pickerWidthDegrees = 26.0, distance = 1.15
    private let buttons: [(symbol: String, title: String)] = [
        ("macwindow.badge.plus", "Add Window"), ("plus.rectangle.on.rectangle", "Add Screen"),
        ("square.grid.3x3", "Template"), ("scope", "Recenter"),
    ]

    init(device: MTLDevice) { self.device = device }

    /// Shown below where the head points when the layer opens.
    func open(gaze: (yaw: Double, pitch: Double)) {
        anchor = (gaze.yaw, max(-50, gaze.pitch - 17))
        pickerOpen = false
        hover = nil
    }

    func close() { pickerOpen = false; hover = nil }

    /// Directions the toolbar (and picker, when open) cover: (centre yaw, pitch, half width, half height).
    var areas: [(yaw: Double, pitch: Double, hw: Double, hh: Double)] {
        var out = [(anchor.yaw, anchor.pitch, Self.toolbarWidthDegrees / 2, 4.0)]
        if pickerOpen {
            let p = pickerPlacement(aspect: 1.0)                  // generous: picker is at most square
            out.append((p.yaw, p.pitch, Self.pickerWidthDegrees / 2, Template.flatHeight(Self.pickerWidthDegrees, aspect: 1.0) / 2))
        }
        return out
    }

    // MARK: Geometry

    private func toolbarPlacement(aspect: Double) -> ScreenPlacement {
        ScreenPlacement(source: .mainDisplay, yaw: anchor.yaw, pitch: anchor.pitch, distance: Self.distance,
                        widthDegrees: Self.toolbarWidthDegrees, curvature: 0)
    }

    private func pickerPlacement(aspect: Double) -> ScreenPlacement {
        // Its bottom edge just above the toolbar.
        let h = Template.flatHeight(Self.pickerWidthDegrees, aspect: aspect)
        return ScreenPlacement(source: .mainDisplay, yaw: anchor.yaw, pitch: anchor.pitch + 3 + h / 2, distance: Self.distance,
                               widthDegrees: Self.pickerWidthDegrees, curvature: 0)
    }

    /// The panels to draw, painted for the current state.
    func panels() -> [ScenePanel] {
        var out: [ScenePanel] = []
        if let t = toolbar() { out.append(ScenePanel(placement: toolbarPlacement(aspect: t.aspect), aspect: t.aspect, texture: t.tex, radius: Float(t.aspect / 2))) }
        if pickerOpen, let p = picker() {
            out.append(ScenePanel(placement: pickerPlacement(aspect: p.aspect), aspect: p.aspect, texture: p.tex, radius: 0.045))
        }
        return out
    }

    /// The element under a view ray, if any (the picker and toolbar sit in front of everything).
    func hit(_ ray: SIMD3<Double>) -> Element? {
        if pickerOpen, let p = pickerTex, let h = pickerPlacement(aspect: p.aspect).project(ray, aspect: p.aspect),
           (0...1).contains(h.uv.x), (0...1).contains(h.uv.y) {
            let y = h.uv.y * pickerHeight
            let row = Int((y - Self.pickerHeader) / Self.rowHeight)
            return y > Self.pickerHeader && row >= 0 && row < windows.count ? .row(row) : .panel
        }
        if let t = toolbarTex, let h = toolbarPlacement(aspect: t.aspect).project(ray, aspect: t.aspect),
           (0...1).contains(h.uv.x), (0...1).contains(h.uv.y) {
            return .button(min(buttons.count - 1, Int(h.uv.x * Double(buttons.count))))
        }
        return nil
    }

    @discardableResult
    func setHover(_ e: Element?) -> Bool {
        guard e != hover else { return false }
        hover = e
        return true
    }

    /// A click on `e`.
    func press(_ e: Element) {
        switch e {
        case .button(0):
            pickerOpen.toggle()
            if pickerOpen { windows = Array(listWindows().prefix(9)) }
        case .button(1): pickerOpen = false; onAction?(.addScreen)
        case .button(2): onAction?(.nextTemplate)
        case .button(3): onAction?(.recenter)
        case .row(let i) where windows.indices.contains(i):
            let w = windows[i]
            pickerOpen = false
            onAction?(.addWindow(w))
        default: break
        }
    }

    // MARK: Painting

    private static let toolbarSize = CGSize(width: 1400, height: 150)
    private static let pickerHeader = 92.0, rowHeight = 76.0
    private var pickerHeight: Double { Self.pickerHeader + Double(max(windows.count, 1)) * Self.rowHeight + 18 }

    private func toolbar() -> (tex: MTLTexture, aspect: Double)? {
        let hovered: Int? = { if case .button(let i) = hover { return i }; return nil }()
        let key = "\(hovered ?? -1)|\(templateName)|\(pickerOpen)"
        if let t = toolbarTex, t.key == key { return (t.tex, t.aspect) }
        let size = Self.toolbarSize
        guard let r = paint(size: size, draw: { [buttons, templateName, pickerOpen] _, rect in
            Self.glass(rect, radius: rect.height / 2)
            let w = rect.width / CGFloat(buttons.count)
            for (i, b) in buttons.enumerated() {
                let cell = CGRect(x: CGFloat(i) * w, y: 0, width: w, height: rect.height).insetBy(dx: 10, dy: 14)
                if i == hovered || (i == 0 && pickerOpen) {
                    NSColor(white: 1, alpha: i == hovered ? 0.22 : 0.12).setFill()
                    NSBezierPath(roundedRect: cell, xRadius: cell.height / 2, yRadius: cell.height / 2).fill()
                }
                let title = i == 2 ? templateName : b.title
                Self.symbolAndText(b.symbol, title, in: cell)
            }
        }) else { return nil }
        toolbarTex = (key, r.tex, r.aspect)
        return (r.tex, r.aspect)
    }

    private func picker() -> (tex: MTLTexture, aspect: Double)? {
        let hovered: Int? = { if case .row(let i) = hover { return i }; return nil }()
        let key = "\(hovered ?? -1)|" + windows.map { "\($0.windowID)" }.joined(separator: ",")
        if let p = pickerTex, p.key == key { return (p.tex, p.aspect) }
        let size = CGSize(width: 1100, height: pickerHeight)
        guard let r = paint(size: size, draw: { [windows] _, rect in
            Self.glass(rect, radius: 50)
            // AppKit's y is up: the header is at the top.
            Self.text("Add a window to the space", size: 34, weight: .semibold, alpha: 0.95,
                      at: CGPoint(x: 44, y: rect.height - Self.pickerHeader + 24))
            if windows.isEmpty {
                Self.text("No other windows are open", size: 30, weight: .regular, alpha: 0.6,
                          at: CGPoint(x: 44, y: rect.height - Self.pickerHeader - Self.rowHeight + 22))
            }
            for (i, w) in windows.enumerated() {
                let top = rect.height - Self.pickerHeader - CGFloat(i) * Self.rowHeight
                let row = CGRect(x: 18, y: top - Self.rowHeight, width: rect.width - 36, height: Self.rowHeight).insetBy(dx: 0, dy: 4)
                if i == hovered {
                    NSColor(white: 1, alpha: 0.18).setFill()
                    NSBezierPath(roundedRect: row, xRadius: 22, yRadius: 22).fill()
                }
                if let icon = NSRunningApplication(processIdentifier: w.pid)?.icon {
                    icon.draw(in: CGRect(x: row.minX + 20, y: row.midY - 26, width: 52, height: 52))
                }
                let name = w.binding.appName
                let title = w.binding.title.isEmpty ? "" : "  —  " + w.binding.title
                let s = NSMutableAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: 30, weight: .semibold),
                                                                             .foregroundColor: NSColor(white: 1, alpha: 0.95)])
                s.append(NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 30, weight: .regular),
                                                                         .foregroundColor: NSColor(white: 1, alpha: 0.6)]))
                s.draw(with: CGRect(x: row.minX + 92, y: row.midY - 19, width: row.width - 120, height: 40),
                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
        }) else { return nil }
        pickerTex = (key, r.tex, r.aspect)
        return (r.tex, r.aspect)
    }

    /// visionOS-like glass: a dark translucent fill with a faint light rim.
    private static func glass(_ r: CGRect, radius: CGFloat) {
        let path = NSBezierPath(roundedRect: r.insetBy(dx: 1.5, dy: 1.5), xRadius: radius, yRadius: radius)
        NSColor(calibratedRed: 0.17, green: 0.17, blue: 0.19, alpha: 0.86).setFill()
        path.fill()
        path.lineWidth = 2.5
        NSColor(white: 1, alpha: 0.16).setStroke()
        path.stroke()
    }

    private static func symbolAndText(_ symbol: String, _ title: String, in cell: CGRect) {
        let font = NSFont.systemFont(ofSize: 32, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 1, alpha: 0.95)]
        let textSize = (title as NSString).size(withAttributes: attrs)
        let iconSize: CGFloat = 40, gap: CGFloat = 14
        let total = iconSize + gap + textSize.width
        var x = cell.midX - total / 2
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 34, weight: .medium).applying(.init(hierarchicalColor: .white))) {
            img.draw(in: CGRect(x: x, y: cell.midY - iconSize / 2, width: iconSize, height: iconSize))
        }
        x += iconSize + gap
        (title as NSString).draw(at: CGPoint(x: x, y: cell.midY - textSize.height / 2), withAttributes: attrs)
    }

    private static func text(_ s: String, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat, at p: CGPoint) {
        (s as NSString).draw(at: p, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                                     .foregroundColor: NSColor(white: 1, alpha: alpha)])
    }

    /// Paints with AppKit into a premultiplied BGRA texture (height / width aspect returned).
    private func paint(size: CGSize, draw: (CGContext, CGRect) -> Void) -> (tex: MTLTexture, aspect: Double)? {
        let w = Int(size.width), h = Int(size.height)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        let rect = CGRect(origin: .zero, size: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        draw(ctx, rect)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = ctx.data else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: d) else { return nil }
        // CGContext rows run top to bottom in memory, as Metal's do.
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
        return (tex, Double(h) / Double(w))
    }
}
