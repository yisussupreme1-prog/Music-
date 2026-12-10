import SwiftUI
import Foundation
import AVFoundation
import MediaPlayer
import Observation
import ImageIO
import CoreImage
import CoreImage.CIFilterBuiltins


@main
struct RetrineFlowApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}




struct Track: Identifiable, Equatable, Hashable {
    let id: Int
    let title: String
    let artist: String
    let album: String
    let artworkURL: URL?
    let duration: Int
    let previewURL: URL?

    var formattedDuration: String {
        String(format: "%d:%02d", duration / 60, duration % 60)
    }
}

struct Playlist: Identifiable, Hashable {
    let id: Int
    let name: String
    let artworkURL: URL?
    let trackCount: Int
}

struct ThemePalette: Equatable {
    var primary: Color = Color(red: 0.12, green: 0.12, blue: 0.14)
    var secondary: Color = Color(red: 0.06, green: 0.06, blue: 0.08)
    var accent: Color = .pink

    static let `default` = ThemePalette()
}



private struct DZList<T: Decodable>: Decodable {
    let data: [T]
}

private struct DZArtist: Decodable {
    let name: String
}

private struct DZAlbum: Decodable {
    let title: String?
    let cover_big: String?
    let cover_xl: String?
}

private struct DZTrack: Decodable {
    let id: Int
    let title: String
    let duration: Int
    let preview: String?
    let artist: DZArtist?
    let album: DZAlbum?
}

private struct DZPlaylist: Decodable {
    let id: Int
    let title: String
    let picture_big: String?
    let nb_tracks: Int?
}

enum DeezerService {
    private static func fetch<T: Decodable>(_ type: T.Type, path: String, query: [String: String] = [:]) async -> T? {
        guard var components = URLComponents(string: "https://api.deezer.com" + path) else { return nil }
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { return nil }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            return nil
        }
    }

    private static func map(_ t: DZTrack) -> Track? {
        guard let preview = t.preview, !preview.isEmpty, let previewURL = URL(string: preview) else { return nil }
        let cover = t.album?.cover_big ?? t.album?.cover_xl
        return Track(
            id: t.id,
            title: t.title,
            artist: t.artist?.name ?? "",
            album: t.album?.title ?? "",
            artworkURL: cover.flatMap { URL(string: $0) },
            duration: t.duration,
            previewURL: previewURL
        )
    }

    static func chartTracks() async -> [Track] {
        guard let list = await fetch(DZList<DZTrack>.self, path: "/chart/0/tracks", query: ["limit": "50"]) else { return [] }
        return list.data.compactMap { map($0) }
    }

    static func chartPlaylists() async -> [Playlist] {
        guard let list = await fetch(DZList<DZPlaylist>.self, path: "/chart/0/playlists", query: ["limit": "20"]) else { return [] }
        return list.data.map {
            Playlist(id: $0.id, name: $0.title, artworkURL: $0.picture_big.flatMap { URL(string: $0) }, trackCount: $0.nb_tracks ?? 0)
        }
    }

    static func playlistTracks(id: Int) async -> [Track] {
        guard let list = await fetch(DZList<DZTrack>.self, path: "/playlist/\(id)/tracks", query: ["limit": "60"]) else { return [] }
        return list.data.compactMap { map($0) }
    }

    static func search(_ text: String) async -> [Track] {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return [] }
        guard let list = await fetch(DZList<DZTrack>.self, path: "/search", query: ["q": q, "limit": "40"]) else { return [] }
        return list.data.compactMap { map($0) }
    }

    /// Los enlaces de preview caducan, asi que se pide uno nuevo al reproducir.
    static func freshPreview(id: Int) async -> URL? {
        guard let t = await fetch(DZTrack.self, path: "/track/\(id)") else { return nil }
        return map(t)?.previewURL
    }
}






