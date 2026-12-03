import CmuxDesignSystem
import CmuxDomain
import Observation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// What the composer is attaching right now: which picker is up, what is still being read, and
/// why the last file wasn't added. Start waits while anything is being read.
@MainActor
@Observable
final class NewTaskAttaching {
    var choosingPhotos = false
    var choosingFiles = false
    var photoItems: [PhotosPickerItem] = []
    /// Why the last picked file wasn't added (too large, unreadable), shown under the strip.
    private(set) var fileRefusal: String?
    private(set) var loadingPhotos = 0
    private(set) var loadingFiles = 0

    var isReading: Bool { loadingPhotos > 0 || loadingFiles > 0 }

    func addPhotos(_ items: [PhotosPickerItem], to model: NewTaskModel) async {
        let room = NewTaskDraft.imageLimit - model.draft.images.count
        let items = Array(items.prefix(max(0, room)))
        loadingPhotos += items.count
        for item in items {
            defer { loadingPhotos -= 1 }
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let image = await NewTaskImageEncoder.encode(data) else { continue }
            guard model.draft.images.count < NewTaskDraft.imageLimit else { continue }
            model.draft.images.append(image)
        }
    }

    /// Each picked file read, up to the file limit and size; one too large or unreadable is said
    /// under the strip.
    func addFiles(_ urls: [URL], to model: NewTaskModel) async {
        fileRefusal = nil
        let room = NewTaskDraft.fileLimit - model.draft.files.count
        let picked = Array(urls.prefix(max(0, room)))
        loadingFiles += picked.count
        for url in picked {
            defer { loadingFiles -= 1 }
            switch await NewTaskFileReader.read(url) {
            case .success(let file):
                guard model.draft.files.count < NewTaskDraft.fileLimit else { continue }
                model.draft.files.append(file)
            case .failure(let reason):
                fileRefusal = reason.message
            }
        }
        if urls.count > room { fileRefusal = "A task takes up to \(NewTaskDraft.fileLimit) files." }
    }

    /// The pasteboard's images, encoded as picked photos are.
    func pastePhotos(to model: NewTaskModel) {
        let room = NewTaskDraft.imageLimit - model.draft.images.count
        let datas = (UIPasteboard.general.images ?? []).prefix(max(0, room)).compactMap { $0.pngData() }
        guard !datas.isEmpty else { return }
        loadingPhotos += datas.count
        Task {
            for data in datas {
                defer { loadingPhotos -= 1 }
                guard let image = await NewTaskImageEncoder.encode(data),
                      model.draft.images.count < NewTaskDraft.imageLimit else { continue }
                model.draft.images.append(image)
            }
        }
    }
}

/// The attach button above the keyboard: Paste, Choose Files, Photo Library.
struct NewTaskAttachMenu: View {
    let model: NewTaskModel
    let attaching: NewTaskAttaching

    var body: some View {
        let full = model.shown.images.count >= NewTaskDraft.imageLimit
        Menu {
            Button("Paste", systemImage: "doc.on.clipboard") { attaching.pastePhotos(to: model) }
                .disabled(full || !UIPasteboard.general.hasImages)
                .accessibilityIdentifier("taskComposer.pastePhoto")
            Button("Choose Files", systemImage: "folder") { attaching.choosingFiles = true }
                .disabled(model.shown.files.count >= NewTaskDraft.fileLimit)
                .accessibilityIdentifier("taskComposer.addFiles")
            Button("Photo Library", systemImage: "photo.on.rectangle") { attaching.choosingPhotos = true }
                .disabled(full)
                .accessibilityIdentifier("taskComposer.addPhotos")
        } label: {
            Image(systemName: "plus")
                .font(NewTaskTypeface.attachGlyph)
                .foregroundStyle(Palette.label)
                .frame(width: NewTaskSizing.control, height: NewTaskSizing.control)
                .glassEffect(.regular.interactive(), in: .circle)
                .frame(width: Sizing.touch, height: Sizing.touch)
                .contentShape(.rect)
        }
        // Source order (Paste first), not the reversed order of a menu near the bottom.
        .menuOrder(.fixed)
        .disabled(model.isSent)
        .accessibilityLabel("Attach")
        .accessibilityIdentifier("taskComposer.attach")
    }
}

/// The photo and file pickers the attach menu opens, on the composer's screen.
struct NewTaskAttachPickers: ViewModifier {
    let model: NewTaskModel
    @Bindable var attaching: NewTaskAttaching

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $attaching.choosingPhotos, selection: $attaching.photoItems,
                          maxSelectionCount: max(1, NewTaskDraft.imageLimit - model.shown.images.count), matching: .images)
            .fileImporter(isPresented: $attaching.choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { Task { await attaching.addFiles(urls, to: model) } }
            }
            .onChange(of: attaching.photoItems) { _, items in
                guard !items.isEmpty else { return }
                attaching.photoItems = []
                Task { await attaching.addPhotos(items, to: model) }
            }
    }
}

