// The live view: a display as hardware video, for one viewer. ScreenCaptureKit gives a picture only when
// something changed, and says which rectangles did. Each goes out as video at once; where it has been quiet for a moment
// the same rectangles follow as lossless stills, as video smears small coloured text. A viewer that falls behind gets no
// more until it caught up, then the newest picture: nothing piles up. macOS shows its own sign while it captures.
//
// The person at the Mac wins: stopping the capture in macOS's own menu ends every view for good, and so does locking the
// screen; a viewer asks for another once it is unlocked.
import Cocoa
import ScreenCaptureKit
import VideoToolbox

/// The formats of pictures, as their headers name them.
enum Format: UInt8 {
	case h264 = 1
	case hevc = 2
	case png = 16
}

/// The codecs this Mac's hardware encodes, by the names viewers ask for them.
private let codecs: [String: (format: Format, type: CMVideoCodecType)] = [
	"hevc": (.hevc, kCMVideoCodecType_HEVC), "h264": (.h264, kCMVideoCodecType_H264),
]

/// The streams running, by the id of the request that started each.
private var views: [UInt32: View] = [:]
private let viewsLock = NSLock()

func view(_ id: UInt32) -> View? {
	viewsLock.lock()
	defer { viewsLock.unlock() }
	return views[id]
}

private func setView(_ id: UInt32, _ view: View?) -> View? {
	viewsLock.lock()
	defer { viewsLock.unlock() }
	let before = views[id]
	views[id] = view
	return before
}

/// Ends stream `id`: from here on nothing reaches it, and it sends nothing.
func endView(_ id: UInt32) { setView(id, nil)?.stop() }

/// Ends every stream, whatever is held down let go before this returns; with `news`, each viewer hears it first.
func endViews(_ news: Fields? = nil) {
	viewsLock.lock()
	let ending = views
	views = [:]
	viewsLock.unlock()
	for (id, view) in ending {
		view.stop()
		if let news { output.send(.event, id, news) }
	}
	for view in ending.values { view.hands.wait() }
}

/// The `control` request: whether the viewer of a stream has the Mac's mouse and keyboard. Giving them back is at once.
func controlView(_ id: UInt32, _ request: Request) {
	guard let stream = request.stream, let view = view(stream) else {
		return output.send(.failure, id, Failure("gone", "this view has ended").fields)
	}
	guard request.on == true else {
		view.hands.close()
		return output.send(.answer, id, ["controls": false])
	}
	do {
		try needAccessibility()
	} catch {
		return output.send(.failure, id, (error as! Failure).fields)
	}
	view.hands.open { failure in
		if let failure { return output.send(.failure, id, failure.fields) }
		view.tell(["used": here.acts])
		output.send(.answer, id, ["controls": true])
	}
}

/// Follows whether the screen is locked, for every view: macOS says so, and it is looked at all the time besides.
func watchLock() {
	let center = DistributedNotificationCenter.default()
	center.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: nil) { _ in everyView { $0.locks() } }
	NSWorkspace.shared.notificationCenter.addObserver(
		forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: nil
	) { _ in everyView { $0.locks() } }
}

func everyView(_ act: (View) -> Void) {
	viewsLock.lock()
	let all = Array(views.values)
	viewsLock.unlock()
	all.forEach(act)
}

/// The displays, the main one first.
func displays() -> [Fields] {
	NSScreen.screens.compactMap { screen in
		let key = NSDeviceDescriptionKey("NSScreenNumber")
		guard let id = screen.deviceDescription[key] as? CGDirectDisplayID else { return nil }
		let bounds = CGDisplayBounds(id)
		let scale = screen.backingScaleFactor
		return [
			"display": Int(id), "name": screen.localizedName, "width": Int(bounds.width * scale),
			"height": Int(bounds.height * scale), "main": CGDisplayIsMain(id) != 0,
		]
	}
}

/// The `view` request: starts the stream with the request's own id.
func startView(_ id: UInt32, _ request: Request) throws -> Fields {
	try needScreenRecording()
	let asked = (request.codecs ?? []).filter { codecs[$0] != nil }
	guard let name = asked.first(where: { hasEncoder(codecs[$0]!.type) }), let codec = codecs[name] else {
		throw Failure("bad_request", "this Mac's hardware encodes none of these codecs: \(asked.joined(separator: ", "))")
	}
	let (filter, area) = try source(request)
	let view = View(id, filter, area, codec.format, codec.type) { try source(request).0 }
	_ = setView(id, view)
	do {
		try view.start(width: request.width ?? 0, height: request.height ?? 0)
		// Taken back before the view was there to be ended.
		if requests.stops { throw stopped() }
	} catch {
		endView(id)
		throw error
	}
	return ["codec": name, "width": view.width, "height": view.height, "displays": displays()]
}

