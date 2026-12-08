package main

import (
	"crypto"
	"crypto/ed25519"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/pem"
	"strings"
	"time"
)

type pairedKey struct {
	key         crypto.PublicKey
	der         []byte
	fingerprint string
}

func parsePairedKey(publicKey string) *pairedKey {
	block, rest := pem.Decode([]byte(publicKey))
	if block == nil || block.Type != "PUBLIC KEY" || len(strings.TrimSpace(string(rest))) != 0 {
		return nil
	}
	key, err := x509.ParsePKIXPublicKey(block.Bytes)
	if err != nil {
		return nil
	}
	switch value := key.(type) {
	case ed25519.PublicKey:
	case *rsa.PublicKey:
		if value.N.BitLen() < 2048 || value.N.BitLen() > 8192 {
			return nil
		}
	default:
		return nil
	}
	digest := sha256.Sum256(block.Bytes)
	return &pairedKey{key: key, der: block.Bytes, fingerprint: "webrtc:" + hex.EncodeToString(digest[:])}
}

func (p *pairedKey) verify(token string, expectedNonce []byte) bool {
	parts := strings.SplitN(token, ".", 6)
	if len(parts) != 5 || parts[0] != "sha256" {
		return false
	}
	decode := base64.RawURLEncoding.DecodeString
	digest, digestErr := decode(parts[1])
	salt, saltErr := decode(parts[2])
	signature, sigErr := decode(parts[4])
	if digestErr != nil || saltErr != nil || sigErr != nil {
		return false
	}
	if expectedNonce != nil {
		if subtle.ConstantTimeCompare(salt, expectedNonce) != 1 {
			return false
		}
	} else {
		if len(salt) != 8 {
			return false
		}
		stamp := binary.LittleEndian.Uint64(salt)
		now := uint64(time.Now().Unix())
		if stamp < now-3600 || stamp > now+60 {
			return false
		}
	}
	hash := sha256.New()
	hash.Write(p.der)
	hash.Write(salt)
	if subtle.ConstantTimeCompare(digest, hash.Sum(nil)) != 1 {
		return false
	}
	switch key := p.key.(type) {
	case ed25519.PublicKey:
		return parts[3] == "ed25519" && ed25519.Verify(key, digest, signature)
	case *rsa.PublicKey:
		signed := sha256.Sum256(digest)
		return parts[3] == "rsa-pss" && rsa.VerifyPSS(key, crypto.SHA256, signed[:], signature, nil) == nil
	}
	return false
}