actor ImageCacheManager {
    static let shared = ImageCacheManager()

    private let memoryCache = NSCache<NSURL, UIImage>()
    private var colorCache: [URL: ThemePalette] = [:]

    init() {
        // Límite estricto de 50 MB en RAM para carátulas
        memoryCache.totalCostLimit = 50 * 1024 * 1024
        memoryCache.countLimit = 100
    }

    func image(for url: URL, targetSize: CGSize = CGSize(width: 600, height: 600)) async -> UIImage? {
        let nsURL = url as NSURL
        if let cached = memoryCache.object(forKey: nsURL) {
            return cached
        }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let downsampled = downsample(imageData: data, to: targetSize) else { return nil }
            let cost = Int(downsampled.size.width * downsampled.size.height * 4)
            memoryCache.setObject(downsampled, forKey: nsURL, cost: cost)
            return downsampled
        } catch {
            return nil
        }
    }

    func extractPalette(for url: URL) async -> ThemePalette {
        if let cached = colorCache[url] {
            return cached
        }

        // Descargamos/usamos una versión muy pequeña para cálculo ultrarrápido y bajo consumo de CPU
        guard let smallImage = await image(for: url, targetSize: CGSize(width: 48, height: 48)),
              let ciImage = CIImage(image: smallImage) else {
            return .default
        }

        let filter = CIFilter.areaAverage()
        filter.inputImage = ciImage
        filter.extent = ciImage.extent

        let context = CIContext(options: [.workingColorSpace: NSNull()])
        var bitmap = [UInt8](repeating: 0, count: 4)

        if let outputImage = filter.outputImage {
            context.render(outputImage,
                           toBitmap: &bitmap,
                           rowBytes: 4,
                           bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBA8,
                           colorSpace: nil)
        }

        let r = Double(bitmap[0]) / 255.0
        let g = Double(bitmap[1]) / 255.0
        let b = Double(bitmap[2]) / 255.0

        // Oscurecemos ligeramente para mantener contraste legítimo con texto blanco
        let palette = ThemePalette(
            primary: Color(red: r * 0.65, green: g * 0.65, blue: b * 0.65),
            secondary: Color(red: r * 0.25, green: g * 0.25, blue: b * 0.25),
            accent: Color(red: min(r * 1.3, 1.0), green: min(g * 1.3, 1.0), blue: min(b * 1.3, 1.0))
        )

        colorCache[url] = palette
        return palette
    }

    // Downsampling nativo a nivel de hardware (evita decodificar imágenes 3000x3000 en memoria)
    private nonisolated func downsample(imageData: Data, to pointSize: CGSize) -> UIImage? {
        let imageSourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let imageSource = CGImageSourceCreateWithData(imageData as CFData, imageSourceOptions) else { return nil }

        let maxDimensionInPixels = max(pointSize.width, pointSize.height) * 2.0
        let downsampleOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimensionInPixels
        ] as CFDictionary

        guard let downsampledImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, downsampleOptions) else { return nil }
        return UIImage(cgImage: downsampledImage)
    }
}






@MainActor
@Observable
final class PlayerModel {
    var current: Track?
    var isPlaying = false
    var progress: Double = 0
    var palette: ThemePalette = .default

