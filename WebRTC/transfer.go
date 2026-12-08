package main

import (
	"bytes"
	"compress/zlib"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"time"

	"github.com/pion/webrtc/v4"
)

const chunkSize = 16 * 1024
const maxMetadata = 16 * 1024 * 1024

var errDeclined = errors.New("recipient declined the transfer")

type file struct {
	ID       string            `json:"id"`
	Name     string            `json:"fileName"`
	Size     uint64            `json:"size"`
	Type     string            `json:"fileType"`
	Checksum string            `json:"sha256,omitempty"`
	Preview  string            `json:"preview,omitempty"`
	Metadata map[string]string `json:"metadata,omitempty"`
}

type status struct {
	Status    string `json:"status"`
	Token     string `json:"token,omitempty"`
	PublicKey string `json:"publicKey,omitempty"`
}

type fileOffer struct {
	Status string `json:"status"`
	Files  []file `json:"files"`
}

type decision struct {
	Status    string            `json:"status"`
	Files     map[string]string `json:"files,omitempty"`
	PublicKey string            `json:"publicKey,omitempty"`
}

type fileHeader struct {
	ID    string `json:"id"`
	Token string `json:"token"`
}

type fileResult struct {
	ID      string `json:"id"`
	Success bool   `json:"success"`
	Error   string `json:"error,omitempty"`
}

type session struct {
	service  *service
	id       string
	peerID   string
	ctx      context.Context
	cancel   context.CancelFunc
	pc       *webrtc.PeerConnection
	channel  *webrtc.DataChannel
	messages chan webrtc.DataChannelMessage
	answers  chan string
	commands chan command
	nonce    []byte
}

func encodeSDP(sdp string) (string, error) {
	var compressed bytes.Buffer
	writer := zlib.NewWriter(&compressed)
	_, err := io.WriteString(writer, sdp)
	if err := errors.Join(err, writer.Close()); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(compressed.Bytes()), nil
}

func decodeSDP(text string) (string, error) {
	data, err := base64.RawURLEncoding.DecodeString(text)
	if err != nil {
		return "", err
	}
	reader, err := zlib.NewReader(bytes.NewReader(data))
	if err != nil {
		return "", err
	}
	defer reader.Close()
	content, err := io.ReadAll(io.LimitReader(reader, 1<<20))
	if err != nil || len(content) >= 1<<20 {
		return "", errors.New("invalid WebRTC session description")
	}
	return string(content), nil
}

func (s *session) connect() error {
	config := webrtc.Configuration{}
	if len(s.service.stun) > 0 {
		config.ICEServers = []webrtc.ICEServer{{URLs: s.service.stun}}
	}
	settingEngine := webrtc.SettingEngine{}
	settingEngine.SetInterfaceFilter(s.service.allowsInterface)
	api := webrtc.NewAPI(webrtc.WithSettingEngine(settingEngine))
	var err error
	s.pc, err = api.NewPeerConnection(config)
	if err != nil {
		return err
	}
	s.pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		if state == webrtc.PeerConnectionStateFailed || state == webrtc.PeerConnectionStateClosed {
			s.cancel()
		}
	})
	return nil
}

func (s *session) bindChannel(channel *webrtc.DataChannel, ready chan<- *webrtc.DataChannel) {
	channel.OnMessage(func(message webrtc.DataChannelMessage) {
		select {
		case s.messages <- message:
		case <-s.ctx.Done():
		}
	})
	channel.OnClose(s.cancel)
	channel.OnOpen(func() {
		select {
		case ready <- channel:
		case <-s.ctx.Done():
		}
	})
}

