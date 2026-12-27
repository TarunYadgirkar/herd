import AppKit
import Security
import SwiftUI
import Testing
@testable import Herd

private let key = "k3yForTests_-0123456789abcdefghijklmnopqrst"

private func request(_ target: String, headers: [String] = []) -> String {
    (["GET \(target) HTTP/1.1", "Host: 100.64.0.1"] + headers).joined(separator: "\r\n") + "\r\n\r\n"
}

@Suite struct RemoteKeyTests {
    @Test func generatedKeysAre256BitsOfURLSafeText() {
        let first = RemoteKey.generate()
        #expect(first.count == RemoteKey.length)
        #expect(first.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        #expect(first != RemoteKey.generate())
    }

    @Test func matchesOnlyTheExactKey() {
        #expect(RemoteKey.matches(key, key))
        #expect(!RemoteKey.matches("", key))
        #expect(!RemoteKey.matches(String(key.dropLast()), key))
        #expect(!RemoteKey.matches(key + "x", key))
        #expect(!RemoteKey.matches(key.uppercased(), key))
    }

    @Test func requestsWithoutTheKeyAreRefused() {
        #expect(!RemoteKey.isAuthorized(request("/stats"), key: key))
        #expect(!RemoteKey.isAuthorized(request("/battery?name=iPhone&level=83"), key: key))
        #expect(!RemoteKey.isAuthorized("", key: key))
    }

    @Test func requestsWithTheWrongKeyAreRefused() {
        #expect(!RemoteKey.isAuthorized(request("/stats", headers: ["Authorization: Bearer nope"]), key: key))
        #expect(!RemoteKey.isAuthorized(request("/stats", headers: ["Authorization: Basic \(key)"]), key: key))
        #expect(!RemoteKey.isAuthorized(request("/battery?key=nope&name=iPhone&level=83"), key: key))
        #expect(!RemoteKey.isAuthorized(request("/stats?key="), key: key))
    }

    @Test func theKeyIsAcceptedInTheHeader() {
        #expect(RemoteKey.isAuthorized(request("/stats", headers: ["Authorization: Bearer \(key)"]), key: key))
        #expect(RemoteKey.isAuthorized(request("/stats", headers: ["authorization:  bearer \(key) "]), key: key))
        #expect(RemoteKey.isAuthorized(String(decoding: RemoteClient.message(host: "old-macbook", key: key), as: UTF8.self), key: key))
    }

    @Test func theKeyIsAcceptedInTheAddress() {
        #expect(RemoteKey.isAuthorized(request("/battery?key=\(key)&name=iPhone&level=83"), key: key))
        #expect(RemoteKey.isAuthorized(request("/stats?key=\(key)"), key: key))
    }

    @Test func aBodyCannotSmuggleTheHeader() {
        #expect(!RemoteKey.isAuthorized(request("/stats") + "Authorization: Bearer \(key)\r\n", key: key))
    }

    @Test func nothingIsAcceptedWithoutAStoredKey() {
        #expect(!RemoteKey.isAuthorized(request("/stats"), key: nil))
        #expect(!RemoteKey.isAuthorized(request("/stats?key="), key: ""))
    }

    @Test func pastedKeysLoseTheirWhitespace() {
        #expect(RemoteKey.cleaned("  \(key)\r\n") == key)
        #expect(RemoteKey.cleaned("ab\ncd") == nil)
        #expect(RemoteKey.cleaned(RemoteKey.generate()) != nil)
    }

    @Test func reportAddressCarriesTheKeyAndEndsAtTheLevel() throws {
        let address = try #require(BatteryReport.address(host: "100.64.0.1", key: key))
        #expect(address == "http://100.64.0.1:47787/battery?key=\(key)&name=iPhone&level=")
        let sent = request(String(address.dropFirst("http://100.64.0.1:47787".count)) + "83")
        #expect(RemoteKey.isAuthorized(sent, key: key))
        #expect(BatteryReport.parse(request: sent) == BatteryReport(name: "iPhone", percent: 83, isCharging: false, kind: .phone))
    }

    @Test func aMacWithoutAKeySaysSo() {
        let mac = RemoteMac(stats: nil, lastSeen: nil, failure: nil, needsKey: true)
        #expect(RemoteSummary.sidebar(mac, now: Date()) == "Needs key")
        #expect(RemoteSummary.waiting(mac).hasPrefix("Needs key."))
    }
}

// Stands in for the real Keychain, which holds the owner's keys and must never be touched by a test.
private final class FakeKeychain: @unchecked Sendable {
    var items: [String: String] = [:]
    var readError: OSStatus?
    var writeError: OSStatus?

