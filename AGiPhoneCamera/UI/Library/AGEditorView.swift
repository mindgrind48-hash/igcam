import SwiftUI
import CoreImage

public struct AGEditorView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    public let item: AGVaultItem
    @State private var recipe: AGRenderConfiguration
    @State private var geometry = AGCropGeometry()
    @State private var previewImage: UIImage?
    @State private var showingOriginal = false
    @State private var showMetadata = false
    @State private var tab = 0
    @State private var exportFormat: AGExportFormat = .heif
    @State private var rating: Int
    @State private var statusMessage: String?

    private var sourceCI: CIImage? {
        let origURL = appState.library.urlForOriginal(item)
        if let rawURL = appState.library.urlForRAW(item),
           let dev = appState.rawEngine.developRAW(url: rawURL, settings: .forNatural(intensity: recipe.processingIntensity)) {
            return dev
        }
        return CIImage(contentsOf: origURL) ?? CIImage(contentsOf: appState.library.urlForRendered(item))
    }

    public init(item: AGVaultItem) {
        self.item = item
        self._recipe = State(initialValue: item.recipe)
        self._rating = State(initialValue: item.rating)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                // Canvas
                ZStack {
                    Color.black
                    if let ui = showingOriginal ? UIImage(contentsOfFile: appState.library.urlForOriginal(item).path) : previewImage {
                        Image(uiImage: ui)
                            .resizable()
                            .scaledToFit()
                    } else {
                        ProgressView()
                    }
                    if showingOriginal {
                        Text("ORIGINAL")
                            .font(AGTheme.readoutFont(size: 10, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(AGTheme.amber, in: Capsule())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .padding(12)
                    }
                }
                .frame(maxHeight: 390)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in showingOriginal = true }
                        .onEnded { _ in showingOriginal = false }
                )

                // Rating / Favorite / Info bar
                HStack {
                    ForEach(1...5, id: \.self) { star in
                        Button {
                            rating = (rating == star) ? 0 : star
                            appState.library.updateRating(id: item.id, rating: rating)
                        } label: {
                            Image(systemName: star <= rating ? "star.fill" : "star")
                                .foregroundStyle(AGTheme.amber)
                                .font(.caption)
                        }
                    }
                    Spacer()
                    Button {
                        appState.library.toggleFavorite(id: item.id)
                    } label: {
                        Image(systemName: item.isFavorite ? "heart.fill" : "heart")
                            .foregroundStyle(item.isFavorite ? .red : AGTheme.bone)
                    }
                    Button { showMetadata.toggle() } label: {
                        Label("EXIF", systemImage: "info.circle")
                            .font(.caption.bold())
                    }
                    .foregroundStyle(AGTheme.bone)
                }
                .padding(.horizontal, 16)

                Picker("Edit", selection: $tab) {
                    Text("Tone").tag(0)
                    Text("Skin").tag(1)
                    Text("Film").tag(2)
                    Text("Portrait").tag(3)
                    Text("Crop").tag(4)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)

                ScrollView {
                    VStack(spacing: 10) {
                        switch tab {
                        case 0: toneControls
                        case 1: skinControls
                        case 2: filmControls
                        case 3: portraitControls
                        default: cropControls
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }

                if let msg = statusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(AGTheme.okGreen)
                }
            }
            .background(AGTheme.obsidian)
            .navigationTitle("igcam Editor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Save") {
                        Button("Save Non-Destructive Edit") { saveEdit() }
                        Button {
                            unlockInApplePhotos()
                        } label: {
                            Label("Unlock in Apple Photos (Styles 3)", systemImage: "sparkles")
                        }
                        Divider()
                        ForEach(AGExportFormat.allCases) { fmt in
                            Button("Export \(fmt.rawValue) to Photos") { exportToPhotos(format: fmt) }
                        }
                    }
                    .foregroundStyle(AGTheme.amber)
                }
            }
            .onAppear { rerender() }
            .onChange(of: recipe) { _, _ in rerender() }
            .onChange(of: geometry) { _, _ in rerender() }
            .sheet(isPresented: $showMetadata) {
                NavigationStack {
                    List {
                        LabeledContent("Lens", value: item.lensLabel)
                        LabeledContent("Mode", value: item.processingMode.displayName)
                        LabeledContent("Look", value: item.recipe.style.look.rawValue)
                        LabeledContent("RAW DNG", value: item.isRAW ? "Yes (preserved)" : "No")
                        if let iso = item.iso { LabeledContent("ISO", value: "\(Int(iso))") }
                        if let sh = item.shutterSeconds { LabeledContent("Shutter", value: AGMath.formatShutterDuration(sh)) }
                        if let fn = item.fNumber { LabeledContent("Aperture", value: String(format: "ƒ/%.2f", fn)) }
                        if let fl = item.focalLengthMM { LabeledContent("Focal Length", value: AGMath.formatFocalLength(fl)) }
                        if let wb = item.whiteBalanceKelvin { LabeledContent("White Balance", value: "\(Int(wb))K") }
                        LabeledContent("Captured", value: item.createdAt.formatted())
                    }
                    .navigationTitle("Metadata & EXIF")
                    .toolbar { Button("Done") { showMetadata = false } }
                }
                .presentationDetents([.medium])
            }
        }
    }

    private var toneControls: some View {
        VStack(spacing: 10) {
            AGLabeledSlider(title: "Exposure", value: $recipe.grading.exposureEV, range: -3...3, format: { AGMath.formatEV($0) + " EV" })
            AGLabeledSlider(title: "Contrast", value: $recipe.style.contrast, range: -1...1, format: { String(format: "%+.0f", $0 * 100) })
            AGLabeledSlider(title: "Highlights", value: $recipe.style.highlights, range: -1...1, format: { String(format: "%+.0f", $0 * 100) })
            AGLabeledSlider(title: "Shadows", value: $recipe.style.shadows, range: -1...1, format: { String(format: "%+.0f", $0 * 100) })
            AGLabeledSlider(title: "Temperature", value: $recipe.grading.temperatureKelvin, range: 2500...10000, format: { "\(Int($0))K" })
            AGLabeledSlider(title: "Tint", value: $recipe.grading.tintOffset, range: -100...100, format: { String(format: "%+.0f", $0) })
            AGLabeledSlider(title: "Saturation", value: $recipe.style.saturation, range: -1...1, format: { String(format: "%+.0f", $0 * 100) })
            AGLabeledSlider(title: "Sharpness", value: $recipe.grading.sharpness, range: 0...1)
            AGLabeledSlider(title: "Noise Reduction", value: $recipe.grading.noiseReduction, range: 0...1)
        }
    }

    private var skinControls: some View {
        VStack(spacing: 10) {
            Toggle("Enable Skin Engine", isOn: $recipe.beauty.isEnabled).tint(AGTheme.amber)
            AGLabeledSlider(title: "Skin Smoothing", value: $recipe.beauty.skinSmoothing, range: 0...1)
            AGLabeledSlider(title: "Texture (Pores)", value: $recipe.beauty.skinTexture, range: 0...1)
            AGLabeledSlider(title: "Blemish Reduction", value: $recipe.beauty.blemishSoftening, range: 0...1)
            AGLabeledSlider(title: "Redness Correction", value: $recipe.beauty.rednessCorrection, range: 0...1)
            AGLabeledSlider(title: "Glow", value: $recipe.beauty.glow, range: 0...1)
        }
    }

    private var filmControls: some View {
        VStack(spacing: 10) {
            Picker("Look", selection: $recipe.style.look) {
                ForEach(AGColourLook.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.menu).tint(AGTheme.amber)
            AGLabeledSlider(title: "Look Intensity", value: $recipe.style.lookIntensity, range: 0...1)
            AGLabeledSlider(title: "Film Grain", value: $recipe.style.grainStrength, range: 0...1)
            AGLabeledSlider(title: "Fade", value: $recipe.style.fade, range: 0...1)
            AGLabeledSlider(title: "Halation", value: $recipe.style.halation, range: 0...1)
            AGLabeledSlider(title: "Glow Bloom", value: $recipe.style.glowIntensity, range: 0...1)
            AGLabeledSlider(title: "Vignette", value: $recipe.grading.vignette, range: 0...1)
        }
    }

    private var portraitControls: some View {
        VStack(spacing: 10) {
            Toggle("Computational Portrait Blur", isOn: $recipe.portrait.isEnabled).tint(AGTheme.amber)
            Text("Software aperture simulation — does not alter physical lens optics.")
                .font(.caption2).foregroundStyle(AGTheme.muted)
            AGLabeledSlider(title: "Simulated Aperture", value: $recipe.portrait.simulatedFStop, range: 1.4...16.0, format: { String(format: "ƒ/%.1f", $0) })
            AGLabeledSlider(title: "Focus X", value: $recipe.portrait.focusPointX, range: 0...1)
            AGLabeledSlider(title: "Focus Y", value: $recipe.portrait.focusPointY, range: 0...1)
            Picker("Bokeh Shape", selection: $recipe.portrait.bokehShape) {
                ForEach(AGBokehShape.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Picker("Portrait Light", selection: $recipe.portrait.lightPreset) {
                ForEach(AGPortraitLightPreset.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.menu).tint(AGTheme.amber)
            Toggle("Show Depth Visualization", isOn: $recipe.portrait.showDepthMap).tint(AGTheme.amber)
        }
    }

    private var cropControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Button("Free") { geometry.aspectRatio = nil }
                    .buttonStyle(.bordered)
                ForEach(AGAspectRatio.allCases) { ratio in
                    Button(ratio.rawValue) { geometry.aspectRatio = ratio }
                        .buttonStyle(.bordered)
                        .tint(geometry.aspectRatio == ratio ? AGTheme.amber : .secondary)
                }
            }
            AGLabeledSlider(title: "Straighten", value: $geometry.straightenDegrees, range: -25...25, format: { String(format: "%+.1f°", $0) })
            AGLabeledSlider(title: "Horizontal Perspective", value: $geometry.horizontalPerspective, range: -1...1, format: { String(format: "%+.0f", $0 * 100) })
            AGLabeledSlider(title: "Vertical Perspective", value: $geometry.verticalPerspective, range: -1...1, format: { String(format: "%+.0f", $0 * 100) })
        }
    }

    private func rerender() {
        guard let src = sourceCI else { return }
        let out = appState.editor.renderEdited(originalImage: src, configuration: recipe, geometry: geometry)
        if let cg = appState.renderer.renderToCGImage(out) {
            previewImage = UIImage(cgImage: cg)
        }
    }

    private func saveEdit() {
        guard let src = sourceCI,
              let data = appState.editor.exportData(originalImage: src, configuration: recipe, geometry: geometry, format: .heif) else { return }
        appState.library.updateRecipe(id: item.id, recipe: recipe, updatedRenderedData: data)
        statusMessage = "Saved non-destructive edit (original preserved)."
        AGHaptics.success()
    }

    private func exportToPhotos(format: AGExportFormat) {
        guard let src = sourceCI,
              let data = appState.editor.exportData(originalImage: src, configuration: recipe, geometry: geometry, format: format) else { return }
        Task {
            _ = await appState.library.saveCapture(
                renderedData: data,
                originalData: data,
                rawData: nil,
                format: .heif,
                livePhotoMovieURL: nil,
                lensLabel: item.lensLabel,
                metadata: nil,
                recipe: recipe,
                groupLabel: "Export \(format.rawValue)"
            )
            statusMessage = "Exported \(format.rawValue) to Photos."
            AGHaptics.success()
        }
    }

    private func unlockInApplePhotos() {
        statusMessage = "Patching ISO-BMFF graph for iOS 27 Styles 3..."
        Task {
            let msg = await appState.unlockStyles3ForVaultItem(item)
            statusMessage = msg
        }
    }
}
