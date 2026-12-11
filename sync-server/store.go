package main

import (
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

var safeIDPattern = regexp.MustCompile(`^[a-zA-Z0-9_-]{8,128}$`)

// SyncEnvelope 是服务端保存并转发的同步事件信封（默认仅存客户端 AES-256-GCM 密文，零明文泄露）。
type SyncEnvelope struct {
	Seq              int64  `json:"seq"`
	ID               string `json:"id"`
	Room             string `json:"room"`
	OriginDeviceID   string `json:"originDeviceId"`
	OriginDeviceName string `json:"originDeviceName"`
	Platform         string `json:"platform"`
	Op               string `json:"op"` // "upsert" | "delete"
	Encrypted        bool   `json:"encrypted"`
	Payload          string `json:"payload,omitempty"`      // E2EE 时为 Base64(nonce12||ct||tag16)；快捷指令明文通道为 JSON
	BlobID           string `json:"blobId,omitempty"`       // 可选独立加密图片 Blob ID
	BlobSize         int64  `json:"blobSize,omitempty"`
	ContentType      string `json:"contentType,omitempty"`
	CreatedAt        int64  `json:"createdAt"` // Unix 毫秒时间戳
}

// ManifestEntry 是摘要集合对账（Anti-Entropy）的单条元数据，用于跨通道/断网恢复后的零漏消息双向补齐。
type ManifestEntry struct {
	ID        string `json:"id"`
	UpdatedAt int64  `json:"updatedAt"`
	Op        string `json:"op"` // "upsert" | "delete"
}

type roomRecord struct {
	RoomID    string         `json:"roomId"`
	AuthToken string         `json:"authToken"`
	NextSeq   int64          `json:"nextSeq"`
	Envelopes []SyncEnvelope `json:"envelopes"`
}

// SyncStore 负责多房间的轻量持久化存储与容量/空间自治理（按房间隔离、单文件原子落盘 + 流式 Blob 落盘）。
type SyncStore struct {
	mu                 sync.RWMutex
	dataDir            string
	maxItemsPerRoom    int
	maxBlobBytes       int64
	maxRoomStorageSize int64
	rooms              map[string]*roomRecord
}

func NewSyncStore(dataDir string, maxItemsPerRoom int, maxBlobBytes, maxRoomStorageSize int64) (*SyncStore, error) {
	if maxItemsPerRoom <= 0 {
		maxItemsPerRoom = 300
	}
	if maxBlobBytes <= 0 {
		maxBlobBytes = 15 * 1024 * 1024
	}
	if maxRoomStorageSize <= 0 {
		maxRoomStorageSize = 512 * 1024 * 1024
	}
	if err := os.MkdirAll(filepath.Join(dataDir, "rooms"), 0o750); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Join(dataDir, "blobs"), 0o750); err != nil {
		return nil, err
	}
	s := &SyncStore{
		dataDir:            dataDir,
		maxItemsPerRoom:    maxItemsPerRoom,
		maxBlobBytes:       maxBlobBytes,
		maxRoomStorageSize: maxRoomStorageSize,
		rooms:              make(map[string]*roomRecord),
	}
	if err := s.loadAllRooms(); err != nil {
		return nil, err
	}
	return s, nil
}

func isValidSafeID(v string) bool {
	return safeIDPattern.MatchString(v)
}

func (s *SyncStore) loadAllRooms() error {
	entries, err := os.ReadDir(filepath.Join(s.dataDir, "rooms"))
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if entry.IsDir() || filepath.Ext(entry.Name()) != ".json" {
			continue
		}
		raw, err := os.ReadFile(filepath.Join(s.dataDir, "rooms", entry.Name()))
		if err != nil {
			continue
		}
		var rec roomRecord
		if err := json.Unmarshal(raw, &rec); err != nil || !isValidSafeID(rec.RoomID) {
			continue
		}
		s.rooms[rec.RoomID] = &rec
	}
	return nil
}

