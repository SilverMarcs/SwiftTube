// keygen: prints a new private key (public key on stderr)
// sign <version> <sha256>: signs a manifest entry with the private key on stdin
// public: prints the public key for the private key on stdin
import CryptoKit
import Foundation

func privateKeyFromStandardInput() throws -> Curve25519.Signing.PrivateKey {
    let text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    guard let raw = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
        FileHandle.standardError.write(Data("invalid private key\n".utf8))
        exit(1)
    }
    return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
}

let arguments = CommandLine.arguments
switch arguments.dropFirst().first {
case "keygen":
    let key = Curve25519.Signing.PrivateKey()
    print(key.rawRepresentation.base64EncodedString())
    FileHandle.standardError.write(Data("public: \(key.publicKey.rawRepresentation.base64EncodedString())\n".utf8))
case "sign" where arguments.count == 4:
    let message = Data("cathode-solver\n\(arguments[2])\n\(arguments[3])".utf8)
    print(try privateKeyFromStandardInput().signature(for: message).base64EncodedString())
case "public":
    print(try privateKeyFromStandardInput().publicKey.rawRepresentation.base64EncodedString())
default:
    FileHandle.standardError.write(Data("usage: sign.swift keygen | sign <version> <sha256> | public\n".utf8))
    exit(2)
}
