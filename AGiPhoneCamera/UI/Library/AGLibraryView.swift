import SwiftUI

public struct AGLibraryView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var favoritesOnly = false
    @State private var rawOnly = false
    @State private var selectedItem: AGVaultItem?

    private let columns = [GridItem(.adaptive(minimum: 112), spacing: 3)]

    public init() {}

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Toggle("Fav", isOn: $favoritesOnly).toggleStyle(.button).tint(AGTheme.amber)
                    Toggle("RAW", isOn: $rawOnly).toggleStyle(.button).tint(AGTheme.amber)
                    Spacer()
                    Text("\(filtered.count) photos")
                        .font(AGTheme.readoutFont(size: 11))
                        .foregroundStyle(AGTheme.muted)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)

                if filtered.isEmpty {
                    ContentUnavailableView(
                        "No Captures Yet",
                        systemImage: "photo.on.rectangle.angled",
                        description: Text("Photos captured in AG iPhone Camera are preserved with untouched originals and non-destructive recipes.")
                    )
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 3) {
                            ForEach(filtered) { item in
                                Button {
                                    selectedItem = item
                                } label: {
                                    ZStack(alignment: .topTrailing) {
                                        if let img = appState.library.loadThumbnail(for: item, maxDimension: 260) {
                                            Image(uiImage: img)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(height: 120)
                                                .clipped()
                                        } else {
                                            Rectangle().fill(AGTheme.surfaceElevated).frame(height: 120)
                                        }

                                        HStack(spacing: 3) {
                                            if item.isRAW { badge("RAW", color: AGTheme.amber) }
                                            if item.isLivePhoto { badge("LIVE", color: .white) }
                                            if item.isFavorite {
                                                Image(systemName: "heart.fill")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(.red)
                                            }
                                        }
                                        .padding(5)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Search lens, look, mode")
            .navigationTitle("AG Library")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
            }
            .sheet(item: $selectedItem) { item in
                AGEditorView(item: item)
            }
        }
    }

    private var filtered: [AGVaultItem] {
        appState.library.filteredItems(searchText: searchText, favoritesOnly: favoritesOnly, rawOnly: rawOnly, minRating: 0)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(AGTheme.readoutFont(size: 8, weight: .bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(color, in: RoundedRectangle(cornerRadius: 3))
    }
}
