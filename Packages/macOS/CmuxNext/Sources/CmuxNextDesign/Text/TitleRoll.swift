public import AppKit
import CmuxNextWakeups
import CoreImage

/// A renamed title rolls its words as the agent chat's live line does when a tool call changes
/// (webviews conversation.css `cv-roll-*`; Leo, 2026-11-08: "i feel like when workspaces get
/// renamed (esp by agents) it should have that same fade in animation that the tool call situation
/// has..."): the old words rise 0.6 em, soften and fade out above while the new rise in from
/// 0.6 em below, on the `fadeIn` token (the chat's `--agent-motion-in`, 120 ms). Opacity,
/// transform and a 2 pt blur only, so nothing reflows and `ui.animationSpeed` scales it.
extension MotionGate {
    /// The outgoing copy's layer name: a newer roll removes the copy an older one left.
    static let rollOutName = "cmux.titleRoll.out"
    static let blurPath = "filters.blur.inputRadius"

    /// Rolls `text` from `old` to the string it now holds. Call after setting the new string and
    /// before the owner lays `text` out again: its frame and mask still fit `old`, and the outgoing
    /// copy takes them. False (nothing added) when movement does not animate (Reduce Motion, speed
    /// off), the view cannot animate, either title is empty or nothing changed; the owner then
    /// swaps or crossfades as before. `flipped`: the host's y runs down (a flipped view's space; Core
    /// Animation's `contentsAreFlipped` misses a plain layer tree inside a flipped view).
    @discardableResult
    public func rollTitle(_ text: ChromeTextLayer, from old: String, flipped: Bool, in view: NSView?) -> Bool {
        // A hidden title (a pinned or narrow tab's) stays hidden: its old words never flash.
        let window = view?.window ?? Motion.window(showing: text)
        guard let host = text.superlayer, !text.isHidden, text.opacity > 0, !old.isEmpty, !text.string.isEmpty, old != text.string,
              animatesMovement(in: window), canAnimate(in: view ?? window?.contentView),
              duration(.fadeIn) > 0 else { return false }
        host.sublayers?.filter { $0.name == Self.rollOutName }.forEach { $0.removeFromSuperlayer() }
        let out = ChromeTextLayer()
        out.name = Self.rollOutName
        out.actions = text.actions
        out.font = text.font
        out.truncation = text.truncation
        out.alignmentMode = text.alignmentMode
        out.foregroundColor = text.foregroundColor
        out.contentsScale = text.contentsScale
        out.string = old
        // The 0.6 em the words travel, up on screen whichever way the host's y runs.
        let rise = (text.font.pointSize * 0.6).rounded() * (flipped ? -1 : 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        out.frame = text.frame
        out.transform = text.transform
        if let mask = text.mask as? CAGradientLayer { out.mask = Self.copy(mask) }
        out.filters = Self.blur()
        text.filters = Self.blur()
        host.insertSublayer(out, below: text)
        let end = TitleRollEnd(out: out, text: text, host: host)
        end.onCommitEnd()
        end.expire(after: duration(.fadeIn))
        set(out, "opacity", to: Float(0), fade: .fadeIn, from: Float(1))
        set(out, "transform.translation.y", to: rise, fade: .fadeIn, from: CGFloat(0))
        // The blur's radius is no model key (KVC would throw), so it only animates.
        out.add(scheduledFade(.fadeIn, Self.blurPath, from: CGFloat(0), to: CGFloat(2), after: 0, on: out), forKey: Self.blurPath)
        // The new words land on the model values the owner gave them.
        let shown = text.opacity, rest = text.transform.m42 // the transform's y translation
        set(text, "opacity", to: shown, fade: .fadeIn, from: Float(0))
        set(text, "transform.translation.y", to: rest, fade: .fadeIn, from: rest - rise)
        text.add(scheduledFade(.fadeIn, Self.blurPath, from: CGFloat(2), to: CGFloat(0), after: 0, on: text), forKey: Self.blurPath)
        CATransaction.commit()
        return true
    }

    /// Keeps one label: removes the outgoing copy of `text`'s title unless the title is still rolling, shows and the
    /// copy still lies exactly where the title lies. The copy is a snapshot of the title's frame at the rename; a layout
    /// that then moves the title (the agent's icon or marks arriving late shift it right) or hides it would
    /// leave the copy drawn at the old place beside the new words (Leo, 2026-12-06: "it didnt load fast
    /// enough and the duplicated thing was shown"). The owner calls it after every layout of the title.
    public func settleTitleRoll(_ text: ChromeTextLayer) {
        guard let host = text.superlayer else { return }
        // The title's own state decides, never the roll's callback: the copy stays only while the title's roll
        // (its blur animation, added with the copy) is in flight, the title shows and it lies where the copy lies.
        let rolling = text.animation(forKey: Self.blurPath) != nil
        let shows = !text.isHidden && text.opacity > 0
        // Where a layer lies is its position and bounds, not its frame: the copy's model transform already holds the
        // rise it rolls out to (`rollTitle`), so its frame sits a rise above the title's from the start, and a frame
        // test removed the copy at the first layout after every rename, a title left in place too.
        for out in host.sublayers?.filter({ $0.name == Self.rollOutName }) ?? []
        where !shows || !rolling || out.position != text.position || out.bounds != text.bounds {
            out.removeFromSuperlayer()
        }
    }

    /// Ends `text`'s roll at once: its outgoing words go and the title stands at rest. A recycled
    /// row calls it, so a roll never carries one workspace's name over another's.
    public func cancelTitleRoll(_ text: ChromeTextLayer) {
        text.superlayer?.sublayers?.filter { $0.name == Self.rollOutName }.forEach { $0.removeFromSuperlayer() }
        for key in ["opacity", "transform.translation.y", Self.blurPath] { text.removeAnimation(forKey: key) }
        text.filters = nil
    }

    /// A Gaussian blur at radius 0, named so `filters.blur.inputRadius` animates it.
    private static func blur() -> [CIFilter] {
        guard let filter = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 0]) else { return [] }
        filter.name = "blur"
        return [filter]
    }

    /// The title's clip and end fade at its old width, for the outgoing words.
    private static func copy(_ mask: CAGradientLayer) -> CAGradientLayer {
        let copy = CAGradientLayer()
        copy.actions = mask.actions
        copy.frame = mask.frame
        copy.colors = mask.colors
        copy.locations = mask.locations
        copy.startPoint = mask.startPoint
        copy.endPoint = mask.endPoint
        copy.transform = mask.transform
        return copy
    }
}