// LookupRoomAuthToken 仅查询已存在房间的鉴权令牌，严禁创建新房间（供 /healthz 挑战-响应发现证明使用）。
func (s *SyncStore) LookupRoomAuthToken(roomID string) (string, bool) {
	if !isValidSafeID(roomID) {
		return "", false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	rec, ok := s.rooms[roomID]
	if !ok || rec.AuthToken == "" {
		return "", false
	}
	return rec.AuthToken, true
}

// AuthorizeOrCreateRoom 校验房间鉴权令牌；首次使用该房间 ID 时绑定令牌（与客户端 HKDF 派生令牌一致）。
func (s *SyncStore) AuthorizeOrCreateRoom(roomID, authToken string) error {
	if !isValidSafeID(roomID) || len(authToken) < 16 {
		return errors.New("invalid room or token")
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	if rec, ok := s.rooms[roomID]; ok {
		if subtle.ConstantTimeCompare([]byte(rec.AuthToken), []byte(authToken)) != 1 {
			return errors.New("unauthorized")
		}
		return nil
	}
	rec := &roomRecord{
		RoomID:    roomID,
		AuthToken: authToken,
		NextSeq:   0,
		Envelopes: make([]SyncEnvelope, 0, 32),
	}
	s.rooms[roomID] = rec
	return s.persistRoomLocked(rec)
}

// AppendEnvelope 写入一条同步信封并分配单调递增 seq；按条数与总空间上限自动裁剪旧记录与孤儿 Blob。
// 返回值 changed 为 false 表示该写入被过期/墓碑粘性/重复保护拦截，调用方不应重复广播。
func (s *SyncStore) AppendEnvelope(roomID, authToken string, env SyncEnvelope) (SyncEnvelope, bool, error) {
	if err := s.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		return SyncEnvelope{}, false, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	rec := s.rooms[roomID]
	env.Room = roomID
	env.ID = strings.TrimSpace(env.ID)
	if env.CreatedAt <= 0 {
		env.CreatedAt = time.Now().UnixMilli()
	}
	if env.Op == "" {
		env.Op = "upsert"
	}
	// 以磁盘真实 Blob 体积为准（防客户端自报 BlobSize=0 绕过单房间存储上限配额）
	if env.BlobID != "" {
		if actualSize, ok := s.blobFileSize(roomID, env.BlobID); ok {
			env.BlobSize = actualSize
		} else if env.BlobSize < 0 {
			env.BlobSize = 0
		}
	} else {
		env.BlobSize = 0
	}

	// 同 ID 去重与墓碑粘性保护（ID 大小写无关匹配，兼容 Mac 大写 UUID 与 Android 小写 UUID）：
	// 1. 已删除墓碑不可被任何非 delete 信封复活；
	// 2. 删除操作即使存在设备时钟偏差（CreatedAt 偏小）也强制生效，并将时间戳钳制为 >= 旧记录；
	// 3. 活条目的过期或完全重复写入返回 changed=false，防止广播风暴。
	if env.ID != "" {
		canonID := strings.ToLower(env.ID)
		for _, old := range rec.Envelopes {
			if strings.ToLower(strings.TrimSpace(old.ID)) == canonID {
				if old.Op == "delete" {
					return old, false, nil
				}
				if env.Op == "delete" {
					if env.CreatedAt < old.CreatedAt {
						env.CreatedAt = old.CreatedAt
					}
					continue
				}
				if env.CreatedAt < old.CreatedAt {
					return old, false, nil
				}
				if env.CreatedAt == old.CreatedAt && env.Payload == old.Payload && env.BlobID == old.BlobID {
					return old, false, nil
				}
			}
		}
		filtered := rec.Envelopes[:0]
		for _, old := range rec.Envelopes {
			if strings.ToLower(strings.TrimSpace(old.ID)) == canonID {
				if old.BlobID != "" && old.BlobID != env.BlobID {
					s.removeBlobFile(roomID, old.BlobID)
				}
				continue
			}
			filtered = append(filtered, old)
		}
		rec.Envelopes = filtered
	}

	rec.NextSeq++
	env.Seq = rec.NextSeq
	rec.Envelopes = append(rec.Envelopes, env)

	// 条数上限裁剪
	for len(rec.Envelopes) > s.maxItemsPerRoom {
		dropped := rec.Envelopes[0]
		rec.Envelopes = rec.Envelopes[1:]
		if dropped.BlobID != "" {
			s.removeBlobFile(roomID, dropped.BlobID)
		}
	}

	// 空间上限裁剪
	var totalBlobBytes int64
	for _, item := range rec.Envelopes {
		totalBlobBytes += item.BlobSize
	}
	for totalBlobBytes > s.maxRoomStorageSize && len(rec.Envelopes) > 1 {
		dropped := rec.Envelopes[0]
		rec.Envelopes = rec.Envelopes[1:]
		if dropped.BlobID != "" {
			totalBlobBytes -= dropped.BlobSize
			s.removeBlobFile(roomID, dropped.BlobID)
		}
	}

	if err := s.persistRoomLocked(rec); err != nil {
		return SyncEnvelope{}, false, err
	}
	return env, true, nil
}

// ListSince 返回某房间在 sinceSeq 之后的全部增量事件与当前最新 seq。
func (s *SyncStore) ListSince(roomID, authToken string, sinceSeq int64, limit int) ([]SyncEnvelope, int64, error) {
	if err := s.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		return nil, 0, err
	}
	if limit <= 0 || limit > 500 {
		limit = 200
	}
	s.mu.RLock()
	defer s.mu.RUnlock()

	rec := s.rooms[roomID]
	result := make([]SyncEnvelope, 0, 32)
	for _, env := range rec.Envelopes {
		if env.Seq > sinceSeq {
			result = append(result, env)
		}
	}
	if len(result) > limit {
		result = result[len(result)-limit:]
	}
	return result, rec.NextSeq, nil
}

// Reconcile 执行摘要集合对账（Anti-Entropy）：
// - toClient：服务端比客户端更新或客户端缺失的完整信封；
// - missingIDs：客户端比服务端更新或服务端缺失的条目 ID（提示客户端补推）。
func (s *SyncStore) Reconcile(roomID, authToken string, clientManifest []ManifestEntry, maxItems int) ([]SyncEnvelope, []string, int64, error) {
	if err := s.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		return nil, nil, 0, err
	}
	if maxItems <= 0 || maxItems > 500 {
		maxItems = s.maxItemsPerRoom
		if maxItems <= 0 || maxItems > 500 {
			maxItems = 300
		}
	}
	// 先在无锁状态下截断与归一化客户端清单，防止恶意超大 manifest 持有全局读锁或放大内存分配。
	const maxManifestEntries = 512
	if len(clientManifest) > maxManifestEntries {
		clientManifest = clientManifest[:maxManifestEntries]
	}
	clientOrder := make([]string, 0, len(clientManifest))
	clientMap := make(map[string]ManifestEntry, len(clientManifest))
	for _, entry := range clientManifest {
		id := strings.TrimSpace(entry.ID)
		if id == "" || len(id) > 128 {
			continue
		}
		entry.ID = id
		if entry.Op == "" {
			entry.Op = "upsert"
		}
		canonID := strings.ToLower(id)
		prev, exists := clientMap[canonID]
		if !exists {
			clientOrder = append(clientOrder, canonID)
			clientMap[canonID] = entry
		} else if entry.Op == "delete" && prev.Op != "delete" {
			clientMap[canonID] = entry
		} else if prev.Op != "delete" && entry.UpdatedAt > prev.UpdatedAt {
			clientMap[canonID] = entry
		} else if entry.Op == "delete" && prev.Op == "delete" && entry.UpdatedAt > prev.UpdatedAt {
			clientMap[canonID] = entry
		}
	}

	s.mu.RLock()
	defer s.mu.RUnlock()

	rec := s.rooms[roomID]
	// 兼容磁盘上可能遗留的混写重复 ID：先归一化为最新/墓碑优先快照
	serverMap := make(map[string]SyncEnvelope, len(rec.Envelopes))
	serverOrder := make([]string, 0, len(rec.Envelopes))
	for _, env := range rec.Envelopes {
		id := strings.TrimSpace(env.ID)
		if id == "" {
			continue
		}
		canonID := strings.ToLower(id)
		prev, exists := serverMap[canonID]
		if !exists {
			serverOrder = append(serverOrder, canonID)
			serverMap[canonID] = env
		} else if env.Op == "delete" && prev.Op != "delete" {
			serverMap[canonID] = env
		} else if prev.Op != "delete" && (env.CreatedAt > prev.CreatedAt || env.Seq > prev.Seq) {
			serverMap[canonID] = env
		}
	}

	toClient := make([]SyncEnvelope, 0, 16)
	for _, canonID := range serverOrder {
		env := serverMap[canonID]
		c, hasClient := clientMap[canonID]
		var needSend bool
		if env.Op == "delete" {
			needSend = !hasClient || c.Op != "delete"
		} else {
			needSend = !hasClient || (c.Op != "delete" && env.CreatedAt > c.UpdatedAt)
		}
		if needSend {
			toClient = append(toClient, env)
		}
	}
	if len(toClient) > maxItems {
		toClient = toClient[len(toClient)-maxItems:]
	}

	missingIDs := make([]string, 0, 16)
	for _, canonID := range clientOrder {
		c := clientMap[canonID]
		srv, hasServer := serverMap[canonID]
		var needUpload bool
		if !hasServer {
			// 服务端原本就不存在该条目时，不要求客户端补传孤儿 delete 墓碑（防挤占配额与误淘汰活记录）
			needUpload = c.Op != "delete"
		} else if srv.Op == "delete" {
			// 服务端墓碑粘性：绝不请求客户端以 upsert 复活已删条目
			needUpload = false
		} else {
			needUpload = c.Op == "delete" || c.UpdatedAt > srv.CreatedAt
		}
		if needUpload {
			missingIDs = append(missingIDs, c.ID)
			if len(missingIDs) >= 64 {
				break
			}
		}
	}
	return toClient, missingIDs, rec.NextSeq, nil
}

