package main

import (
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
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
func (s *SyncStore) AppendEnvelope(roomID, authToken string, env SyncEnvelope) (SyncEnvelope, error) {
	if err := s.AuthorizeOrCreateRoom(roomID, authToken); err != nil {
		return SyncEnvelope{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	rec := s.rooms[roomID]
	rec.NextSeq++
	env.Seq = rec.NextSeq
	env.Room = roomID
	if env.CreatedAt <= 0 {
		env.CreatedAt = time.Now().UnixMilli()
	}
	if env.Op == "" {
		env.Op = "upsert"
	}

	// 同 ID 去重保留最新信封，避免同一条目多次置顶/收藏产生冗余积压。
	if env.ID != "" {
		filtered := rec.Envelopes[:0]
		for _, old := range rec.Envelopes {
			if old.ID == env.ID {
				if old.BlobID != "" && old.BlobID != env.BlobID {
					s.removeBlobFile(roomID, old.BlobID)
				}
				continue
			}
			filtered = append(filtered, old)
		}
		rec.Envelopes = filtered
	}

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
		return SyncEnvelope{}, err
	}
	return env, nil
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
