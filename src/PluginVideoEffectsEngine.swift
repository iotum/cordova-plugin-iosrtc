import Foundation
import CoreImage
import CoreVideo
import ImageIO
import Metal
import Vision

/*
 * Background effects (blur / image replacement) on raw camera pixel buffers using
 * Vision person segmentation + Core Image. Independent of WebRTC so it can be
 * exercised on its own; PluginVideoEffectsProcessor feeds it camera frames.
 *
 * Not thread-safe: call every method from the same serial queue.
 */
@available(iOS 15.0, macOS 12.0, *)
final class PluginVideoEffectsEngine {

	enum Effect {
		case none
		// strength 0...1
		case blur(strength: Double)
		case image(CIImage)
	}

	enum Quality {
		case balanced
		case fast
	}

	var effect: Effect = .none {
		didSet { backgroundCache = nil }
	}

	var quality: Quality = .balanced {
		didSet {
			if quality != oldValue {
				segmentationRequest.qualityLevel = quality == .fast ? .fast : .balanced
			}
		}
	}

	private let ciContext: CIContext
	private let segmentationRequest: VNGeneratePersonSegmentationRequest
	private var sequenceHandler = VNSequenceRequestHandler()

	private var outputPool: CVPixelBufferPool?
	private var outputPoolKey: (width: Int, height: Int, format: OSType)?

	private var lastMaskSize: CGSize = .zero

	// Aspect-filled background image, rendered once per output size.
	private var backgroundCache: (size: CGSize, image: CIImage)?

	init() {
		let options: [CIContextOption: Any] = [
			// Camera and background images are both display-referred; skip colour management for speed.
			.workingColorSpace: NSNull(),
			.outputColorSpace: NSNull(),
			.cacheIntermediates: false,
			.name: "iosrtc-video-effects"
		]
		if let device = MTLCreateSystemDefaultDevice() {
			ciContext = CIContext(mtlDevice: device, options: options)
		} else {
			ciContext = CIContext(options: options)
		}

		segmentationRequest = VNGeneratePersonSegmentationRequest()
		segmentationRequest.qualityLevel = .balanced
		segmentationRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8
	}

	// Drop temporal state and pooled buffers (camera switch, capture stop).
	func reset() {
		sequenceHandler = VNSequenceRequestHandler()
		lastMaskSize = .zero
		outputPool = nil
		outputPoolKey = nil
		backgroundCache = nil
	}

