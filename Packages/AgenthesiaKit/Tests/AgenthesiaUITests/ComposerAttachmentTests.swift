import AppKit
import CoreTransferable
import Testing
import UniformTypeIdentifiers

@testable import AgenthesiaUI

@MainActor @Suite struct ComposerAttachmentTests {
    static func data(_ format: NSBitmapImageRep.FileType) throws -> Data {
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 2,
                pixelsHigh: 2,
                bitsPerSample: 8,
                samplesPerPixel: 3,
                hasAlpha: false,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        bitmap.bitmapData?[0] = 255
        return try #require(bitmap.representation(using: format, properties: [:]))
    }

    @Test func pasteKeepsOneRepresentationPerItemInOrder() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let file = URL(filePath: "/tmp/a file.txt")
        let png = try Self.data(.png), jpeg = try Self.data(.jpeg), tiff = try Self.data(.tiff)
        let photo = NSPasteboardItem()
        photo.setData(jpeg, forType: .init(UTType.jpeg.identifier))
        let preview = NSPasteboardItem()
        preview.setData(tiff, forType: .tiff)
        preview.setString(file.absoluteString, forType: .fileURL)
        let screenshot = NSPasteboardItem()
        screenshot.setData(tiff, forType: .tiff)
        screenshot.setData(png, forType: .png)
        screenshot.setString("fallback", forType: .string)
        #expect(board.writeObjects([photo, preview, screenshot]))
        let view = FileTextView(usingTextLayoutManager: true)
        view.isRichText = false
        view.string = "keep"
        var received: [ComposerAttachment] = []
        view.onAttachments = { received += $0 }
        #expect(view.readSelection(from: board))
        #expect(view.string == "keep")
        #expect(
            received == [
                .image(jpeg, extension: try #require(UTType.jpeg.preferredFilenameExtension)), .file(file),
                .image(png, extension: "png"),
            ]
        )
    }

    @Test func tiffOnlyBecomesAPNGAndInvalidDataDoesNotAttach() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setData(try Self.data(.tiff), forType: .tiff)
        let view = FileTextView(usingTextLayoutManager: true)
        view.isRichText = false
        var received: [ComposerAttachment] = []
        view.onAttachments = { received += $0 }
        #expect(view.readSelection(from: board))
        guard case .image(let bytes, "png") = received.first else {
            Issue.record("Expected a PNG attachment")
            return
        }
        #expect(bytes.starts(with: [137, 80, 78, 71]))
        #expect(NSBitmapImageRep(data: bytes)?.pixelsWide == 2)
        view.isEditable = false
        #expect(!view.takeFiles(from: board))
        view.isEditable = true
        view.onAttachments = nil
        #expect(!view.takeFiles(from: board))
        view.onAttachments = { received += $0 }
        board.clearContents()
        board.setData(Data("broken".utf8), forType: .png)
        #expect(!view.takeFiles(from: board))
        board.clearContents()
        board.setString("plain", forType: .string)
        #expect(view.readSelection(from: board))
        #expect(view.string == "plain" && received.count == 1)
    }

    @Test func cardDropAcceptsImagesAndPrefersAFileToItsPreview() async throws {
        let png = try Self.data(.png)
        func load(_ provider: NSItemProvider) async throws -> ComposerAttachment {
            try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadTransferable(type: ComposerAttachment.self) { continuation.resume(with: $0) }
            }
        }
        let screenshot = NSItemProvider()
        let tiff = try Self.data(.tiff)
        screenshot.registerDataRepresentation(for: .tiff, visibility: .all) { done in
            done(tiff, nil)
            return nil
        }
        screenshot.registerDataRepresentation(for: .png, visibility: .all) { done in
            done(png, nil)
            return nil
        }
        #expect(try await load(screenshot) == .image(png, extension: "png"))
        let file = URL(filePath: "/tmp/original file.png")
        let preview = NSItemProvider()
        preview.registerDataRepresentation(for: .png, visibility: .all) { done in
            done(png, nil)
            return nil
        }
        preview.registerDataRepresentation(for: .fileURL, visibility: .all) { done in
            done(file.dataRepresentation, nil)
            return nil
        }
        #expect(try await load(preview) == .file(file))
        let generic = NSItemProvider()
        generic.registerDataRepresentation(for: .url, visibility: .all) { done in
            done(file.dataRepresentation, nil)
            return nil
        }
        #expect(try await load(generic) == .file(file))
        let web = NSItemProvider()
        web.registerDataRepresentation(for: .url, visibility: .all) { done in
            done(Data("https://example.com/image.png".utf8), nil)
            return nil
        }
        await #expect(throws: (any Error).self) { try await load(web) }
    }
}
