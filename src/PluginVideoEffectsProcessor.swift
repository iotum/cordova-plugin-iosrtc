import Foundation
import AVFoundation
import CoreImage
import UIKit
import WebRTC

/*
 * Sits between RTCCameraVideoCapturer and RTCVideoSource and applies background effects
 * to camera frames before WebRTC fans them out to local renderers and encoders.
 *
 *   RTCCameraVideoCapturer --delegate--> PluginVideoEffectsProcessor --> RTCVideoSource
 *
 * - No effect: frames are forwarded synchronously, unchanged.
 * - Effect active: frames are processed on a private serial queue, one at a time; frames that
 *   arrive while busy are dropped. If processing fails the frame is dropped rather than sent
 *   unprocessed, so the real background is never exposed while an effect is on.
 */
class PluginVideoEffectsProcessor : NSObject, RTCVideoCapturerDelegate {

	private static var associationKey: UInt8 = 0

	// The source owns the processor (see attach) so cloned tracks can find it.
	private weak var source: RTCVideoSource?

	private let processingQueue = DispatchQueue(label: "cordova-plugin-iosrtc.video-effects", qos: .userInteractive)
	private let loadingQueue = DispatchQueue(label: "cordova-plugin-iosrtc.video-effects.loading", qos: .userInitiated)

	// Guarded by `lock`.
	private let lock = NSLock()
	private var effectActive = false
	private var busy = false
	private var generation = 0
	// Latest setEffect request; older requests that finish later (e.g. slow image loads) are rejected.
	private var latestRequest = 0
	// Process every Nth camera frame (raised under thermal pressure).
	private var frameStride = 1
	private var frameCounter = 0

	// Only touched on processingQueue.
	private var engineStorage: AnyObject?
	private var currentEffectJSON: [String: Any] = ["type": "none"]
	// Raw value of ProcessInfo.ThermalState (iOS 11+); stored as Int to keep the class deployable below iOS 11.
	private var lastThermalState: Int = 0
	private var statsWindowStart = CACurrentMediaTime()
	private var statsProcessed = 0
	private var statsDropped = 0
	private var statsFailed = 0
	private var statsProcessingTime: CFTimeInterval = 0

	init(source: RTCVideoSource) {
		self.source = source
		super.init()
		objc_setAssociatedObject(source, &PluginVideoEffectsProcessor.associationKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
	}

	static func processor(for source: RTCVideoSource) -> PluginVideoEffectsProcessor? {
		return objc_getAssociatedObject(source, &associationKey) as? PluginVideoEffectsProcessor
	}

	static var isSupported: Bool {
		#if targetEnvironment(simulator)
		return false
		#else
		if #available(iOS 15.0, *) {
			return true
		}
		return false
		#endif
	}

	static func capabilities() -> [String: Any] {
		let supported = isSupported
		return [
			"supported": supported,
			"blur": supported,
			"image": supported,
			"engine": "vision"
		]
	}

	// MARK: - RTCVideoCapturerDelegate

	func capturer(_ capturer: RTCVideoCapturer, didCapture frame: RTCVideoFrame) {
		lock.lock()
		if !effectActive {
			// Forward under the lock so an effect can't become active (and be reported as
			// applied) while an unprocessed frame is still being delivered.
			source?.capturer(capturer, didCapture: frame)
			lock.unlock()
			return
		}
		frameCounter &+= 1
		if busy || (frameStride > 1 && frameCounter % frameStride != 0) {
			lock.unlock()
			processingQueue.async { self.statsDropped += 1 }
			return
		}
		busy = true
		let frameGeneration = generation
		lock.unlock()

		processingQueue.async {
			let output = autoreleasepool { self.process(frame) }

			self.lock.lock()
			self.busy = false
			// Discard results produced under a stale effect so frames never go out of order
			// with the pass-through path, and never leak after the effect is switched.
			let deliver = output != nil && self.effectActive && frameGeneration == self.generation
			self.lock.unlock()

			if deliver {
				self.source?.capturer(capturer, didCapture: output!)
			}
		}
	}

	// MARK: - Effect configuration

	/*
	 * options:
	 *   type: "none" | "blur" | "image"
	 *   blurStrength: 0...1 (blur only, default 0.5)
	 *   image: URL of the background (image only). Supports data:, http(s)://, file:// and paths
	 *          relative to the app's www folder (also app://localhost/... style URLs).
	 *
	 * The completion is called on an arbitrary queue once the effect is in place, with nil or an
	 * error message. On error the previous effect stays active.
	 */
	func setEffect(options: NSDictionary, completion: @escaping (_ state: [String: Any]?, _ error: String?) -> Void) {
		guard #available(iOS 15.0, *), PluginVideoEffectsProcessor.isSupported else {
			completion(nil, "video effects require iOS 15 on a physical device")
			return
		}

