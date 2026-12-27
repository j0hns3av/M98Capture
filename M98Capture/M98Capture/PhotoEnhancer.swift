import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// Мягкая обработка снимка: шумоподавление, резкость и контраст.
/// Не добавляет деталей, которых нет в исходном JPEG.
enum PhotoEnhancer {
    private static let context = CIContext()

    static func enhance(_ image: UIImage) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        let input = CIImage(cgImage: cgImage)

        let denoise = CIFilter.noiseReduction()
        denoise.inputImage = input
        denoise.noiseLevel = 0.02
        denoise.sharpness = 0.4
        guard let denoised = denoise.outputImage else { return nil }

        let sharpen = CIFilter.unsharpMask()
        sharpen.inputImage = denoised
        sharpen.radius = 2.0
        sharpen.intensity = 0.45
        guard let sharpened = sharpen.outputImage else { return nil }

        let controls = CIFilter.colorControls()
        controls.inputImage = sharpened
        controls.contrast = 1.05
        controls.saturation = 1.03
        controls.brightness = 0.01
        guard let adjusted = controls.outputImage else { return nil }

        guard let output = context.createCGImage(adjusted, from: input.extent) else { return nil }
        return UIImage(cgImage: output, scale: image.scale, orientation: image.imageOrientation)
    }
}
