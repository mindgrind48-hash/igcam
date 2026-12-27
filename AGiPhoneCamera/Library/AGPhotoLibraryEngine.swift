import Foundation
import Photos
import UIKit
import ImageIO
import Combine

public struct AGVaultItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let fileName: String           // Processed image file (or DNG)
    public let originalFileName: String   // Untouched original preserved for non-destructive edits!
    public let rawFileName: String?       // Optional paired Bayer/ProRAW DNG
    public let isRAW: Bool
    public let isLivePhoto: Bool
    public let groupID: UUID?             // Burst / bracket grouping
    public let groupLabel: String?
    public var rating: Int                // 0...5 stars
    public var isFavorite: Bool
    public var tags: [String]
    public var lensLabel: String
    public var iso: Double?
    public var shutterSeconds: Double?
    public var fNumber: Double?
    public var focalLengthMM: Double?
    public var whiteBalanceKelvin: Double?
    public var processingMode: AGProcessingMode
    public var recipe: AGRenderConfiguration
    public var photoKitLocalIdentifier: String?
}

/// Manages both PhotoKit saving and AG's non-destructive local vault (preserving original files + JSON edit recipes).
@MainActor
public final class AGPhotoLibraryEngine: ObservableObject {
    @Published public private(set) var items: [AGVaultItem] = []
    @Published public private(set) var photoAuthorizationStatus: PHAuthorizationStatus = .notDetermined
    @Published public private(set) var latestThumbnail: UIImage? = nil
    @Published public private(set) var lastSaveError: String? = nil

    public let vaultDirectory: URL
    private let indexURL: URL

    public init(directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("AGVault", isDirectory: true)
        self.vaultDirectory = root
        self.indexURL = root.appendingPathComponent("vault_index.json")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        loadIndex()
    }