// LatestShortcutText 获取房间内最新一条非加密快捷通道文本（专供 iOS 快捷指令一键拉取）。
func (s *SyncStore) LatestShortcutText(roomID, authToken string) (*SyncEnvelope, error) {
	if err := s.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		return nil, err
	}
	s.mu.RLock()
	defer s.mu.RUnlock()

	rec := s.rooms[roomID]
	for i := len(rec.Envelopes) - 1; i >= 0; i-- {
		env := rec.Envelopes[i]
		if env.Op == "upsert" && !env.Encrypted && env.Payload != "" {
			copyEnv := env
			return &copyEnv, nil
		}
	}
	return nil, nil
}

// SaveBlob 流式落盘一个图片/附件 Blob（绝不整块缓存在内存中）。
func (s *SyncStore) SaveBlob(roomID, authToken, blobID string, reader io.Reader) (int64, error) {
	if err := s.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		return 0, err
	}
	if !isValidSafeID(blobID) {
		return 0, errors.New("invalid blob id")
	}
	roomBlobDir := filepath.Join(s.dataDir, "blobs", roomID)
	if err := os.MkdirAll(roomBlobDir, 0o750); err != nil {
		return 0, err
	}
	tmpPath := filepath.Join(roomBlobDir, blobID+".tmp")
	finalPath := filepath.Join(roomBlobDir, blobID+".bin")
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o640)
	if err != nil {
		return 0, err
	}
	limited := io.LimitReader(reader, s.maxBlobBytes+1)
	written, copyErr := io.Copy(f, limited)
	closeErr := f.Close()
	if copyErr != nil {
		_ = os.Remove(tmpPath)
		return 0, copyErr
	}
	if closeErr != nil {
		_ = os.Remove(tmpPath)
		return 0, closeErr
	}
	if written > s.maxBlobBytes {
		_ = os.Remove(tmpPath)
		return 0, errors.New("blob exceeds maximum allowed size")
	}
	if err := os.Rename(tmpPath, finalPath); err != nil {
		_ = os.Remove(tmpPath)
		return 0, err
	}
	return written, nil
}