func (s *session) setLocal(description webrtc.SessionDescription, kind string) error {
	gathered := webrtc.GatheringCompletePromise(s.pc)
	if err := s.pc.SetLocalDescription(description); err != nil {
		return err
	}
	select {
	case <-gathered:
	case <-time.After(12 * time.Second):
	case <-s.ctx.Done():
		return s.ctx.Err()
	}
	local := s.pc.LocalDescription()
	if local == nil {
		return errors.New("no local WebRTC session description")
	}
	encoded, err := encodeSDP(local.SDP)
	if err != nil {
		return err
	}
	return s.service.sendSignal(signal{Type: kind, Target: s.peerID, SessionID: s.id, SDP: encoded})
}

func (s *session) awaitChannel(ready <-chan *webrtc.DataChannel) error {
	select {
	case s.channel = <-ready:
		return nil
	case <-s.ctx.Done():
		return s.ctx.Err()
	case <-time.After(40 * time.Second):
		return errors.New("WebRTC data channel timed out")
	}
}

func (s *session) read() (webrtc.DataChannelMessage, error) {
	select {
	case message := <-s.messages:
		return message, nil
	case <-s.ctx.Done():
		select {
		case message := <-s.messages:
			return message, nil
		default:
			return webrtc.DataChannelMessage{}, s.ctx.Err()
		}
	case <-time.After(2 * time.Minute):
		return webrtc.DataChannelMessage{}, errors.New("WebRTC transfer timed out")
	}
}

func (s *session) sendText(value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	return s.channel.SendText(string(data))
}

func (s *session) readText(value any) error {
	message, err := s.read()
	if err != nil {
		return err
	}
	if !message.IsString {
		return errors.New("expected a WebRTC text frame")
	}
	return json.Unmarshal(message.Data, value)
}

func (s *session) sendMetadata(value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	for len(data) > 0 {
		count := min(len(data), chunkSize)
		if err := s.channel.Send(data[:count]); err != nil {
			return err
		}
		data = data[count:]
	}
	return s.channel.SendText("0")
}

func (s *session) readMetadata(value any) error {
	var buffer bytes.Buffer
	for {
		message, err := s.read()
		if err != nil {
			return err
		}
		if message.IsString {
			return json.Unmarshal(buffer.Bytes(), value)
		}
		if len(message.Data) > maxMetadata-buffer.Len() {
			return errors.New("WebRTC metadata exceeds size limit")
		}
		buffer.Write(message.Data)
	}
}

func (s *session) token(initiator bool) (string, error) {
	var local [32]byte
	if _, err := rand.Read(local[:]); err != nil {
		return "", err
	}
	message := map[string]string{"nonce": base64.RawURLEncoding.EncodeToString(local[:])}
	if initiator {
		if err := s.sendText(message); err != nil {
			return "", err
		}
	}
	var response struct {
		Nonce string `json:"nonce"`
	}
	if err := s.readText(&response); err != nil {
		return "", err
	}
	remote, err := base64.RawURLEncoding.DecodeString(response.Nonce)
	if err != nil || len(remote) < 16 || len(remote) > 128 {
		return "", errors.New("invalid WebRTC nonce")
	}
	nonce := append(bytes.Clone(local[:]), remote...)
	if !initiator {
		if err := s.sendText(message); err != nil {
			return "", err
		}
		nonce = append(remote, local[:]...)
	}
	s.nonce = nonce
	return signedToken(s.service.signingKey, nonce), nil
}

func (s *session) nextCommand(action string) (command, error) {
	for {
		select {
		case response := <-s.commands:
			if response.Action == action {
				return response, nil
			}
		case <-s.ctx.Done():
			return command{}, s.ctx.Err()
		case <-time.After(2 * time.Minute):
			return command{}, errors.New("WebRTC request expired")
		}
	}
}

func (s *session) askForPIN(initial string) error {
	for attempt := 0; attempt < 5; attempt++ {
		if initial == "" {
			s.service.emit("pin_required", map[string]any{"sessionId": s.id, "retry": attempt > 0})
			response, err := s.nextCommand("pin")
			if err != nil {
				return err
			}
			initial = response.PIN
		}
		if err := s.sendText(map[string]string{"pin": initial}); err != nil {
			return err
		}
		initial = ""
		var result status
		if err := s.readText(&result); err != nil {
			return err
		}
		if result.Status == "OK" {
			return nil
		}
		if result.Status != "PIN_REQUIRED" {
			break
		}
	}
	return errors.New("WebRTC PIN authentication failed")
}

