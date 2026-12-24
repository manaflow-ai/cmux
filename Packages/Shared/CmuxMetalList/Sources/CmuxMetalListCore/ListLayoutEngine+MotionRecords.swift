import Foundation

// The engine's motion records: a row's and a primitive's animated values, a removed row's ghost (`ListLayoutEngine`).
struct PrimitiveMotion {
    var dx = ListAnimatedValue(0)
    var dy = ListAnimatedValue(0)
    var rotation = ListAnimatedValue(0)
    var opacity = ListAnimatedValue(1)
    var scale = ListAnimatedValue(1)

    var isAnimating: Bool {
        dx.isAnimating || dy.isAnimating || rotation.isAnimating || opacity.isAnimating || scale.isAnimating
    }

    /// Every part runs Core Animation's closed form (`ListMotion.closedForm`).
    var closedFormSettle: Double? {
        get { dx.closedFormSettle }
        set {
            dx.closedFormSettle = newValue
            dy.closedFormSettle = newValue
            rotation.closedFormSettle = newValue
            opacity.closedFormSettle = newValue
            scale.closedFormSettle = newValue
        }
    }

    mutating func step(to now: Double) -> Bool {
        dx.step(to: now)
        dy.step(to: now)
        rotation.step(to: now)
        opacity.step(to: now)
        scale.step(to: now)
        return isAnimating
    }
}

struct FadingPrimitive {
    var display: ListRowDisplay
    var item: Int
    var opacity = ListAnimatedValue(1)
    var scale = ListAnimatedValue(1)
}

struct RowMotion {
    var dy = ListAnimatedValue(0)
    var opacity = ListAnimatedValue(1)
    var scale = ListAnimatedValue(1)
    var primitives: [ListTag: PrimitiveMotion] = [:]
    var fading: [FadingPrimitive] = []

    /// Returns whether anything still moves.
    mutating func step(to now: Double) -> Bool {
        var moving = dy.step(to: now)
        moving = opacity.step(to: now) || moving
        moving = scale.step(to: now) || moving
        for (tag, var primitive) in primitives {
            if primitive.step(to: now) { primitives[tag] = primitive; moving = true } else { primitives[tag] = nil }
        }
        fading = fading.compactMap { fading in
            var fading = fading
            fading.scale.step(to: now)
            return fading.opacity.step(to: now) ? fading : nil
        }
        return moving || !fading.isEmpty
    }
}

struct Ghost {
    var id: String
    var display: ListRowDisplay
    var contentY: Double
    var opacity = ListAnimatedValue(1)
    var dy = ListAnimatedValue(0)
    /// A dropped row landing inside another (`ListLayoutEngine.landDroppedRow(into:insetX:insetY:)`): its x and its
    /// scale about its centre. Other ghosts keep 0 and 1.
    var dx = ListAnimatedValue(0)
    var scale = ListAnimatedValue(1)
    /// A landing dropped row: it outlives the unanimated applies that follow the drop (the data path's own model of
    /// the move), which drop every other ghost.
    var lands = false
    /// Drawn as the lifted row is: over every row, with the lift's shadow, as a UICollectionView's drop preview flies
    /// over the cells (a landing row; it stays opaque and goes once it reaches its box).
    var lifted = false
    /// Additive motion (`ListMotion.additive`): its offset from `contentY`, opacity, open height and fold band.
    var track: RowTrack?
}

extension ListMotion {
    /// Reduce Motion, or every curve off: changes jump.
    var reducedOrNone: Bool { reduced || (move == .none && insert == .none && remove == .none) }
}