// OpenBlob 打开已落盘的 Blob 文件供流式回传。
func (s *SyncStore) OpenBlob(roomID, authToken, blobID string) (*os.File, os.FileInfo, error) {
	if err := s.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		return nil, nil, err
	}
	if !isValidSafeID(blobID) {
		return nil, nil, errors.New("invalid blob id")
	}
	finalPath := filepath.Join(s.dataDir, "blobs", roomID, blobID+".bin")
	f, err := os.Open(finalPath)
	if err != nil {
		return nil, nil, err
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, nil, err
	}
	return f, info, nil
}

func (s *SyncStore) blobFileSize(roomID, blobID string) (int64, bool) {
	if !isValidSafeID(roomID) || !isValidSafeID(blobID) {
		return 0, false
	}
	info, err := os.Stat(filepath.Join(s.dataDir, "blobs", roomID, blobID+".bin"))
	if err != nil {
		return 0, false
	}
	return info.Size(), true
}

func (s *SyncStore) removeBlobFile(roomID, blobID string) {
	if !isValidSafeID(roomID) || !isValidSafeID(blobID) {
		return
	}
	_ = os.Remove(filepath.Join(s.dataDir, "blobs", roomID, blobID+".bin"))
}

func (s *SyncStore) persistRoomLocked(rec *roomRecord) error {
	raw, err := json.Marshal(rec)
	if err != nil {
		return err
	}
	dst := filepath.Join(s.dataDir, "rooms", rec.RoomID+".json")
	tmp := dst + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o640); err != nil {
		return err
	}
	return os.Rename(tmp, dst)
}
