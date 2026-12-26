import Foundation
import Combine

@MainActor
public final class AGSettingsStore: ObservableObject {
    @Published public var renderConfig: AGRenderConfiguration = .naturalDefault
    @Published public var overlays: AGOverlaySettings = AGOverlaySettings()
    @Published public var captureFormat: AGCaptureFormat = .heif
    @Published public var aspectRatio: AGAspectRatio = .fourThree
    @Published public var resolution: AGResolutionPreference = .balanced24MP
    @Published public var livePhotoEnabled: Bool = false
    @Published public var timerSeconds: Int = 0
    @Published public var hapticsEnabled: Bool = true
    @Published public var preserveOriginals: Bool = true
    @Published public var mirrorFrontCamera: Bool = true
    @Published public var previewFitMode: IGPreviewFitMode = .fit
    @Published public var centerStage: IGCenterStageSettings = IGCenterStageSettings()
    @Published public var autoUnlockStyles3OnSave: Bool = false
    @Published public var useZeroShutterLag: Bool = true
    @Published public var astroMaxSeconds: Double = 24.0
    @Published public var topShotEnabled: Bool = true
    @Published public var intervalometerSeconds: Double = 3.0
    @Published public var intervalometerCount: Int = 5
    @Published public var exposureBracketCount: Int = 3
    @Published public var focusBracketCount: Int = 5
    @Published public var longExposureDurationSeconds: Double = 4.0
    @Published public var longExposureMode: AGLongExposureMode = .waterSmoothing
    @Published public var videoResolution: AGVideoResolution = .k4
    @Published public var videoFPS: Int = 30
    @Published public var videoCodec: AGVideoCodec = .hevc
    @Published public var videoColorProfile: AGVideoColorProfile = .sdr
    @Published public var videoStabilizationEnabled: Bool = true
    @Published public var videoLiveBeautyEnabled: Bool = false
    @Published public var recordToExternalStorage: Bool = false
    @Published public var externalStoragePath: String? = nil
    @Published public var savedCameraPresets: [AGCameraPreset] = []
    @Published public var savedRecipes: [AGFilmRecipe] = []
    @Published public var favoriteLookIDs: Set<String> = []

    private let defaults: UserDefaults
    private let recipesKey = "ag.savedRecipes.v1"
    private let presetsKey = "ag.cameraPresets.v1"
    private let configKey = "ag.lastRenderConfig.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    public func load() {
        let decoder = JSONDecoder()
        if let data = defaults.data(forKey: configKey),
           let cfg = try? decoder.decode(AGRenderConfiguration.self, from: data) {
            renderConfig = cfg
        }
        if let data = defaults.data(forKey: recipesKey),
           let recipes = try? decoder.decode([AGFilmRecipe].self, from: data) {
            savedRecipes = recipes
        }
        if let data = defaults.data(forKey: presetsKey),
           let presets = try? decoder.decode([AGCameraPreset].self, from: data) {
            savedCameraPresets = presets
        }
        if defaults.object(forKey: "ag.hapticsEnabled") != nil {
            hapticsEnabled = defaults.bool(forKey: "ag.hapticsEnabled")
            AGHaptics.isEnabled = hapticsEnabled
        }
    }

    public func save() {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(renderConfig) {
            defaults.set(data, forKey: configKey)
        }
        if let data = try? encoder.encode(savedRecipes) {
            defaults.set(data, forKey: recipesKey)
        }
        if let data = try? encoder.encode(savedCameraPresets) {
            defaults.set(data, forKey: presetsKey)
        }
        defaults.set(hapticsEnabled, forKey: "ag.hapticsEnabled")
        AGHaptics.isEnabled = hapticsEnabled
    }

    public func applyProcessingMode(_ mode: AGProcessingMode) {
        renderConfig.processingMode = mode
        switch mode {
        case .pure:
            renderConfig.processingIntensity = 0.0
            renderConfig.dynamicRangeLevel = .off
            renderConfig.hdrLevel = .off
            if captureFormat == .heif {
                captureFormat = .bayerRAW
            }
        case .natural:
            renderConfig.processingIntensity = 50.0
            renderConfig.dynamicRangeLevel = .light
            renderConfig.hdrLevel = .auto
        case .smartHDR:
            renderConfig.processingIntensity = 65.0
            renderConfig.dynamicRangeLevel = .medium
            if renderConfig.hdrLevel == .off {
                renderConfig.hdrLevel = .medium
            }
        }
        save()
    }

    public func saveRecipe(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let recipe = AGFilmRecipe(name: trimmed, style: renderConfig.style, grading: renderConfig.grading)
        savedRecipes.insert(recipe, at: 0)
        save()
    }

    public func deleteRecipe(id: UUID) {
        savedRecipes.removeAll { $0.id == id }
        save()
    }

    public func applyRecipe(_ recipe: AGFilmRecipe) {
        renderConfig.style = recipe.style
        renderConfig.grading = recipe.grading
        save()
    }

    public func saveCameraPreset(_ preset: AGCameraPreset) {
        savedCameraPresets.insert(preset, at: 0)
        save()
    }

    public func deleteCameraPreset(id: UUID) {
        savedCameraPresets.removeAll { $0.id == id }
        save()
    }

    public func applyFaceRetouchPreset(_ preset: AGFaceRetouchPreset) {
        renderConfig.beauty.apply(preset: preset)
        if preset == .smooth {
            renderConfig.style.texturePreset = .softSkin
            renderConfig.style.textureIntensity = max(renderConfig.style.textureIntensity, 0.6)
        } else if preset == .natural {
            renderConfig.style.texturePreset = .naturalTexture
        }
        save()
    }

    public func exportPresetJSON(name: String) -> Data? {
        let preset = IGConfigPreset(
            name: name,
            renderConfig: renderConfig,
            preferredCaptureFormat: captureFormat,
            preferredAspectRatio: aspectRatio
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(preset)
    }

    @discardableResult
    public func importPresetJSON(_ data: Data) -> IGConfigPreset? {
        guard let preset = try? JSONDecoder().decode(IGConfigPreset.self, from: data) else {
            return nil
        }
        renderConfig = preset.renderConfig
        captureFormat = preset.preferredCaptureFormat
        aspectRatio = preset.preferredAspectRatio
        save()
        return preset
    }
}
