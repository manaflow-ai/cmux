#if os(iOS)
import PhotosUI
import SwiftUI

public extension View {
    /// `photosPicker(isPresented:...)`, built the first time it is asked for. The system
    /// modifier opens the shared photo library (`PHPhotoLibrary._sharedPhotoLibrary`, a
    /// PhotoLibraryServices bundle) as soon as its view's body runs, so a composer paid
    /// for it on its first render, on the main thread, though nobody had tapped Photos
    /// (23 to 29 ms of a workspace's first open in the 2026-12-04 hang tour). The picker is
    /// the same one, presented the same way, from the first tap on: it slides up as a sheet
    /// on the first open as on every later one.
    func lazyPhotosPicker(
        isPresented: Binding<Bool>,
        selection: Binding<[PhotosPickerItem]>,
        maxSelectionCount: Int? = nil,
        matching filter: PHPickerFilter? = nil,
        preferredItemEncoding: PhotosPickerItem.EncodingDisambiguationPolicy = .automatic
    ) -> some View {
        modifier(LazyPhotosPicker(isPresented: isPresented, selection: selection, maxSelectionCount: maxSelectionCount,
                                  filter: filter, preferredItemEncoding: preferredItemEncoding))
    }
}

private struct LazyPhotosPicker: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var selection: [PhotosPickerItem]
    let maxSelectionCount: Int?
    let filter: PHPickerFilter?
    let preferredItemEncoding: PhotosPickerItem.EncodingDisambiguationPolicy
    /// Set by the first request; kept, so later ones present at once.
    @State private var armed = false
    /// The picker's own presentation. It follows `isPresented`, except on the first request:
    /// the picker is built with it false and it turns true once the picker is in place, the
    /// same false-to-true change every later open makes. A picker built already presented was
    /// shown without the sheet's animation: the photo library snapped into place on the first
    /// tap (T53, 2026-12-06).
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            // In a background, so arming it adds a view beside the content and
            // never rebuilds the content (its text, focus and attachments stay).
            .background {
                if armed {
                    Color.clear
                        .photosPicker(isPresented: $shown, selection: $selection, maxSelectionCount: maxSelectionCount,
                                      matching: filter, preferredItemEncoding: preferredItemEncoding)
                        .accessibilityHidden(true)
                        // The first request: present on the main actor's next turn, after the update
                        // that built the picker reached the screen, so the picker sees a change and
                        // slides up. Asked and taken back meanwhile: nothing shows.
                        .task { if isPresented { shown = true } }
                }
            }
            .onChange(of: isPresented, initial: true) { _, wanted in
                if armed {
                    if shown != wanted { shown = wanted }
                } else if wanted {
                    armed = true
                }
            }
            // The picker closed itself (Cancel, a pick, a swipe down).
            .onChange(of: shown) { _, now in
                if !now, isPresented { isPresented = false }
            }
    }
}
#endif
