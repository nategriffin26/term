import UIKit

/// The window as he sees it, with the terminal's Metal layers in it.
@MainActor
enum ImproveCapture {
  static func image(of window: UIWindow) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.opaque = true
    format.scale = window.traitCollection.displayScale
    return UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
      window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
    }
  }

  /// JPEG at a size the Mac can hold: the longest side at most `maxSide` pixels.
  nonisolated static func jpeg(_ image: UIImage, maxSide: CGFloat) -> Data? {
    let longest = max(image.size.width, image.size.height) * image.scale
    guard longest > maxSide else { return image.jpegData(compressionQuality: 0.8) }
    let ratio = maxSide / longest
    let size = CGSize(width: image.size.width * image.scale * ratio, height: image.size.height * image.scale * ratio)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
    }.jpegData(compressionQuality: 0.8)
  }
}
