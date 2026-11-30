#if os(tvOS)
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// The Quick Connect page's address as a QR code the user scans with their
/// own phone or tablet — tvOS only, where there is no browser to hand a link
/// to. The hand-off keeps the same principle as the browser link on the
/// other platforms: signing in to the Jellyfin server belongs to the
/// server, on a device the app is not standing between.
///
/// The address stays in small text beneath the code as the manual fallback:
/// a scan can fail on glare or distance, and typing a local address is a
/// reasonable second way across.
struct QuickConnectQRCode: View {
    /// The server's Quick Connect page — the sheet's `quickConnectURL`,
    /// fragment route included, encoded verbatim so the scanner lands on
    /// the SPA's own page.
    let url: URL

    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 20) {
            if let image {
                // Nearest-neighbor at display time keeps the module edges
                // hard; the white padding is the quiet zone scanners need
                // around the code, on a TV's dark UI.
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 380, height: 380)
                    .padding(28)
                    .background(.white, in: RoundedRectangle(cornerRadius: 24))
            }
            Text(url.absoluteString)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .task(id: url) { image = Self.image(for: url) }
    }

    /// Renders the address as a QR bitmap. Internal so the tests can decode
    /// it back with Apple's own QR detector — a scan's round trip without a
    /// physical camera.
    static func image(for url: URL) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }

        // The filter answers a tiny bitmap — one pixel per module. Scale it
        // by a whole number with nearest-neighbor sampling so every module
        // stays a hard square; a fractional or smoothed scale is what makes
        // generated codes blurry and hard to scan.
        let side = max(output.extent.width, output.extent.height)
        let scale = max(1, (800 / side).rounded(.up))
        let scaled = output.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
#endif
