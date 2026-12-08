package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"testing"
	"time"
)

func TestPairedKeyAuthenticatesWebRTCToken(t *testing.T) {
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKIXPublicKey(public)
	if err != nil {
		t.Fatal(err)
	}
	encoded := string(pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der}))
	key := parsePairedKey(encoded)
	if key == nil {
		t.Fatal("valid Ed25519 public key was rejected")
	}
	nonce := []byte("authenticated-session-nonce-123456")
	token := signedToken(private, nonce)
	if !key.verify(token, nonce) {
		t.Fatal("valid token signature was not accepted")
	}
	if key.verify(token, []byte("different-session-nonce-123456789")) {
		t.Fatal("token signed for another session was accepted")
	}
	if key.verify(token+"x", nonce) {
		t.Fatal("malformed token signature was accepted")
	}
}

func TestPairedKeyAcceptsRecentTimestampToken(t *testing.T) {
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	publicDER, err := x509.MarshalPKIXPublicKey(private.Public())
	if err != nil {
		t.Fatal(err)
	}
	key := parsePairedKey(string(pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: publicDER})))
	var timestamp [8]byte
	stamp := uint64(time.Now().Unix())
	for index := range timestamp {
		timestamp[index] = byte(stamp >> (8 * index))
	}
	if !key.verify(signedToken(private, timestamp[:]), nil) {
		t.Fatal("recent timestamp token was rejected")
	}
}