/// Removes a roll's outgoing words, and the title's blur unless a newer roll still runs, when the
/// roll's transaction ends.
struct TitleRollEnd {
    let out: CALayer, text: CALayer, host: CALayer

    /// The copy leaves by the clock too, not only by the transaction's completion: a completion that
    /// never comes (a tree no window draws yet, a stalled main thread) must not leave two titles.
    /// The new words are on the model values already, so only the copy needs removing.
    func expire(after seconds: TimeInterval) {
        let timer = DemandTimer(owner: "titleRoll.expire")
        let held = MainBound(self)
        timer.schedule(after: .seconds(seconds + 0.25)) { @MainActor in
            let end = held.value
            _ = timer // the deadline lives until it fires
            end.out.removeFromSuperlayer()
            guard end.host.sublayers?.contains(where: { $0.name == MotionGate.rollOutName }) != true,
                  end.text.superlayer === end.host else { return }
            end.text.removeAnimation(forKey: MotionGate.blurPath)
            end.text.filters = nil
        }
    }

    /// Call inside the roll's open transaction.
    func onCommitEnd() {
        CATransaction.setCompletionBlock { [out, text, host] in
            MainActor.assumeIsolated { // main-proof: CATransaction.h: the completion block is called on the main thread
                out.removeFromSuperlayer()
                guard host.sublayers?.contains(where: { $0.name == MotionGate.rollOutName }) != true,
                      text.superlayer === host else { return }
                text.removeAnimation(forKey: MotionGate.blurPath)
                text.filters = nil
            }
        }
    }
}

/// The roll's layers handed to a main-actor deadline: a main-actor class is Sendable, and only that action reads it.
@MainActor private final class MainBound {
    let value: TitleRollEnd
    init(_ value: TitleRollEnd) { self.value = value }
}
