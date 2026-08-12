import Foundation
import UIKit

/// Where report photos live on disk.
///
/// Photos are held as file paths rather than as blobs in SwiftData: they go to
/// CloudKit as `CKAsset`, which needs a file URL anyway, and a few hundred KB of
/// JPEG per report would make every fetch of the local store drag them along.
///
/// Application Support rather than Caches — the system may empty Caches whenever
/// it likes, and a photo waiting in the outbox for a signal that hasn't arrived
/// yet must survive that.
enum PhotoStore {

    /// Big enough to see whether a ramp exists, small enough to upload on
    /// cellular from a stairwell. Reports are taken standing in the way of other
    /// people; the upload has to finish before they give up on it.
    private static let maxDimension: CGFloat = 1600
    private static let jpegQuality: CGFloat = 0.7

    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
            .appendingPathComponent("photos", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// Downscales, re-encodes as JPEG and returns the path. Nil when the image
    /// can't be encoded or written — a failed photo must never fail the report.
    static func save(_ image: UIImage) -> String? {
        guard let data = downscaled(image).jpegData(compressionQuality: jpegQuality) else {
            return nil
        }
        let url = directory.appendingPathComponent("\(UUID().uuidString).jpg")
        do {
            try data.write(to: url, options: .atomic)
            return url.path
        } catch {
            return nil
        }
    }

    /// Copies a photo that arrived from CloudKit into our own directory.
    /// `CKAsset.fileURL` points at a temporary file that is deleted as soon as
    /// the fetch's records go out of scope, so it cannot be stored as-is.
    static func adopt(_ remote: URL) -> String? {
        let url = directory.appendingPathComponent("\(UUID().uuidString).jpg")
        do {
            try FileManager.default.copyItem(at: remote, to: url)
            return url.path
        } catch {
            return nil
        }
    }

    static func load(_ path: String) -> UIImage? {
        UIImage(contentsOfFile: path)
    }

    static func delete(_ path: String) {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: path))
    }

    private static func downscaled(_ image: UIImage) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxDimension else { return image }
        let scale = maxDimension / longest
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }
}
