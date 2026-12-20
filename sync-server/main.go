package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"io/fs"
	"log"
	"math"
	"math/bits"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

//go:embed web/*
var webFS embed.FS

type PeerLanInfo struct {
	DeviceID   string   `json:"deviceId"`
	DeviceName string   `json:"deviceName,omitempty"`
	Platform   string   `json:"platform,omitempty"`
	Endpoints  []string `json:"endpoints"`
}

type wsClient struct {
	roomID         string
	deviceID       string
	deviceName     string
	platform       string
	lanEndpoints   []string
	lanAnnouncedAt int64
	conn           *wsConn
	sendCh         chan []byte
	stopCh         chan struct{}
}

// SyncHub 维护各房间的实时在线设备连接，提供亚毫秒级内存事件广播。
type SyncHub struct {
	mu    sync.RWMutex
	rooms map[string]map[*wsClient]struct{}
}

func NewSyncHub() *SyncHub {
	return &SyncHub{
		rooms: make(map[string]map[*wsClient]struct{}),
	}
}

func (h *SyncHub) Register(c *wsClient) int {
	h.mu.Lock()
	defer h.mu.Unlock()
	set, ok := h.rooms[c.roomID]
	if !ok {
		set = make(map[*wsClient]struct{})
		h.rooms[c.roomID] = set
	}
	set[c] = struct{}{}
	return len(set)
}

func (h *SyncHub) Unregister(c *wsClient) int {
	h.mu.Lock()
	defer h.mu.Unlock()
	set, ok := h.rooms[c.roomID]
	if !ok {
		return 0
	}
	delete(set, c)
	remaining := len(set)
	if remaining == 0 {
		delete(h.rooms, c.roomID)
	}
	return remaining
}

func (h *SyncHub) PeerCount(roomID string) int {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return len(h.rooms[roomID])
}

func (h *SyncHub) SetLanEndpoints(c *wsClient, endpoints []string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if len(c.lanEndpoints) == len(endpoints) {
		same := true
		for i := range endpoints {
			if c.lanEndpoints[i] != endpoints[i] {
				same = false
				break
			}
		}
		if same {
			return false
		}
	}
	cp := make([]string, len(endpoints))
	copy(cp, endpoints)
	c.lanEndpoints = cp
	c.lanAnnouncedAt = time.Now().UnixNano()
	return true
}

func (h *SyncHub) PeerLanInfos(roomID string, exclude *wsClient) []PeerLanInfo {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.peerLanInfosLocked(roomID, exclude)
}

func (h *SyncHub) peerLanInfosLocked(roomID string, exclude *wsClient) []PeerLanInfo {
	set := h.rooms[roomID]
	if len(set) == 0 {
		return []PeerLanInfo{}
	}
	type bestEntry struct {
		info        PeerLanInfo
		announcedAt int64
	}
	byDevice := make(map[string]bestEntry, len(set))
	anon := make([]PeerLanInfo, 0)
	for client := range set {
		if client == exclude || len(client.lanEndpoints) == 0 {
			continue
		}
		if exclude != nil && client.deviceID != "" && client.deviceID == exclude.deviceID {
			continue
		}
		epCopy := make([]string, len(client.lanEndpoints))
		copy(epCopy, client.lanEndpoints)
		info := PeerLanInfo{
			DeviceID:   client.deviceID,
			DeviceName: client.deviceName,
			Platform:   client.platform,
			Endpoints:  epCopy,
		}
		if client.deviceID == "" {
			anon = append(anon, info)
			continue
		}
		if prev, ok := byDevice[client.deviceID]; !ok || client.lanAnnouncedAt >= prev.announcedAt {
			byDevice[client.deviceID] = bestEntry{info: info, announcedAt: client.lanAnnouncedAt}
		}
	}
	out := make([]PeerLanInfo, 0, len(byDevice)+len(anon))
	for _, entry := range byDevice {
		out = append(out, entry.info)
	}
	out = append(out, anon...)
	return out
}

type presenceTarget struct {
	client    *wsClient
	peerInfos []PeerLanInfo
}

func (h *SyncHub) PresenceSnapshot(roomID string, exclude *wsClient) (int, []presenceTarget) {
	h.mu.RLock()
	defer h.mu.RUnlock()
	set := h.rooms[roomID]
	peers := len(set)
	if peers == 0 {
		return 0, nil
	}
	// 先 O(P) 单次收集本房间全部按 deviceId 去重后的最新 LAN 端点表，
	// 避免原实现外层 P 次调用 peerLanInfosLocked 造成 O(P²) 分配与遍历。
	type bestEntry struct {
		info        PeerLanInfo
		announcedAt int64
		owner       *wsClient
	}
	byDevice := make(map[string]bestEntry, peers)
	anon := make([]bestEntry, 0)
	for client := range set {
		if len(client.lanEndpoints) == 0 {
			continue
		}
		info := PeerLanInfo{
			DeviceID:   client.deviceID,
			DeviceName: client.deviceName,
			Platform:   client.platform,
			Endpoints:  client.lanEndpoints,
		}
		if client.deviceID == "" {
			anon = append(anon, bestEntry{info: info, announcedAt: client.lanAnnouncedAt, owner: client})
			continue
		}
		if prev, ok := byDevice[client.deviceID]; !ok || client.lanAnnouncedAt >= prev.announcedAt {
			byDevice[client.deviceID] = bestEntry{info: info, announcedAt: client.lanAnnouncedAt, owner: client}
		}
	}
	allEntries := make([]bestEntry, 0, len(byDevice)+len(anon))
	for _, entry := range byDevice {
		allEntries = append(allEntries, entry)
	}
	allEntries = append(allEntries, anon...)

	targets := make([]presenceTarget, 0, peers)
	for client := range set {
		if client == exclude {
			continue
		}
		infos := make([]PeerLanInfo, 0, len(allEntries))
		for _, entry := range allEntries {
			if entry.owner == client {
				continue
			}
			if client.deviceID != "" && entry.info.DeviceID == client.deviceID {
				continue
			}
			infos = append(infos, entry.info)
		}
		targets = append(targets, presenceTarget{
			client:    client,
			peerInfos: infos,
		})
	}
	return peers, targets
}

