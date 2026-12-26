// Pictures of one window, also while others cover it, by ScreenCaptureKit; never of the whole screen.
import Cocoa
import ScreenCaptureKit

/// macOS's capture gave no answer in time: it is asked again, as it answers the next one while others capture too.
struct NoAnswer: Error {}

/// How long macOS's capture gets for one answer, and how often it is asked.
private let patience = 2
private let attempts = 3

/// Does `work`, which asks macOS's capture, and again when no answer comes; after the last one that failed the driver may
/// have to end (`captureHangs`).
func insisting<T>(_ work: () throws -> T) throws -> T {
	for _ in 1..<attempts {
		do { return try work() } catch is NoAnswer { if requests.stops { throw stopped() } }
	}
	do { return try work() } catch is NoAnswer {
		captureHangs()
		throw Failure("failed", "no picture from macOS within \(patience * attempts) s, asked \(attempts) times")
	}
}

/// What a task leaves for who waits for it: written before the semaphore is signalled, read after.
private final class Outcome<T>: @unchecked Sendable {
	var result: Result<T, Error> = .failure(Failure("failed", "no answer from macOS in time"))
}

/// Runs `work` and waits for it: requests run one after the other.
func waitFor<T>(_ work: @escaping () async throws -> T) throws -> T {
	let done = DispatchSemaphore(value: 0)
	let outcome = Outcome<T>()
	let task = Task {
		do { outcome.result = .success(try await work()) } catch { outcome.result = .failure(error) }
		done.signal()
	}
	if done.wait(timeout: .now() + .seconds(patience)) == .timedOut {
		task.cancel()
		throw NoAnswer()
	}
	unanswered = 0
	return try outcome.result.get()
}

/// How often in a row macOS's capture gave no answer.
private var unanswered = 0

/// After other drivers ended, macOS's capture may never answer this process again, and answers a new one at once: so the
/// second time the driver ends, and the plugin starts another at the next use.
private func captureHangs() {
	unanswered += 1
	if unanswered >= 2 { DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { end() } }
}

/// The windows macOS lets capture, kept between pictures: asking for all of them takes most of a picture's time.
private var captured: [CGWindowID: SCWindow] = [:]