func (s *session) savePair(device peer, key *pairedKey, publicKey string) {
	device.Fingerprint = key.fingerprint
	s.service.emit("paired", map[string]any{"sessionId": s.id, "peer": device, "publicKey": publicKey})
}

func (s *session) send(request command) error {
	if err := s.connect(); err != nil {
		return err
	}
	defer s.pc.Close()
	channel, err := s.pc.CreateDataChannel("data", nil)
	if err != nil {
		return err
	}
	ready := make(chan *webrtc.DataChannel, 1)
	s.bindChannel(channel, ready)
	offer, err := s.pc.CreateOffer(nil)
	if err != nil {
		return err
	}
	if err := s.setLocal(offer, "OFFER"); err != nil {
		return err
	}
	select {
	case encoded := <-s.answers:
		answer, err := decodeSDP(encoded)
		if err != nil {
			return err
		}
		if err := s.pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: answer}); err != nil {
			return err
		}
	case <-time.After(40 * time.Second):
		return errors.New("WebRTC offer was not answered")
	case <-s.ctx.Done():
		return s.ctx.Err()
	}
	if err := s.awaitChannel(ready); err != nil {
		return err
	}
	token, err := s.token(true)
	if err != nil {
		return err
	}
	if err := s.sendText(status{Token: token}); err != nil {
		return err
	}
	var response status
	if err := s.readText(&response); err != nil {
		return err
	}
	device, known := s.service.knownPeer(s.peerID, request.Fingerprint)
	if request.Fingerprint != "" && known == nil {
		return errors.New("paired WebRTC recipient key is unavailable")
	}
	if known != nil && !known.verify(response.Token, s.nonce) {
		return errors.New("paired WebRTC recipient identity could not be verified")
	}
	switch response.Status {
	case "OK":
	case "PIN_REQUIRED":
		if err := s.askForPIN(request.PIN); err != nil {
			return err
		}
	default:
		return errors.New("WebRTC recipient refused authentication")
	}
	if err := s.sendOffer(request); err != nil {
		return err
	}
	var selected decision
	if err := s.readMetadata(&selected); err != nil {
		return err
	}
	if selected.Status == "PAIR" {
		key := parsePairedKey(selected.PublicKey)
		if key == nil || !key.verify(response.Token, s.nonce) {
			if err := s.sendText(status{Status: "INVALID_SIGNATURE"}); err == nil {
				_ = s.drain()
			}
			return errors.New("WebRTC pairing signature could not be verified")
		}
		s.service.emit("pair_request", map[string]any{"sessionId": s.id, "peer": device, "fingerprint": key.fingerprint})
		pair, err := s.nextCommand("pair")
		if err != nil {
			return err
		}
		answer := status{Status: "PAIR_DECLINED"}
		if pair.Pair {
			answer = status{Status: "OK", PublicKey: s.service.publicKey}
		}
		if err := s.sendText(answer); err != nil {
			return err
		}
		if pair.Pair {
			s.savePair(device, key, selected.PublicKey)
		}
		if err := s.readMetadata(&selected); err != nil {
			return err
		}
	}
	if selected.Status != "OK" || len(selected.Files) == 0 {
		return errDeclined
	}
	return s.sendFiles(request, selected)
}

func (s *session) sendOffer(request command) error {
	if request.OfferPIN != "" {
		for attempt := 0; attempt < 5; attempt++ {
			if err := s.sendMetadata(fileOffer{Status: "PIN_REQUIRED"}); err != nil {
				return err
			}
			if ok, err := s.checkPIN(request.OfferPIN); err != nil {
				return err
			} else if ok {
				return s.sendMetadata(fileOffer{Status: "OK", Files: request.Files})
			}
		}
		if err := s.sendMetadata(fileOffer{Status: "TOO_MANY_ATTEMPTS"}); err == nil {
			_ = s.drain()
		}
		return errors.New("WebRTC PIN authentication failed")
	}
	return s.sendMetadata(fileOffer{Status: "OK", Files: request.Files})
}

