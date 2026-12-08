package main

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/url"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"
)

const protocolVersion = "2.3"

type peer struct {
	ID          string `json:"id,omitempty"`
	Alias       string `json:"alias"`
	Version     string `json:"version"`
	DeviceModel string `json:"deviceModel,omitempty"`
	DeviceType  string `json:"deviceType,omitempty"`
	Token       string `json:"token"`
	Fingerprint string `json:"fingerprint,omitempty"`
}

type signal struct {
	Type      string `json:"type"`
	Client    peer   `json:"client,omitempty"`
	Info      *peer  `json:"info,omitempty"`
	Peer      peer   `json:"peer,omitempty"`
	Peers     []peer `json:"peers,omitempty"`
	PeerID    string `json:"peerId,omitempty"`
	SessionID string `json:"sessionId,omitempty"`
	Target    string `json:"target,omitempty"`
	SDP       string `json:"sdp,omitempty"`
	Code      int    `json:"code,omitempty"`
}

type command struct {
	Action           string            `json:"action"`
	Alias            string            `json:"alias"`
	DeviceType       string            `json:"deviceType"`
	DeviceModel      string            `json:"deviceModel"`
	InterfaceMode    string            `json:"interfaceFilterMode"`
	InterfaceFilters []string          `json:"interfaceFilters"`
	Signaling        string            `json:"signaling"`
	STUN             []string          `json:"stun"`
	KeyPath          string            `json:"keyPath"`
	SessionID        string            `json:"sessionId"`
	PeerID           string            `json:"peerId"`
	Fingerprint      string            `json:"fingerprint"`
	Files            []file            `json:"files"`
	Paths            map[string]string `json:"paths"`
	PIN              string            `json:"pin"`
	OfferPIN         string            `json:"offerPIN"`
	ReceivePIN       string            `json:"receivePIN"`
	PublicKeys       []string          `json:"publicKeys"`
	Pair             bool              `json:"pair"`
}

type service struct {
	info             peer
	signingKey       ed25519.PrivateKey
	publicKey        string
	stun             []string
	interfaceMode    string
	interfaceFilters []string
	receivePIN       string
	connection       *websocket.Conn
	writeMu          sync.Mutex
	outputMu         sync.Mutex
	sessionsMu       sync.Mutex
	sessions         map[string]*session
	peersMu          sync.Mutex
	peers            map[string]peer
	paired           map[string]*pairedKey
}

func main() {
	input := bufio.NewScanner(os.Stdin)
	input.Buffer(make([]byte, 4096), 16<<20)
	bridge := &service{sessions: make(map[string]*session), peers: make(map[string]peer)}
	if !input.Scan() {
		return
	}
	var config command
	if err := json.Unmarshal(input.Bytes(), &config); err != nil {
		bridge.emit("error", map[string]any{"error": err.Error()})
		return
	}
	if err := bridge.connect(config); err != nil {
		bridge.emit("error", map[string]any{"error": err.Error()})
		return
	}
	defer bridge.connection.Close()
	go bridge.readSignals()
	go bridge.keepAlive()
	for input.Scan() {
		var request command
		if err := json.Unmarshal(input.Bytes(), &request); err == nil {
			bridge.handle(request)
		}
	}
}

