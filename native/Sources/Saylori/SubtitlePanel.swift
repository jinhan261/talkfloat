import AppKit
import SayloriCore

@MainActor final class SubtitlePanel:NSPanel {
    override var canBecomeKey:Bool{true}
    override var canBecomeMain:Bool{false}
    var dragLocked=false
    var onBrowse: (() -> Void)?
    var compact = false
    // Points of deliberate downward scrolling before live captions are held.
    private static let browseDistance: CGFloat = 28
    private var browsed: CGFloat = 0
    private var dragOrigin:NSPoint?
    private var mouseOrigin=NSPoint.zero
    private var resizeOrigin:NSRect?
    private var resizeEdges:CaptionEdges=[]
    override func sendEvent(_ event:NSEvent){
        switch event.type {
        case .scrollWheel:
            if event.phase == .began || event.scrollingDeltaY > 0 { browsed = 0 }
            // Momentum after a brush of the trackpad is not an intention to read back.
            if !compact && event.momentumPhase == [] && event.scrollingDeltaY < 0 {
                browsed -= event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
                if browsed >= Self.browseDistance {
                    browsed = 0
                    onBrowse?()
                }
            }
        case .leftMouseDown:
            let point=event.locationInWindow
            // Let the native scroller track its own drag, even at a resize edge.
            if let contentView {
                var hit = contentView.hitTest(point)
                while let view = hit {
                    if view is NSScroller { super.sendEvent(event); return }
                    hit = view.superview
                }
            }
            let tools=NSRect(x:0,y:frame.height-44,width:frame.width,height:44)
            let edges=CaptionEdges.hit(point,size:frame.size)
            if !dragLocked,!edges.isEmpty {
                resizeOrigin=frame;resizeEdges=edges;mouseOrigin=convertPoint(toScreen:point);return
            }
            if !dragLocked,!tools.contains(point){
                dragOrigin=frame.origin;mouseOrigin=convertPoint(toScreen:point)
                return
            }
        case .leftMouseDragged:
            if let origin=resizeOrigin {
                let point=convertPoint(toScreen:event.locationInWindow)
                setFrame(resizeEdges.resizing(origin,delta:NSSize(width:point.x-mouseOrigin.x,height:point.y-mouseOrigin.y),minimum:minSize,maximum:maxSize),display:true)
                return
            }
            if let origin=dragOrigin {
                let point=convertPoint(toScreen:event.locationInWindow)
                setFrameOrigin(NSPoint(x:origin.x+point.x-mouseOrigin.x,y:origin.y+point.y-mouseOrigin.y))
                return
            }
        case .leftMouseUp:
            if resizeOrigin != nil {
                resizeOrigin=nil
                UserDefaults.standard.set(NSStringFromPoint(frame.origin),forKey:"captionOrigin")
                UserDefaults.standard.set(NSStringFromSize(frame.size),forKey:compact ? "compactCaptionSize" : "captionSize")
                TestDiagnostics.record("edge-resize",["edges":resizeEdges.rawValue,"frame":NSStringFromRect(frame)])
                return
            }
            if let origin=dragOrigin {
                dragOrigin=nil
                UserDefaults.standard.set(NSStringFromPoint(frame.origin),forKey:"captionOrigin")
                TestDiagnostics.record("content-drag",["moved":origin != frame.origin,"frame":NSStringFromRect(frame)])
                return
            }
        default:break
        }
        // Scroll-wheel events still reach the SwiftUI scroll views. Toolbar clicks
        // and the resize grip keep their normal behavior.
        super.sendEvent(event)
    }
}