func (s *session) sendFiles(request command, selected decision) error {
	files := make([]file, 0, len(selected.Files))
	var total uint64
	for _, item := range request.Files {
		if selected.Files[item.ID] != "" {
			files = append(files, item)
			total += item.Size
		}
	}
	if len(files) == 0 {
		return errors.New("recipient selected no offered files")
	}
	ids := make([]string, 0, len(files))
	for _, item := range files {
		ids = append(ids, item.ID)
	}
	s.service.emit("selected_files", map[string]any{"sessionId": s.id, "fileIds": ids})
	sendHeader := func(item file) error {
		return s.sendText(fileHeader{ID: item.ID, Token: selected.Files[item.ID]})
	}
	if err := sendHeader(files[0]); err != nil {
		return err
	}
	var sent uint64
	for index, item := range files {
		if err := s.streamOutgoingFile(request.Paths[item.ID], item, func(count uint64) {
			s.progress(index, len(files), sent+count, total, item.ID, count)
		}); err != nil {
			return err
		}
		sent += item.Size
		var err error
		if index+1 < len(files) {
			err = sendHeader(files[index+1])
		} else {
			err = s.channel.SendText("0")
		}
		if err != nil {
			return err
		}
		var result fileResult
		if err := s.readText(&result); err != nil {
			return err
		}
		if result.ID != item.ID || !result.Success {
			return fmt.Errorf("recipient could not save %s: %s", item.Name, result.Error)
		}
		s.service.emit("sent_file", map[string]any{"sessionId": s.id, "fileId": item.ID})
		s.progress(index+1, len(files), sent, total, item.ID, item.Size)
	}
	return nil
}

func (s *session) streamOutgoingFile(path string, item file, report func(uint64)) error {
	input, err := os.Open(path)
	if err != nil {
		return err
	}
	defer input.Close()
	buffer := make([]byte, chunkSize)
	var sent uint64
	nextUpdate := time.Now()
	for sent < item.Size {
		length := min(uint64(len(buffer)), item.Size-sent)
		if _, err := io.ReadFull(input, buffer[:length]); err != nil {
			return err
		}
		for s.channel.BufferedAmount() > 512*1024 {
			select {
			case <-s.ctx.Done():
				return s.ctx.Err()
			case <-time.After(20 * time.Millisecond):
			}
		}
		if err := s.ctx.Err(); err != nil {
			return err
		}
		if err := s.channel.Send(buffer[:length]); err != nil {
			return err
		}
		sent += length
		if now := time.Now(); !now.Before(nextUpdate) {
			report(sent)
			nextUpdate = now.Add(100 * time.Millisecond)
		}
	}
	return nil
}

