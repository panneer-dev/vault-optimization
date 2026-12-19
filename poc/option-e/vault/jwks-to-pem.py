#!/usr/bin/env python3
"""Convert a Kubernetes JWKS (RSA keys) on stdin to PEM public keys, one per key, on stdout.
Used when Vault runs outside the cluster and cannot fetch the JWKS itself (JWT_KEYS=pubkeys).
Standard library only: builds the SubjectPublicKeyInfo DER by hand.
Usage: kubectl get --raw /openid/v1/jwks | python3 -I vault/jwks-to-pem.py"""
import base64, json, sys, textwrap

def b64u(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))

def der_len(n):
    if n < 0x80:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b

def tlv(tag, body):
    return bytes([tag]) + der_len(len(body)) + body

def der_int(b):
    b = b.lstrip(b"\x00")
    if b and b[0] & 0x80:
        b = b"\x00" + b
    return tlv(0x02, b)

RSA_OID = bytes.fromhex("06092a864886f70d0101010500")  # rsaEncryption + NULL

for key in json.load(sys.stdin)["keys"]:
    if key.get("kty") != "RSA":
        sys.exit("only RSA keys are supported; got " + str(key.get("kty")))
    rsa = tlv(0x30, der_int(b64u(key["n"])) + der_int(b64u(key["e"])))
    spki = tlv(0x30, tlv(0x30, RSA_OID) + tlv(0x03, b"\x00" + rsa))
    body = "\n".join(textwrap.wrap(base64.b64encode(spki).decode(), 64))
    print("-----BEGIN PUBLIC KEY-----\n" + body + "\n-----END PUBLIC KEY-----")
