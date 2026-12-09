import SwiftUI
import AppKit

/// Displays the original score as one logical image. Horizontal scrolling never
/// reduces the image to fit the window width; vertical source layouts stay intact.
struct LongScoreViewer: View {
    let image: NSImage
    @State private var zoom: CGFloat = 1
    @State private var position = 0.0
    @State private var fitted = false
    @State private var followsHeight = true
    @State private var viewport = CGSize.zero

    private func fitHeight(_ height: CGFloat) {
        guard image.size.height > 0, height > 0 else { return }
        zoom = min(4, max(0.05, height / image.size.height))
        fitted = true; followsHeight = true
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button("开头") { position = 0 }
                Button("结尾") { position = 1 }
                Button("缩小") { zoom = max(0.05, zoom / 1.25); fitted = true; followsHeight = false }
                Button("放大") { zoom = min(4, zoom * 1.25); fitted = true; followsHeight = false }
                Button("适配高度") { fitHeight(viewport.height) }
                Text("\(Int((zoom * 100).rounded()))%")
                    .monospacedDigit().accessibilityLabel("缩放比例")
                Slider(value: $position, in: 0...1).accessibilityLabel("谱面水平位置")
                Text("\(Int((position * 100).rounded()))%")
                    .monospacedDigit().accessibilityLabel("当前位置")
            }.controlSize(.small)
            GeometryReader { geometry in
                ScoreScrollView(image: image, zoom: zoom, position: $position)
                    .onAppear {
                        viewport = geometry.size
                        if !fitted { fitHeight(geometry.size.height) }
                    }
                    .onChange(of: geometry.size) { size in
                        viewport = size
                        if followsHeight { fitHeight(size.height) }
                    }
            }.background(Color.gray.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

private struct ScoreScrollView: NSViewRepresentable {
    let image: NSImage
    let zoom: CGFloat
    @Binding var position: Double

    final class Coordinator: NSObject {
        var position: Binding<Double>
        weak var scrollView: NSScrollView?
        var observer: NSObjectProtocol?
        var changing = false
        init(_ position: Binding<Double>) { self.position = position }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
        func observe() {
            guard !changing, let scroll = scrollView, let document = scroll.documentView else { return }
            let range = max(0, document.frame.width - scroll.contentView.bounds.width)
            let value = range > 0 ? min(1, max(0, scroll.contentView.bounds.origin.x / range)) : 0
            if abs(value - position.wrappedValue) > 0.0001 {
                DispatchQueue.main.async { self.position.wrappedValue = value }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($position) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.drawsBackground = false
        let view = NSImageView()
        view.imageScaling = .scaleAxesIndependently
        view.imageAlignment = .alignTopLeft
        view.image = image
        scroll.documentView = view
        scroll.contentView.postsBoundsChangedNotifications = true
        context.coordinator.scrollView = scroll
        context.coordinator.observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main
        ) { [weak coordinator = context.coordinator] _ in coordinator?.observe() }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSImageView else { return }
        context.coordinator.position = $position
        view.image = image
        let size = CGSize(width: max(1, image.size.width * zoom), height: max(1, image.size.height * zoom))
        if view.frame.size != size { view.frame = CGRect(origin: .zero, size: size) }
        let range = max(0, size.width - scroll.contentView.bounds.width)
        let x = CGFloat(position) * range
        if abs(scroll.contentView.bounds.origin.x - x) > 1 {
            context.coordinator.changing = true
            scroll.contentView.scroll(to: CGPoint(x: x, y: scroll.contentView.bounds.origin.y))
            scroll.reflectScrolledClipView(scroll.contentView)
            context.coordinator.changing = false
        }
    }
}