// sanitizePrivateLanEndpoints 仅放行私网局域网 http://<RFC1918-IPv4>:<port> 地址（绝不转发回环/链路/公网/带路径 URL，防 SSRF）。
func sanitizePrivateLanEndpoints(raw []string) []string {
	if len(raw) == 0 {
		return nil
	}
	if len(raw) > 32 {
		raw = raw[:32]
	}
	seen := make(map[string]struct{}, 6)
	out := make([]string, 0, 6)
	for _, s := range raw {
		trimmed := strings.TrimRight(strings.TrimSpace(s), "/")
		if trimmed == "" || len(trimmed) > 96 {
			continue
		}
		u, err := url.Parse(trimmed)
		if err != nil || u.Scheme != "http" || u.Host == "" || u.User != nil ||
			(u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.Fragment != "" {
			continue
		}
		host := u.Hostname()
		portStr := u.Port()
		port, err := strconv.Atoi(portStr)
		if err != nil || port < 1 || port > 65535 {
			continue
		}
		ip := net.ParseIP(host)
		if ip == nil {
			continue
		}
		ip4 := ip.To4()
		if ip4 == nil || ip4.IsLoopback() || ip4.IsLinkLocalUnicast() || ip4.IsUnspecified() || !ip4.IsPrivate() {
			continue
		}
		canonical := "http://" + net.JoinHostPort(ip4.String(), strconv.Itoa(port))
		if _, dup := seen[canonical]; dup {
			continue
		}
		seen[canonical] = struct{}{}
		out = append(out, canonical)
		if len(out) >= 6 {
			break
		}
	}
	return out
}

func (h *SyncHub) Broadcast(roomID string, exclude *wsClient, payload []byte) {
	h.mu.RLock()
	set := h.rooms[roomID]
	targets := make([]*wsClient, 0, len(set))
	for client := range set {
		if client == exclude {
			continue
		}
		targets = append(targets, client)
	}
	h.mu.RUnlock()

	for _, client := range targets {
		select {
		case <-client.stopCh:
		case client.sendCh <- payload:
		default:
			// 慢消费客户端防背压积压内存：主动断开由客户端断线重连后按 sinceSeq 增量补齐。
			_ = client.conn.Close()
		}
	}
}

type wsOutboundMessage struct {
	Type             string         `json:"type"`
	Seq              int64          `json:"seq,omitempty"`
	Peers            int            `json:"peers,omitempty"`
	Item             *SyncEnvelope  `json:"item,omitempty"`
	Items            []SyncEnvelope `json:"items,omitempty"`
	MissingIDs       []string       `json:"missingIds,omitempty"`
	PeerLanEndpoints *[]PeerLanInfo `json:"peerLanEndpoints,omitempty"`
	Ts               int64          `json:"ts,omitempty"`
	ErrorMsg         string         `json:"error,omitempty"`
}

type wsInboundMessage struct {
	Type             string          `json:"type"`
	ID               string          `json:"id,omitempty"`
	Op               string          `json:"op,omitempty"`
	Encrypted        *bool           `json:"encrypted,omitempty"`
	Payload          string          `json:"payload,omitempty"`
	BlobID           string          `json:"blobId,omitempty"`
	BlobSize         int64           `json:"blobSize,omitempty"`
	ContentType      string          `json:"contentType,omitempty"`
	OriginDeviceID   string          `json:"originDeviceId,omitempty"`
	OriginDeviceName string          `json:"originDeviceName,omitempty"`
	Platform         string          `json:"platform,omitempty"`
	CreatedAt        int64           `json:"createdAt,omitempty"`
	Since            int64           `json:"since,omitempty"`
	Ts               int64           `json:"ts,omitempty"`
	Item             *SyncEnvelope   `json:"item,omitempty"`
	Manifest         []ManifestEntry `json:"manifest,omitempty"`
	LanEndpoints     []string        `json:"lanEndpoints,omitempty"`
}

const (
	defaultAndroidAPKURL       = "https://github.com/zzhang-AL/anShot/releases/latest/download/anShot-Sync-Android.apk"
	defaultAndroidReleasesURL  = "https://github.com/zzhang-AL/anShot/releases"
	shortcutSyncedSentinel     = "__ANSHOT_SYNCED__"
	shortcutPushedSentinel     = "__ANSHOT_PUSHED__"
	shortcutNoopSentinel       = "__ANSHOT_NOOP__"
	shortcutColdPullWindowMs   = int64(10 * time.Minute / time.Millisecond)
	maxShortcutCacheTotalBytes = 64 * 1024 * 1024 // 全服快捷指令内存热槽硬上限 64 MiB，防多房间 OOM
	maxShortcutCacheRooms      = 64
	shortcutSnapshotTTLMs      = int64(30 * time.Minute / time.Millisecond)
)

// shortcutFingerprint 用于智能双向同步判定内容是否变化（图片额外带 8×8 感知哈希抵御 iOS 重编码）。
type shortcutFingerprint struct {
	IsImage     bool
	SHA256      string
	HasAHash    bool
	ImageAHash  uint64
	ImageWidth  int
	ImageHeight int
}

func (a shortcutFingerprint) matches(b shortcutFingerprint) bool {
	if a.IsImage != b.IsImage {
		return false
	}
	if a.SHA256 == b.SHA256 {
		return true
	}
	if !a.IsImage || !a.HasAHash || !b.HasAHash {
		return false
	}
	if a.ImageHeight > 0 && b.ImageHeight > 0 {
		r1 := float64(a.ImageWidth) / float64(a.ImageHeight)
		r2 := float64(b.ImageWidth) / float64(b.ImageHeight)
		maxR := math.Max(r1, r2)
		if maxR > 0 && math.Abs(r1-r2)/maxR > 0.15 {
			return false
		}
	}
	return bits.OnesCount64(a.ImageAHash^b.ImageAHash) <= 4
}

// shortcutSnapshot 是每个房间仅驻留内存的最新 1 条快捷指令快照（不落盘、重启清空）。
type shortcutSnapshot struct {
	ContentType string
	Data        []byte
	UpdatedAt   int64
	Fingerprint shortcutFingerprint
}

// shortcutLastPush 记录最近一次通过快捷指令推送落库的信封及指纹，用于短时防连点/重试去重。
type shortcutLastPush struct {
	Fingerprint shortcutFingerprint
	Envelope    SyncEnvelope
	UpdatedAt   int64
}

type cachedWebAsset struct {
	raw                []byte
	gzipped            []byte
	contentType        string
	contentDisposition string
	cacheControl       string
	etag               string
}

// SyncServer 封装 HTTP + WebSocket 同步服务，便于独立运行与单元测试复用。
type SyncServer struct {
	store                   *SyncStore
	hub                     *SyncHub
	mux                     *http.ServeMux
	accessKey               string // 可选全局服务器访问密钥（ANSHOT_SERVER_ACCESS_KEY）
	androidAPKURL           string // Android APK 下载地址（默认 GitHub Releases，可用 ANSHOT_ANDROID_APK_URL 覆盖）
	startedAt               time.Time
	staticAssets            map[string]cachedWebAsset
	shortcutMu              sync.RWMutex
	shortcutLatest          map[string]shortcutSnapshot
	shortcutLatestTotalSize int64
	shortcutLastSynced      map[string]shortcutFingerprint
	shortcutLastPushed      map[string]shortcutLastPush
}

func NewSyncServer(store *SyncStore, accessKey string) *SyncServer {
	srv := &SyncServer{
		store:              store,
		hub:                NewSyncHub(),
		mux:                http.NewServeMux(),
		accessKey:          strings.TrimSpace(accessKey),
		androidAPKURL:      envOrDefault("ANSHOT_ANDROID_APK_URL", defaultAndroidAPKURL),
		startedAt:          time.Now(),
		staticAssets:       preloadEmbeddedWebAssets(),
		shortcutLatest:     make(map[string]shortcutSnapshot),
		shortcutLastSynced: make(map[string]shortcutFingerprint),
		shortcutLastPushed: make(map[string]shortcutLastPush),
	}
	srv.registerRoutes()
	return srv
}

func preloadEmbeddedWebAssets() map[string]cachedWebAsset {
	assets := make(map[string]cachedWebAsset, 8)
	sub, err := fs.Sub(webFS, "web")
	if err != nil {
		return assets
	}
	_ = fs.WalkDir(sub, ".", func(rel string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil || d.IsDir() {
			return nil
		}
		data, err := fs.ReadFile(sub, rel)
		if err != nil {
			return nil
		}
		ext := strings.ToLower(path.Ext(rel))
		entry := cachedWebAsset{
			raw:          data,
			cacheControl: "public, max-age=300",
		}
		compressible := false
		switch ext {
		case ".html":
			entry.contentType = "text/html; charset=utf-8"
			compressible = true
		case ".js":
			entry.contentType = "application/javascript; charset=utf-8"
			compressible = true
		case ".svg":
			entry.contentType = "image/svg+xml"
			compressible = true
		case ".css":
			entry.contentType = "text/css; charset=utf-8"
			compressible = true
		case ".shortcut":
			entry.contentType = "application/x-apple-shortcut"
			entry.contentDisposition = `attachment; filename="` + path.Base(rel) + `"`
			entry.cacheControl = "no-store"
		default:
			entry.contentType = "application/octet-stream"
		}
		sum := sha256.Sum256(data)
		entry.etag = `"` + hex.EncodeToString(sum[:8]) + `"`
		if compressible && len(data) >= 512 {
			var gzBuf bytes.Buffer
			if zw, err := gzip.NewWriterLevel(&gzBuf, gzip.BestCompression); err == nil {
				_, _ = zw.Write(data)
				if zw.Close() == nil && gzBuf.Len() < len(data) {
					entry.gzipped = gzBuf.Bytes()
				}
			}
		}
		assets[rel] = entry
		return nil
	})
	return assets
}

func (s *SyncServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// 轻量 CORS 头，支持局域网与反向代理自部署 PWA。
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
	w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, X-Sync-Room, X-Device-Id, X-Device-Name, X-Platform, X-Access-Key")
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	s.mux.ServeHTTP(w, r)
}

func (s *SyncServer) registerRoutes() {
	s.mux.HandleFunc("/healthz", s.handleHealth)
	s.mux.HandleFunc("/ws", s.handleWebSocket)
	s.mux.HandleFunc("/api/v1/items", s.handleItems)
	s.mux.HandleFunc("/api/v1/items/", s.handleItemDelete)
	s.mux.HandleFunc("/api/v1/blobs/", s.handleBlob)
	s.mux.HandleFunc("/api/v1/shortcuts/profile", s.handleShortcutProfile)
	s.mux.HandleFunc("/api/v1/shortcuts/sync", s.handleShortcutSmartSync)
	s.mux.HandleFunc("/api/v1/shortcuts/push", s.handleShortcutPush)
	s.mux.HandleFunc("/api/v1/shortcuts/latest", s.handleShortcutLatest)

	// 智能配对与安装引导页：/pair 与 / 统一服务 pair.html，/m 兼容跳转，/shortcuts/ 下发官方预签名快捷指令
	sub, err := fs.Sub(webFS, "web")
	if err == nil {
		s.mux.HandleFunc("/m", func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, "/pair", http.StatusFound)
		})
		s.mux.HandleFunc("/m/", func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, "/pair", http.StatusFound)
		})
		s.mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
			s.serveEmbeddedWebAsset(sub, w, r)
		})
	}
}

