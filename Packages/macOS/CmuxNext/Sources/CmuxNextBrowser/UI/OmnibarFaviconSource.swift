public import AppKit

/// The icon of a suggestion row's site: `fetching` off answers only an icon already known for the site (an open
/// tab's, the favicon cache's, the site's last good icon kept on disk) and never touches the network, as for the
/// typed address, whose host may be half typed. Nil: the row keeps its kind glyph.
public typealias OmnibarFaviconSource = (_ url: URL, _ fetching: Bool) async -> NSImage?