    var keychain: Keychain {
        Keychain(
            copyMatching: { [self] query, result in
                if let readError { return readError }
                guard let item = items[Self.account(query)] else { return errSecItemNotFound }
                result?.pointee = Data(item.utf8) as CFData
                return errSecSuccess
            },
            addItem: { [self] attributes, _ in
                if let writeError { return writeError }
                guard items[Self.account(attributes)] == nil else { return errSecDuplicateItem }
                items[Self.account(attributes)] = Self.value(attributes)
                return errSecSuccess
            },
            updateItem: { [self] query, changes in
                guard items[Self.account(query)] != nil else { return errSecItemNotFound }
                if let writeError { return writeError }
                items[Self.account(query)] = Self.value(changes)
                return errSecSuccess
            }
        )
    }

    private static func account(_ query: CFDictionary) -> String { (query as NSDictionary)[kSecAttrAccount] as? String ?? "" }
    private static func value(_ query: CFDictionary) -> String? {
        ((query as NSDictionary)[kSecValueData] as? Data).map { String(decoding: $0, as: UTF8.self) }
    }
}

@Suite struct SavedKeyTests {
    private let fake = FakeKeychain()

    @Test func aMissingKeyIsMadeOnceAndKept() throws {
        let made = try #require(RemoteKey.own(in: fake.keychain))
        #expect(RemoteKey.cleaned(made) == made)
        #expect(RemoteKey.own(in: fake.keychain) == made)
    }

    @Test(arguments: [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecNotAvailable])
    func aKeyThatCannotBeReadIsLeftAlone(error: OSStatus) {
        fake.items = ["sharing-key": key]
        fake.readError = error
        #expect(RemoteKey.own(in: fake.keychain) == nil)
        #expect(fake.items == ["sharing-key": key])
        fake.readError = nil
        #expect(RemoteKey.own(in: fake.keychain) == key)
    }

    @Test func resettingReplacesTheKey() {
        fake.items = ["sharing-key": key]
        #expect(RemoteKey.reset(in: fake.keychain))
        #expect(RemoteKey.own(in: fake.keychain).map { $0 != key } == true)
    }

    @Test func aSaveThatFailsKeepsTheOldKeys() {
        fake.items = ["sharing-key": key, "remote.mini": key]
        fake.writeError = errSecAuthFailed
        #expect(!RemoteKey.saveRemote(RemoteKey.generate(), host: "mini", in: fake.keychain))
        #expect(!RemoteKey.reset(in: fake.keychain))
        #expect(fake.items == ["sharing-key": key, "remote.mini": key])
    }

    @MainActor @Test func aPastedKeyThatCannotBeSavedIsReported() {
        let monitor = RemoteMonitor(keychain: fake.keychain)
        #expect(monitor.setKey("first", for: "mini"))
        fake.writeError = errSecAuthFailed
        #expect(!monitor.setKey("second", for: "mini"))
        #expect(!monitor.setKey("first", for: "studio"))
        #expect(!monitor.hasKey(for: "studio"))
        #expect(fake.items == ["remote.mini": "first"])
    }

    @Test func aPastedKeyReplacesTheOldOne() {
        #expect(RemoteKey.saveRemote("first", host: "mini", in: fake.keychain))
        #expect(RemoteKey.saveRemote("second", host: "mini", in: fake.keychain))
        #expect(RemoteKey.remote(host: "mini", in: fake.keychain) == "second")
        #expect(fake.items.count == 1)
    }
}

@MainActor @Suite struct RemoteKeyFieldTests {
    // What is half typed, or couldn't be saved, belongs to the Mac it was for.
    @Test func theKeyFieldStartsOverOnAnotherMac() async throws {
        let hosts = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(hosts.merging([RemoteMonitor.hostsKey: "mini, studio"]) { $1 }, forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(hosts, forName: UserDefaults.argumentDomain) }
        let monitor = RemoteMonitor(keychain: FakeKeychain().keychain)
        monitor.refreshNow()
        while monitor.macs.count < 2 { await Task.yield() }

        func page(_ host: String) -> some View { RemoteMacView(host: host).environment(monitor).frame(width: 600, height: 400) }
        func field(in view: NSView) -> NSSecureTextField? { view as? NSSecureTextField ?? view.subviews.lazy.compactMap(field).first }
        let content = NSHostingView(rootView: page("mini"))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        OffscreenWindow.waitUntilDrawn()
        let typed = try #require(field(in: content))
        typed.stringValue = "half a key"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: typed)
        OffscreenWindow.waitUntilDrawn()
        content.rootView = page("mini")
        OffscreenWindow.waitUntilDrawn()
        #expect(field(in: content)?.stringValue == "half a key")
        content.rootView = page("studio")
        OffscreenWindow.waitUntilDrawn()
        #expect(field(in: content)?.stringValue == "")
    }
}