func (s *session) receive(encoded string, sender peer) error {
	if err := s.connect(); err != nil {
		return err
	}
	defer s.pc.Close()
	ready := make(chan *webrtc.DataChannel, 1)
	s.pc.OnDataChannel(func(channel *webrtc.DataChannel) {
		if channel.Label() == "data" {
			s.bindChannel(channel, ready)
		}
	})
	offer, err := decodeSDP(encoded)
	if err != nil {
		return err
	}
	if err := s.pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: offer}); err != nil {
		return err
	}
	answer, err := s.pc.CreateAnswer(nil)
	if err != nil {
		return err
	}
	if err := s.setLocal(answer, "ANSWER"); err != nil {
		return err
	}
	if err := s.awaitChannel(ready); err != nil {
		return err
	}
	token, err := s.token(false)
	if err != nil {
		return err
	}
	var remote status
	if err := s.readText(&remote); err != nil || remote.Token == "" {
		return errors.New("sender did not provide a WebRTC identity")
	}
	_, known := s.service.knownPeer(s.peerID, sender.Fingerprint)
	if sender.Fingerprint != "" && known == nil {
		return errors.New("paired WebRTC sender key is unavailable")
	}
	if known != nil && !known.verify(remote.Token, s.nonce) {
		if err := s.sendText(status{Status: "INVALID_SIGNATURE"}); err == nil {
			_ = s.drain()
		}
		return errors.New("paired WebRTC sender identity could not be verified")
	}
	if known == nil {
		sender.Fingerprint = ""
	} else {
		sender.Fingerprint = known.fingerprint
	}
	if err := s.verifyIncomingPIN(s.service.receivePIN, token); err != nil {
		return err
	}
	var offered fileOffer
	for {
		if err := s.readMetadata(&offered); err != nil {
			return err
		}
		if offered.Status != "PIN_REQUIRED" {
			break
		}
		s.service.emit("pin_required", map[string]any{"sessionId": s.id})
		response, err := s.nextCommand("pin")
		if err != nil {
			return err
		}
		if err := s.sendText(map[string]string{"pin": response.PIN}); err != nil {
			return err
		}
	}
	if offered.Status != "OK" || len(offered.Files) == 0 {
		return errors.New("sender did not offer WebRTC files")
	}
	s.service.emit("offer", map[string]any{"sessionId": s.id, "peer": sender, "files": offered.Files})
	accept, err := s.nextCommand("accept")
	if err != nil {
		return err
	}
	files := make(map[string]file)
	tokens := make(map[string]string)
	var total uint64
	for _, item := range offered.Files {
		if accept.Paths[item.ID] == "" || tokens[item.ID] != "" {
			continue
		}
		files[item.ID] = item
		tokens[item.ID] = randomToken()
		total += item.Size
	}
	if len(files) == 0 {
		if err := s.sendMetadata(decision{Status: "DECLINED"}); err != nil {
			return err
		}
		_ = s.drain()
		return errDeclined
	}
	if accept.Pair && known == nil {
		if err := s.sendMetadata(decision{Status: "PAIR", PublicKey: s.service.publicKey}); err != nil {
			return err
		}
		var pair status
		if err := s.readText(&pair); err != nil {
			return err
		}
		switch pair.Status {
		case "OK":
			key := parsePairedKey(pair.PublicKey)
			if key == nil || !key.verify(remote.Token, s.nonce) {
				s.service.emit("error", map[string]any{"error": "WebRTC pairing signature could not be verified"})
			} else {
				s.savePair(sender, key, pair.PublicKey)
			}
		case "PAIR_DECLINED":
			s.service.emit("pair_declined", map[string]any{"sessionId": s.id})
		default:
			return errors.New("WebRTC peer rejected the pairing signature")
		}
	}
	if err := s.sendMetadata(decision{Status: "OK", Files: tokens}); err != nil {
		return err
	}
	return s.receiveFiles(files, tokens, accept.Paths, total)
}

func (s *session) verifyIncomingPIN(required, token string) error {
	if required == "" {
		return s.sendText(status{Status: "OK", Token: token})
	}
	if err := s.sendText(status{Status: "PIN_REQUIRED", Token: token}); err != nil {
		return err
	}
	for attempt := 0; attempt < 5; attempt++ {
		matched, err := s.checkPIN(required)
		if err != nil {
			return err
		}
		if matched {
			return s.sendText(status{Status: "OK"})
		}
		if attempt < 4 {
			if err := s.sendText(status{Status: "PIN_REQUIRED"}); err != nil {
				return err
			}
		}
	}
	if err := s.sendText(status{Status: "TOO_MANY_ATTEMPTS"}); err != nil {
		return err
	}
	s.drain()
	return errors.New("WebRTC PIN authentication failed")
}