    @ObservationIgnored private let player = AVPlayer()
    @ObservationIgnored private var queue: [Track] = []
    @ObservationIgnored private var index = 0
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var loadToken = 0

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)

        player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                self?.updateProgress(time)
            }
        }
        setupRemoteCommands()
    }

    private func updateProgress(_ time: CMTime) {
        guard let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 else { return }
        progress = min(max(time.seconds / duration, 0), 1)
    }

    func play(_ track: Track, in list: [Track]) {
        queue = list
        index = list.firstIndex(of: track) ?? 0
        Task { await load(track) }
    }

    private func load(_ track: Track) async {
        loadToken += 1
        let token = loadToken
        current = track
        progress = 0
        let url = await DeezerService.freshPreview(id: track.id) ?? track.previewURL
        guard token == loadToken, let url else { return }

        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        let item = AVPlayerItem(url: url)
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.next()
            }
        }
        player.replaceCurrentItem(with: item)
        player.play()
        isPlaying = true
        updateNowPlaying()

        if let artwork = track.artworkURL {
            let newPalette = await ImageCacheManager.shared.extractPalette(for: artwork)
            if token == loadToken { palette = newPalette }
        }
    }

    func toggle() {
        guard current != nil else { return }
        if isPlaying { player.pause() } else { player.play() }
        isPlaying.toggle()
        updateNowPlaying()
    }

    func next() {
        guard !queue.isEmpty else { return }
        index = (index + 1) % queue.count
        let track = queue[index]
        Task { await load(track) }
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if let seconds = Optional(player.currentTime().seconds), seconds > 3 {
            seek(to: 0)
            return
        }
        index = (index - 1 + queue.count) % queue.count
        let track = queue[index]
        Task { await load(track) }
    }

    func seek(to fraction: Double) {
        guard let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 else { return }
        let target = CMTime(seconds: duration * fraction, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        progress = fraction
    }

    private func updateNowPlaying() {
        guard let track = current else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let duration = player.currentItem?.duration.seconds, duration.isFinite {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if self?.isPlaying == false { self?.toggle() }
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if self?.isPlaying == true { self?.toggle() }
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.next()
            }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.previous()
            }
            return .success
        }
    }
}



// MARK: - Piezas compartidas

struct CachedArtworkView: View {
    let url: URL?
    let cornerRadius: CGFloat
    @State private var uiImage: UIImage?

    var body: some View {
        Group {
            if let uiImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: url) {
            guard let url else { return }
            uiImage = await ImageCacheManager.shared.image(for: url)
        }
    }
}

struct AmbientBackgroundView: View {
    let palette: ThemePalette

    var body: some View {
        ZStack {
            palette.secondary.ignoresSafeArea()
            Circle()
                .fill(palette.primary)
                .frame(width: 380, height: 380)
                .blur(radius: 90)
                .offset(x: -90, y: -160)
            Circle()
                .fill(palette.accent.opacity(0.45))
                .frame(width: 320, height: 320)
                .blur(radius: 100)
                .offset(x: 110, y: 180)
        }
        .drawingGroup()
        .animation(.easeInOut(duration: 0.9), value: palette)
    }
}

struct TactileScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .opacity(configuration.isPressed ? 0.85 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

struct TrackRow: View {
    let track: Track
    let list: [Track]
    let player: PlayerModel

    var body: some View {
        let isCurrent = player.current?.id == track.id
        Button {
            player.play(track, in: list)
        } label: {
            HStack(spacing: 12) {
                CachedArtworkView(url: track.artworkURL, cornerRadius: 10)
                    .frame(width: 50, height: 50)
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.system(.body, design: .rounded, weight: .medium))
                        .foregroundStyle(isCurrent ? player.palette.accent : Color.white)
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.65))
                        .lineLimit(1)
                }
                Spacer()
                Text(track.formattedDuration)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.5))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                isCurrent ? Color.white.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
        }
        .buttonStyle(TactileScaleButtonStyle())
    }
}

// MARK: - Inicio