/// Whether this Mac's hardware encodes video of `type`.
private func hasEncoder(_ type: CMVideoCodecType) -> Bool {
	newEncoder(type, width: 640, height: 360).map { VTCompressionSessionInvalidate($0) } != nil
}

/// A hardware encoder. Intel Macs' know no low latency mode: theirs are fast enough without.
private func newEncoder(_ type: CMVideoCodecType, width: Int, height: Int) -> VTCompressionSession? {
	for lowLatency in [true, false] {
		var made: VTCompressionSession?
		var specification: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
		if lowLatency { specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
		let status = VTCompressionSessionCreate(
			allocator: nil, width: Int32(width), height: Int32(height), codecType: type,
			encoderSpecification: specification as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
			outputCallback: nil, refcon: nil, compressionSessionOut: &made)
		if status == noErr, let made { return made }
	}
	return nil
}

/// How many pixels the display at `area` has per point. macOS 13's filters don't know, though the SDK lets them be asked:
/// asking one ends the process.
private func pixelsPerPoint(_ filter: SCContentFilter, _ area: CGRect) -> CGFloat {
	if #available(macOS 14.0, *) { return CGFloat(filter.pointPixelScale) }
	var display = CGMainDisplayID()
	var count: UInt32 = 0
	CGGetDisplaysWithPoint(CGPoint(x: area.midX, y: area.midY), 1, &display, &count)
	guard let mode = CGDisplayCopyDisplayMode(display), mode.width > 0 else { return 1 }
	return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
}

/// The display a request wants to see, and where that is on the screen, in points.
private func source(_ request: Request) throws -> (SCContentFilter, CGRect) {
	let content = try insisting {
		try waitFor { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
	}
	let wanted = request.display.map(CGDirectDisplayID.init) ?? CGMainDisplayID()
	guard let display = content.displays.first(where: { $0.displayID == wanted }) else {
		throw Failure("no_display", "this Mac has no such display now", ["displays": displays()])
	}
	return (SCContentFilter(display: display, excludingWindows: []), CGDisplayBounds(wanted))
}

/// How long a capture that began may take to its first picture, and how often it begins anew without one.
private let firstPicture: TimeInterval = 1.5
private let mostBeginnings = 4
/// How long a rectangle is quiet before it is sent sharp.
private let quiet: TimeInterval = 0.25
/// The largest still, in pixels: a picture of the computer's shows whole in many of them, and nothing waits long for one.
private let stillPixels = 96_000

final class View: NSObject, SCStreamOutput, SCStreamDelegate {
	/// Where the picture is on the screen, in points.
	let area: CGRect
	let hands: Hands
	private let caret: CaretWatch
	private let pointer: PointerWatch
	private(set) var width = 0
	private(set) var height = 0
	private let id: UInt32
	private var filter: SCContentFilter
	/// Finds what is captured anew, for a stream that starts over.
	private let findAgain: () throws -> SCContentFilter
	private let format: Format
	private let type: CMVideoCodecType
	/// Everything below is touched on this queue only.
	private let queue: DispatchQueue
	/// The capture wanted now: another one that still runs, or starts late, is stopped.
	private var stream: SCStream?
	private var encoder: VTCompressionSession?
	private var latest: (picture: CVPixelBuffer, captured: UInt64)?
	/// What changed since the last video picture, and since each place was last sent sharp.
	private var changed: [CGRect] = []
	private var soft = SoftPlaces()
	private var wantsKey = true
	private var sent: UInt32 = 0
	private var stillsSent: UInt32 = 0
	private var line = Line()
	/// The screen was locked: the view shows nothing any more, and only says when it is unlocked.
	private var locked = false
	/// Since when it is not locked any more: said once that has held for a moment.
	private var unlockedAt: Date?
	/// Rises when what was captured before may no longer be sent: pictures still being encoded are dropped.
	private var round = 0
	private var timer: DispatchSourceTimer?
	private var stopped = false
	/// Since when the capture runs that has given no picture yet, and how often it began anew for that in a row.
	private var started: Date?
	private var beginnings = 0

	fileprivate init(
		_ id: UInt32, _ filter: SCContentFilter, _ area: CGRect, _ format: Format, _ type: CMVideoCodecType,
		findAgain: @escaping () throws -> SCContentFilter
	) {
		self.findAgain = findAgain
		self.id = id
		self.filter = filter
		self.area = area
		hands = Hands(over: area)
		caret = CaretWatch(over: area)
		pointer = PointerWatch(over: area)
		self.format = format
		self.type = type
		queue = DispatchQueue(label: "view \(id)", qos: .userInteractive)
		super.init()
		hands.onIgnored = {
			output.send(.event, id, [
				"ignored": "no_control", "message": "Nobody controls this view: input goes nowhere until control is asked for.",
			])
		}
		hands.onLost = { output.send(.event, id, ["controls": false]) }
		hands.onDone = { output.send(.event, id, $1 ? ["did": $0, "late": true] : ["did": $0]) }
	}

	func start(width: Int, height: Int) throws {
		try queue.sync {
			size(width, height)
			try makeEncoder()
		}
		try insisting { try capture() }
		queue.async { [self] in
			guard !stopped else { return }
			let timer = DispatchSource.makeTimerSource(queue: queue)
			timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
			timer.setEventHandler { [weak self] in
				self?.lookAtLock()
				self?.lookAtStart()
				self?.sharpen()
				self?.lookAtCaret()
				self?.lookAtPointer()
			}
			timer.resume()
			self.timer = timer
		}
	}

	/// Starts capturing. Where the view ended or the screen was locked meanwhile, also while macOS had not answered yet,
	/// nothing is captured.
	private func capture() throws {
		let stream = try queue.sync { () -> SCStream? in
			guard !stopped, !locked else { return nil }
			let stream = SCStream(filter: filter, configuration: configuration(), delegate: self)
			try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
			self.stream = stream
			return stream
		}
		guard let stream else { return }
		do {
			try waitFor { [self] in
				try await stream.startCapture()
				if !isWanted(stream) { try? await stream.stopCapture() }
			}
		} catch {
			// It may start late after all: nobody wants it then.
			queue.sync { if self.stream === stream { self.stream = nil } }
			stream.stopCapture { _ in }
			throw error
		}
		queue.sync { if self.stream === stream { started = Date() } }
	}

	/// A capture that began gives its first picture at once. Sometimes none comes, while other programs capture too: then it
	/// begins anew.
	private func lookAtStart() {
		guard let since = started, latest == nil, !stopped, !locked, Date().timeIntervalSince(since) > firstPicture else {
			return
		}
		started = nil
		DispatchQueue.global(qos: .userInitiated).async { [self] in captureAgain("macOS gives no picture of the screen") }
	}

	private func isWanted(_ stream: SCStream) -> Bool { queue.sync { self.stream === stream } }

	/// Lets go of the capture and of everything seen; on `queue`.
	private func dropCapture() {
		stream?.stopCapture { _ in }
		stream = nil
		latest = nil
		changed = []
		soft.clear()
		round += 1
		output.forget(id)
		// Nobody waits for the viewer to draw what it will never see.
		line.forget()
	}

	/// Ends it. What is held down is let go, and nothing is sent any more once this returns.
	func stop() {
		hands.close()
		queue.sync {
			guard !stopped else { return }
			stopped = true
			timer?.cancel()
			timer = nil
			dropCapture()
			if let encoder { VTCompressionSessionInvalidate(encoder) }
			encoder = nil
		}
	}

	func tell(_ news: Fields) { output.send(.event, id, news) }

	/// The screen is being locked: nobody controls it, and nothing of it is captured or sent.
	func locks() {
		hands.close()
		queue.async { [self] in
			unlockedAt = nil
			guard !stopped, !locked else { return }
			locked = true
			dropCapture()
			output.send(.event, id, ["locked": true])
		}
	}

	/// Tells where the pointer is and what it looks like: it is in the picture too, but later.
	private func lookAtPointer() {
		guard !stopped, !locked, latest != nil, let news = pointer.look() else { return }
		output.send(.event, id, news)
	}

	/// Tells who controls the screen where the text cursor is, as places in input are told.
	private func lookAtCaret() {
		guard !stopped, !locked, hands.areOpen else { return }
		caret.look(on: queue) { [weak self] place in
			guard let self, !self.stopped, !self.locked, self.hands.areOpen else { return }
			let along = { (at: CGFloat, from: CGFloat, length: CGFloat) in Int((at - from) / length * 65535) }
			output.send(.event, self.id, ["caret": [
				along(place.x, self.area.minX, self.area.width), along(place.y, self.area.minY, self.area.height),
			]])
		}
	}

	/// Looks whether the screen is locked, and says so once it has been unlocked for a moment.
	private func lookAtLock() {
		if screenLocked() { return locks() }
		guard locked else { return }
		guard let since = unlockedAt else {
			unlockedAt = Date()
			return
		}
		guard Date().timeIntervalSince(since) > 0.5 else { return }
		output.send(.event, id, ["locked": false])
		timer?.cancel()
	}

	/// Takes the size for a viewer of `width` by `height` pixels: an eighth of the full size or more of them.
	private func size(_ width: Int, _ height: Int) {
		let scale = pixelsPerPoint(filter, area)
		let full = CGSize(width: area.width * scale, height: area.height * scale)
		let fits = width > 0 && height > 0 ? min(CGFloat(width) / full.width, CGFloat(height) / full.height) : 1
		let part = min(max((fits * 8).rounded(.up) / 8, 0.25), 1)
		// Video wants even sizes.
		self.width = Int(full.width * part) & ~1
		self.height = Int(full.height * part) & ~1
	}

	private func configuration() -> SCStreamConfiguration {
		let configuration = SCStreamConfiguration()
		configuration.width = width
		configuration.height = height
		configuration.pixelFormat = kCVPixelFormatType_32BGRA
		configuration.colorSpaceName = CGColorSpace.sRGB
		configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
		configuration.queueDepth = 6
		configuration.showsCursor = true
		configuration.scalesToFit = true
		configuration.leaveOutShadow()
		return configuration
	}

	private func makeEncoder() throws {
		if let encoder { VTCompressionSessionInvalidate(encoder) }
		guard let made = newEncoder(type, width: width, height: height) else {
			throw Failure("failed", "this Mac has no hardware encoder for the video")
		}
		let properties: [CFString: Any] = [
			kVTCompressionPropertyKey_RealTime: true,
			kVTCompressionPropertyKey_AllowFrameReordering: false,
			kVTCompressionPropertyKey_ProfileLevel: format == .hevc
				? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
			kVTCompressionPropertyKey_ExpectedFrameRate: 60,
			// Key frames come when they are asked for.
			kVTCompressionPropertyKey_MaxKeyFrameInterval: 1_000_000,
			kVTCompressionPropertyKey_AverageBitRate: line.rate,
			// Stills are sRGB: the video has to say the same, or the two differ in colour where they meet.
			kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
			kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_sRGB,
			kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
		]
		for (key, value) in properties { VTSessionSetProperty(made, key: key, value: value as CFTypeRef) }
		encoder = made
		followLine()
		VTCompressionSessionPrepareToEncodeFrames(made)
		wantsKey = true
	}

	// MARK: Pictures in

	func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of kind: SCStreamOutputType) {
		guard stream === self.stream, let picture = sample.imageBuffer,
			let about = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
				as? [[SCStreamFrameInfo: Any]])?.first,
			about[.status] as? Int == SCFrameStatus.complete.rawValue,
			// One of the size before a change of it.
			CVPixelBufferGetWidth(picture) == width, CVPixelBufferGetHeight(picture) == height
		else { return }
		let whole = CGRect(x: 0, y: 0, width: width, height: height)
		let rectangles = (about[.dirtyRects] as? [Fields])?.compactMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
		var dirty = joined((rectangles ?? [whole]).map { $0.integral.intersection(whole) }.filter { !$0.isEmpty })
		if let before = latest { dirty = differing(picture, before.picture, in: dirty) }
		if screenLocked() { return locks() }
		latest = (picture, machMicroseconds(about[.displayTime] as? UInt64))
		started = nil
		beginnings = 0
		changed = joined(changed + dirty)
		encode()
	}

	/// macOS ends the captures of every driver when one of them ends, as they share a name, and sometimes one by itself:
	/// the stream starts over. Once a person stopped one in macOS's own menu, no view goes on.
	func stream(_ stream: SCStream, didStopWithError error: Error) {
		DispatchQueue.global(qos: .userInitiated).async { [self] in
			if (error as? SCStreamError)?.code == .userStopped {
				return endViews(["stopped": error.localizedDescription, "byPerson": true])
			}
			guard isWanted(stream) else { return }
			usleep(300_000)
			captureAgain(error.localizedDescription)
		}
	}

	/// Captures anew, tried three times; `why` is what the viewer hears when it does not come back.
	private func captureAgain(_ why: String) {
		let isHopeless = queue.sync { () -> Bool in
			beginnings += 1
			return beginnings > mostBeginnings
		}
		for turn in 1...3 where !isHopeless {
			do {
				let found = try findAgain()
				queue.sync {
					stream?.stopCapture { _ in }
					stream = nil
					started = nil
					filter = found
					latest = nil
					wantsKey = true
				}
				try insisting { try capture() }
				return
			} catch { usleep(useconds_t(turn) * 300_000) }
			if queue.sync(execute: { stopped || locked }) { return }
		}
		endViews(["stopped": why])
		// macOS answers a new process where it no longer answers this one: the plugin starts one at the next use.
		usleep(200_000)
		end()
	}

	/// Sends the newest picture as video, unless the viewer is behind or has it already.
	private func encode() {
		guard let encoder, let (picture, captured) = latest, wantsKey || !changed.isEmpty, line.takesPicture else {
			return
		}
		let key = wantsKey
		let rectangles = key ? [CGRect(x: 0, y: 0, width: width, height: height)] : changed
		wantsKey = false
		changed = []
		soft.add(rectangles)
		sent += 1
		let number = sent
		line.encodes(number)
		let options = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
		let time = CMTime(value: CMTimeValue(captured), timescale: 1_000_000)
		let now = round
		let status = VTCompressionSessionEncodeFrame(
			encoder, imageBuffer: picture, presentationTimeStamp: time, duration: .invalid, frameProperties: options,
			infoFlagsOut: nil
		) { [weak self, format, id, width, height] status, info, sample in
			guard status == noErr, let sample, let data = annexB(sample, hevc: format == .hevc) else {
				let left = status == noErr && info.contains(.frameDropped) ? rectangles : nil
				self?.queue.async { self?.lost(number, left) }
				return
			}
			let message = pictureHeader(number, captured, width, height, format.rawValue, key: key, rectangles) + data
			self?.queue.async {
				guard let self, self.round == now else { return }
				self.line.sendsVideo(number, message.count)
				output.send(.video, id, message)
			}
		}
		if status != noErr { lost(number, nil) }
	}

	/// A picture the encoder did not give. One it left out to keep its bit rate is made up for by the next, which has
	/// `left` to show too; after a failure the next stands on its own.
	private func lost(_ number: UInt32, _ left: [CGRect]?) {
		line.lost(number)
		if let left {
			changed = joined(changed + left)
		} else {
			wantsKey = true
		}
	}

	/// Sends the next place sharp that has been quiet for a moment, as long as the line holds more.
	private func sharpen() {
		encode()
		guard !stopped, changed.isEmpty, line.takesStill, let (picture, captured) = latest else { return }
		guard let rectangle = soft.quiet(for: quiet, most: stillPixels) else { return }
		// What was captured meanwhile comes before the next.
		queue.async { [weak self] in self?.sharpen() }
		if let data = png(picture, rectangle) {
			stillsSent += 1
			line.sendsStill(stillsSent, data.count)
			let header = pictureHeader(
				stillsSent, captured, width, height, Format.png.rawValue, key: true, [rectangle])
			output.send(.still, id, header + data)
		}
	}

	// MARK: What the viewer says

	/// Takes a viewer's feedback: what it drew, what it wants, how large it shows the picture.
	func feedback(_ body: Data) {
		guard body.count >= 18 else { return }
		let video = body.number(0, as: UInt32.self)
		let still = body.number(4, as: UInt32.self)
		let flags = body[body.startIndex + 8]
		let now = Date()
		let viewer = (Int(body.number(10, as: UInt16.self)), Int(body.number(12, as: UInt16.self)))
		queue.async { [self] in
			guard !stopped else { return }
			if line.drew(video: video, still: still, at: now) { followLine() }
			if flags & 1 != 0 {
				wantsKey = true
				// Whatever was on its way is lost to this viewer.
				line.forget()
			}
			if flags & 2 != 0 { soft.add([CGRect(x: 0, y: 0, width: width, height: height)]) }
			resize(viewer)
			sharpen()
		}
	}

	private func resize(_ viewer: (width: Int, height: Int)) {
		let before = (width, height)
		size(viewer.width, viewer.height)
		guard before != (width, height) else { return }
		latest = nil
		changed = []
		soft.clear()
		stream?.updateConfiguration(configuration()) { _ in }
		guard (try? makeEncoder()) == nil else { return }
		output.send(.event, id, ["stopped": "the video encoder failed"])
		DispatchQueue.global().async { [id] in endView(id) }
	}

	/// Gives the encoder the line's bit rate, on the average and for one picture: a page that changes whole comes soft at
	/// once, not sharp later. The stills make up for it.
	private func followLine() {
		guard let encoder else { return }
		VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: line.rate as CFTypeRef)
	}
}

