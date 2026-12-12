import AgenthesiaCore
import AppKit
import CoreTransferable
import ImageIO
import UniformTypeIdentifiers

/// One attachment per pasteboard item. A file and its preview describe the same thing.
enum ComposerAttachment: Transferable, Equatable {
    case file(URL)
    case image(Data, extension: String)

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .fileURL) { data in
            guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return .file(url)
        }
        representation(.png)
        representation(.jpeg)
        representation(.gif)
        representation(.webP)
        representation(.heic)
        representation(.tiff)
    }

    private static func representation(_ type: UTType) -> DataRepresentation<Self> {
        DataRepresentation(importedContentType: type) { data in
            guard let image = image(from: data) else { throw CocoaError(.fileReadCorruptFile) }
            return image
        }
    }

    private static let imageTypes = importedContentTypes().filter { $0.conforms(to: .image) }
    static let pasteboardTypes: [NSPasteboard.PasteboardType] =
        [.fileURL] + imageTypes.map { .init($0.identifier) }

    @MainActor static func read(_ pasteboard: NSPasteboard) -> [Self] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            if let path = item.string(forType: .fileURL) ?? item.string(forType: .URL),
                let url = URL(string: path), url.isFileURL
            {
                return .file(url)
            }
            for type in pasteboardTypes.dropFirst() where item.types.contains(type) {
                if let data = item.data(forType: type), let image = image(from: data) { return image }
            }
            return nil
        }
    }

    /// Preserve original encodings, including animated images. A native screenshot may only offer TIFF;
    /// use lossless PNG there so agents without a TIFF reader can open it.
    private static func image(from data: Data) -> Self? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
            imageTypes.contains(type), let ext = type.preferredFilenameExtension,
            CGImageSourceGetCount(source) > 0, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return nil }
        guard type == .tiff else { return .image(data, extension: ext) }
        guard let bitmap = NSBitmapImageRep(data: data),
            let png = bitmap.representation(using: .png, properties: [:])
        else { return nil }
        return .image(png, extension: "png")
    }
}

extension SessionWindowModel {
    /// Shared by the text view and the rest of its card. Refuse stale drops before creating any files.
    func attach(_ items: [ComposerAttachment], to session: SessionController? = nil) {
        let folder: URL?
        if let session {
            guard !showingSetup, displayed === session, composer.editingQueueID == nil, dockedInput(session) == nil
            else { return }
            folder = sessions.imageFolder(for: session.session, withoutProject: displaysSessionWithoutProject)
        } else {
            guard inDraft, !draftNeedsAgent else { return }
            folder = nil
        }
        var prompt = session == nil ? draft : composer.message
        for item in items {
            switch item {
            case .file(let url): ComposerInput.add([url], to: &prompt.attachments)
            case .image(let data, let ext):
                do { try prompt.attachImage(data, extension: ext, in: folder) } catch {
                    let message = "Cannot attach the image. \(error.localizedDescription)"
                    if session == nil { draftError = message } else { errorMessage = message }
                }
            }
        }
        if session == nil { draft = prompt } else { composer.message = prompt }
    }
}