struct HomeView: View {
    let player: PlayerModel
    @State private var playlists: [Playlist] = []
    @State private var tracks: [Track] = []
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            ZStack {
                AmbientBackgroundView(palette: player.palette)
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if !loaded {
                            ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                        } else if tracks.isEmpty && playlists.isEmpty {
                            Text("No se pudo cargar. Revisa tu conexion y vuelve a abrir la app.")
                                .foregroundStyle(Color.white.opacity(0.7))
                                .padding()
                        }

                        if !playlists.isEmpty {
                            Text("Playlists populares")
                                .font(.system(.title3, design: .rounded, weight: .bold))
                                .padding(.horizontal, 16)
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 16) {
                                    ForEach(playlists) { playlist in
                                        NavigationLink {
                                            PlaylistView(playlist: playlist, player: player)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 8) {
                                                CachedArtworkView(url: playlist.artworkURL, cornerRadius: 18)
                                                    .frame(width: 150, height: 150)
                                                    .shadow(color: .black.opacity(0.28), radius: 10, y: 6)
                                                Text(playlist.name)
                                                    .font(.system(.subheadline, design: .rounded, weight: .semibold))
                                                    .foregroundStyle(Color.white)
                                                    .lineLimit(1)
                                                    .frame(width: 150, alignment: .leading)
                                            }
                                        }
                                        .buttonStyle(TactileScaleButtonStyle())
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                        }

                        if !tracks.isEmpty {
                            Text("Top canciones")
                                .font(.system(.title3, design: .rounded, weight: .bold))
                                .padding(.horizontal, 16)
                            LazyVStack(spacing: 10) {
                                ForEach(tracks) { track in
                                    TrackRow(track: track, list: tracks, player: player)
                                }
                            }
                            .padding(.horizontal, 4)
                        }
                    }
                    .padding(.bottom, 140)
                }
            }
            .navigationTitle("Inicio")
            .task {
                if loaded { return }
                async let p = DeezerService.chartPlaylists()
                async let t = DeezerService.chartTracks()
                playlists = await p
                tracks = await t
                loaded = true
            }
        }
        .tint(.white)
    }
}

struct PlaylistView: View {
    let playlist: Playlist
    let player: PlayerModel
    @State private var tracks: [Track] = []
    @State private var isLoading = true

    var body: some View {
        ZStack {
            AmbientBackgroundView(palette: player.palette)
            ScrollView {
                VStack(spacing: 20) {
                    CachedArtworkView(url: playlist.artworkURL, cornerRadius: 24)
                        .frame(width: 210, height: 210)
                        .shadow(color: .black.opacity(0.4), radius: 18, y: 10)
                    Text(playlist.name)
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                    if isLoading {
                        ProgressView().padding(.top, 30)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(tracks) { track in
                                TrackRow(track: track, list: tracks, player: player)
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                }
                .padding(.bottom, 140)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task {
            tracks = await DeezerService.playlistTracks(id: playlist.id)
            isLoading = false
        }
    }
}

// MARK: - Buscar

struct SearchView: View {
    let player: PlayerModel
    @State private var text = ""
    @State private var results: [Track] = []
    @State private var searched = false

    var body: some View {
        NavigationStack {
            ZStack {
                AmbientBackgroundView(palette: player.palette)
                ScrollView {
                    if searched && results.isEmpty {
                        Text("Sin resultados")
                            .foregroundStyle(Color.white.opacity(0.7))
                            .padding(.top, 40)
                    }
                    LazyVStack(spacing: 10) {
                        ForEach(results) { track in
                            TrackRow(track: track, list: results, player: player)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.bottom, 140)
                }
            }
            .navigationTitle("Buscar")
            .searchable(text: $text, prompt: "Canciones o artistas")
            .onSubmit(of: .search) {
                Task {
                    results = await DeezerService.search(text)
                    searched = true
                }
            }
        }
        .tint(.white)
    }
}

// MARK: - Reproductor

struct MiniPlayerBar: View {
    let track: Track
    let player: PlayerModel

    var body: some View {
        HStack(spacing: 12) {
            CachedArtworkView(url: track.artworkURL, cornerRadius: 10)
                .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.system(.subheadline, design: .rounded, weight: .semibold))
                    .lineLimit(1)
                Text(track.artist)
                    .font(.caption)
                    .foregroundStyle(Color.white.opacity(0.7))
                    .lineLimit(1)
            }
            Spacer()
            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 36, height: 36)
            }
            .sensoryFeedback(.impact(weight: .light), trigger: player.isPlaying)
            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.body)
                    .frame(width: 36, height: 36)
            }
        }
        .foregroundStyle(Color.white)
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.15), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.35), radius: 15, y: 8)
    }
}

