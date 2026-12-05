import SwiftUI
import PhotosUI
import Photos

// MARK: - App

@main
struct PhotoRenamerApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

// MARK: - Modèle

enum NamingMode: String, CaseIterable, Identifiable {
    case number = "Numéro"
    case date = "Date de prise de vue"
    var id: String { rawValue }
}

enum RenameError: Error {
    case edited(String)       // photo modifiée (filtre, recadrage) : on la saute pour ne rien perdre
    case noResource(String)
    case step(String, Error)  // échec à une étape précise
}

// MARK: - Interface

struct ContentView: View {
    @State private var items: [PhotosPickerItem] = []
    @State private var baseName = "Vacances"
    @State private var mode: NamingMode = .number
    @State private var startNumber = 1
    @State private var isWorking = false
    @State private var status = ""

    private var cleanBase: String {
        baseName.replacingOccurrences(of: "/", with: "-")
                .trimmingCharacters(in: .whitespaces)
    }

    private var example: String {
        switch mode {
        case .number: return "\(cleanBase) \(startNumber).HEIC"
        case .date:   return "\(cleanBase) 2026-12-05_101500.HEIC"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("1. Photos") {
                    PhotosPicker(selection: $items,
                                 matching: .any(of: [.images, .videos]),
                                 photoLibrary: .shared()) {
                        Label(items.isEmpty ? "Choisir des photos" : "\(items.count) sélectionnée(s)",
                              systemImage: "photo.on.rectangle")
                    }
                }

                Section("2. Nouveau nom") {
                    Picker("Format", selection: $mode) {
                        ForEach(NamingMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    TextField("Préfixe", text: $baseName)
                    if mode == .number {
                        Stepper("Premier numéro : \(startNumber)", value: $startNumber, in: 0...9999)
                    }
                    Text("Exemple : \(example)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button {
                        Task { await run() }
                    } label: {
                        HStack {
                            if isWorking { ProgressView() }
                            Text(isWorking ? "Renommage…" : "Renommer")
                        }
                    }
                    .disabled(items.isEmpty || isWorking || cleanBase.isEmpty)
                } footer: {
                    Text("Chaque photo est recréée avec son nouveau nom (date, lieu et favori conservés), puis l'original est placé dans « Supprimés récemment » après ta confirmation.")
                }

                if !status.isEmpty {
                    Section("Résultat") { Text(status).textSelection(.enabled) }
                }
            }
            .navigationTitle("Photo Renamer")
        }
    }

    // MARK: - Traitement

    func run() async {
        isWorking = true
        defer { isWorking = false }

        let auth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard auth == .authorized else {
            status = "Accès complet à la photothèque requis (Réglages > Photos)."
            return
        }

        let ids = items.compactMap { $0.itemIdentifier }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var assets: [PHAsset] = []
        fetched.enumerateObjects { asset, _, _ in assets.append(asset) }
        // Numérotation dans l'ordre chronologique
        assets.sort { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }

        var done: [PHAsset] = []
        var skipped = 0
        var reasons: [String] = []
        var counter = startNumber

        for asset in assets {
            do {
                try await duplicate(asset, as: makeName(for: asset, number: counter))
                done.append(asset)
                counter += 1
            } catch {
                skipped += 1
                reasons.append(describe(error))
            }
        }

        guard !done.isEmpty else {
            status = "Aucune photo renommée (\(skipped) ignorée(s)).\n"
                + reasons.prefix(3).joined(separator: "\n")
            return
        }

        // On ne supprime les originaux qu'une fois toutes les copies créées.
        let toDelete = done
        let firstReason = reasons.first ?? ""
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(toDelete as NSArray)
            }
            status = "\(done.count) renommée(s)."
                + (skipped > 0 ? " \(skipped) ignorée(s) : \(firstReason)" : "")
            items = []
        } catch {
            status = "Copies créées, mais suppression des originaux refusée : tu as maintenant des doublons à supprimer."
        }
    }

    func makeName(for asset: PHAsset, number: Int) -> String {
        switch mode {
        case .number:
            return "\(cleanBase) \(number)"
        case .date:
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd_HHmmss"
            return "\(cleanBase) \(f.string(from: asset.creationDate ?? Date()))"
        }
    }

    func describe(_ error: Error) -> String {
        if let e = error as? RenameError {
            switch e {
            case .edited(let info):
                return "photo détectée comme modifiée. Ressources : \(info)"
            case .noResource(let info):
                return "aucune ressource utilisable. Ressources : \(info)"
            case .step(let name, let inner):
                return "échec à l'étape « \(name) » : \(describe(inner))"
            }
        }
        let ns = error as NSError
        return "\(ns.domain) \(ns.code) : \(ns.localizedDescription)"
    }

    /// Recrée l'élément dans la photothèque avec un nouveau nom de fichier d'origine.
    func duplicate(_ asset: PHAsset, as baseFileName: String) async throws {
        let resources = PHAssetResource.assetResources(for: asset)
        let info = resources
            .map { "\($0.type.rawValue)=\($0.originalFilename)" }
            .joined(separator: ", ")

        // Photo modifiée : la recréer ferait perdre les retouches. On la saute.
        if resources.contains(where: {
            $0.type == .adjustmentData || $0.type == .fullSizePhoto || $0.type == .fullSizeVideo
        }) { throw RenameError.edited(info) }

        let wanted: [PHAssetResourceType] = [.photo, .video, .pairedVideo] // pairedVideo = Live Photo
        let selected = resources.filter { wanted.contains($0.type) }
        guard !selected.isEmpty else { throw RenameError.noResource(info) }

        var files: [(resource: PHAssetResource, url: URL, filename: String)] = []
        defer { files.forEach { try? FileManager.default.removeItem(at: $0.url) } }

        for r in selected {
            let ext = (r.originalFilename as NSString).pathExtension
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(ext)
            let opts = PHAssetResourceRequestOptions()
            opts.isNetworkAccessAllowed = true // télécharge depuis iCloud si besoin
            do {
                try await write(r, to: tmp, options: opts)
            } catch {
                throw RenameError.step("copie de la ressource \(r.type.rawValue)", error)
            }
            files.append((r, tmp, ext.isEmpty ? baseFileName : "\(baseFileName).\(ext)"))
        }

        let toAdd = files
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                for f in toAdd {
                    let o = PHAssetResourceCreationOptions()
                    o.originalFilename = f.filename
                    request.addResource(with: f.resource.type, fileURL: f.url, options: o)
                }
                request.creationDate = asset.creationDate
                request.location = asset.location
                request.isFavorite = asset.isFavorite
            }
        } catch {
            throw RenameError.step("création de la copie", error)
        }
    }

    func write(_ resource: PHAssetResource, to url: URL, options: PHAssetResourceRequestOptions) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
    }
}
