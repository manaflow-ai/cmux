import AppKit

/// `debug.sidebar_rows` as a JSONSerialization object graph (nil is NSNull),
/// so the app adds only its window fields. Rects are {x, y, width, height}.
extension SidebarViewComponents {
    /// One window's sidebar: rows, selection, drag and drop state, paging,
    /// section headers and arrangements, status glyphs, layout items, + button.
    /// `realizedOnly`: `rows` holds only the rows that have a view now (`debugRows(realizedOnly:)`).
    public func debugReport(realizedOnly: Bool = false) -> [String: Any] {
        let (rows, selection, dragging) = debugRows(realizedOnly: realizedOnly)
        return [
            "selection": selection, "dragging": dragging, "drag_active": debugDragActive(),
            "drop": debugDropProbe().map(Self.probe) ?? NSNull(), "paging": debugPaging(), "items": debugLayoutItemsReport(),
            // Section headers the band or a list block draws (an empty custom section has no item to aim a drop at).
            "sections": debugSectionHeaders().map { ["id": $0.id, "title": Self.opt($0.title), "window_frame": Self.rect($0.frame)] },
            // Every shown section's arrangement (align, gap) and item count: reads alignment, spacing and reset edits back.
            "layout_sections": debugLayoutSections().map {
                ["id": $0.id, "title": Self.opt($0.title), "align": $0.align, "gap": Self.opt($0.gap.map(Double.init)), "items": $0.items]
            },
            "status_glyphs": debugStatusGlyphs().map(Self.statusGlyph),
            "new_button": debugNewButtonFrame().map(Self.rect) ?? NSNull(),
            "rows": rows.map(Self.row),
            // Row frame and scroll changes in the first seconds after the launch (SidebarLaunchShift).
            "launch_shift": list.debugLaunchShiftReport(),
        ]
    }

    /// The layout items (Home, App Store, Settings) with their frames.
    public func debugLayoutItemsReport() -> [[String: Any]] {
        debugLayoutItems().map { item in
            ["id": item.id, "ref_kind": item.refKind, "ref": item.ref, "region": item.region, "section": item.section,
             "section_title": Self.opt(item.sectionTitle), "active": item.isActive, "window_frame": item.windowFrame.map(Self.rect) ?? NSNull()]
        }
    }

    /// `{"motion": "start"|"stop"}`: the per-display-frame samples (SidebarMotionFrame); stop returns them as
    /// {t, link, target, refresh, scroll, lift, work_ms, revision, settling, views: {key: [x, y, w, h, opacity]},
    /// ids: {key: view object id}, selected: the key of the row that draws the selection, selection: its presented
    /// [x, y, w, h], closing: the keys whose `views` entry is a removed row closing its slot} and, at the top, `scale`
    /// (device pixels per point). `t` is when the presentation was read;
    /// `link` / `target` are the display link's vsync and show times of the tick, `refresh` its period (null for a
    /// synthesized frame).
    public func debugMotionReport(start: Bool) -> [String: Any] {
        func box(_ r: CGRect) -> [Double] { [r.minX, r.minY, r.width, r.height].map { Double($0) } }
        let frames = debugMotion(start: start)
        let scale = frames.last?.scale ?? list.window?.backingScaleFactor ?? 1
        return ["scale": Double(scale), "process_start_media": Self.processStartMedia(), "frames": frames.map { frame -> [String: Any] in
            ["t": frame.time, "link": frame.linkTimestamp, "target": frame.targetTimestamp,
             "refresh": frame.refreshInterval.map { $0 as Any } ?? NSNull(),
             "ids": frame.identity.mapValues { String($0) },
             "selected": frame.selectedKey ?? NSNull(), "selection": frame.selection.map(box) ?? NSNull(),
             "scroll": Double(frame.scrollY), "lift": frame.lift.map(box) ?? NSNull(), "work_ms": frame.dragWorkMs,
             "revision": Double(frame.revision), "settling": frame.settling, "closing": frame.closing,
             "views": Dictionary(uniqueKeysWithValues: frame.views.map { key, rect in (key, box(rect) + [Double(frame.opacity[key] ?? 1)]) })]
        }]
    }

    /// The process start on the frames' clock (`t` is CACurrentMediaTime): (t - this) * 1000 is a frame's ms since the
    /// process started, the launch marks' zero (`sysctl` `KERN_PROC_PID`, as LaunchTimesRecorder.processStart reads it).
    private static func processStartMedia() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let now = CACurrentMediaTime()
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return now }
        let start = info.kp_proc.p_un.__p_starttime
        return now - (Date().timeIntervalSince1970 - (Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000))
    }

    private static func row(_ row: SidebarDebugRow) -> [String: Any] {
        [
            "key": row.key, "title": opt(row.title), "frame": rect(row.frame), "window_frame": rect(row.windowFrame),
            "view_frame": row.viewFrame.map(rect) ?? NSNull(), "view_alpha": opt(row.viewAlpha.map(Double.init)), "row_state": opt(row.rowState),
            "directory": opt(row.directory), "in_list": row.inList, "suppressed": row.suppressed, "selected": row.selected, "muted": row.muted, "activity": opt(row.activity),
            "icon": opt(row.icon), "icon_address": opt(row.iconAddress), "shown_frame": row.shownFrame.map(rect) ?? NSNull(), "clips": row.clips,
            "group": opt(row.group), "item": opt(row.item), "kind": opt(row.itemKind), "detail": opt(row.detail), "unread": opt(row.unread),
            "progress": row.progress, "shows_working": row.showsWorking, "fill": row.fill, "hovered": row.hovered, "archived": row.archived,
            "disclosure": row.disclosureIcon.map { icon -> Any in
                ["icon": icon, "frame": row.disclosureFrame.map(rect) ?? NSNull(), "shown": row.disclosureShown]
            } ?? NSNull(),
        ]
    }

    /// A shown status glyph (sidebar-status-glyph-live.py); rects as [x, y, width, height] rounded to 0.01.
    private static func statusGlyph(_ g: SidebarDebugStatusGlyph) -> [String: Any] {
        func box(_ r: CGRect?) -> Any { r.map { r in [r.minX, r.minY, r.width, r.height].map { (Double($0) * 100).rounded() / 100 } } ?? NSNull() }
        func num(_ v: CGFloat?) -> Any { opt(v.map(Double.init)) }
        return [
            "state": g.state, "frame": box(g.frame), "scale": num(g.scale), "badge_height": num(g.badgeHeight),
            "drawn": box(g.drawn), "glyph_side": num(g.glyphSide), "badge": box(g.badge),
            "soft_1x": opt(g.soft1x), "soft_2x": opt(g.soft2x),
            "title": g.title.map { ["text": $0, "cap_center_y": num(g.titleCapCenterY)] as [String: Any] } ?? NSNull(),
            "glyph": g.glyph, "animation": opt(g.animation), "phase": opt(g.phase),
        ]
    }

    /// The last drop resolution of a live drag: card edge, hit row, zone, target.
    private static func probe(_ p: SidebarDropProbe) -> [String: Any] {
        [
            "edge": p.edge, "display_y": Double(p.displayY), "base_y": opt(p.baseY.map(Double.init)), "row": opt(p.row),
            "fraction": opt(p.fraction.map(Double.init)), "target": opt(p.target), "indicator": opt(p.indicator), "refusal": opt(p.refusal),
        ]
    }

    private static func opt(_ value: Any?) -> Any { value ?? NSNull() }

    private static func rect(_ r: CGRect) -> [String: Any] {
        ["x": Double(r.minX), "y": Double(r.minY), "width": Double(r.width), "height": Double(r.height)]
    }
}
