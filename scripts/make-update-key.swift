// Generates the Ed25519 key pair that signs LidGlow updates.
//
//   swift scripts/make-update-key.swift
//
// The private key is written (base64, raw 32 bytes) to
//   ~/Library/Application Support/LidGlow-Release/update-signing-key
// with mode 0600 inside a 0700 folder, and is never printed. An existing key is never overwritten.
// Only the PUBLIC key is printed: paste it into scripts/build.sh as LGUpdatePublicKey.
// LIDGLOW_RELEASE_KEY_DIR overrides the folder (used by tests of the release tooling).
import CryptoKit
import Darwin
import Foundation

let directory: URL = {
  if let override = ProcessInfo.processInfo.environment["LIDGLOW_RELEASE_KEY_DIR"], !override.isEmpty {
    return URL(fileURLWithPath: override, isDirectory: true)
  }
  return FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/LidGlow-Release", isDirectory: true)
}()
let keyURL = directory.appendingPathComponent("update-signing-key")

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(1)
}

if let existing = try? String(contentsOf: keyURL, encoding: .utf8) {
  guard let raw = Data(base64Encoded: existing.trimmingCharacters(in: .whitespacesAndNewlines)),
    let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
  else { fail("A file already exists at the key path but is not a valid key. Not overwriting it.") }
  FileHandle.standardError.write(
    Data("A signing key already exists; not overwriting it. Its public key:\n".utf8))
  print(key.publicKey.rawRepresentation.base64EncodedString())
  exit(0)
}

do {
  try FileManager.default.createDirectory(
    at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
} catch { fail("Could not create the key folder: \(error.localizedDescription)") }

let key = Curve25519.Signing.PrivateKey()
let encoded = Data((key.rawRepresentation.base64EncodedString() + "\n").utf8)
let descriptor = open(keyURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
guard descriptor >= 0 else { fail("Could not create the key file (it may already exist).") }
let written = encoded.withUnsafeBytes { write(descriptor, $0.baseAddress, encoded.count) }
fsync(descriptor)
close(descriptor)
guard written == encoded.count else {
  unlink(keyURL.path)
  fail("Could not write the key file.")
}
print(key.publicKey.rawRepresentation.base64EncodedString())
