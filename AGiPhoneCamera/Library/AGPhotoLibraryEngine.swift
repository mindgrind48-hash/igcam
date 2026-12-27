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

/// Manages PhotoKit saving and the non-destructive local vault.
/// A vault item is not published until every required local file and the index are persisted.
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

    /// Persists all required local resources first. If any required write or index update fails,
    /// every file created for this capture is removed and no library item is published.
    /// PhotoKit is attempted only after the local vault transaction has committed.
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
    ) async throws -> AGVaultItem {
        guard !renderedData.isEmpty, !originalData.isEmpty else {
            let err = Self.vaultError("The rendered or original image data is empty.")
            lastSaveError = err.localizedDescription
            throw err
        }

        let id = UUID()
        let renderedExtension = format.isRAW
            ? (renderedData == rawData ? "dng" : "heic")
            : format.fileExtension
        let fileName = "\(id.uuidString).\(renderedExtension)"
        let originalExtension = (rawData != nil && rawData == originalData) ? "dng" : renderedExtension
        let originalFileName = "\(id.uuidString)_orig.\(originalExtension)"
        let rawFileName: String? = rawData == nil ? nil : "\(id.uuidString).dng"
        let sidecarFileName = "\(id.uuidString).agrecipe.json"

        // Use a path-keyed payload map so identical rendered/RAW paths are written once.
        var payloads: [String: Data] = [
            fileName: renderedData,
            originalFileName: originalData
        ]
        if let rawData, let rawFileName {
            if let existing = payloads[rawFileName], existing != rawData {
                let err = Self.vaultError("The rendered and RAW resources resolve to the same vault filename but contain different data.")
                lastSaveError = err.localizedDescription
                throw err
            }
            payloads[rawFileName] = rawData
        }

        let encodedRecipe: Data
        do {
            encodedRecipe = try JSONEncoder().encode(recipe)
        } catch {
            let err = Self.vaultError("Could not encode the edit recipe: \(error.localizedDescription)")
            lastSaveError = err.localizedDescription
            throw err
        }
        payloads[sidecarFileName] = encodedRecipe

        var createdURLs: [URL] = []
        do {
            try FileManager.default.createDirectory(
                at: vaultDirectory,
                withIntermediateDirectories: true
            )
            for (name, data) in payloads {
                let destination = vaultDirectory.appendingPathComponent(name, isDirectory: false)
                try data.write(to: destination, options: .atomic)
                createdURLs.append(destination)
            }
        } catch {
            Self.removeFiles(createdURLs)
            let err = Self.vaultError("Could not persist the capture in the local vault: \(error.localizedDescription)")
            lastSaveError = err.localizedDescription
            AGLogger.library.error("Failed persisting vault capture \(fileName): \(error.localizedDescription)")
            throw err
        }

        let item = AGVaultItem(
            id: id,
            createdAt: Date(),
            fileName: fileName,
            originalFileName: originalFileName,
            rawFileName: rawFileName,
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
            photoKitLocalIdentifier: nil
        )

        let previousItems = items
        items.insert(item, at: 0)
        do {
            try persistIndexStrict()
        } catch {
            items = previousItems
            Self.removeFiles(createdURLs)
            let err = Self.vaultError("The capture files were written, but the vault index could not be committed: \(error.localizedDescription)")
            lastSaveError = err.localizedDescription
            AGLogger.library.error("Failed committing vault index for \(fileName): \(error.localizedDescription)")
            throw err
        }
        lastSaveError = nil

        // PhotoKit failure does not invalidate a safely committed local vault capture.
        // Callers needing guaranteed Photos export must inspect `returnedItem.photoKitLocalIdentifier`.
        if saveToSystemPhotos {
            let localIdentifier = await saveToPhotos(
                primaryData: renderedData,
                rawData: rawData,
                livePhotoMovieURL: livePhotoMovieURL
            )
            if let localIdentifier,
               let index = items.firstIndex(where: { $0.id == id }) {
                items[index].photoKitLocalIdentifier = localIdentifier
                do {
                    try persistIndexStrict()
                } catch {
                    items[index].photoKitLocalIdentifier = nil
                    AGLogger.library.error("Could not persist PhotoKit identifier for \(fileName): \(error.localizedDescription)")
                }
            }
        }

        guard let committedItem = items.first(where: { $0.id == id }) else {
            Self.removeFiles(createdURLs)
            let err = Self.vaultError("The vault item disappeared immediately after its index commit.")
            lastSaveError = err.localizedDescription
            throw err
        }
        latestThumbnail = Self.downsampleThumbnail(from: renderedData, maxPixelSize: 220)
            ?? loadThumbnail(for: committedItem, maxDimension: 220)
        return committedItem
    }

    public func saveVideoToPhotos(url: URL) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { success, error in
                if let error {
                    AGLogger.library.error("PhotoKit video save failed: \(error.localizedDescription)")
                }
                continuation.resume(returning: success)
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

    public static func downsampleThumbnail(from data: Data, maxPixelSize: Int = 220) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    public func loadThumbnail(for item: AGVaultItem, maxDimension: CGFloat = 420) -> UIImage? {
        let url = urlForRendered(item)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(64, maxDimension.rounded()))
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    public func updateRating(id: UUID, rating: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].rating = AGMath.clamp(rating, min: 0, max: 5)
        persistIndex()
    }

    public func toggleFavorite(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isFavorite.toggle()
        persistIndex()
    }

    public func updateRecipe(id: UUID, recipe: AGRenderConfiguration, updatedRenderedData: Data?) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if let updatedRenderedData {
            do {
                try updatedRenderedData.write(to: urlForRendered(items[index]), options: .atomic)
            } catch {
                AGLogger.library.error("Failed updating rendered image: \(error.localizedDescription)")
                return
            }
        }
        do {
            let sidecar = try JSONEncoder().encode(recipe)
            try sidecar.write(
                to: vaultDirectory.appendingPathComponent("\(id.uuidString).agrecipe.json"),
                options: .atomic
            )
        } catch {
            AGLogger.library.error("Failed updating recipe sidecar: \(error.localizedDescription)")
            return
        }
        let previous = items[index].recipe
        items[index].recipe = recipe
        do {
            try persistIndexStrict()
        } catch {
            items[index].recipe = previous
            AGLogger.library.error("Failed persisting updated recipe index: \(error.localizedDescription)")
        }
    }

    public func deleteItem(id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: urlForRendered(item))
        try? FileManager.default.removeItem(at: urlForOriginal(item))
        try? FileManager.default.removeItem(at: vaultDirectory.appendingPathComponent("\(id.uuidString).agrecipe.json"))
        if let rawURL = urlForRAW(item) { try? FileManager.default.removeItem(at: rawURL) }
        items.removeAll { $0.id == id }
        persistIndex()
    }

    public func filteredItems(searchText: String, favoritesOnly: Bool, rawOnly: Bool, minRating: Int) -> [AGVaultItem] {
        items.filter { item in
            if favoritesOnly && !item.isFavorite { return false }
            if rawOnly && !item.isRAW { return false }
            if item.rating < minRating { return false }
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !query.isEmpty {
                let haystack = ([item.lensLabel, item.processingMode.rawValue, item.recipe.style.look.rawValue] + item.tags)
                    .joined(separator: " ").lowercased()
                if !haystack.contains(query) { return false }
            }
            return true
        }
    }

    private func saveToPhotos(primaryData: Data, rawData: Data?, livePhotoMovieURL: URL?) async -> String? {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return nil }
        var placeholderIdentifier: String?
        let success: Bool = await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                if let rawData, rawData != primaryData {
                    request.addResource(with: .photo, data: primaryData, options: nil)
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = false
                    request.addResource(with: .alternatePhoto, data: rawData, options: options)
                } else {
                    request.addResource(with: .photo, data: primaryData, options: nil)
                }
                if let movieURL = livePhotoMovieURL {
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = false
                    request.addResource(with: .pairedVideo, fileURL: movieURL, options: options)
                }
                placeholderIdentifier = request.placeholderForCreatedAsset?.localIdentifier
            }) { success, error in
                if let error { AGLogger.library.error("PhotoKit save failed: \(error.localizedDescription)") }
                continuation.resume(returning: success)
            }
        }
        return success ? placeholderIdentifier : nil
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([AGVaultItem].self, from: data) else {
            items = []
            return
        }
        items = decoded.sorted { $0.createdAt > $1.createdAt }
        if let firstItem = items.first {
            latestThumbnail = loadThumbnail(for: firstItem, maxDimension: 180)
        }
    }

    private func persistIndexStrict() throws {
        let data = try JSONEncoder().encode(items)
        try data.write(to: indexURL, options: .atomic)
    }

    private func persistIndex() {
        do {
            try persistIndexStrict()
        } catch {
            AGLogger.library.error("Failed persisting vault index: \(error.localizedDescription)")
        }
    }

    private static func removeFiles(_ urls: [URL]) {
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func vaultError(_ message: String) -> NSError {
        NSError(
            domain: "com.mindgrind.igcam.vault",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