func (s *SyncServer) checkAccessKey(r *http.Request) bool {
	if s.accessKey == "" {
		return true
	}
	got := strings.TrimSpace(r.Header.Get("X-Access-Key"))
	if got == "" {
		got = strings.TrimSpace(r.URL.Query().Get("accessKey"))
	}
	return subtle.ConstantTimeCompare([]byte(got), []byte(s.accessKey)) == 1
}

func extractRoomAndToken(r *http.Request) (string, string) {
	room := strings.TrimSpace(r.Header.Get("X-Sync-Room"))
	if room == "" {
		room = strings.TrimSpace(r.URL.Query().Get("room"))
	}
	token := ""
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if strings.HasPrefix(strings.ToLower(auth), "bearer ") {
		token = strings.TrimSpace(auth[7:])
	}
	if token == "" {
		token = strings.TrimSpace(r.URL.Query().Get("token"))
	}
	return room, token
}

func isValidDiscoveryNonce(nonce string) bool {
	if len(nonce) < 8 || len(nonce) > 64 {
		return false
	}
	for i := 0; i < len(nonce); i++ {
		c := nonce[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_') {
			return false
		}
	}
	return true
}

func computeDiscoveryProof(roomID, authToken, nonce string) string {
	mac := hmac.New(sha256.New, []byte(authToken))
	mac.Write([]byte("anshot-discover:" + roomID + ":" + nonce))
	return hex.EncodeToString(mac.Sum(nil))
}