func capturable(_ window: Window) throws -> SCWindow {
	if let known = captured[window.id], known.frame.size == window.frame.size { return known }
	let content = try insisting {
		try waitFor { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
	}
	captured = Dictionary(content.windows.map { ($0.windowID, $0) }) { first, _ in first }
	guard let found = captured[window.id] else { throw Failure("no_window", "macOS gives no picture of this window") }
	return found
}

extension SCStreamConfiguration {
	/// Leaves a window's shadow out of its picture. macOS 13 can't be told; its pictures of windows are not taken by this.
	func leaveOutShadow() {
		if #available(macOS 14.0, *) { ignoreShadowsSingleWindow = true }
	}
}

/// `part` of the window as macOS 13 gives it, which has no single pictures by ScreenCaptureKit; `width` by `height` pixels.
private func olderPicture(of window: Window, _ part: CGRect, width: Int, height: Int) throws -> CGImage {
	guard
		let whole = CGWindowListCreateImage(
			.null, .optionIncludingWindow, window.id, [.boundsIgnoreFraming, .bestResolution]),
		whole.width > 1, whole.height > 1
	else { throw Failure("failed", "macOS gave no picture of this window") }
	let across = CGFloat(whole.width) / window.frame.width
	let down = CGFloat(whole.height) / window.frame.height
	let pixels = CGRect(x: part.minX * across, y: part.minY * down, width: part.width * across, height: part.height * down)
	guard
		let cut = whole.cropping(to: pixels.integral), let colors = CGColorSpace(name: CGColorSpace.sRGB),
		let canvas = CGContext(
			data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colors,
			bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
	else { throw Failure("failed", "no memory for a picture of this window") }
	canvas.interpolationQuality = .high
	canvas.draw(cut, in: CGRect(x: 0, y: 0, width: width, height: height))
	guard let image = canvas.makeImage() else { throw Failure("failed", "no memory for a picture of this window") }
	return image
}

/// The longest edge a model takes without scaling a picture down itself.
private let longestEdge = 1568

/// A picture of a target's window as PNG, one pixel per point unless that is too large; of `region`, sharper.
func picture(of target: Target, _ request: Request) throws -> (fields: Fields, bytes: Data) {
	try needScreenRecording()
	let window = target.window
	let whole = CGRect(origin: .zero, size: window.frame.size)
	var part = whole
	if let region = request.region {
		guard region.count == 4 else { throw Failure("bad_request", "a region is x, y, width, height") }
		part = CGRect(x: region[0], y: region[1], width: region[2], height: region[3]).intersection(whole)
		guard part.width >= 1, part.height >= 1 else { throw Failure("bad_request", "the region is outside the window") }
	}
	let most = Double(min(max(request.size ?? longestEdge, 64), 4096))
	// A part of a window is asked for to see it better: as sharp as the screen.
	let scale = min(request.region == nil && request.size == nil ? 1 : 2, most / max(part.width, part.height))
	let configuration = SCStreamConfiguration()
	configuration.width = Int((part.width * scale).rounded())
	configuration.height = Int((part.height * scale).rounded())
	configuration.showsCursor = false
	configuration.leaveOutShadow()
	configuration.scalesToFit = true
	let take = { () throws -> CGImage in
		if screenLocked() { throw lockedMeanwhile() }
		guard #available(macOS 14.0, *) else {
			return try olderPicture(of: window, part, width: configuration.width, height: configuration.height)
		}
		let filter = SCContentFilter(desktopIndependentWindow: try capturable(window))
		// A window that belongs to another, as a list of suggestions, is given with that one around it: its own part of that.
		let given = filter.contentRect
		let inset = CGPoint(x: window.frame.minX - given.minX, y: window.frame.minY - given.minY)
		let isInside = given.width > window.frame.width + 1 || given.height > window.frame.height + 1
		if isInside { configuration.sourceRect = part.offsetBy(dx: inset.x, dy: inset.y) }
		else if part != whole { configuration.sourceRect = part }
		return try insisting {
			try waitFor { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) }
		}
	}
	let image: CGImage
	do {
		image = try take()
	} catch {
		// What was known of the windows may be old, and another driver's end interrupts this one too: once more.
		if let failure = error as? Failure, failure.code == "locked" { throw failure }
		captured = [:]
		do { image = try take() } catch let failure as Failure { throw failure } catch {
			throw Failure("failed", "macOS gave no picture of this window: \(error.localizedDescription)")
		}
	}
	let fields: Fields = [
		"window": window.fields, "mimeType": "image/png", "width": image.width, "height": image.height,
		"region": numbers(part), "pixelsPerPoint": scale,
	]
	return (fields, try png(image))
}

/// The window as it looks now, small: only to tell whether it changes. Nothing where no picture can be had.
func glance(_ target: Target) -> Data? {
	guard (try? needScreenRecording()) != nil, !screenLocked() else { return nil }
	let frame = target.window.frame
	let scale = min(1, 640 / max(frame.width, frame.height))
	guard #available(macOS 14.0, *) else {
		let image = try? olderPicture(
			of: target.window, CGRect(origin: .zero, size: frame.size),
			width: max(1, Int(frame.width * scale)), height: max(1, Int(frame.height * scale)))
		return image?.dataProvider?.data as Data?
	}
	guard let window = try? capturable(target.window) else { return nil }
	let configuration = SCStreamConfiguration()
	configuration.width = max(1, Int(frame.width * scale))
	configuration.height = max(1, Int(frame.height * scale))
	configuration.showsCursor = false
	configuration.leaveOutShadow()
	let image = try? waitFor {
		try await SCScreenshotManager.captureImage(
			contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
	}
	return image?.dataProvider?.data as Data?
}

/// Whether the window looks other than `shown` within half a second.
func changes(_ target: Target, since shown: Data) -> Bool {
	let deadline = Date(timeIntervalSinceNow: 0.5)
	repeat {
		usleep(60_000)
		if let now = glance(target), now != shown { return true }
	} while Date() < deadline
	return false
}

func png(_ image: CGImage) throws -> Data {
	let data = NSMutableData()
	guard let file = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
		throw Failure("failed", "no PNG from macOS")
	}
	CGImageDestinationAddImage(file, image, nil)
	guard CGImageDestinationFinalize(file) else { throw Failure("failed", "no PNG from macOS") }
	return data as Data
}

/// The `screenshot` request.
func screenshot(_ request: Request) throws -> Answer {
	let picture = try picture(of: try target(request), request)
	return Answer(picture.fields, bytes: picture.bytes)
}