/// The strip of attached photos and files above the controls, with what is still being read and
/// why something wasn't added.
struct NewTaskAttachmentStrip: View {
    let model: NewTaskModel
    let attaching: NewTaskAttaching

    /// Whether there is anything to show.
    static func shows(_ model: NewTaskModel, _ attaching: NewTaskAttaching) -> Bool {
        !model.shown.images.isEmpty || !model.shown.files.isEmpty || attaching.loadingPhotos > 0 || attaching.fileRefusal != nil
    }

    var body: some View {
        let draft = model.shown
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.snug) {
                    ForEach(draft.images) { image in
                        NewTaskImageThumb(image: image) { model.draft.images.removeAll { $0.id == image.id } }
                    }
                    ForEach(draft.files) { file in
                        NewTaskFileChip(file: file) { model.draft.files.removeAll { $0.id == file.id } }
                    }
                    ForEach(0..<attaching.loadingPhotos, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: Radius.avatar, style: .continuous)
                            .fill(Palette.fill)
                            .frame(width: NewTaskSizing.attachment, height: NewTaskSizing.attachment)
                            .overlay { Spinner() }
                            .padding(.top, NewTaskSizing.attachmentOverhang)
                    }
                }
                .padding(.horizontal, Spacing.l)
            }
            .accessibilityIdentifier("taskComposer.attachments")
            if let refusal = attaching.fileRefusal {
                Text(refusal)
                    .font(Typeface.meta)
                    .foregroundStyle(Palette.dangerText)
                    .padding(.horizontal, Spacing.l)
                    .accessibilityIdentifier("taskComposer.fileRefusal")
            }
            if draft.images.count >= NewTaskDraft.imageLimit {
                Text("\(NewTaskDraft.imageLimit) of \(NewTaskDraft.imageLimit) photos. A task takes up to \(NewTaskDraft.imageLimit).")
                    .font(Typeface.meta)
                    .foregroundStyle(Palette.label2)
                    .padding(.horizontal, Spacing.l)
                    .accessibilityIdentifier("taskComposer.photosFull")
            }
        }
    }
}

/// The remove button in an attachment's top trailing corner: a small glyph in a 44 pt target.
private struct NewTaskRemoveButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(NewTaskPalette.removeCross, NewTaskPalette.removeDisc)
                .font(NewTaskTypeface.removeGlyph)
                .frame(width: Sizing.touch, height: Sizing.touch, alignment: .topTrailing)
                .contentShape(.rect)
        }
        .buttonStyle(.pressFill)
        .offset(x: NewTaskSizing.attachmentOverhang, y: -NewTaskSizing.attachmentOverhang)
        .accessibilityLabel(label)
    }
}

/// One attached photo with its remove button.
struct NewTaskImageThumb: View {
    let image: NewTaskAttachment
    let remove: () -> Void
    @State private var thumbnail: UIImage?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                } else {
                    Palette.fill.color
                }
            }
            .frame(width: NewTaskSizing.attachment, height: NewTaskSizing.attachment)
            .clipShape(RoundedRectangle(cornerRadius: Radius.avatar, style: .continuous))
            .padding(.top, NewTaskSizing.attachmentOverhang)
            .padding(.trailing, NewTaskSizing.attachmentOverhang)
            NewTaskRemoveButton(label: "Remove photo", action: remove)
        }
        .task(id: image.id) {
            thumbnail = await NewTaskImageEncoder.thumbnail(image.data, side: NewTaskSizing.thumbnailPixels)
        }
        .accessibilityIdentifier("taskComposer.photo")
    }
}

/// One attached file: a document symbol and its name, with its remove button.
struct NewTaskFileChip: View {
    let file: NewTaskAttachment
    let remove: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            HStack(spacing: Spacing.s) {
                Image(systemName: "doc")
                    .foregroundStyle(Palette.label2)
                    .accessibilityHidden(true)
                Text(file.name)
                    .font(NewTaskTypeface.fileName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: NewTaskSizing.fileNameWidth, alignment: .leading)
            }
            .padding(.horizontal, Spacing.m)
            .frame(height: NewTaskSizing.attachment)
            .background(Palette.fill, in: RoundedRectangle(cornerRadius: Radius.avatar, style: .continuous))
            .padding(.top, NewTaskSizing.attachmentOverhang)
            .padding(.trailing, NewTaskSizing.attachmentOverhang)
            NewTaskRemoveButton(label: "Remove \(file.name)", action: remove)
        }
        .accessibilityIdentifier("taskComposer.file")
    }
}
