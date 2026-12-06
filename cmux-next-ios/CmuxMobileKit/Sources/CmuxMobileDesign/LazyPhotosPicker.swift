#if os(iOS)
import PhotosUI
import SwiftUI

public extension View {
    /// `photosPicker(isPresented:...)`, built the first time it is asked for. The system
    /// modifier opens the shared photo library (`PHPhotoLibrary._sharedPhotoLibrary`, a
    /// PhotoLibraryServices bundle) as soon as its view's body runs, so a composer paid
    /// for it on its first render, on the main thread, though nobody had tapped Photos
    /// (23 to 29 ms of a workspace's first open in the 2026-12-04 hang tour). The picker is
    /// the same one, presented the same way, from the first tap on.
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

    func body(content: Content) -> some View {
        content
            // In a background, so arming it adds a view beside the content and
            // never rebuilds the content (its text, focus and attachments stay).
            .background {
                if armed {
                    Color.clear
                        .photosPicker(isPresented: $isPresented, selection: $selection, maxSelectionCount: maxSelectionCount,
                                      matching: filter, preferredItemEncoding: preferredItemEncoding)
                        .accessibilityHidden(true)
                }
            }
            .onChange(of: isPresented, initial: true) { _, wanted in
                if wanted { armed = true }
            }
    }
}
#endif
