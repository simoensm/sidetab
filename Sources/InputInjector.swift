import AppKit
import CoreGraphics

/// Turns touch and pen events from the tablet into mouse events on the SideTab
/// display. Positions arrive as fractions (0...1) of the picture.
/// Posting events needs Accessibility permission. Use on the main thread.
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)

    // Scroll-wheel fields from CGEventTypes.h, by number so every SDK accepts them.
    private static let isContinuous = CGEventField(rawValue: 88)!     // kCGScrollWheelEventIsContinuous
    private var pressed: CGMouseButton?
    private var lastPoint = CGPoint.zero
    private var clickCount = 1
    private var lastDownTime = Date.distantPast
    private var lastDownPoint = CGPoint.zero
    private var scrollRemainder = CGPoint.zero

    /// System Settings > Trackpad > Natural scrolling (on unless the user turned it off).
    private static var naturalScrolling: Bool {
        UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["com.apple.swipescrolldirection"] as? Bool ?? true
    }

    func handle(_ message: [String: Any], displayID: CGDirectDisplayID) {
        guard let kind = message["e"] as? String else { return }
        let bounds = CGDisplayBounds(displayID)

        func point() -> CGPoint? {
            guard let x = (message["x"] as? NSNumber)?.doubleValue,
                  let y = (message["y"] as? NSNumber)?.doubleValue
            else { return nil }
            return CGPoint(x: bounds.minX + min(max(x, 0), 1) * (bounds.width - 1),
                           y: bounds.minY + min(max(y, 0), 1) * (bounds.height - 1))
        }
        let button: CGMouseButton = (message["b"] as? NSNumber)?.intValue == 1 ? .right : .left

        switch kind {
        case "move":
            guard let p = point() else { return }
            switch pressed {
            case .left?: post(.leftMouseDragged, at: p, button: .left)
            case .right?: post(.rightMouseDragged, at: p, button: .right)
            default: post(.mouseMoved, at: p, button: .left)
            }

        case "down":
            guard let p = point() else { return }
            let quick = Date().timeIntervalSince(lastDownTime) < NSEvent.doubleClickInterval
            let near = hypot(p.x - lastDownPoint.x, p.y - lastDownPoint.y) < 12
            clickCount = quick && near ? clickCount + 1 : 1
            lastDownTime = Date()
            lastDownPoint = p
            pressed = button
            post(.mouseMoved, at: p, button: .left)
            post(button == .left ? .leftMouseDown : .rightMouseDown, at: p, button: button)

        case "up":
            guard let held = pressed else { return }
            pressed = nil
            post(held == .left ? .leftMouseUp : .rightMouseUp, at: point() ?? lastPoint, button: held)

        case "right":
            guard let p = point() else { return }
            clickCount = 1
            lastDownTime = .distantPast
            post(.mouseMoved, at: p, button: .left)
            post(.rightMouseDown, at: p, button: .right)
            post(.rightMouseUp, at: p, button: .right)

        case "scroll":
            // Posted the moment each movement arrives, like a trackpad: continuous,
            // with began/changed/ended phases and separate momentum events, so apps
            // scroll natively and target what's under the finger.
            let phase = message["ph"] as? String ?? "change"
            if phase == "begin", let p = point() {
                post(.mouseMoved, at: p, button: .left)
            }
            let direction: Double = InputInjector.naturalScrolling ? 1 : -1
            let dx = ((message["dx"] as? NSNumber)?.doubleValue ?? 0) * bounds.width * direction + scrollRemainder.x
            let dy = ((message["dy"] as? NSNumber)?.doubleValue ?? 0) * bounds.height * direction + scrollRemainder.y
            let step = CGPoint(x: dx.rounded(.towardZero), y: dy.rounded(.towardZero))
            scrollRemainder = CGPoint(x: dx - step.x, y: dy - step.y)
            switch phase {
            case "begin": postScroll(step, phase: 1, momentum: false)
            case "end": postScroll(step, phase: 3, momentum: false); scrollRemainder = .zero
            case "mbegin": postScroll(step, phase: 1, momentum: true)
            case "mchange": postScroll(step, phase: 2, momentum: true)
            case "mend": postScroll(step, phase: 3, momentum: true); scrollRemainder = .zero
            default: postScroll(step, phase: 2, momentum: false)
            }

        case "point":
            // A finger touched: put the pointer where it is, like a tablet would.
            guard pressed == nil, let p = point() else { return }
            post(.mouseMoved, at: p, button: .left)

        default:
            break
        }
    }

    /// Posts a smooth (pixel, continuous) scroll that apps apply immediately.
    /// Gesture phases are deliberately left out: with them, macOS held the
    /// movement until the fingers lifted. The tablet page adds momentum itself.
    private func postScroll(_ delta: CGPoint, phase: Int64, momentum: Bool) {
        guard delta != .zero,
              let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: Int32(delta.y), wheel2: Int32(delta.x), wheel3: 0)
        else { return }
        event.setIntegerValueField(InputInjector.isContinuous, value: 1)
        event.post(tap: .cghidEventTap)
    }

    /// Releases a held button, e.g. when the display goes away mid-drag.
    func reset() {
        if let held = pressed {
            post(held == .left ? .leftMouseUp : .rightMouseUp, at: lastPoint, button: held)
        }
        pressed = nil
        scrollRemainder = .zero
    }

    private func post(_ type: CGEventType, at point: CGPoint, button: CGMouseButton) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: button)
        else { return }
        switch type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .leftMouseDragged, .rightMouseDragged:
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        default:
            break
        }
        lastPoint = point
        event.post(tap: .cghidEventTap)
    }
}
