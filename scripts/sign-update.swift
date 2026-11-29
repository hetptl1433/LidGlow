// Signs a LidGlow DMG and writes the update manifest next to it as lidglow.json.
//
//   swift scripts/sign-update.swift <dmg> <version> <build> <download-url> [note ...]
//
// The Ed25519 signature covers the exact bytes of the DMG, so sign the final, stapled DMG and do
// not modify it afterwards. The private key is read from
//   ~/Library/Application Support/LidGlow-Release/update-signing-key
// (LIDGLOW_RELEASE_KEY_DIR overrides the folder) and is never printed.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(1)
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 4 else {
  fail("usage: sign-update.swift <dmg> <version> <build> <download-url> [note ...]")
}
let dmgURL = URL(fileURLWithPath: arguments[0])
let version = arguments[1]
guard let build = Int(arguments[2]), build > 0 else { fail("build must be a positive integer") }
guard version.range(of: #"^[0-9]+(\.[0-9]+){0,3}$"#, options: .regularExpression) != nil else {
  fail("version must look like 0.2.0")
}
guard let downloadURL = URL(string: arguments[3]), downloadURL.scheme == "https",
  downloadURL.host?.isEmpty == false
else { fail("the download URL must be https") }
let notes = Array(arguments.dropFirst(4))

let keyDirectory: URL = {
  if let override = ProcessInfo.processInfo.environment["LIDGLOW_RELEASE_KEY_DIR"], !override.isEmpty {
    return URL(fileURLWithPath: override, isDirectory: true)
  }
  return FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/LidGlow-Release", isDirectory: true)
}()
let keyURL = keyDirectory.appendingPathComponent("update-signing-key")
guard let stored = try? String(contentsOf: keyURL, encoding: .utf8),
  let raw = Data(base64Encoded: stored.trimmingCharacters(in: .whitespacesAndNewlines)),
  let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
else { fail("No valid signing key. Run: swift scripts/make-update-key.swift") }

guard let dmg = try? Data(contentsOf: dmgURL, options: .mappedIfSafe), !dmg.isEmpty else {
  fail("Could not read the DMG")
}
guard dmg.count <= 200 * 1024 * 1024 else { fail("The DMG exceeds the 200 MB update limit") }
let signature = try key.signature(for: dmg)
guard key.publicKey.isValidSignature(signature, for: dmg) else { fail("Self-check failed") }
let sha256 = SHA256.hash(data: dmg).map { String(format: "%02x", $0) }.joined()

let formatter = DateFormatter()
formatter.locale = Locale(identifier: "en_US_POSIX")
formatter.timeZone = TimeZone(identifier: "UTC")
formatter.dateFormat = "yyyy-MM-dd"

let manifest: [String: Any] = [
  "version": version,
  "build": build,
  "minimumSystemVersion": ProcessInfo.processInfo.environment["LIDGLOW_UPDATE_MIN_OS"] ?? "15.0",
  "url": downloadURL.absoluteString,
  "length": dmg.count,
  "sha256": sha256,
  "signature": signature.base64EncodedString(),
  "notes": notes,
  "published": formatter.string(from: Date()),
]
let json = try JSONSerialization.data(
  withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
let output = dmgURL.deletingLastPathComponent().appendingPathComponent("lidglow.json")
try (json + Data("\n".utf8)).write(to: output, options: .atomic)
print("Wrote \(output.path)")
print("length \(dmg.count)  sha256 \(sha256)")
