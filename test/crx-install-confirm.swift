// Presses "Add extension" in the install dialog a running Europium shows for a
// .crx, the way a person installing an extension from a file would. Run by
// scripts/mv2-install-test.sh.
//
// The dialog is native browser UI, which the debugging protocol cannot reach,
// and Chromium has no switch to accept it outside its own test binaries, so
// this goes through the accessibility API, like context-menu-check.swift.
//
// Only a dialog whose title names the extension is touched: the button is
// looked up inside the element that carries that title, so no other dialog
// can be accepted by mistake.
//
// usage: crx-install-confirm <pid of the browser> <extension name>

import AppKit
import ApplicationServices

// The browser UI follows the system language; these cover English and Chinese
// (IDS_EXTENSION_INSTALL_PROMPT_ACCEPT_BUTTON_EXTENSION and its zh-CN entry).
let acceptTitles = ["Add extension", "添加扩展程序"]

guard CommandLine.arguments.count == 3, let pid = pid_t(CommandLine.arguments[1]) else {
  print("usage: crx-install-confirm <pid> <extension name>"); exit(2)
}
let extensionName = CommandLine.arguments[2]
guard AXIsProcessTrusted() else {
  print("error: no Accessibility permission. Allow the app that runs this terminal under")
  print("       System Settings > Privacy & Security > Accessibility, then run again.")
  exit(2)
}

let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 2.0)

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
  var value: AnyObject?
  return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}
func role(_ element: AXUIElement) -> String { (attribute(element, "AXRole") as? String) ?? "" }
func title(_ element: AXUIElement) -> String { (attribute(element, "AXTitle") as? String) ?? "" }
func children(_ element: AXUIElement) -> [AXUIElement] { (attribute(element, "AXChildren") as? [AXUIElement]) ?? [] }

/// Depth-first search, skipping the menu bar and web content (neither can hold
/// the dialog, and the page tree can be large).
func find(in root: AXUIElement, depth: Int = 0, where matches: (AXUIElement) -> Bool) -> AXUIElement? {
  if matches(root) { return root }
  if depth > 40 { return nil }
  for child in children(root) where !["AXMenuBar", "AXWebArea"].contains(role(child)) {
    if let found = find(in: child, depth: depth + 1, where: matches) { return found }
  }
  return nil
}
func buttons(in root: AXUIElement) -> [String] {
  var titles: [String] = []
  func walk(_ element: AXUIElement, _ depth: Int) {
    if role(element) == "AXButton" { titles.append(title(element)) }
    if depth < 20 { for child in children(element) { walk(child, depth + 1) } }
  }
  walk(root, 0)
  return titles
}

/// An element titled after the extension that holds buttons: the install
/// dialog, or after the install the "added" bubble. The title quotes the name
/// ('Add "<name>"?' in English).
func titled() -> AXUIElement? {
  find(in: app) { role($0) != "AXHeading" && title($0).contains(extensionName) && !buttons(in: $0).isEmpty }
}
/// The accept button of the install dialog. Looked up through the title, so
/// that only this extension's dialog counts, and by button, so that the
/// "added" bubble that replaces it does not.
func acceptButton() -> AXUIElement? {
  find(in: app) { role($0) != "AXHeading" && title($0).contains(extensionName) && buttons(in: $0).contains { acceptTitles.contains($0) } }
    .flatMap { prompt in find(in: prompt) { role($0) == "AXButton" && acceptTitles.contains(title($0)) } }
}

func waitFor<T>(_ seconds: Double, _ body: () -> T?) -> T? {
  let deadline = Date().addingTimeInterval(seconds)
  repeat {
    if let value = body() { return value }
    usleep(200_000)
  } while Date() < deadline
  return nil
}

NSRunningApplication(processIdentifier: pid)?.activate()

guard let accept = waitFor(30, acceptButton) else {
  if let other = titled() {
    print("FAIL  the dialog for \"\(extensionName)\" has no button titled \(acceptTitles); its buttons are: \(buttons(in: other))")
  } else {
    print("FAIL  no install dialog for \"\(extensionName)\" appeared within 30s")
  }
  exit(1)
}
let label = title(accept)
// The dialog keeps its accept button disabled for its first 500 ms
// (g_install_delay_in_ms in extension_install_dialog_view.cc, against
// clickjacking). Pressing a disabled button reports success and does nothing.
guard waitFor(10, { (attribute(accept, "AXEnabled") as? Bool) == true ? true : nil }) != nil else {
  print("FAIL  \"\(label)\" was still disabled 10s after the install dialog appeared"); exit(1)
}
let result = AXUIElementPerformAction(accept, "AXPress" as CFString)
guard result == .success else { print("FAIL  pressing \"\(label)\" returned AXError \(result.rawValue)"); exit(1) }
guard waitFor(10, { acceptButton() == nil ? true : nil }) != nil else {
  print("FAIL  the install dialog was still open 10s after pressing \"\(label)\""); exit(1)
}
print("    pressed \"\(label)\" in the install dialog")
