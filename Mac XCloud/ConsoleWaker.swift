import AppKit

/// Turns the console on before Remote Play by calling a Home Assistant webhook.
/// The address is kept on this Mac only; anyone who has it can run the webhook.
enum ConsoleWaker {
    private static let defaultsKey = "xcgWakeWebhookURL"
    private static var lastSent = Date.distantPast

    static var address: String { UserDefaults.standard.string(forKey: defaultsKey) ?? "" }

    /// Does nothing until an address is set. Repeat calls within a minute are
    /// dropped unless the user asked for this one.
    static func wake(userAsked: Bool = false, log: @escaping @MainActor @Sendable (String) -> Void = { _ in }) {
        guard let url = URL(string: address), url.host != nil else {
            if userAsked { promptForAddress() }
            return
        }
        guard userAsked || Date().timeIntervalSince(lastSent) > 60 else { return }
        lastSent = Date()
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        URLSession.shared.dataTask(with: request) { _, response, error in
            let result = error?.localizedDescription ?? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
            Task { @MainActor in log("Console wake request: \(result)") }
        }.resume()
    }

    static func promptForAddress() {
        let alert = NSAlert()
        alert.messageText = "Wake your console"
        alert.informativeText = "Paste the Home Assistant webhook address that turns your console on. Leave it empty to turn this off."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.stringValue = address
        field.placeholderString = "http://homeassistant.local:8123/api/webhook/…"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        UserDefaults.standard.set(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: defaultsKey)
    }
}