func (s *SyncServer) handleHealth(w http.ResponseWriter, r *http.Request) {
	resp := map[string]any{
		"ok":       true,
		"service":  "anshot-sync-server",
		"version":  "1.0.0",
		"uptimeMs": time.Since(s.startedAt).Milliseconds(),
	}
	if queryRoom := strings.TrimSpace(r.URL.Query().Get("room")); queryRoom != "" {
		tok, exists := s.store.LookupRoomAuthToken(queryRoom)
		active := exists || s.hub.PeerCount(queryRoom) > 0
		resp["roomActive"] = active
		if nonce := strings.TrimSpace(r.URL.Query().Get("nonce")); exists && isValidDiscoveryNonce(nonce) {
			resp["roomProof"] = computeDiscoveryProof(queryRoom, tok, nonce)
		}
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *SyncServer) handleWebSocket(w http.ResponseWriter, r *http.Request) {
	if !s.checkAccessKey(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	roomID, authToken := extractRoomAndToken(r)
	if err := s.store.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	sinceSeq, _ := strconv.ParseInt(r.URL.Query().Get("since"), 10, 64)
	deviceID := strings.TrimSpace(r.URL.Query().Get("deviceId"))
	if deviceID == "" {
		deviceID = randomHex(8)
	}
	deviceName := strings.TrimSpace(r.URL.Query().Get("deviceName"))
	if deviceName == "" {
		deviceName = "Device"
	}
	platform := strings.TrimSpace(r.URL.Query().Get("platform"))
	if platform == "" {
		platform = "web"
	}

	conn, err := upgradeWebSocket(w, r, 2*1024*1024)
	if err != nil {
		http.Error(w, "websocket upgrade failed", http.StatusBadRequest)
		return
	}

	client := &wsClient{
		roomID:     roomID,
		deviceID:   deviceID,
		deviceName: deviceName,
		platform:   platform,
		conn:       conn,
		sendCh:     make(chan []byte, 64),
		stopCh:     make(chan struct{}),
	}

	// 先准备并入队 hello 首帧（此时尚未注册进 hub 且写协程未启动，100% 保证首帧为 hello 且绝不阻塞死锁）。
	items, latestSeq, _ := s.store.ListSince(roomID, authToken, sinceSeq, 100)
	initialPeers := s.hub.PeerCount(roomID) + 1
	helloLanInfos := s.hub.PeerLanInfos(roomID, client)
	welcomeBytes, _ := json.Marshal(wsOutboundMessage{
		Type:             "hello",
		Seq:              latestSeq,
		Peers:            initialPeers,
		Items:            items,
		PeerLanEndpoints: &helloLanInfos,
		Ts:               time.Now().UnixMilli(),
	})
	client.sendCh <- welcomeBytes

	s.hub.Register(client)
	// 单 goroutine 负责顺序写帧 + 定时保活 Ping，严格控制 goroutine 数量与内存。
	// 45s 服务端心跳远低于 90s ReadDeadline，相比 25s 减少近半移动端射频唤醒。
	done := make(chan struct{})
	go func() {
		defer close(done)
		ticker := time.NewTicker(45 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-client.stopCh:
				return
			case msg := <-client.sendCh:
				if err := conn.WriteText(msg); err != nil {
					_ = conn.Close()
					return
				}
			case <-ticker.C:
				if err := conn.WriteControl(wsOpPing, []byte("hb")); err != nil {
					_ = conn.Close()
					return
				}
			}
		}
	}()

	defer func() {
		_ = s.hub.Unregister(client)
		close(client.stopCh)
		_ = conn.Close()
		<-done
		s.broadcastPresence(roomID, nil)
	}()

	// 新连入客户端首帧 hello 已包含最新 peers 与 peerLanEndpoints，广播 presence 时排除其自身消除冗余双发。
	s.broadcastPresence(roomID, client)

	for {
		_ = conn.SetReadDeadline(time.Now().Add(90 * time.Second))
		op, raw, err := conn.ReadMessage()
		if err != nil {
			break
		}
		if op != wsOpText {
			continue
		}
		var in wsInboundMessage
		if err := json.Unmarshal(raw, &in); err != nil {
			continue
		}
		switch in.Type {
		case "ping":
			pongBytes, _ := json.Marshal(wsOutboundMessage{
				Type:  "pong",
				Peers: s.hub.PeerCount(roomID),
				Ts:    in.Ts,
			})
			select {
			case client.sendCh <- pongBytes:
			default:
			}
		case "sync":
			sinceItems, curSeq, err := s.store.ListSince(roomID, authToken, in.Since, 100)
			if err == nil {
				respBytes, _ := json.Marshal(wsOutboundMessage{
					Type:  "snapshot",
					Seq:   curSeq,
					Peers: s.hub.PeerCount(roomID),
					Items: sinceItems,
				})
				select {
				case client.sendCh <- respBytes:
				default:
				}
			}
		case "manifest":
			toClient, missingIDs, curSeq, err := s.store.Reconcile(roomID, authToken, in.Manifest, s.store.maxItemsPerRoom)
			if err == nil {
				respBytes, _ := json.Marshal(wsOutboundMessage{
					Type:       "reconcile",
					Seq:        curSeq,
					Peers:      s.hub.PeerCount(roomID),
					Items:      toClient,
					MissingIDs: missingIDs,
					Ts:         time.Now().UnixMilli(),
				})
				select {
				case client.sendCh <- respBytes:
				default:
				}
			}
		case "announce":
			sanitized := sanitizePrivateLanEndpoints(in.LanEndpoints)
			if s.hub.SetLanEndpoints(client, sanitized) {
				s.broadcastPresence(roomID, nil)
			}
		case "push":
			createdAt := in.CreatedAt
			if createdAt <= 0 {
				createdAt = time.Now().UnixMilli()
			}
			env := SyncEnvelope{
				ID:               in.ID,
				OriginDeviceID:   firstNonEmpty(in.OriginDeviceID, client.deviceID),
				OriginDeviceName: firstNonEmpty(in.OriginDeviceName, client.deviceName),
				Platform:         firstNonEmpty(in.Platform, client.platform),
				Op:               firstNonEmpty(in.Op, "upsert"),
				Encrypted:        in.Encrypted == nil || *in.Encrypted,
				Payload:          in.Payload,
				BlobID:           in.BlobID,
				BlobSize:         in.BlobSize,
				ContentType:      in.ContentType,
				CreatedAt:        createdAt,
			}
			if in.Item != nil {
				env = *in.Item
				if env.OriginDeviceID == "" {
					env.OriginDeviceID = client.deviceID
				}
				if env.OriginDeviceName == "" {
					env.OriginDeviceName = client.deviceName
				}
				if env.Platform == "" {
					env.Platform = client.platform
				}
			}
			if env.ID == "" {
				env.ID = randomUUID()
			}
			saved, changed, err := s.store.AppendEnvelope(roomID, authToken, env)
			if err != nil {
				continue
			}
			// 立即给发送方 ACK，仅当状态真实变化时才广播给同房间其余在线设备（防止过期/重放触发广播风暴）。
			ackBytes, _ := json.Marshal(wsOutboundMessage{
				Type: "ack",
				Seq:  saved.Seq,
				Item: &saved,
			})
			select {
			case client.sendCh <- ackBytes:
			default:
			}
			if changed {
				eventBytes, _ := json.Marshal(wsOutboundMessage{
					Type:  "event",
					Seq:   saved.Seq,
					Peers: s.hub.PeerCount(roomID),
					Item:  &saved,
				})
				s.hub.Broadcast(roomID, client, eventBytes)
			}
		}
	}
}

func (s *SyncServer) broadcastPresence(roomID string, exclude *wsClient) {
	nowMs := time.Now().UnixMilli()
	peers, targets := s.hub.PresenceSnapshot(roomID, exclude)
	for _, entry := range targets {
		infos := entry.peerInfos
		if infos == nil {
			infos = []PeerLanInfo{}
		}
		msg, _ := json.Marshal(wsOutboundMessage{
			Type:             "presence",
			Peers:            peers,
			PeerLanEndpoints: &infos,
			Ts:               nowMs,
		})
		select {
		case <-entry.client.stopCh:
		case entry.client.sendCh <- msg:
		default:
			_ = entry.client.conn.Close()
		}
	}
}

func (s *SyncServer) handleItems(w http.ResponseWriter, r *http.Request) {
	if !s.checkAccessKey(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	roomID, authToken := extractRoomAndToken(r)
	switch r.Method {
	case http.MethodGet:
		sinceSeq, _ := strconv.ParseInt(r.URL.Query().Get("since"), 10, 64)
		limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
		items, latestSeq, err := s.store.ListSince(roomID, authToken, sinceSeq, limit)
		if err != nil {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"seq":   latestSeq,
			"peers": s.hub.PeerCount(roomID),
			"items": items,
		})
	case http.MethodPost:
		var env SyncEnvelope
		if err := json.NewDecoder(io.LimitReader(r.Body, 2*1024*1024)).Decode(&env); err != nil {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		if env.ID == "" {
			env.ID = randomUUID()
		}
		saved, changed, err := s.store.AppendEnvelope(roomID, authToken, env)
		if err != nil {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		if changed {
			s.broadcastEvent(roomID, saved)
		}
		writeJSON(w, http.StatusOK, saved)
	default:
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func (s *SyncServer) handleItemDelete(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodDelete {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !s.checkAccessKey(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	roomID, authToken := extractRoomAndToken(r)
	itemID := strings.TrimPrefix(r.URL.Path, "/api/v1/items/")
	if itemID == "" {
		http.Error(w, "missing id", http.StatusBadRequest)
		return
	}
	saved, changed, err := s.store.AppendEnvelope(roomID, authToken, SyncEnvelope{
		ID:               itemID,
		OriginDeviceID:   r.Header.Get("X-Device-Id"),
		OriginDeviceName: r.Header.Get("X-Device-Name"),
		Platform:         firstNonEmpty(r.Header.Get("X-Platform"), "web"),
		Op:               "delete",
		Encrypted:        true,
	})
	if err != nil {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if changed {
		s.broadcastEvent(roomID, saved)
	}
	writeJSON(w, http.StatusOK, saved)
}

func (s *SyncServer) handleBlob(w http.ResponseWriter, r *http.Request) {
	if !s.checkAccessKey(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	roomID, authToken := extractRoomAndToken(r)
	blobID := strings.TrimPrefix(r.URL.Path, "/api/v1/blobs/")
	switch r.Method {
	case http.MethodPut, http.MethodPost:
		n, err := s.store.SaveBlob(roomID, authToken, blobID, r.Body)
		if err != nil {
			status := http.StatusBadRequest
			if strings.Contains(err.Error(), "unauthorized") {
				status = http.StatusUnauthorized
			}
			http.Error(w, err.Error(), status)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"blobId": blobID, "size": n})
	case http.MethodGet:
		f, info, err := s.store.OpenBlob(roomID, authToken, blobID)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				http.Error(w, "not found", http.StatusNotFound)
				return
			}
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		defer f.Close()
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("Content-Length", strconv.FormatInt(info.Size(), 10))
		w.Header().Set("Cache-Control", "private, max-age=86400")
		_, _ = io.Copy(w, f)
	default:
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

// handleShortcutProfile 返回快捷指令与配对引导页所需的服务端能力配置与客户端下载地址。
func (s *SyncServer) handleShortcutProfile(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"mode":               "selfHosted",
		"dynamicShortcuts":   false,
		"androidApkUrl":      s.androidAPKURL,
		"androidReleasesUrl": defaultAndroidReleasesURL,
	})
}

func (s *SyncServer) serveEmbeddedWebAsset(_ fs.FS, w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	rel := strings.TrimPrefix(path.Clean("/"+r.URL.Path), "/")
	if rel == "" || rel == "pair" {
		rel = "pair.html"
	}
	asset, ok := s.staticAssets[rel]
	if !ok {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", asset.contentType)
	if asset.contentDisposition != "" {
		w.Header().Set("Content-Disposition", asset.contentDisposition)
	}
	if asset.cacheControl != "" {
		w.Header().Set("Cache-Control", asset.cacheControl)
	}
	if asset.etag != "" && asset.cacheControl != "no-store" {
		w.Header().Set("ETag", asset.etag)
		if inm := strings.TrimSpace(r.Header.Get("If-None-Match")); inm == asset.etag {
			w.WriteHeader(http.StatusNotModified)
			return
		}
	}
	body := asset.raw
	if len(asset.gzipped) > 0 && strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
		w.Header().Set("Content-Encoding", "gzip")
		w.Header().Set("Vary", "Accept-Encoding")
		body = asset.gzipped
	}
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodHead {
		return
	}
	_, _ = w.Write(body)
}

func sniffImageContentType(data []byte) string {
	if len(data) < 12 {
		return ""
	}
	if data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47 &&
		data[4] == 0x0D && data[5] == 0x0A && data[6] == 0x1A && data[7] == 0x0A {
		return "image/png"
	}
	if data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return "image/jpeg"
	}
	if data[0] == 0x47 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x38 {
		return "image/gif"
	}
	if data[0] == 0x52 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x46 &&
		data[8] == 0x57 && data[9] == 0x45 && data[10] == 0x42 && data[11] == 0x50 {
		return "image/webp"
	}
	return ""
}

func computeShortcutFingerprint(contentType string, data []byte) shortcutFingerprint {
	lower := strings.ToLower(strings.TrimSpace(contentType))
	isImg := strings.HasPrefix(lower, "image/") || sniffImageContentType(data) != ""
	if isImg {
		sum := sha256.Sum256(data)
		fp := shortcutFingerprint{
			IsImage: true,
			SHA256:  hex.EncodeToString(sum[:]),
		}
		if img, _, err := image.Decode(bytes.NewReader(data)); err == nil {
			b := img.Bounds()
			w, h := b.Dx(), b.Dy()
			if w > 0 && h > 0 {
				var gray [64]int
				total := 0
				for gy := 0; gy < 8; gy++ {
					sy := b.Min.Y + (gy*2+1)*h/16
					if sy >= b.Max.Y {
						sy = b.Max.Y - 1
					}
					for gx := 0; gx < 8; gx++ {
						sx := b.Min.X + (gx*2+1)*w/16
						if sx >= b.Max.X {
							sx = b.Max.X - 1
						}
						r, g, bl, _ := img.At(sx, sy).RGBA()
						lum := int((299*(r>>8) + 587*(g>>8) + 114*(bl>>8)) / 1000)
						gray[gy*8+gx] = lum
						total += lum
					}
				}
				mean := total / 64
				var ahash uint64
				for i, v := range gray {
					if v >= mean {
						ahash |= 1 << uint(i)
					}
				}
				fp.HasAHash = true
				fp.ImageAHash = ahash
				fp.ImageWidth = w
				fp.ImageHeight = h
			}
		}
		return fp
	}
	normalized := strings.TrimSpace(strings.ReplaceAll(string(data), "\r\n", "\n"))
	sum := sha256.Sum256([]byte(normalized))
	return shortcutFingerprint{
		IsImage: false,
		SHA256:  hex.EncodeToString(sum[:]),
	}
}

func (s *SyncServer) setShortcutLatestSnapshot(
	roomID, contentType string,
	data []byte,
	precomputedFP *shortcutFingerprint,
	owned bool,
) shortcutFingerprint {
	buf := data
	if !owned {
		buf = make([]byte, len(data))
		copy(buf, data)
	}
	var fp shortcutFingerprint
	if precomputedFP != nil {
		fp = *precomputedFP
	} else {
		fp = computeShortcutFingerprint(contentType, buf)
	}
	nowMs := time.Now().UnixMilli()
	s.shortcutMu.Lock()
	if prev, exists := s.shortcutLatest[roomID]; exists {
		s.shortcutLatestTotalSize -= int64(len(prev.Data))
	}
	s.shortcutLatest[roomID] = shortcutSnapshot{
		ContentType: contentType,
		Data:        buf,
		UpdatedAt:   nowMs,
		Fingerprint: fp,
	}
	s.shortcutLatestTotalSize += int64(len(buf))
	s.pruneShortcutCachesLocked(nowMs, roomID)
	s.shortcutMu.Unlock()
	return fp
}

func (s *SyncServer) pruneShortcutCachesLocked(nowMs int64, keepRoomID string) {
	// 1. 清理过期快照（默认 30 分钟 TTL）
	for id, snap := range s.shortcutLatest {
		if id == keepRoomID {
			continue
		}
		if nowMs-snap.UpdatedAt > shortcutSnapshotTTLMs {
			s.shortcutLatestTotalSize -= int64(len(snap.Data))
			delete(s.shortcutLatest, id)
			delete(s.shortcutLastSynced, id)
			delete(s.shortcutLastPushed, id)
		}
	}
	// 2. 按最旧 UpdatedAt 执行 LRU 淘汰，确保全服内存热槽永不突破房间数与 64 MiB 硬上限
	for len(s.shortcutLatest) > maxShortcutCacheRooms ||
		(s.shortcutLatestTotalSize > maxShortcutCacheTotalBytes && len(s.shortcutLatest) > 1) {
		var oldestID string
		var oldestTs int64 = math.MaxInt64
		for id, snap := range s.shortcutLatest {
			if id == keepRoomID {
				continue
			}
			if snap.UpdatedAt < oldestTs {
				oldestTs = snap.UpdatedAt
				oldestID = id
			}
		}
		if oldestID == "" {
			break
		}
		s.shortcutLatestTotalSize -= int64(len(s.shortcutLatest[oldestID].Data))
		delete(s.shortcutLatest, oldestID)
		delete(s.shortcutLastSynced, oldestID)
		delete(s.shortcutLastPushed, oldestID)
	}
	if s.shortcutLatestTotalSize < 0 {
		s.shortcutLatestTotalSize = 0
	}
}

func (s *SyncServer) setShortcutLastSynced(roomID string, fp shortcutFingerprint) {
	s.shortcutMu.Lock()
	s.shortcutLastSynced[roomID] = fp
	s.shortcutMu.Unlock()
}

func (s *SyncServer) resolveLatestShortcutSnapshot(roomID, authToken string) (*shortcutSnapshot, error) {
	s.shortcutMu.RLock()
	snap, ok := s.shortcutLatest[roomID]
	s.shortcutMu.RUnlock()
	if ok && len(snap.Data) > 0 {
		return &snap, nil
	}
	env, err := s.store.LatestShortcutText(roomID, authToken)
	if err != nil {
		return nil, err
	}
	if env == nil {
		return nil, nil
	}
	var payload struct {
		TextContent string `json:"textContent"`
	}
	if json.Unmarshal([]byte(env.Payload), &payload) == nil && payload.TextContent != "" {
		raw := []byte(payload.TextContent)
		return &shortcutSnapshot{
			ContentType: "text/plain; charset=utf-8",
			Data:        raw,
			UpdatedAt:   env.CreatedAt,
			Fingerprint: computeShortcutFingerprint("text/plain; charset=utf-8", raw),
		}, nil
	}
	return nil, nil
}

type parsedShortcutInbound struct {
	ContentType string
	Data        []byte
	Text        string
	IsImage     bool
	DeviceName  string
	Platform    string
	Fingerprint shortcutFingerprint
}

func (s *SyncServer) parseShortcutInbound(r *http.Request) (*parsedShortcutInbound, int, string) {
	deviceName := firstNonEmpty(r.Header.Get("X-Device-Name"), r.URL.Query().Get("device"), "iPhone")
	platform := firstNonEmpty(r.Header.Get("X-Platform"), r.URL.Query().Get("platform"), "ios")
	rawContentType := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))

	limit := s.store.maxBlobBytes
	if limit <= 0 {
		limit = 15 * 1024 * 1024
	}
	bodyBytes, err := io.ReadAll(io.LimitReader(r.Body, limit+1))
	if err != nil {
		return nil, http.StatusBadRequest, "read failed"
	}
	if int64(len(bodyBytes)) > limit {
		return nil, http.StatusRequestEntityTooLarge, "payload too large"
	}
	if len(bodyBytes) == 0 {
		return nil, 0, ""
	}

	imageMime := ""
	if strings.HasPrefix(rawContentType, "image/") {
		imageMime = strings.Split(rawContentType, ";")[0]
	} else {
		imageMime = sniffImageContentType(bodyBytes)
	}
	if imageMime != "" {
		return &parsedShortcutInbound{
			ContentType: imageMime,
			Data:        bodyBytes,
			IsImage:     true,
			DeviceName:  deviceName,
			Platform:    platform,
			Fingerprint: computeShortcutFingerprint(imageMime, bodyBytes),
		}, 0, ""
	}

	text := strings.TrimSpace(string(bodyBytes))
	if strings.Contains(rawContentType, "application/json") {
		var parsed struct {
			Text       *string `json:"text"`
			DeviceName string  `json:"deviceName"`
			Platform   string  `json:"platform"`
		}
		if json.Unmarshal(bodyBytes, &parsed) == nil && parsed.Text != nil {
			// 明确含 text 键时（含 {"text":""} 空剪贴板）必须覆盖原始 JSON，避免误推送 JSON 原文
			text = strings.TrimSpace(*parsed.Text)
			if parsed.DeviceName != "" {
				deviceName = parsed.DeviceName
			}
			if parsed.Platform != "" {
				platform = parsed.Platform
			}
		}
	}
	if text == "" {
		return nil, 0, ""
	}
	textBytes := []byte(text)
	return &parsedShortcutInbound{
		ContentType: "text/plain; charset=utf-8",
		Data:        textBytes,
		Text:        text,
		IsImage:     false,
		DeviceName:  deviceName,
		Platform:    platform,
		Fingerprint: computeShortcutFingerprint("text/plain; charset=utf-8", textBytes),
	}, 0, ""
}

func (s *SyncServer) persistShortcutInbound(roomID, authToken string, item *parsedShortcutInbound) (SyncEnvelope, error) {
	if item.IsImage {
		blobID := "sc-" + randomHex(12)
		size, err := s.store.SaveBlob(roomID, authToken, blobID, bytes.NewReader(item.Data))
		if err != nil {
			return SyncEnvelope{}, err
		}
		s.setShortcutLatestSnapshot(roomID, item.ContentType, item.Data, &item.Fingerprint, true)
		payloadObj, _ := json.Marshal(map[string]any{
			"kind":          "image",
			"title":         item.DeviceName + " 图片",
			"sourceAppName": item.DeviceName,
			"imageMime":     item.ContentType,
			"blobId":        blobID,
			"createdAtMs":   time.Now().UnixMilli(),
		})
		saved, changed, err := s.store.AppendEnvelope(roomID, authToken, SyncEnvelope{
			ID:               randomUUID(),
			OriginDeviceID:   "shortcut-" + item.Platform,
			OriginDeviceName: item.DeviceName,
			Platform:         item.Platform,
			Op:               "upsert",
			Encrypted:        false,
			Payload:          string(payloadObj),
			BlobID:           blobID,
			BlobSize:         size,
			ContentType:      item.ContentType,
		})
		if err != nil {
			return SyncEnvelope{}, err
		}
		s.recordShortcutLastPushed(roomID, item.Fingerprint, saved)
		if changed {
			s.broadcastEvent(roomID, saved)
		}
		return saved, nil
	}

	s.setShortcutLatestSnapshot(roomID, "text/plain; charset=utf-8", item.Data, &item.Fingerprint, true)
	payloadObj, _ := json.Marshal(map[string]any{
		"kind":          "text",
		"title":         truncateTitle(item.Text, 80),
		"textContent":   item.Text,
		"sourceAppName": item.DeviceName,
		"createdAtMs":   time.Now().UnixMilli(),
	})
	saved, changed, err := s.store.AppendEnvelope(roomID, authToken, SyncEnvelope{
		ID:               randomUUID(),
		OriginDeviceID:   "shortcut-" + item.Platform,
		OriginDeviceName: item.DeviceName,
		Platform:         item.Platform,
		Op:               "upsert",
		Encrypted:        false,
		Payload:          string(payloadObj),
	})
	if err != nil {
		return SyncEnvelope{}, err
	}
	s.recordShortcutLastPushed(roomID, item.Fingerprint, saved)
	if changed {
		s.broadcastEvent(roomID, saved)
	}
	return saved, nil
}

func (s *SyncServer) recordShortcutLastPushed(roomID string, fp shortcutFingerprint, env SyncEnvelope) {
	s.shortcutMu.Lock()
	s.shortcutLastPushed[roomID] = shortcutLastPush{
		Fingerprint: fp,
		Envelope:    env,
		UpdatedAt:   time.Now().UnixMilli(),
	}
	s.shortcutMu.Unlock()
}

// handleShortcutSmartSync 单指令智能双向同步接口：自动判断推送手机新剪贴板到 Mac，或拉取 Mac 最新内容回手机。
func (s *SyncServer) handleShortcutSmartSync(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !s.checkAccessKey(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	roomID, authToken := extractRoomAndToken(r)
	if err := s.store.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	clientItem, errStatus, errMsg := s.parseShortcutInbound(r)
	if errStatus != 0 {
		http.Error(w, errMsg, errStatus)
		return
	}

	serverLatest, err := s.resolveLatestShortcutSnapshot(roomID, authToken)
	if err != nil {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	s.shortcutMu.RLock()
	lastSynced, hasLastSynced := s.shortcutLastSynced[roomID]
	s.shortcutMu.RUnlock()

	protocolV2 := strings.TrimSpace(r.URL.Query().Get("v")) == "2"

	sendSentinel := func(action string) {
		body := shortcutSyncedSentinel
		if protocolV2 {
			if action == "pushed" {
				body = shortcutPushedSentinel
			} else {
				body = shortcutNoopSentinel
			}
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-AnShot-Action", action)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(body))
	}

	sendPulled := func(snap *shortcutSnapshot) {
		s.setShortcutLastSynced(roomID, snap.Fingerprint)
		w.Header().Set("Content-Type", snap.ContentType)
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-AnShot-Action", "pulled")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(snap.Data)
	}

	pushClient := func(item *parsedShortcutInbound) {
		if _, err := s.persistShortcutInbound(roomID, authToken, item); err != nil {
			http.Error(w, "failed to save", http.StatusInternalServerError)
			return
		}
		s.setShortcutLastSynced(roomID, item.Fingerprint)
		sendSentinel("pushed")
	}

	forcePush := strings.EqualFold(strings.TrimSpace(r.URL.Query().Get("force")), "push")
	if forcePush && clientItem != nil {
		if serverLatest != nil && clientItem.Fingerprint.matches(serverLatest.Fingerprint) {
			s.setShortcutLastSynced(roomID, clientItem.Fingerprint)
			sendSentinel("noop")
			return
		}
		pushClient(clientItem)
		return
	}

	if clientItem == nil {
		if serverLatest != nil {
			sendPulled(serverLatest)
		} else {
			sendSentinel("noop")
		}
		return
	}

	if serverLatest == nil {
		pushClient(clientItem)
		return
	}

	if clientItem.Fingerprint.matches(serverLatest.Fingerprint) {
		s.setShortcutLastSynced(roomID, serverLatest.Fingerprint)
		sendSentinel("noop")
		return
	}

	if hasLastSynced && clientItem.Fingerprint.matches(lastSynced) {
		sendPulled(serverLatest)
		return
	}

	nowMs := time.Now().UnixMilli()
	if !hasLastSynced && serverLatest.UpdatedAt > 0 && (nowMs-serverLatest.UpdatedAt) <= shortcutColdPullWindowMs {
		sendPulled(serverLatest)
		return
	}

	pushClient(clientItem)
}

// 支持 text/plain、application/json({"text":...}) 或直接上传 image/png、image/jpeg（含魔数嗅探）二进制。
func (s *SyncServer) handleShortcutPush(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !s.checkAccessKey(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	roomID, authToken := extractRoomAndToken(r)
	if err := s.store.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	parsed, errStatus, errMsg := s.parseShortcutInbound(r)
	if errStatus != 0 {
		http.Error(w, errMsg, errStatus)
		return
	}
	if parsed == nil {
		http.Error(w, "empty text", http.StatusBadRequest)
		return
	}
	// 短时重复推送去重：同一房间 30 秒内收到完全相同内容（含图片感知指纹）直接复用上次信封，避免连点/重试产生双份。
	s.shortcutMu.RLock()
	lastPush, hasLastPush := s.shortcutLastPushed[roomID]
	s.shortcutMu.RUnlock()
	if hasLastPush && (time.Now().UnixMilli()-lastPush.UpdatedAt) <= 30_000 && parsed.Fingerprint.matches(lastPush.Fingerprint) {
		s.setShortcutLastSynced(roomID, parsed.Fingerprint)
		writeJSON(w, http.StatusOK, lastPush.Envelope)
		return
	}
	saved, err := s.persistShortcutInbound(roomID, authToken, parsed)
	if err != nil {
		http.Error(w, "failed to save", http.StatusInternalServerError)
		return
	}
	s.setShortcutLastSynced(roomID, parsed.Fingerprint)
	writeJSON(w, http.StatusOK, saved)
}

func (s *SyncServer) handleShortcutLatest(w http.ResponseWriter, r *http.Request) {
	if !s.checkAccessKey(r) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	roomID, authToken := extractRoomAndToken(r)
	if err := s.store.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	switch r.Method {
	case http.MethodPut, http.MethodPost:
		// Mac 端更新快捷指令纯内存最新快照（不落盘，仅保留最新 1 条，供 iOS 快捷指令外网秒拉）
		limit := s.store.maxBlobBytes
		if limit <= 0 {
			limit = 15 * 1024 * 1024
		}
		data, err := io.ReadAll(io.LimitReader(r.Body, limit+1))
		if err != nil {
			http.Error(w, "read failed", http.StatusBadRequest)
			return
		}
		if len(data) == 0 {
			http.Error(w, "empty body", http.StatusBadRequest)
			return
		}
		if int64(len(data)) > limit {
			http.Error(w, "payload too large", http.StatusRequestEntityTooLarge)
			return
		}
		ct := sanitizeShortcutLatestContentType(r.Header.Get("Content-Type"), data)
		s.setShortcutLatestSnapshot(roomID, ct, data, nil, true)
		w.WriteHeader(http.StatusNoContent)
		return

	case http.MethodGet:
		w.Header().Set("X-Content-Type-Options", "nosniff")
		s.shortcutMu.RLock()
		snap, ok := s.shortcutLatest[roomID]
		s.shortcutMu.RUnlock()
		if ok && len(snap.Data) > 0 {
			w.Header().Set("Content-Type", sanitizeShortcutLatestContentType(snap.ContentType, snap.Data))
			w.Header().Set("Cache-Control", "no-store")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(snap.Data)
			return
		}

		env, err := s.store.LatestShortcutText(roomID, authToken)
		if err != nil {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		if env == nil {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		var payload struct {
			TextContent string `json:"textContent"`
		}
		if json.Unmarshal([]byte(env.Payload), &payload) == nil && payload.TextContent != "" {
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			_, _ = w.Write([]byte(payload.TextContent))
			return
		}
		writeJSON(w, http.StatusOK, env)

	default:
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func sanitizeShortcutLatestContentType(raw string, data []byte) string {
	base := strings.ToLower(strings.TrimSpace(strings.SplitN(raw, ";", 2)[0]))
	switch base {
	case "image/png", "image/jpeg", "image/gif", "image/webp":
		return base
	case "text/plain":
		return "text/plain; charset=utf-8"
	default:
		if sniffed := sniffImageContentType(data); sniffed != "" {
			return sniffed
		}
		return "text/plain; charset=utf-8"
	}
}

func (s *SyncServer) broadcastEvent(roomID string, saved SyncEnvelope) {
	eventBytes, _ := json.Marshal(wsOutboundMessage{
		Type:  "event",
		Seq:   saved.Seq,
		Peers: s.hub.PeerCount(roomID),
		Item:  &saved,
	})
	s.hub.Broadcast(roomID, nil, eventBytes)
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if trimmed := strings.TrimSpace(v); trimmed != "" {
			return trimmed
		}
	}
	return ""
}

func truncateTitle(text string, limit int) string {
	runes := []rune(strings.Join(strings.Fields(text), " "))
	if len(runes) <= limit {
		return string(runes)
	}
	return string(runes[:limit]) + "…"
}

func randomHex(byteLen int) string {
	b := make([]byte, byteLen)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func randomUUID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	h := hex.EncodeToString(b[:])
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32]
}

func envOrDefault(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func envIntOrDefault(key string, fallback int) int {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			return n
		}
	}
	return fallback
}

func main() {
	addr := flag.String("addr", envOrDefault("ANSHOT_SYNC_ADDR", ":8787"), "监听地址（如 :8787 或 0.0.0.0:8787）")
	dataDir := flag.String("data", envOrDefault("ANSHOT_SYNC_DATA", "./data"), "数据持久化目录")
	maxItems := flag.Int("max-items", envIntOrDefault("ANSHOT_SYNC_MAX_ITEMS", 300), "单房间最大保留条数")
	maxBlobMB := flag.Int("max-blob-mb", envIntOrDefault("ANSHOT_SYNC_MAX_BLOB_MB", 15), "单个加密图片 Blob 上限（MB）")
	maxRoomMB := flag.Int("max-room-mb", envIntOrDefault("ANSHOT_SYNC_MAX_ROOM_MB", 512), "单房间总存储上限（MB）")
	accessKey := flag.String("access-key", envOrDefault("ANSHOT_SERVER_ACCESS_KEY", ""), "可选全局服务器访问密钥")
	flag.Parse()

	store, err := NewSyncStore(*dataDir, *maxItems, int64(*maxBlobMB)*1024*1024, int64(*maxRoomMB)*1024*1024)
	if err != nil {
		log.Fatalf("初始化存储失败: %v", err)
	}

	syncSrv := NewSyncServer(store, *accessKey)
	httpServer := &http.Server{
		Addr:              *addr,
		Handler:           syncSrv,
		ReadHeaderTimeout: 10 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go func() {
		log.Printf("anShot 多端同步服务端已启动：%s（数据目录：%s，配对引导页：/pair）", *addr, *dataDir)
		if err := httpServer.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Fatalf("服务异常退出: %v", err)
		}
	}()

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = httpServer.Shutdown(shutdownCtx)
	store.Close()
	log.Println("anShot 多端同步服务端已优雅退出")
}