struct FullPlayerView: View {
    let player: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @State private var swipeHorizontal: CGFloat = 0

    var body: some View {
        ZStack {
            AmbientBackgroundView(palette: player.palette)
            if let track = player.current {
                VStack(spacing: 26) {
                    Capsule()
                        .fill(Color.white.opacity(0.35))
                        .frame(width: 40, height: 5)
                        .padding(.top, 14)
                    Spacer()
                    CachedArtworkView(url: track.artworkURL, cornerRadius: 28)
                        .frame(width: 310, height: 310)
                        .scaleEffect(player.isPlaying ? 1.0 : 0.88)
                        .offset(x: swipeHorizontal)
                        .shadow(
                            color: .black.opacity(player.isPlaying ? 0.45 : 0.2),
                            radius: player.isPlaying ? 28 : 12,
                            y: player.isPlaying ? 16 : 6
                        )
                        .animation(.spring(response: 0.45, dampingFraction: 0.72), value: player.isPlaying)
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    swipeHorizontal = value.translation.width * 0.4
                                }
                                .onEnded { value in
                                    withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                                        swipeHorizontal = 0
                                    }
                                    if value.translation.width < -70 {
                                        player.next()
                                    } else if value.translation.width > 70 {
                                        player.previous()
                                    }
                                }
                        )
                    VStack(spacing: 6) {
                        Text(track.title)
                            .font(.system(.title2, design: .rounded, weight: .bold))
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.system(.body, design: .rounded))
                            .foregroundStyle(Color.white.opacity(0.75))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 28)

                    VStack(spacing: 4) {
                        Slider(
                            value: Binding(
                                get: { player.progress },
                                set: { player.seek(to: $0) }
                            ),
                            in: 0...1
                        )
                        .tint(.white)
                        Text("Fragmento de 30 s")
                            .font(.caption2)
                            .foregroundStyle(Color.white.opacity(0.5))
                    }
                    .padding(.horizontal, 24)

                    HStack(spacing: 44) {
                        Button {
                            player.previous()
                        } label: {
                            Image(systemName: "backward.fill").font(.system(size: 28))
                        }
                        .buttonStyle(TactileScaleButtonStyle())

                        Button {
                            player.toggle()
                        } label: {
                            ZStack {
                                Circle().fill(Color.white).frame(width: 74, height: 74)
                                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 30))
                                    .foregroundStyle(Color.black)
                            }
                        }
                        .buttonStyle(TactileScaleButtonStyle())
                        .sensoryFeedback(.impact(weight: .medium), trigger: player.isPlaying)

                        Button {
                            player.next()
                        } label: {
                            Image(systemName: "forward.fill").font(.system(size: 28))
                        }
                        .buttonStyle(TactileScaleButtonStyle())
                    }
                    .foregroundStyle(Color.white)
                    Spacer()
                }
                .padding(.horizontal, 20)
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Raiz

struct ContentView: View {
    @State private var player = PlayerModel()
    @State private var showFullPlayer = false

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView {
                HomeView(player: player)
                    .tabItem { Label("Inicio", systemImage: "house.fill") }
                SearchView(player: player)
                    .tabItem { Label("Buscar", systemImage: "magnifyingglass") }
            }
            if let track = player.current {
                MiniPlayerBar(track: track, player: player)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 62)
                    .onTapGesture { showFullPlayer = true }
            }
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(isPresented: $showFullPlayer) {
            FullPlayerView(player: player)
                .overlay(alignment: .topTrailing) {
                    Button {
                        showFullPlayer = false
                    } label: {
                        Image(systemName: "chevron.down.circle.fill")
                            .font(.title)
                            .foregroundStyle(Color.white.opacity(0.7))
                            .padding(16)
                    }
                }
        }
    }
}
