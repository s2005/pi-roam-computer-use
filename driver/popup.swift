// Menus that open in windows of their own: a native menu, a select, a context menu. While one is open macOS gives it the
// keyboard, though the app in front stays the same, and nothing gives it back but closing the menu. So one is opened only
// for a caller who accepts that, in a pause of the typing, and never left open: its item is taken at once, or its items are
// read and it is closed.
import ApplicationServices
import Cocoa

/// How a caller accepts it.
private let accept = "Say mayDisturb: true if that is all right, best with choose: the item to take."

/// Refuses to open what is known to be a native menu without the caller's yes, else waits for a pause in the typing.
func needMayDisturb(_ request: Request, _ target: Target, _ what: String) throws {
	guard request.mayDisturb == true else {
		throw Failure(
			"may_disturb",
			"\(what) opens a menu, which takes the keyboard from the person at this Mac until it closes. \(accept)")
	}
	try waitForPause()
}

/// Waits up to three seconds until nobody has typed for one, and refuses when no such pause comes.
func waitForPause() throws {
	let deadline = Date(timeIntervalSinceNow: 3)
	while idle(.keyDown) < 1 {
		if requests.stops { throw stopped() }
		if Date() > deadline {
			throw Failure(
				"busy",
				"Someone is typing at this Mac, and this could take the keyboard from them. Nothing was done: try again later.")
		}
		usleep(50_000)
	}
}

/// Whether app `target` opens a menu within `time`.
func waitForMenu(_ target: Target, _ time: TimeInterval) -> Bool {
	let deadline = Date(timeIntervalSinceNow: time)
	repeat {
		if menuIsOpen(target.pid) { return true }
		usleep(5_000)
	} while Date() < deadline
	return false
}

/// Deals with the menu an action opened: takes the item asked for, or reads the items; it is closed in every case.
func popup(_ target: Target, _ request: Request, _ did: Fields) throws -> Fields {
	let opened = Date()
	defer { closeMenus(target) }
	guard request.mayDisturb == true else {
		closeMenus(target)
		throw Failure(
			"may_disturb",
			"This opened a menu, which takes the keyboard from the person at this Mac. It was closed again. \(accept)", did)
	}
	let menus = shownMenus(target)
	guard let choice = request.choose else {
		let items = menus.flatMap { elements($0, kAXChildrenAttribute) }.compactMap { single($0, target.window) }
			.filter { !$0.label.isEmpty }
		closeMenus(target)
		return [
			"menu": items.map { ["item": $0.label, "disabled": $0.states.contains("disabled")] as Fields },
			"menuClosed": true, "keyboardAwayMs": milliseconds(since: opened),
		]
	}
	guard let menu = menus.first else { throw Failure("failed", "\(target.name) does not say what is in its menu", did) }
	let item = try menuItem(choice, in: menu, target)
	try goOn(target)
	let result = AXUIElementPerformAction(item.element, kAXPressAction as CFString)
	guard result == .success || result == .cannotComplete else {
		throw Failure("failed", "the menu item \(choice) took no press (\(result.rawValue))", did)
	}
	closeMenus(target, after: 0.3)
	return ["chose": item.label, "keyboardAwayMs": milliseconds(since: opened)]
}

private func milliseconds(since start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

/// The open menus of an app, once it says them.
private func shownMenus(_ target: Target) -> [AXUIElement] {
	for _ in 0..<20 {
		let menus = openMenus(target.pid).filter { !elements($0, kAXChildrenAttribute).isEmpty }
		if !menus.isEmpty { return menus }
		usleep(10_000)
	}
	return []
}

/// Closes the menus of an app that are still open after `after` seconds, and waits until they are. Answers whether.
@discardableResult
func closeMenus(_ target: Target, after wait: TimeInterval = 0) -> Bool {
	let patience = Date(timeIntervalSinceNow: wait)
	while menuIsOpen(target.pid), Date() < patience { usleep(5_000) }
	for _ in 0..<4 where menuIsOpen(target.pid) {
		for menu in openMenus(target.pid) { AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
		let deadline = Date(timeIntervalSinceNow: 0.15)
		while menuIsOpen(target.pid), Date() < deadline { usleep(5_000) }
		// An open menu takes Escape itself. Whoever uses the Mac by now: a menu the driver opened never stays.
		if menuIsOpen(target.pid) { postKey(escapeKey, [], target) }
		let last = Date(timeIntervalSinceNow: 0.15)
		while menuIsOpen(target.pid), Date() < last { usleep(5_000) }
	}
	guard !menuIsOpen(target.pid) else { return false }
	// The keyboard comes back a moment after the menu is gone: up to 21 ms were seen on macOS 13.
	let back = Date(timeIntervalSinceNow: 0.3)
	while keyboardOwner() == target.pid, !target.inFront, Date() < back { usleep(5_000) }
	return true
}

/// Takes an item of a menu drawn in the page itself, which opens no window and leaves the keyboard alone.
func choosePageItem(_ choice: String, _ target: Target) throws -> Fields {
	var request = Request(do: "press")
	request.label = choice
	let deadline = Date(timeIntervalSinceNow: 0.8)
	while true {
		do {
			let item = try find(request, in: target, roles: ["MenuItem", "MenuItemRadio", "MenuItemCheckbox", "Option"])
			try goOn(target)
			guard AXUIElementPerformAction(item.element, kAXPressAction as CFString) == .success else {
				throw Failure("failed", "\(item.role) \"\(item.label)\" took no press")
			}
			return ["chose": item.label]
		} catch let failure as Failure where failure.code == "no_match" && Date() < deadline {
			usleep(40_000)
		}
	}
}

/// The `close_menu` request: closes what native menu is open.
func closeMenu(_ request: Request) throws -> Answer {
	let target = try target(request)
	try needAccessibility()
	guard menuIsOpen(target.pid) else { return Answer(["did": "nothing: no menu is open in a window of its own"]) }
	return try guarded(target, request) {
		guard closeMenus(target) else { throw Failure("menu_open", "the menu stays open") }
		return ["did": "closed the menu"]
	}
}
