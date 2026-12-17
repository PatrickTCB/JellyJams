import SwiftUI

/// The full artwork, popped up from a detail page's header cover: the image
/// at its own aspect ratio — never stretched — filling 90% of the
/// presentation's width or height, whichever limit it hits first. Tap (or,
/// on tvOS, select) anywhere to dismiss.
///
/// The zoom asks the server for the original with no size limit, fresh on
/// every open: neither the artwork URL cache nor the decoded-image cache
/// answers for it, and it stores no copy. The header covers and every other
/// artwork surface keep their own bucketed, cached reads unchanged. A
/// downloaded item's saved file stays authoritative — browsing downloads
/// never issues a request — and is likewise decoded at full size.
///
/// Presented as a sheet on every platform, the player's own arrangement:
/// the sheet fills the window or screen and centres on it, and the view
/// measures the space it is given and centres the artwork in it. iOS and
/// macOS sheets are opaque by design and keep the system background; on
/// tvOS, whose sheets are translucent, a partly transparent dim following
/// the appearance keeps the page visible behind the artwork.
struct ArtworkZoomView: View {
    let url: URL?
    var localURL: URL? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var image: PlatformImage?
    @State private var hasLoaded = false

    #if os(tvOS)
    /// How opaque the backdrop's dim is: 0.5 leaves the page behind half
    /// visible. Tweak here; the artwork is never affected. tvOS only —
    /// sheets on iOS and macOS are always opaque.
    private static let backdropOpacity: CGFloat = 0.1

    @Environment(\.colorScheme) private var colorScheme

    /// The backdrop's dim, following the appearance: black in dark mode,
    /// white in light.
    private var backdrop: Color {
        (colorScheme == .dark ? Color.black : .white).opacity(Self.backdropOpacity)
    }
    #endif

    /// Ephemeral: no URL cache stands between the zoom and the server's
    /// original. The audit protocol rides along as on every other artwork
    /// session, so a request issued while browsing downloads is still
    /// reported.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        JellyfinService.registerAuditProtocol(in: configuration)
        return URLSession(configuration: configuration)
    }()

    var body: some View {
        GeometryReader { geo in
            // 90% of each dimension: the artwork aspect-fits the box, so it
            // reaches the width or the height limit first, whichever the
            // space's shape dictates.
            let bounds = CGSize(width: geo.size.width * 0.9, height: geo.size.height * 0.9)
            ZStack {
                if let image {
                    Button { dismiss() } label: {
                        Image(platformImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: bounds.width, maxHeight: bounds.height)
                    .accessibilityLabel("Close artwork")
                } else if hasLoaded {
                    // Nothing resolved — no artwork on the server or on disk.
                    Image(systemName: "music.note")
                        .font(.system(size: min(bounds.width, bounds.height) * 0.2))
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .onTapGesture { dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 360)
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        #elseif os(tvOS)
        .frame(minWidth: 1280, idealWidth: 1920, minHeight: 720, idealHeight: 1080)
        // The sheet's own backdrop is translucent on tvOS; the dim is the
        // content's background over it, following the appearance.
        .background(backdrop.ignoresSafeArea())
        .remotePlayPause()
        #endif
        .task { await load() }
    }

    /// Fetches the original fresh — no cache read, no cache write — and
    /// decodes it at full pixel size. A saved file ends the lookup without a
    /// request, the offline promise ``ArtworkImage`` keeps.
    private func load() async {
        image = nil
        hasLoaded = false
        defer { hasLoaded = true }
        if let localURL {
            image = await ArtworkDecoder.decodeFullSize(fileAt: localURL)
            return
        }
        guard let url else { return }
        do {
            let (data, response) = try await Self.session.data(from: url)
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode)
            else { return }
            image = await ArtworkDecoder.decodeFullSize(data: data)
        } catch {
            return
        }
    }
}
