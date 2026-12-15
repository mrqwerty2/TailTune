import Crypto
import Foundation
import SRP

/// SRP proofs bind the PIN to the exact fingerprint and short-lived BLE challenge.
struct MetadataPINExchange {
  let identity: MetadataPairingID
  private let client = SRPClient(configuration: SRPConfiguration<SHA256>(.N2048))
  private let keys: SRPKeyPair

  init(identity: MetadataPairingID, keys: SRPKeyPair? = nil) {
    self.identity = identity
    self.keys = keys ?? client.generateKeys()
  }

  var startHeaders: [String: String] {
    ["X-TailTune-Pairing-Public": Data(keys.public.bytes).base64EncodedString()]
  }

  func answer(_ data: Data, pin: String) throws -> Proof {
    let challenge = try JSONDecoder().decode(Challenge.self, from: data)
    guard MetadataPair.validSecret(challenge.id), challenge.salt.count == 16,
          challenge.publicKey.count == 256 else { throw MetadataError.invalidData }
    let name = "TailTune:\(identity.pin):\(identity.challenge)"
    let salt = Array(challenge.salt)
    let server = SRPKey(challenge.publicKey, padding: 256)
    let secret = try client.calculateSharedSecret(
      username: name, password: pin, salt: salt, clientKeys: keys, serverPublicKey: server
    )
    let proof = client.calculateClientProof(
      username: name, salt: salt, clientPublicKey: keys.public, serverPublicKey: server, sharedSecret: secret
    )
    return Proof(id: challenge.id, client: client, clientKey: keys.public, proof: proof, secret: secret)
  }

  private struct Challenge: Decodable {
    let id: String
    let salt: Data
    let publicKey: Data
  }

  struct Proof {
    let id: String
    let client: SRPClient<SHA256>
    let clientKey: SRPKey
    let proof: [UInt8]
    let secret: SRPKey

    var headers: [String: String] {
      ["X-TailTune-Pairing-ID": id, "X-TailTune-Pairing-Proof": Data(proof).base64EncodedString()]
    }

    func verifiedPair(_ data: Data, identity: MetadataPairingID) throws -> MetadataPair {
      let reply = try JSONDecoder().decode(Reply.self, from: data)
      do {
        try client.verifyServerProof(serverProof: Array(reply.proof), clientProof: proof,
                                     clientPublicKey: clientKey, sharedSecret: secret)
      } catch {
        throw MetadataError.identityMismatch
      }
      guard let pair = MetadataPair(host: identity.host, pin: identity.pin, token: reply.token)
      else { throw MetadataError.invalidData }
      return pair
    }

    private struct Reply: Decodable {
      let proof: Data
      let token: String
    }
  }
}