func loadKey(path string) (ed25519.PrivateKey, error) {
	if data, err := os.ReadFile(path); err == nil {
		if len(data) != ed25519.SeedSize {
			return nil, errors.New("invalid WebRTC identity")
		}
		return ed25519.NewKeyFromSeed(data), nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	target, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if errors.Is(err, os.ErrExist) {
		return loadKey(path)
	}
	if err != nil {
		return nil, err
	}
	_, writeErr := target.Write(key.Seed())
	closeErr := target.Close()
	if err := errors.Join(writeErr, closeErr); err != nil {
		os.Remove(path)
		return nil, err
	}
	return key, nil
}

func signedToken(key ed25519.PrivateKey, salt []byte) string {
	publicDER, err := x509.MarshalPKIXPublicKey(key.Public())
	if err != nil {
		panic(err)
	}
	hash := sha256.New()
	hash.Write(publicDER)
	hash.Write(salt)
	digest := hash.Sum(nil)
	encode := base64.RawURLEncoding.EncodeToString
	return strings.Join([]string{"sha256", encode(digest), encode(salt), "ed25519", encode(ed25519.Sign(key, digest))}, ".")
}

func (s *service) infoWithToken() peer {
	var salt [8]byte
	binary.LittleEndian.PutUint64(salt[:], uint64(time.Now().Unix()))
	info := s.info
	info.Token = signedToken(s.signingKey, salt[:])
	return info
}

func (s *service) connect(config command) error {
	var err error
	s.signingKey, err = loadKey(config.KeyPath)
	if err != nil {
		return fmt.Errorf("load WebRTC identity: %w", err)
	}
	publicDER, err := x509.MarshalPKIXPublicKey(s.signingKey.Public())
	if err != nil {
		return err
	}
	s.publicKey = string(pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: publicDER}))
	s.setPaired(config.PublicKeys)
	s.info = peer{Alias: config.Alias, Version: protocolVersion, DeviceModel: config.DeviceModel, DeviceType: strings.ToUpper(config.DeviceType)}
	s.stun = config.STUN
	s.interfaceMode = config.InterfaceMode
	s.interfaceFilters = append([]string(nil), config.InterfaceFilters...)
	s.receivePIN = config.ReceivePIN
	server, err := url.Parse(config.Signaling)
	if err != nil || server.Host == "" || (server.Scheme != "wss" && server.Scheme != "ws") {
		return errors.New("invalid WebRTC signaling URL")
	}
	info, err := json.Marshal(s.infoWithToken())
	if err != nil {
		return err
	}
	query := server.Query()
	query.Set("d", base64.RawURLEncoding.EncodeToString(info))
	server.RawQuery = query.Encode()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	dialer := websocket.Dialer{HandshakeTimeout: 10 * time.Second}
	var responseStatus string
	connection, response, err := dialer.DialContext(ctx, server.String(), nil)
	if err != nil {
		if response != nil {
			responseStatus = response.Status
			if reason, readErr := io.ReadAll(io.LimitReader(response.Body, 512)); readErr == nil {
				if message := strings.TrimSpace(string(reason)); len(message) > 0 && len(message) < 180 && !strings.ContainsAny(message, "<>") {
					responseStatus += ": " + message
				}
			}
			response.Body.Close()
		}
		return fmt.Errorf("connect to WebRTC signaling at %s (%s): %w", server.Hostname(), responseStatus, withoutURL(err))
	}
	s.connection = connection
	s.connection.SetReadLimit(4 << 20)
	return nil
}

func (s *service) allowsInterface(name string) bool {
	mode := strings.ToLower(s.interfaceMode)
	if mode != "allow" && mode != "block" {
		return true
	}
	matched := false
	iface, err := net.InterfaceByName(name)
	if err == nil {
		addresses, _ := iface.Addrs()
		candidates := make([]string, 0, len(addresses)+1)
		candidates = append(candidates, name)
		for _, address := range addresses {
			host, _, splitErr := net.ParseCIDR(address.String())
			if splitErr == nil {
				candidates = append(candidates, host.String())
			}
		}
		for _, filter := range s.interfaceFilters {
			pattern := "^" + strings.ReplaceAll(regexp.QuoteMeta(strings.TrimSpace(filter)), `\*`, `[^.]*`) + "$"
			matcher, compileErr := regexp.Compile("(?i)" + pattern)
			if compileErr != nil {
				continue
			}
			for _, candidate := range candidates {
				if matcher.MatchString(candidate) {
					matched = true
					break
				}
			}
			if matched {
				break
			}
		}
	}
	if mode == "allow" {
		return matched
	}
	return !matched
}

func withoutURL(err error) error {
	var urlError *url.Error
	if errors.As(err, &urlError) {
		return urlError.Err
	}
	return err
}

func (s *service) emit(kind string, body map[string]any) {
	s.outputMu.Lock()
	defer s.outputMu.Unlock()
	body["event"] = kind
	if err := json.NewEncoder(os.Stdout).Encode(body); err != nil {
		log.Print(err)
	}
}

func (s *service) sendSignal(message signal) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if err := s.connection.SetWriteDeadline(time.Now().Add(10 * time.Second)); err != nil {
		return err
	}
	return s.connection.WriteJSON(message)
}

func (s *service) keepAlive() {
	ping := time.NewTicker(90 * time.Second)
	token := time.NewTicker(30 * time.Minute)
	defer ping.Stop()
	defer token.Stop()
	for {
		select {
		case <-ping.C:
			if s.connection.WriteControl(websocket.PingMessage, nil, time.Now().Add(5*time.Second)) != nil {
				return
			}
		case <-token.C:
			info := s.infoWithToken()
			if s.sendSignal(signal{Type: "UPDATE", Info: &info}) != nil {
				return
			}
		}
	}
}

