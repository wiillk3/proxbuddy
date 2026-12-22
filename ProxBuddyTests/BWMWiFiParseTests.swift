import Testing
@testable import ProxBuddy

struct BWMWiFiParseTests {

    @Test func parsesConnectString() {
        let lines = [
            "[+] WiFi................ connected, IP 192.168.1.77",
            "[?] Hint: Use `pm3 -p tcp:192.168.1.77:18888`",
            "[?]       by name: `pm3 -p tcp:Proxmark5:18888`",
            "[?]       by mDNS: `pm3 -p tcp:Proxmark5.local:18888`",
        ]
        let parsed = BWMWiFiParse.endpoint(from: lines)
        #expect(parsed?.host == "192.168.1.77")
        #expect(parsed?.port == 18888)
    }

    @Test func parsesCustomPort() {
        let lines = ["[?] Hint: Use `pm3 -p tcp:10.0.0.8:9000`"]
        let parsed = BWMWiFiParse.endpoint(from: lines)
        #expect(parsed?.host == "10.0.0.8")
        #expect(parsed?.port == 9000)
    }

    @Test func parsesStateLineWithoutConnectString() {
        let parsed = BWMWiFiParse.endpoint(from: ["[+] WiFi................ connected, IP 192.168.1.77"])
        #expect(parsed?.host == "192.168.1.77")
        #expect(parsed?.port == 18888)
    }

    @Test func returnsNilWhenMissing() {
        #expect(BWMWiFiParse.endpoint(from: ["[-] BWM WiFi bring-up failed (check SSID/password and signal)"]) == nil)
        #expect(BWMWiFiParse.endpoint(from: ["[+] WiFi................ associated, waiting for a DHCP lease"]) == nil)
    }
}