	/*
	 * Applies the current effect to `pixelBuffer`, whose content must be rotated by
	 * `orientation` to be upright. Returns a new buffer with the same size, pixel format and
	 * orientation as the input, or nil if the frame could not be processed (callers must not
	 * fall back to the unprocessed frame, that would leak the real background).
	 */
	func process(pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> CVPixelBuffer? {
		if case .none = effect {
			return pixelBuffer
		}

		let width = CVPixelBufferGetWidth(pixelBuffer)
		let height = CVPixelBufferGetHeight(pixelBuffer)
		let format = CVPixelBufferGetPixelFormatType(pixelBuffer)

		let upright = PluginVideoEffectsEngine.normalized(
			CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
		)
		let extent = upright.extent

		guard let mask = personMask(for: upright),
			  let background = backgroundImage(for: upright) else {
			return nil
		}

		let composited = upright
			.applyingFilter("CIBlendWithMask", parameters: [
				kCIInputBackgroundImageKey: background,
				kCIInputMaskImageKey: mask
			])
			.cropped(to: extent)

		let output = PluginVideoEffectsEngine.normalized(
			composited.oriented(PluginVideoEffectsEngine.inverse(orientation))
		)

		guard let outputBuffer = makeOutputBuffer(width: width, height: height, format: format) else {
			return nil
		}
		CVBufferPropagateAttachments(pixelBuffer, outputBuffer)
		ciContext.render(output, to: outputBuffer, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: nil)
		return outputBuffer
	}

	// MARK: - Segmentation

	private func personMask(for upright: CIImage) -> CIImage? {
		let size = upright.extent.size

		if lastMaskSize != size {
			// Temporal smoothing across different geometry produces garbage.
			sequenceHandler = VNSequenceRequestHandler()
			lastMaskSize = size
		}

		do {
			try sequenceHandler.perform([segmentationRequest], on: upright)
		} catch {
			NSLog("PluginVideoEffectsEngine#personMask() | Vision error: %@", error.localizedDescription)
			return nil
		}

		guard let maskBuffer = segmentationRequest.results?.first?.pixelBuffer else {
			return nil
		}

		let raw = CIImage(cvPixelBuffer: maskBuffer)
		let scaled = raw.transformed(by: CGAffineTransform(
			scaleX: size.width / raw.extent.width,
			y: size.height / raw.extent.height
		))
		// Feather the edge so hair and shoulders don't look cut out.
		let feather = max(1.0, min(size.width, size.height) / 240.0)
		let mask = scaled
			.clampedToExtent()
			.applyingGaussianBlur(sigma: feather)
			.cropped(to: CGRect(origin: .zero, size: size))

		return mask
	}

	// MARK: - Background

	private func backgroundImage(for upright: CIImage) -> CIImage? {
		let extent = upright.extent

		switch effect {
		case .none:
			return nil

		case .blur(let strength):
			// Blur at quarter resolution: same look, a fraction of the GPU cost.
			let downscale: CGFloat = 0.25
			let shortSide = min(extent.width, extent.height)
			let sigma = (4.0 + 36.0 * CGFloat(min(max(strength, 0), 1))) * (shortSide / 480.0) * downscale
			return upright
				.transformed(by: CGAffineTransform(scaleX: downscale, y: downscale))
				.clampedToExtent()
				.applyingGaussianBlur(sigma: Double(sigma))
				.transformed(by: CGAffineTransform(scaleX: 1 / downscale, y: 1 / downscale))
				.cropped(to: extent)

		case .image(let image):
			if let cache = backgroundCache, cache.size == extent.size {
				return cache.image
			}
			guard let filled = renderAspectFill(image, size: extent.size) else {
				return nil
			}
			backgroundCache = (extent.size, filled)
			return filled
		}
	}

	// Scales/crops `image` to fill `size` and renders it once into a GPU-friendly buffer.
	private func renderAspectFill(_ image: CIImage, size: CGSize) -> CIImage? {
		let source = PluginVideoEffectsEngine.normalized(image)
		let scale = max(size.width / source.extent.width, size.height / source.extent.height)
		let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
		let filled = scaled
			.transformed(by: CGAffineTransform(
				translationX: -(scaled.extent.width - size.width) / 2,
				y: -(scaled.extent.height - size.height) / 2
			))
			.cropped(to: CGRect(origin: .zero, size: size))

		var buffer: CVPixelBuffer?
		let attributes: [String: Any] = [
			kCVPixelBufferIOSurfacePropertiesKey as String: [:],
			kCVPixelBufferMetalCompatibilityKey as String: true
		]
		let status = CVPixelBufferCreate(
			kCFAllocatorDefault, Int(size.width), Int(size.height),
			kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer
		)
		guard status == kCVReturnSuccess, let buffer = buffer else {
			return nil
		}
		ciContext.render(filled, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: nil)
		return CIImage(cvPixelBuffer: buffer)
	}

	// MARK: - Buffers

	private func makeOutputBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
		if outputPoolKey?.width != width || outputPoolKey?.height != height || outputPoolKey?.format != format {
			let attributes: [String: Any] = [
				kCVPixelBufferPixelFormatTypeKey as String: format,
				kCVPixelBufferWidthKey as String: width,
				kCVPixelBufferHeightKey as String: height,
				kCVPixelBufferIOSurfacePropertiesKey as String: [:],
				kCVPixelBufferMetalCompatibilityKey as String: true
			]
			var pool: CVPixelBufferPool?
			CVPixelBufferPoolCreate(
				kCFAllocatorDefault,
				[kCVPixelBufferPoolMinimumBufferCountKey as String: 3] as CFDictionary,
				attributes as CFDictionary,
				&pool
			)
			outputPool = pool
			// Only cache the key on success so a transient failure is retried on the next frame.
			outputPoolKey = pool != nil ? (width, height, format) : nil
			if pool == nil {
				NSLog("PluginVideoEffectsEngine#makeOutputBuffer() | failed to create pool %dx%d format=%u", width, height, format)
			}
		}

		guard let pool = outputPool else {
			return nil
		}
		var buffer: CVPixelBuffer?
		CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
		return buffer
	}

	// MARK: - Geometry helpers

	static func normalized(_ image: CIImage) -> CIImage {
		let origin = image.extent.origin
		if origin == .zero {
			return image
		}
		return image.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
	}

	static func inverse(_ orientation: CGImagePropertyOrientation) -> CGImagePropertyOrientation {
		switch orientation {
		case .right: return .left
		case .left: return .right
		case .rightMirrored: return .rightMirrored
		case .leftMirrored: return .leftMirrored
		default: return orientation // .up, .down, .upMirrored, .downMirrored are self-inverse
		}
	}

	// Loads an image (JPEG/PNG/HEIC...) honouring EXIF orientation, capped at `maxDimension`.
	static func loadBackground(data: Data, maxDimension: CGFloat = 1920) -> CIImage? {
		guard var image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
			return nil
		}
		image = normalized(image)
		let longSide = max(image.extent.width, image.extent.height)
		if longSide > maxDimension {
			let scale = maxDimension / longSide
			image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
		}
		return image
	}
}