    public func requestPhotoLibraryPermission() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        photoAuthorizationStatus = status
    }

    public func saveCapture(
        renderedData: Data,
        originalData: Data,
        rawData: Data?,
        format: AGCaptureFormat,
        livePhotoMovieURL: URL?,
        lensLabel: String,
        metadata: AGRAWMetadataSummary?,
        recipe: AGRenderConfiguration,
        groupID: UUID? = nil,
        groupLabel: String? = nil,
        saveToSystemPhotos: Bool = true
    ) async -> AGVaultItem? {
        let id = UUID()
        let ext = format.isRAW ? (renderedData == rawData ? "dng" : "heic") : format.fileExtension
        let fileName = "\(id.uuidString).\(ext)"
        let origName = "\(id.uuidString)_orig.\(rawData != nil && rawData == originalData ? "dng" : ext)"
        let rawName: String? = rawData != nil ? "\(id.uuidString).dng" : nil
        let renderedURL = vaultDirectory.appendingPathComponent(fileName)
        let originalURL = vaultDirectory.appendingPathComponent(origName)
        let rawURL = rawName.map { vaultDirectory.appendingPathComponent($0) }
        let sidecarURL = vaultDirectory.appendingPathComponent("\(id.uuidString).agrecipe.json")

        var writtenURLs: [URL] = []
        do {
            try renderedData.write(to: renderedURL, options: .atomic)
            writtenURLs.append(renderedURL)
            try originalData.write(to: originalURL, options: .atomic)
            writtenURLs.append(originalURL)
            if let rawData, let rawURL {
                try rawData.write(to: rawURL, options: .atomic)
                writtenURLs.append(rawURL)
            }
        } catch {
            // Roll back partially written files and never insert a broken vault entry!
            for url in writtenURLs {
                try? FileManager.default.removeItem(at: url)
            }
            try? FileManager.default.removeItem(at: sidecarURL)
            lastSaveError = error.localizedDescription
            AGLogger.library.error("Failed persisting vault capture \(fileName): \(error.localizedDescription)")
            return nil
        }
        lastSaveError = nil

        // Write JSON sidecar alongside original for portable non-destructive editing (non-fatal warning if skipped)
        do {
            let sidecar = try JSONEncoder().encode(recipe)
            try sidecar.write(to: sidecarURL, options: .atomic)
        } catch {
            AGLogger.library.warning("Failed writing recipe sidecar \(sidecarURL.lastPathComponent): \(error.localizedDescription)")
        }

        var localID: String?
        if saveToSystemPhotos {
            localID = await saveToPhotos(
                primaryData: renderedData,
                rawData: rawData,
                livePhotoMovieURL: livePhotoMovieURL
            )
        }

        let item = AGVaultItem(
            id: id,
            createdAt: Date(),
            fileName: fileName,
            originalFileName: origName,
            rawFileName: rawName,
            isRAW: rawData != nil || format.isRAW,
            isLivePhoto: livePhotoMovieURL != nil,
            groupID: groupID,
            groupLabel: groupLabel,
            rating: 0,
            isFavorite: false,
            tags: [recipe.processingMode.rawValue, recipe.style.look.shortName],
            lensLabel: lensLabel,
            iso: metadata?.iso,
            shutterSeconds: metadata?.shutterSeconds,
            fNumber: metadata?.fNumber,
            focalLengthMM: metadata?.focalLengthMM,
            whiteBalanceKelvin: recipe.grading.temperatureKelvin,
            processingMode: recipe.processingMode,
            recipe: recipe,
            photoKitLocalIdentifier: localID
        )

        items.insert(item, at: 0)
        persistIndex()
        latestThumbnail = Self.downsampleThumbnail(from: renderedData, maxPixelSize: 220) ?? loadThumbnail(for: item, maxDimension: 220)
        return item
    }

    public func saveVideoToPhotos(url: URL) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        return await withCheckedContinuation { cont in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, error in
                if let error {
                    AGLogger.library.error("PhotoKit video save failed: \(error.localizedDescription)")
                }
                cont.resume(returning: ok)
            }
        }
    }

    public func saveImageDataToPhotos(_ data: Data) async -> Bool {
        (await saveToPhotos(primaryData: data, rawData: nil, livePhotoMovieURL: nil)) != nil
    }

    public func urlForRendered(_ item: AGVaultItem) -> URL {
        vaultDirectory.appendingPathComponent(item.fileName)
    }

    public func urlForOriginal(_ item: AGVaultItem) -> URL {
        vaultDirectory.appendingPathComponent(item.originalFileName)
    }

    public func urlForRAW(_ item: AGVaultItem) -> URL? {
        item.rawFileName.map { vaultDirectory.appendingPathComponent($0) }
    }

    /// Fast low-memory thumbnail decoder using `CGImageSourceCreateThumbnailAtIndex`
    /// so saving or browsing 48MP photos never decodes the full bitmap onto `@MainActor`.
    public static func downsampleThumbnail(from data: Data, maxPixelSize: Int = 220) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    public func loadThumbnail(for item: AGVaultItem, maxDimension: CGFloat = 420) -> UIImage? {
        let url = urlForRendered(item)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(64, maxDimension.rounded()))
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    public func updateRating(id: UUID, rating: Int) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].rating = AGMath.clamp(rating, min: 0, max: 5)
        persistIndex()
    }

    public func toggleFavorite(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isFavorite.toggle()
        persistIndex()
    }

    public func updateRecipe(id: UUID, recipe: AGRenderConfiguration, updatedRenderedData: Data?) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].recipe = recipe
        if let updatedRenderedData {
            try? updatedRenderedData.write(to: urlForRendered(items[idx]), options: .atomic)
        }
        if let sidecar = try? JSONEncoder().encode(recipe) {
            try? sidecar.write(to: vaultDirectory.appendingPathComponent("\(id.uuidString).agrecipe.json"), options: .atomic)
        }
        persistIndex()
    }

    public func deleteItem(id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: urlForRendered(item))
        try? FileManager.default.removeItem(at: urlForOriginal(item))
        try? FileManager.default.removeItem(at: vaultDirectory.appendingPathComponent("\(id.uuidString).agrecipe.json"))
        if let raw = urlForRAW(item) { try? FileManager.default.removeItem(at: raw) }
        items.removeAll { $0.id == id }
        persistIndex()
    }

    public func filteredItems(searchText: String, favoritesOnly: Bool, rawOnly: Bool, minRating: Int) -> [AGVaultItem] {
        items.filter { item in
            if favoritesOnly && !item.isFavorite { return false }
            if rawOnly && !item.isRAW { return false }
            if item.rating < minRating { return false }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !q.isEmpty {
                let haystack = ([item.lensLabel, item.processingMode.rawValue, item.recipe.style.look.rawValue] + item.tags)
                    .joined(separator: " ").lowercased()
                if !haystack.contains(q) { return false }
            }
            return true
        }
    }

    private func saveToPhotos(primaryData: Data, rawData: Data?, livePhotoMovieURL: URL?) async -> String? {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return nil }
        var placeholderID: String?
        let ok: Bool = await withCheckedContinuation { cont in
            PHPhotoLibrary.shared().performChanges({
                let req = PHAssetCreationRequest.forAsset()
                if let rawData, rawData != primaryData {
                    req.addResource(with: .photo, data: primaryData, options: nil)
                    let opt = PHAssetResourceCreationOptions()
                    opt.shouldMoveFile = false
                    req.addResource(with: .alternatePhoto, data: rawData, options: opt)
                } else {
                    req.addResource(with: .photo, data: primaryData, options: nil)
                }
                if let movie = livePhotoMovieURL {
                    let opt = PHAssetResourceCreationOptions()
                    opt.shouldMoveFile = false
                    req.addResource(with: .pairedVideo, fileURL: movie, options: opt)
                }
                placeholderID = req.placeholderForCreatedAsset?.localIdentifier
            }) { success, error in
                if let error { AGLogger.library.error("PhotoKit save failed: \(error.localizedDescription)") }
                cont.resume(returning: success)
            }
        }
        return ok ? placeholderID : nil
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([AGVaultItem].self, from: data) else {
            items = []
            return
        }
        items = decoded.sorted { $0.createdAt > $1.createdAt }
        if let first = items.first {
            latestThumbnail = loadThumbnail(for: first, maxDimension: 180)
        }
    }

    private func persistIndex() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }
}