func (s *session) checkPIN(required string) (bool, error) {
	var reply struct {
		PIN string `json:"pin"`
	}
	err := s.readText(&reply)
	return subtle.ConstantTimeCompare([]byte(reply.PIN), []byte(required)) == 1, err
}

func (s *session) receiveFiles(files map[string]file, tokens, paths map[string]string, total uint64) error {
	var header fileHeader
	if err := s.readText(&header); err != nil {
		return err
	}
	fileCount := len(files)
	var received uint64
	for index := 0; index < fileCount; index++ {
		item, ok := files[header.ID]
		if !ok || header.Token != tokens[header.ID] {
			return errors.New("invalid WebRTC file token")
		}
		writeErr := s.streamIncomingFile(paths[header.ID], item, func(count uint64) {
			s.progress(index, fileCount, received+count, total, item.ID, count)
		})
		if writeErr != nil {
			s.sendText(fileResult{ID: item.ID, Error: writeErr.Error()})
			s.drain()
			return writeErr
		}
		delete(files, header.ID)
		received += item.Size
		s.service.emit("saved_file", map[string]any{"sessionId": s.id, "file": item, "path": paths[item.ID]})
		s.progress(index+1, fileCount, received, total, item.ID, item.Size)
		frame, err := s.read()
		if err != nil {
			return err
		}
		if !frame.IsString {
			return errors.New("invalid WebRTC file boundary")
		}
		if err := s.sendText(fileResult{ID: item.ID, Success: true}); err != nil {
			return err
		}
		if index+1 == fileCount {
			if string(frame.Data) != "0" {
				return errors.New("unexpected extra WebRTC file")
			}
			err := s.drain()
			if errors.Is(err, context.Canceled) {
				return nil
			}
			return err
		}
		if err := json.Unmarshal(frame.Data, &header); err != nil {
			return err
		}
	}
	return nil
}

func (s *session) streamIncomingFile(path string, item file, report func(uint64)) error {
	output, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	committed := false
	defer func() {
		output.Close()
		if !committed {
			os.Remove(path)
		}
	}()
	hash := sha256.New()
	var received uint64
	nextUpdate := time.Now()
	for received < item.Size {
		frame, err := s.read()
		if err != nil {
			return err
		}
		if frame.IsString || uint64(len(frame.Data)) > item.Size-received {
			return errors.New("WebRTC file does not match the announced size")
		}
		if _, err := output.Write(frame.Data); err != nil {
			return err
		}
		hash.Write(frame.Data)
		received += uint64(len(frame.Data))
		if now := time.Now(); !now.Before(nextUpdate) {
			report(received)
			nextUpdate = now.Add(100 * time.Millisecond)
		}
	}
	if item.Checksum != "" {
		expected, err := hex.DecodeString(item.Checksum)
		if err != nil || subtle.ConstantTimeCompare(hash.Sum(nil), expected) != 1 {
			return errors.New("WebRTC file failed SHA-256 verification")
		}
	}
	if err := output.Close(); err != nil {
		return err
	}
	committed = true
	return nil
}

func (s *session) drain() error {
	deadline := time.Now().Add(5 * time.Second)
	for s.channel.BufferedAmount() > 0 {
		select {
		case <-s.ctx.Done():
			return s.ctx.Err()
		case <-time.After(15 * time.Millisecond):
			if time.Now().After(deadline) {
				return errors.New("WebRTC delivery timed out")
			}
		}
	}
	return nil
}

func (s *session) progress(done, count int, size, total uint64, fileID string, fileBytes uint64) {
	s.service.emit("progress", map[string]any{
		"sessionId": s.id, "completed": done, "count": count, "bytes": size, "total": total,
		"fileId": fileID, "fileBytes": fileBytes,
	})
}

func randomToken() string {
	var value [16]byte
	if _, err := rand.Read(value[:]); err != nil {
		panic(err)
	}
	return base64.RawURLEncoding.EncodeToString(value[:])
}
