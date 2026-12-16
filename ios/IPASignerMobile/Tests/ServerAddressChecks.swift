import Foundation

func require(_ condition: @autoclosure () -> Bool, _ description: String) {
    if !condition() {
        fputs("FAIL: \(description)\n", stderr)
        exit(1)
    }
}

let base = ServerAddress.normalized(" https://SIGN.EXAMPLE.COM:8443/ ")
require(base?.absoluteString == "https://sign.example.com:8443/", "canonical HTTPS origin")
for bad in ["http://example.com", "https://user:pass@example.com", "https://a.com/login",
            "https://a.com?token=abc", "https://a.com/#secret", "file:///etc/passwd", ""] {
    require(ServerAddress.normalized(bad) == nil, "reject invalid server origin: \(bad)")
}
require(ServerAddress.sameOrigin(URL(string: "https://sign.example.com:8443/mobile")!, as: base!), "same origin")
require(!ServerAddress.sameOrigin(URL(string: "https://sign.example.com.evil.test/mobile")!, as: base!), "host prefix attack")
require(!ServerAddress.sameOrigin(URL(string: "https://sign.example.com/mobile")!, as: base!), "port mismatch")
let ota = URL(string: "itms-services://?action=download-manifest&url=https%3A%2F%2Fsign.example.com%3A8443%2Fmanifest%2F123.plist")!
require(ServerAddress.trustedInstallURL(ota, server: base!), "trusted manifest")
let evil = URL(string: "itms-services://?action=download-manifest&url=https%3A%2F%2Fevil.test%2Fmanifest.plist")!
require(!ServerAddress.trustedInstallURL(evil, server: base!), "external manifest blocked")
print("SERVER_ADDRESS_SECURITY=PASS")