		let type = (options.object(forKey: "type") as? String) ?? "none"

		lock.lock()
		latestRequest += 1
		let request = latestRequest
		lock.unlock()

		switch type {
		case "none":
			apply(effect: .none, json: ["type": "none"], request: request, completion: completion)

		case "blur":
			var strength = (options.object(forKey: "blurStrength") as? NSNumber)?.doubleValue ?? 0.5
			strength = min(max(strength, 0), 1)
			apply(effect: .blur(strength: strength), json: ["type": "blur", "blurStrength": strength], request: request, completion: completion)

		case "image":
			guard let image = options.object(forKey: "image") as? String, !image.isEmpty else {
				completion(nil, "image is required for type 'image'")
				return
			}
			PluginVideoEffectsProcessor.loadImageData(image, queue: loadingQueue) { data, error in
				guard let data = data else {
					completion(nil, error ?? "failed to load image")
					return
				}
				guard let background = PluginVideoEffectsEngine.loadBackground(data: data) else {
					completion(nil, "unsupported image data")
					return
				}
				self.apply(effect: .image(background), json: ["type": "image"], request: request, completion: completion)
			}

		default:
			completion(nil, "unknown effect type '\(type)'")
		}
	}

	@available(iOS 15.0, *)
	private func apply(effect: PluginVideoEffectsEngine.Effect, json: [String: Any], request: Int, completion: @escaping (_ state: [String: Any]?, _ error: String?) -> Void) {
		processingQueue.async {
			self.lock.lock()
			let superseded = request != self.latestRequest
			self.lock.unlock()
			if superseded {
				completion(nil, "superseded by a newer setVideoEffect call")
				return
			}

			let active: Bool
			if case .none = effect {
				active = false
			} else {
				active = true
			}

			let engine = self.engine(createIfNeeded: active)
			engine?.effect = effect
			if !active {
				engine?.reset()
			}
			self.currentEffectJSON = json

			self.lock.lock()
			self.effectActive = active
			self.generation += 1
			self.lock.unlock()

			NSLog("PluginVideoEffectsProcessor#setEffect() | %@", json.description)
			completion(json, nil)
		}
	}

	func getEffect(completion: @escaping (_ state: [String: Any]) -> Void) {
		processingQueue.async {
			completion(self.currentEffectJSON)
		}
	}

	// Drop temporal state (masks, pools) e.g. when the camera changes or capture stops.
	func reset() {
		processingQueue.async {
			if #available(iOS 15.0, *) {
				self.engine(createIfNeeded: false)?.reset()
			}
		}
	}

	// MARK: - Processing (processingQueue)

	@available(iOS 15.0, *)
	private func engine(createIfNeeded: Bool) -> PluginVideoEffectsEngine? {
		if let engine = engineStorage as? PluginVideoEffectsEngine {
			return engine
		}
		guard createIfNeeded else {
			return nil
		}
		let engine = PluginVideoEffectsEngine()
		engineStorage = engine
		return engine
	}

	private func process(_ frame: RTCVideoFrame) -> RTCVideoFrame? {
		guard #available(iOS 15.0, *), let engine = engine(createIfNeeded: false) else {
			return nil
		}
		guard let buffer = frame.buffer as? RTCCVPixelBuffer else {
			statsFailed += 1
			return nil
		}

		adaptToThermalState(engine)

		let start = CACurrentMediaTime()
		guard let processed = engine.process(
			pixelBuffer: buffer.pixelBuffer,
			orientation: PluginVideoEffectsProcessor.orientation(for: frame.rotation)
		) else {
			statsFailed += 1
			logStatsIfNeeded()
			return nil
		}
		statsProcessingTime += CACurrentMediaTime() - start
		statsProcessed += 1
		logStatsIfNeeded()

		let outputBuffer = RTCCVPixelBuffer(
			pixelBuffer: processed,
			adaptedWidth: buffer.width,
			adaptedHeight: buffer.height,
			cropWidth: buffer.cropWidth,
			cropHeight: buffer.cropHeight,
			cropX: buffer.cropX,
			cropY: buffer.cropY
		)
		return RTCVideoFrame(buffer: outputBuffer, rotation: frame.rotation, timeStampNs: frame.timeStampNs)
	}

	@available(iOS 15.0, *)
	private func adaptToThermalState(_ engine: PluginVideoEffectsEngine) {
		let state = ProcessInfo.processInfo.thermalState
		if state.rawValue == lastThermalState {
			return
		}
		lastThermalState = state.rawValue

		// Never reuse a stale mask under load (it would expose the background where the person
		// moved); lower quality and skip frames instead.
		let stride: Int
		switch state {
		case .nominal, .fair:
			engine.quality = .balanced
			stride = 1
		case .serious:
			engine.quality = .fast
			stride = 1
		case .critical:
			engine.quality = .fast
			stride = 2
		@unknown default:
			engine.quality = .fast
			stride = 2
		}
		lock.lock()
		frameStride = stride
		lock.unlock()
		NSLog("PluginVideoEffectsProcessor | thermal state %d -> quality %@ frameStride %d",
			  state.rawValue, engine.quality == .fast ? "fast" : "balanced", stride)
	}

	private func logStatsIfNeeded() {
		let now = CACurrentMediaTime()
		let elapsed = now - statsWindowStart
		if elapsed < 5 {
			return
		}
		let average = statsProcessed > 0 ? statsProcessingTime / Double(statsProcessed) * 1000 : 0
		NSLog("PluginVideoEffectsProcessor | %.1f fps processed, avg %.1f ms/frame, dropped %d, failed %d",
			  Double(statsProcessed) / elapsed, average, statsDropped, statsFailed)
		statsWindowStart = now
		statsProcessed = 0
		statsDropped = 0
		statsFailed = 0
		statsProcessingTime = 0
	}

	// MARK: - Helpers

	// RTCVideoRotation is the clockwise rotation needed to display the buffer upright.
	static func orientation(for rotation: RTCVideoRotation) -> CGImagePropertyOrientation {
		switch rotation {
		case ._90: return .right
		case ._180: return .down
		case ._270: return .left
		default: return .up
		}
	}

	// Percent-decodes into raw bytes (unlike removingPercentEncoding, which requires valid UTF-8).
	static func percentDecodedBytes(_ payload: Substring) -> Data? {
		let input = Array(payload.utf8)
		var output = Data(capacity: input.count)
		var i = 0
		while i < input.count {
			let byte = input[i]
			if byte == UInt8(ascii: "%") {
				guard i + 2 < input.count,
					  let hi = hexValue(input[i + 1]),
					  let lo = hexValue(input[i + 2]) else {
					return nil
				}
				output.append(hi << 4 | lo)
				i += 3
			} else {
				output.append(byte)
				i += 1
			}
		}
		return output
	}

	private static func hexValue(_ c: UInt8) -> UInt8? {
		switch c {
		case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
		case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
		case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
		default: return nil
		}
	}

	static func loadImageData(_ source: String, queue: DispatchQueue, completion: @escaping (_ data: Data?, _ error: String?) -> Void) {
		if source.hasPrefix("data:") {
			queue.async {
				guard let comma = source.firstIndex(of: ",") else {
					completion(nil, "invalid data URL")
					return
				}
				let header = source[source.startIndex..<comma]
				var data = PluginVideoEffectsProcessor.percentDecodedBytes(source[source.index(after: comma)...])
				if let bytes = data, header.hasSuffix(";base64") {
					data = Data(base64Encoded: bytes, options: .ignoreUnknownCharacters)
				}
				completion(data, data == nil ? "invalid data URL" : nil)
			}
			return
		}

		let url = URL(string: source)
		let scheme = url?.scheme?.lowercased()

		if scheme == "http" || scheme == "https" {
			var request = URLRequest(url: url!)
			request.timeoutInterval = 15
			URLSession.shared.dataTask(with: request) { data, response, error in
				if let error = error {
					completion(nil, "failed to download image: \(error.localizedDescription)")
					return
				}
				if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
					completion(nil, "failed to download image: HTTP \(http.statusCode)")
					return
				}
				completion(data, nil)
			}.resume()
			return
		}

		queue.async {
			guard let fileURL = resolveLocalURL(source, url: url, scheme: scheme),
				  let data = try? Data(contentsOf: fileURL) else {
				completion(nil, "image not found: \(source)")
				return
			}
			completion(data, nil)
		}
	}

	private static func resolveLocalURL(_ source: String, url: URL?, scheme: String?) -> URL? {
		if scheme == "file" {
			return url
		}

		let www = Bundle.main.bundleURL.appendingPathComponent("www", isDirectory: true)
		let path: String
		if let scheme = scheme, !scheme.isEmpty, let url = url {
			// app://localhost/foo.jpg (WKURLSchemeHandler) -> www/foo.jpg
			path = url.path
		} else {
			path = source.components(separatedBy: CharacterSet(charactersIn: "?#")).first ?? source
		}

		let relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
		let candidate = www.appendingPathComponent(relative.removingPercentEncoding ?? relative)
		if FileManager.default.fileExists(atPath: candidate.path) {
			return candidate
		}
		if path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) {
			return URL(fileURLWithPath: path)
		}
		return nil
	}
}
