//  ContentView.swift — Álbumes a SSD
//  Copia los álbumes del iPhone a un disco externo (o cualquier carpeta de Archivos),
//  creando una carpeta por álbum con su nombre. Respeta las carpetas de álbumes del iPhone.
//  Copia los originales sin convertir. Si lo corres otra vez, salta lo que ya se copió.

import SwiftUI
import Photos
import UniformTypeIdentifiers

// MARK: - Modelo

struct AlbumNode: Identifiable {
    let id: String                 // localIdentifier del álbum
    let path: [String]             // carpetas padre + nombre del álbum
    let collection: PHAssetCollection
    let count: Int
    var displayPath: String { path.joined(separator: " / ") }
}

@MainActor
final class Exporter: ObservableObject {
    @Published var albums: [AlbumNode] = []
    @Published var selected: Set<String> = []
    @Published var destination: URL?
    @Published var status = "Toca «Cargar álbumes» para empezar."
    @Published var isRunning = false
    @Published var done = 0          // elementos (fotos/videos) procesados
    @Published var total = 0
    @Published var copied = 0        // archivos copiados
    @Published var skipped = 0       // archivos que ya existían
    @Published var failed: [String] = []
    @Published var includeEdited = true

    private var cancelRequested = false

    // MARK: Cargar álbumes

    func loadAlbums() async {
        let auth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard auth == .authorized else {
            status = auth == .limited
                ? "Diste acceso limitado. Ve a Ajustes > Privacidad y seguridad > Fotos > Álbumes a SSD y elige «Acceso total»."
                : "Sin permiso para leer Fotos. Actívalo en Ajustes > Privacidad y seguridad > Fotos."
            return
        }
        var result: [AlbumNode] = []
        var usedPaths = Set<String>()
        walk(PHCollectionList.fetchTopLevelUserCollections(with: nil),
             parents: [], into: &result, usedPaths: &usedPaths)
        albums = result
        selected = Set(result.map(\.id))
        status = result.isEmpty ? "No encontré álbumes." : "\(result.count) álbumes encontrados. Elige la carpeta del SSD."
    }

    private func walk(_ fetch: PHFetchResult<PHCollection>, parents: [String],
                      into result: inout [AlbumNode], usedPaths: inout Set<String>) {
        for i in 0..<fetch.count {
            let collection = fetch.object(at: i)
            var name = Self.clean(collection.localizedTitle ?? "Sin nombre")
            // Dos álbumes con el mismo nombre en el mismo lugar → "Nombre (2)"
            var n = 2
            let base = name
            while usedPaths.contains((parents + [name]).joined(separator: "/").lowercased()) {
                name = "\(base) (\(n))"; n += 1
            }
            usedPaths.insert((parents + [name]).joined(separator: "/").lowercased())

            if let album = collection as? PHAssetCollection {
                let count = PHAsset.fetchAssets(in: album, options: nil).count
                result.append(AlbumNode(id: album.localIdentifier, path: parents + [name],
                                        collection: album, count: count))
            } else if let folder = collection as? PHCollectionList {
                walk(PHCollection.fetchCollections(in: folder, options: nil),
                     parents: parents + [name], into: &result, usedPaths: &usedPaths)
            }
        }
    }

    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func cancel() {
        cancelRequested = true
        status = "Deteniendo al terminar el archivo actual…"
    }

    // MARK: Exportar

    func export() async {
        guard let root = destination else { return }
        let chosen = albums.filter { selected.contains($0.id) }
        guard !chosen.isEmpty else { return }

        isRunning = true
        cancelRequested = false
        done = 0; copied = 0; skipped = 0; failed = []
        total = chosen.reduce(0) { $0 + $1.count }
        UIApplication.shared.isIdleTimerDisabled = true   // que no se bloquee la pantalla
        let access = root.startAccessingSecurityScopedResource()
        defer {
            if access { root.stopAccessingSecurityScopedResource() }
            UIApplication.shared.isIdleTimerDisabled = false
            isRunning = false
        }

        for album in chosen {
            if cancelRequested { break }
            status = "Copiando «\(album.displayPath)»…"

            var folder = root
            for part in album.path { folder.appendPathComponent(part, isDirectory: true) }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                failed.append("\(album.displayPath): no se pudo crear la carpeta (\(error.localizedDescription))")
                done += album.count
                continue
            }

            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let assets = PHAsset.fetchAssets(in: album.collection, options: options)
            var usedNames = Set<String>()
            for i in 0..<assets.count {
                if cancelRequested { break }
                await exportAsset(assets.object(at: i), to: folder,
                                  usedNames: &usedNames, albumName: album.displayPath)
                done += 1
            }
        }