func (s *service) readSignals() {
	for {
		var message signal
		if err := s.connection.ReadJSON(&message); err != nil {
			s.emit("disconnected", map[string]any{"error": err.Error()})
			return
		}
		switch message.Type {
		case "HELLO":
			for index := range message.Peers {
				message.Peers[index] = s.rememberPeer(message.Peers[index])
			}
			s.emit("connected", map[string]any{"peers": message.Peers})
		case "JOIN", "UPDATE":
			s.emit("peer", map[string]any{"peer": s.rememberPeer(message.Peer)})
		case "LEFT":
			s.peersMu.Lock()
			delete(s.peers, message.PeerID)
			s.peersMu.Unlock()
			s.emit("left", map[string]any{"peerId": message.PeerID})
		case "OFFER":
			if message.SessionID != "" && message.Peer.ID != "" && message.SDP != "" {
				s.start(message.SessionID, message.Peer.ID, s.rememberPeer(message.Peer), message.SDP, command{})
			}
		case "ANSWER":
			if item := s.lookup(message.SessionID); item != nil && item.peerID == message.Peer.ID {
				select {
				case item.answers <- message.SDP:
				default:
				}
			}
		case "ERROR":
			s.emit("error", map[string]any{"error": fmt.Sprintf("Signaling returned %d", message.Code)})
		}
	}
}

func (s *service) setPaired(keys []string) {
	paired := make(map[string]*pairedKey)
	for _, encoded := range keys {
		if key := parsePairedKey(encoded); key != nil {
			paired[key.fingerprint] = key
		}
	}
	s.peersMu.Lock()
	s.paired = paired
	s.peersMu.Unlock()
}

func (s *service) rememberPeer(device peer) peer {
	s.peersMu.Lock()
	defer s.peersMu.Unlock()
	device.Fingerprint = ""
	s.peers[device.ID] = device
	if key := s.findPaired(device.Token); key != nil {
		device.Fingerprint = key.fingerprint
	}
	return device
}

func (s *service) findPaired(token string) *pairedKey {
	for _, key := range s.paired {
		if key.verify(token, nil) {
			return key
		}
	}
	return nil
}

func (s *service) knownPeer(id string, fingerprint string) (peer, *pairedKey) {
	s.peersMu.Lock()
	defer s.peersMu.Unlock()
	device := s.peers[id]
	if fingerprint != "" {
		return device, s.paired[fingerprint]
	}
	return device, s.findPaired(device.Token)
}

func (s *service) lookup(id string) *session {
	s.sessionsMu.Lock()
	defer s.sessionsMu.Unlock()
	return s.sessions[id]
}

func (s *service) handle(request command) {
	switch request.Action {
	case "send":
		if request.SessionID != "" && request.PeerID != "" && len(request.Files) != 0 {
			s.start(request.SessionID, request.PeerID, peer{}, "", request)
		}
	case "trust":
		s.setPaired(request.PublicKeys)
	case "cancel", "accept", "pin", "pair":
		if item := s.lookup(request.SessionID); item != nil {
			if request.Action == "cancel" {
				item.cancel()
			} else {
				select {
				case item.commands <- request:
				default:
				}
			}
		}
	}
}

func (s *service) start(id, peerID string, sender peer, offer string, request command) {
	s.sessionsMu.Lock()
	defer s.sessionsMu.Unlock()
	if s.sessions[id] != nil {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	item := &session{service: s, id: id, peerID: peerID, ctx: ctx, cancel: cancel,
		answers: make(chan string, 1), commands: make(chan command, 1), messages: make(chan webrtc.DataChannelMessage, 32)}
	s.sessions[id] = item
	go func() {
		var err error
		if offer == "" {
			err = item.send(request)
		} else {
			err = item.receive(offer, sender)
		}
		result := map[string]any{"sessionId": id}
		switch {
		case errors.Is(err, errDeclined):
			result["status"] = "declined"
		case errors.Is(err, context.Canceled):
			result["status"] = "cancelled"
		case err != nil:
			result["error"] = err.Error()
		}
		s.emit("finished", result)
		cancel()
		s.sessionsMu.Lock()
		delete(s.sessions, id)
		s.sessionsMu.Unlock()
	}()
}
