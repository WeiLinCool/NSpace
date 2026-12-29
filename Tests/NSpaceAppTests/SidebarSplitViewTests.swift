import AppKit
import Testing
@testable import NSpaceApp

@MainActor
@Test func sidebarDividerDisappearsWhenCollapsed() throws {
    _ = NSApplication.shared
    let frame = NSRect(x: 0, y: 0, width: 2056, height: 1289)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let split = SidebarSplitView(frame: frame)
    split.isVertical = true
    split.dividerStyle = .thin
    let sidebar = NSVisualEffectView()
    sidebar.material = .sidebar
    let content = NSView()
    split.addArrangedSubview(sidebar)
    split.addArrangedSubview(content)
    window.contentView = split

    // 仅检查 frame 无法发现 AppKit 留在原位的分隔线图层。用透明内容区采样实际合成结果。
    func render(_ width: CGFloat) throws -> NSBitmapImageRep {
        split.layoutColumns(savedSidebarWidth: width)
        split.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 330, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: image)).cgContext
        context.clear(CGRect(x: 0, y: 0, width: 330, height: 16))
        let layer = try #require(split.layer)
        layer.render(in: context)
        return image
    }

    for width in [200, 160, 320] {
        split.isSidebarCollapsed = false
        let expanded = try render(CGFloat(width))
        #expect(sidebar.frame.width == CGFloat(width))
        #expect(content.frame.minX == sidebar.frame.maxX + split.dividerThickness)
        #expect(split.dividerThickness > 0)
        #expect(expanded.colorAt(x: width, y: 8) != expanded.colorAt(x: width + 2, y: 8))

        split.isSidebarCollapsed = true
        for size in [window.frame.size, NSSize(width: 800, height: 500), frame.size] {
            window.setContentSize(size)
            let collapsed = try render(CGFloat(width))
            #expect(content.frame == split.bounds)
            #expect(split.dividerThickness == 0)
            let background = try #require(collapsed.colorAt(x: width + 2, y: 8))
            #expect(collapsed.colorAt(x: width, y: 8) == background)
            #expect(collapsed.colorAt(x: 0, y: 8) == background)
        }
    }
}