/// A picture's header: its number, when it was captured, the whole picture's size, its format, and where it is new.
private func pictureHeader(
	_ number: UInt32, _ captured: UInt64, _ width: Int, _ height: Int, _ format: UInt8, key: Bool, _ rectangles: [CGRect]
) -> Data {
	var data = Data(capacity: 20 + rectangles.count * 8)
	append(number, to: &data)
	append(captured, to: &data)
	append(UInt16(width), to: &data)
	append(UInt16(height), to: &data)
	data.append(format)
	data.append(key ? 1 : 0)
	append(UInt16(rectangles.count), to: &data)
	for rectangle in rectangles {
		for side in [rectangle.minX, rectangle.minY, rectangle.width, rectangle.height] { append(UInt16(side), to: &data) }
	}
	return data
}

/// The microseconds of `ticks` of the Mac's clock; now without them.
func machMicroseconds(_ ticks: UInt64? = nil) -> UInt64 {
	var base = mach_timebase_info_data_t()
	mach_timebase_info(&base)
	return (ticks ?? mach_absolute_time()) * UInt64(base.numer) / UInt64(base.denom) / 1000
}

/// An encoded picture with start codes in place of lengths, a key frame's parameter sets before it.
private func annexB(_ sample: CMSampleBuffer, hevc: Bool) -> Data? {
	guard let block = sample.dataBuffer, let description = sample.formatDescription else { return nil }
	let startCode: [UInt8] = [0, 0, 0, 1]
	var data = Data()
	let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
	let isKey = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
	if isKey {
		let get = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
		var count = 0
		_ = get(description, 0, nil, nil, &count, nil)
		for index in 0..<count {
			var bytes: UnsafePointer<UInt8>?
			var size = 0
			guard get(description, index, &bytes, &size, nil, nil) == noErr, let bytes else { return nil }
			data.append(contentsOf: startCode)
			data.append(bytes, count: size)
		}
	}
	guard let units = try? block.dataBytes() else { return nil }
	var at = 0
	while at + 4 <= units.count {
		let size = Int(UInt32(bigEndian: units.number(at, as: UInt32.self, swapped: false)))
		guard at + 4 + size <= units.count else { return nil }
		data.append(contentsOf: startCode)
		data.append(units.subdata(in: units.startIndex + at + 4..<units.startIndex + at + 4 + size))
		at += 4 + size
	}
	return data
}

extension Data {
	/// The number at `offset`, little endian.
	func number<T: FixedWidthInteger>(_ offset: Int, as type: T.Type, swapped: Bool = true) -> T {
		let raw = withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
		return swapped ? T(littleEndian: raw) : raw
	}
}

/// A part of a picture, lossless.
private func png(_ picture: CVPixelBuffer, _ part: CGRect) -> Data? {
	CVPixelBufferLockBaseAddress(picture, .readOnly)
	defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
	guard let base = CVPixelBufferGetBaseAddress(picture) else { return nil }
	let stride = CVPixelBufferGetBytesPerRow(picture)
	let (left, top, width, height) = (Int(part.minX), Int(part.minY), Int(part.width), Int(part.height))
	// Row by row: an image over the picture's own memory would reach past its end at the last row.
	var pixels = Data(capacity: width * height * 4)
	for row in top..<top + height {
		pixels.append((base + row * stride + left * 4).assumingMemoryBound(to: UInt8.self), count: width * 4)
	}
	let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
	guard let space = CGColorSpace(name: CGColorSpace.sRGB), let source = CGDataProvider(data: pixels as CFData),
		let image = CGImage(
			width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
			bitmapInfo: info, provider: source, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
	else { return nil }
	return try? png(image)
}