        if cancelRequested {
            status = "Detenido. Si lo corres otra vez, continúa donde quedó."
        } else {
            status = failed.isEmpty
                ? "¡Listo! Ya puedes desconectar el SSD."
                : "Terminó con \(failed.count) errores (abajo). Puedes correrlo otra vez para reintentar."
        }
    }

    private func exportAsset(_ asset: PHAsset, to folder: URL,
                             usedNames: inout Set<String>, albumName: String) async {
        let resources = PHAssetResource.assetResources(for: asset)

        // Originales: foto, video, RAW, video de la Live Photo, audio
        let originalTypes: [PHAssetResourceType] = [.photo, .video, .alternatePhoto, .pairedVideo, .audio]
        // Versiones editadas (si la foto/video fue editada en el iPhone)
        let editedTypes: [PHAssetResourceType] = [.fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo]

        let originals = resources.filter { originalTypes.contains($0.type) }
        let edited = includeEdited ? resources.filter { editedTypes.contains($0.type) } : []

        // Nombre base, p. ej. "IMG_1234"
        let mainName = (originals.first { $0.type == .photo || $0.type == .video } ?? originals.first)?
            .originalFilename ?? "archivo"
        let stem = (mainName as NSString).deletingPathExtension

        // Si dos fotos distintas del álbum se llaman igual, se agrega un código corto
        let stemKey = stem.lowercased()
        var finalStem = stem
        if usedNames.contains(stemKey) {
            let code = asset.localIdentifier.prefix(8).filter { $0.isLetter || $0.isNumber }
            finalStem = "\(stem)_\(code)"
        }
        usedNames.insert(finalStem.lowercased())

        for res in originals + edited {
            let ext = (res.originalFilename as NSString).pathExtension
            var name = finalStem
            if editedTypes.contains(res.type) { name += "_editada" }
            if res.type == .alternatePhoto && ext.lowercased() == (mainName as NSString).pathExtension.lowercased() {
                name += "_alt"
            }
            if !ext.isEmpty { name += "." + ext }
            await writeResource(res, named: name, in: folder, date: asset.creationDate, albumName: albumName)
        }
    }

    private func writeResource(_ res: PHAssetResource, named name: String, in folder: URL,
                               date: Date?, albumName: String) async {
        let fm = FileManager.default
        let target = folder.appendingPathComponent(name)

        // Ya existe con contenido → saltar (permite continuar si se interrumpió)
        if let size = (try? fm.attributesOfItem(atPath: target.path))?[.size] as? NSNumber,
           size.int64Value > 0 {
            skipped += 1
            return
        }

        let temp = folder.appendingPathComponent(".\(name).part")
        try? fm.removeItem(at: temp)
        try? fm.removeItem(at: target)

        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true

        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: res, toFile: temp, options: opts) { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
            try fm.moveItem(at: temp, to: target)
            if let date {   // que el archivo tenga la fecha de la foto, útil para ordenar en el PC
                try? fm.setAttributes([.modificationDate: date, .creationDate: date], ofItemAtPath: target.path)
            }
            copied += 1
        } catch {
            try? fm.removeItem(at: temp)
            failed.append("\(albumName) / \(name): \(error.localizedDescription)")
        }
    }

    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "/", with: "-")
                 .replacingOccurrences(of: ":", with: "-")
                 .trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasPrefix(".") { t.removeFirst() }
        return t.isEmpty ? "Sin nombre" : t
    }
}

// MARK: - Pantalla

struct ContentView: View {
    @StateObject private var ex = Exporter()
    @State private var pickingFolder = false

    private var allSelected: Bool { !ex.albums.isEmpty && ex.selected.count == ex.albums.count }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("Cargar álbumes") { Task { await ex.loadAlbums() } }
                        .disabled(ex.isRunning)

                    Button {
                        pickingFolder = true
                    } label: {
                        if let dest = ex.destination {
                            Text("Destino: \(dest.lastPathComponent)")
                        } else {
                            Text("Elegir carpeta en el SSD")
                        }
                    }
                    .disabled(ex.isRunning)

                    Toggle("Copiar también la versión editada", isOn: $ex.includeEdited)
                        .disabled(ex.isRunning)
                }

                Section("Progreso") {
                    Text(ex.status)
                    if ex.total > 0 {
                        ProgressView(value: Double(ex.done), total: Double(ex.total))
                        Text("\(ex.done) de \(ex.total) elementos · \(ex.copied) archivos copiados · \(ex.skipped) ya estaban")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if ex.isRunning {
                        Button("Detener", role: .destructive) { ex.cancel() }
                    } else {
                        Button("Copiar álbumes seleccionados") { Task { await ex.export() } }
                            .disabled(ex.destination == nil || ex.selected.isEmpty)
                    }
                    if !ex.failed.isEmpty {
                        DisclosureGroup("\(ex.failed.count) errores") {
                            ForEach(Array(ex.failed.enumerated()), id: \.offset) { item in
                                Text(item.element).font(.caption)
                            }
                        }
                    }
                }

                if !ex.albums.isEmpty {
                    Section {
                        ForEach(ex.albums) { album in
                            Button {
                                ex.toggle(album.id)
                            } label: {
                                HStack {
                                    Image(systemName: ex.selected.contains(album.id)
                                          ? "checkmark.circle.fill" : "circle")
                                    VStack(alignment: .leading) {
                                        Text(album.displayPath)
                                        Text("\(album.count) elementos")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .foregroundStyle(.primary)
                            .disabled(ex.isRunning)
                        }
                    } header: {
                        HStack {
                            Text("Álbumes (\(ex.selected.count)/\(ex.albums.count))")
                            Spacer()
                            Button(allSelected ? "Ninguno" : "Todos") {
                                ex.selected = allSelected ? [] : Set(ex.albums.map(\.id))
                            }
                            .disabled(ex.isRunning)
                        }
                    }
                }
            }
            .navigationTitle("Álbumes a SSD")
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { ex.destination = url }
            }
        }
    }
}
