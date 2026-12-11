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
	Payload          string `json:"payload,omitempty"` // E2EE 时为 Base64(nonce12||ct||tag16)；快捷指令明文通道为 JSON
	BlobID           string `json:"blobId,omitempty"`  // 可选独立加密图片 Blob ID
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
	mu             sync.RWMutex   `json:"-"`
	byCanonID      map[string]int `json:"-"`
	totalBlobBytes int64          `json:"-"`
	dirty          bool           `json:"-"`

	RoomID    string         `json:"roomId"`
	AuthToken string         `json:"authToken"`
	NextSeq   int64          `json:"nextSeq"`
	Envelopes []SyncEnvelope `json:"envelopes"`
}

func (r *roomRecord) rebuildIndexLocked() {
	if r.byCanonID == nil {
		r.byCanonID = make(map[string]int, len(r.Envelopes))
	} else {
		clear(r.byCanonID)
	}
	var total int64
	// 兼容磁盘上可能遗留的混写重复 ID：在加载期一次性归一化为最新/墓碑优先快照
	compacted := make([]SyncEnvelope, 0, len(r.Envelopes))
	for _, env := range r.Envelopes {
		id := strings.TrimSpace(env.ID)
		if id == "" {
			compacted = append(compacted, env)
			total += env.BlobSize
			continue
		}
		canonID := strings.ToLower(id)
		if idx, exists := r.byCanonID[canonID]; exists {
			prev := compacted[idx]
			replace := false
			if env.Op == "delete" && prev.Op != "delete" {
				replace = true
			} else if prev.Op != "delete" && (env.CreatedAt > prev.CreatedAt || env.Seq > prev.Seq) {
				replace = true
			}
			if replace {
				total -= prev.BlobSize
				compacted[idx] = env
				total += env.BlobSize
			}
			continue
		}
		r.byCanonID[canonID] = len(compacted)
		compacted = append(compacted, env)
		total += env.BlobSize
	}
	r.Envelopes = compacted
	r.totalBlobBytes = total
}

// SyncStore 负责多房间的轻量持久化存储与容量/空间自治理：
// - 全局 RWMutex 仅保护 rooms 索引表（热路径 99.99% 走无竞争 RLock）；
// - 每个房间拥有独立 RWMutex + O(1) canonical ID 索引 + 增量 Blob 体积统计；
// - 异步防抖合并原子落盘（不持锁序列化/写盘），并在关闭时 Flush 兜底。
type SyncStore struct {
	mu                 sync.RWMutex
	dataDir            string
	maxItemsPerRoom    int
	maxBlobBytes       int64
	maxRoomStorageSize int64
	rooms              map[string]*roomRecord

	persistMu    sync.Mutex
	dirtyRooms   map[string]*roomRecord
	persistWake  chan struct{}
	stopPersist  chan struct{}
	persistDone  chan struct{}
	closed       bool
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
		dirtyRooms:         make(map[string]*roomRecord),
		persistWake:        make(chan struct{}, 1),
		stopPersist:        make(chan struct{}),
		persistDone:        make(chan struct{}),
	}
	if err := s.loadAllRooms(); err != nil {
		return nil, err
	}
	s.pruneOrphanBlobsOnStartup()
	go s.persistLoop()
	return s, nil
}

func (s *SyncStore) Close() {
	s.persistMu.Lock()
	if s.closed {
		s.persistMu.Unlock()
		return
	}
	s.closed = true
	close(s.stopPersist)
	s.persistMu.Unlock()
	<-s.persistDone
}

// Flush 立即同步刷盘所有待持久化脏房间（用于优雅退出与测试校验）。
func (s *SyncStore) Flush() {
	s.flushDirtyRooms()
}

func (s *SyncStore) persistLoop() {
	defer close(s.persistDone)
	const debounce = 120 * time.Millisecond
	var timer *time.Timer
	var timerC <-chan time.Time

	for {
		select {
		case <-s.stopPersist:
			if timer != nil {
				timer.Stop()
			}
			s.flushDirtyRooms()
			return
		case <-s.persistWake:
			if timer == nil {
				timer = time.NewTimer(debounce)
				timerC = timer.C
			}
		case <-timerC:
			timer = nil
			timerC = nil
			s.flushDirtyRooms()
		}
	}
}

func (s *SyncStore) markDirty(rec *roomRecord) {
	s.persistMu.Lock()
	if s.closed {
		s.persistMu.Unlock()
		_ = s.persistRoomSnapshot(rec)
		return
	}
	s.dirtyRooms[rec.RoomID] = rec
	s.persistMu.Unlock()
	select {
	case s.persistWake <- struct{}{}:
	default:
	}
}

func (s *SyncStore) flushDirtyRooms() {
	s.persistMu.Lock()
	if len(s.dirtyRooms) == 0 {
		s.persistMu.Unlock()
		return
	}
	batch := make([]*roomRecord, 0, len(s.dirtyRooms))
	for id, rec := range s.dirtyRooms {
		batch = append(batch, rec)
		delete(s.dirtyRooms, id)
	}
	s.persistMu.Unlock()

	for _, rec := range batch {
		_ = s.persistRoomSnapshot(rec)
	}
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
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		if strings.HasSuffix(name, ".tmp") {
			_ = os.Remove(filepath.Join(s.dataDir, "rooms", name))
			continue
		}
		if filepath.Ext(name) != ".json" {
			continue
		}
		raw, err := os.ReadFile(filepath.Join(s.dataDir, "rooms", name))
		if err != nil {
			continue
		}
		var rec roomRecord
		if err := json.Unmarshal(raw, &rec); err != nil || !isValidSafeID(rec.RoomID) {
			continue
		}
		rec.rebuildIndexLocked()
		s.rooms[rec.RoomID] = &rec
	}
	return nil
}

// pruneOrphanBlobsOnStartup 启动期清理未完成的 .tmp 残留及未被任何信封引用的孤儿 .bin 文件。
func (s *SyncStore) pruneOrphanBlobsOnStartup() {
	blobsRoot := filepath.Join(s.dataDir, "blobs")
	roomDirs, err := os.ReadDir(blobsRoot)
	if err != nil {
		return
	}
	for _, roomDir := range roomDirs {
		if !roomDir.IsDir() {
			continue
		}
		roomID := roomDir.Name()
		rec, exists := s.rooms[roomID]
		var referenced map[string]struct{}
		if exists {
			referenced = make(map[string]struct{}, len(rec.Envelopes))
			for _, env := range rec.Envelopes {
				if env.BlobID != "" {
					referenced[env.BlobID+".bin"] = struct{}{}
				}
			}
		}
		dirPath := filepath.Join(blobsRoot, roomID)
		files, err := os.ReadDir(dirPath)
		if err != nil {
			continue
		}
		for _, f := range files {
			if f.IsDir() {
				continue
			}
			fname := f.Name()
			if strings.HasSuffix(fname, ".tmp") {
				_ = os.Remove(filepath.Join(dirPath, fname))
				continue
			}
			if !exists {
				_ = os.Remove(filepath.Join(dirPath, fname))
				continue
			}
			if strings.HasSuffix(fname, ".bin") {
				if _, ok := referenced[fname]; !ok {
					_ = os.Remove(filepath.Join(dirPath, fname))
				}
			}
		}
	}
}

// LookupRoomAuthToken 仅查询已存在房间的鉴权令牌，严禁创建新房间（供 /healthz 挑战-响应发现证明使用）。
func (s *SyncStore) LookupRoomAuthToken(roomID string) (string, bool) {
	if !isValidSafeID(roomID) {
		return "", false
	}
	s.mu.RLock()
	rec, ok := s.rooms[roomID]
	s.mu.RUnlock()
	if !ok || rec.AuthToken == "" {
		return "", false
	}
	return rec.AuthToken, true
}

// authorizeRoom 校验房间鉴权令牌：
// - 热路径（房间已存在）仅持全局 RLock，绝不阻塞其他房间并发读写；
// - 仅当 allowCreate == true 且房间尚不存在时才升级写锁建房。
func (s *SyncStore) authorizeRoom(roomID, authToken string, allowCreate bool) (*roomRecord, error) {
	if !isValidSafeID(roomID) || len(authToken) < 16 {
		return nil, errors.New("invalid room or token")
	}
	// 快路径：仅全局读锁
	s.mu.RLock()
	rec, ok := s.rooms[roomID]
	s.mu.RUnlock()
	if ok {
		if subtle.ConstantTimeCompare([]byte(rec.AuthToken), []byte(authToken)) != 1 {
			return nil, errors.New("unauthorized")
		}
		return rec, nil
	}
	if !allowCreate {
		return nil, errors.New("unauthorized")
	}

	// 慢路径：仅首次建房时升级全局写锁（double-check）
	s.mu.Lock()
	if existing, exists := s.rooms[roomID]; exists {
		s.mu.Unlock()
		if subtle.ConstantTimeCompare([]byte(existing.AuthToken), []byte(authToken)) != 1 {
			return nil, errors.New("unauthorized")
		}
		return existing, nil
	}
	rec = &roomRecord{
		RoomID:    roomID,
		AuthToken: authToken,
		NextSeq:   0,
		Envelopes: make([]SyncEnvelope, 0, 32),
		byCanonID: make(map[string]int, 32),
		dirty:     true,
	}
	s.rooms[roomID] = rec
	s.mu.Unlock()

	s.markDirty(rec)
	return rec, nil
}

// AuthorizeOrCreateRoom 校验房间鉴权令牌；首次使用该房间 ID 时绑定令牌（与客户端 HKDF 派生令牌一致）。
func (s *SyncStore) AuthorizeOrCreateRoom(roomID, authToken string) error {
	_, err := s.authorizeRoom(roomID, authToken, true)
	return err
}

// AppendEnvelope 写入一条同步信封并分配单调递增 seq；按条数与总空间上限自动裁剪旧记录与孤儿 Blob。
// 返回值 changed 为 false 表示该写入被过期/墓碑粘性/重复保护拦截，调用方不应重复广播。
func (s *SyncStore) AppendEnvelope(roomID, authToken string, env SyncEnvelope) (SyncEnvelope, bool, error) {
	rec, err := s.authorizeRoom(roomID, authToken, true)
	if err != nil {
		return SyncEnvelope{}, false, err
	}

	env.Room = roomID
	env.ID = strings.TrimSpace(env.ID)
	if env.CreatedAt <= 0 {
		env.CreatedAt = time.Now().UnixMilli()
	}
	if env.Op == "" {
		env.Op = "upsert"
	}
	// 以磁盘真实 Blob 体积为准（防客户端自报 BlobSize=0 绕过单房间存储上限配额；在无锁下执行 stat）
	if env.BlobID != "" {
		if actualSize, ok := s.blobFileSize(roomID, env.BlobID); ok {
			env.BlobSize = actualSize
		} else if env.BlobSize < 0 {
			env.BlobSize = 0
		}
	} else {
		env.BlobSize = 0
	}

	var blobsToDelete []string

	rec.mu.Lock()

	// O(1) 同 ID 去重与墓碑粘性保护（ID 大小写无关匹配，兼容 Mac 大写 UUID 与 Android 小写 UUID）：
	// 1. 已删除墓碑不可被任何非 delete 信封复活；
	// 2. 删除操作即使存在设备时钟偏差（CreatedAt 偏小）也强制生效，并将时间戳钳制为 >= 旧记录；
	// 3. 活条目的过期或完全重复写入返回 changed=false，防止广播风暴。
	if env.ID != "" {
		canonID := strings.ToLower(env.ID)
		if oldIdx, exists := rec.byCanonID[canonID]; exists {
			old := rec.Envelopes[oldIdx]
			if old.Op == "delete" {
				rec.mu.Unlock()
				return old, false, nil
			}
			if env.Op == "delete" {
				if env.CreatedAt < old.CreatedAt {
					env.CreatedAt = old.CreatedAt
				}
			} else {
				if env.CreatedAt < old.CreatedAt {
					rec.mu.Unlock()
					return old, false, nil
				}
				if env.CreatedAt == old.CreatedAt && env.Payload == old.Payload && env.BlobID == old.BlobID {
					rec.mu.Unlock()
					return old, false, nil
				}
			}
			if old.BlobID != "" && old.BlobID != env.BlobID {
				blobsToDelete = append(blobsToDelete, old.BlobID)
			}
			rec.totalBlobBytes -= old.BlobSize
			// 原地左移删除旧槽位并清零尾槽，防止底层数组滞留过期字符串引用
			copy(rec.Envelopes[oldIdx:], rec.Envelopes[oldIdx+1:])
			rec.Envelopes[len(rec.Envelopes)-1] = SyncEnvelope{}
			rec.Envelopes = rec.Envelopes[:len(rec.Envelopes)-1]
			delete(rec.byCanonID, canonID)
			for i := oldIdx; i < len(rec.Envelopes); i++ {
				if cid := strings.ToLower(strings.TrimSpace(rec.Envelopes[i].ID)); cid != "" {
					rec.byCanonID[cid] = i
				}
			}
		}
	}

	rec.NextSeq++
	env.Seq = rec.NextSeq
	rec.Envelopes = append(rec.Envelopes, env)
	if env.ID != "" {
		rec.byCanonID[strings.ToLower(env.ID)] = len(rec.Envelopes) - 1
	}
	rec.totalBlobBytes += env.BlobSize

	// 条数与空间上限一次性批量裁剪（O(1) 移位 + clear 尾槽释放内存）
	dropCount := 0
	if len(rec.Envelopes) > s.maxItemsPerRoom {
		dropCount = len(rec.Envelopes) - s.maxItemsPerRoom
	}
	for i := 0; i < dropCount; i++ {
		dropped := rec.Envelopes[i]
		rec.totalBlobBytes -= dropped.BlobSize
		if dropped.BlobID != "" {
			blobsToDelete = append(blobsToDelete, dropped.BlobID)
		}
		if cid := strings.ToLower(strings.TrimSpace(dropped.ID)); cid != "" {
			delete(rec.byCanonID, cid)
		}
	}
	for rec.totalBlobBytes > s.maxRoomStorageSize && len(rec.Envelopes)-dropCount > 1 {
		dropped := rec.Envelopes[dropCount]
		dropCount++
		rec.totalBlobBytes -= dropped.BlobSize
		if dropped.BlobID != "" {
			blobsToDelete = append(blobsToDelete, dropped.BlobID)
		}
		if cid := strings.ToLower(strings.TrimSpace(dropped.ID)); cid != "" {
			delete(rec.byCanonID, cid)
		}
	}
	if dropCount > 0 {
		remaining := len(rec.Envelopes) - dropCount
		copy(rec.Envelopes, rec.Envelopes[dropCount:])
		clear(rec.Envelopes[remaining:])
		rec.Envelopes = rec.Envelopes[:remaining]
		for i, item := range rec.Envelopes {
			if cid := strings.ToLower(strings.TrimSpace(item.ID)); cid != "" {
				rec.byCanonID[cid] = i
			}
		}
	}
	if rec.totalBlobBytes < 0 {
		rec.totalBlobBytes = 0
	}
	rec.dirty = true
	rec.mu.Unlock()

	// 在房间锁外清理淘汰 Blob 磁盘文件，并异步防抖刷盘房间元数据
	for _, blobID := range blobsToDelete {
		s.removeBlobFile(roomID, blobID)
	}
	s.markDirty(rec)
	return env, true, nil
}

// ListSince 返回某房间在 sinceSeq 之后的全部增量事件与当前最新 seq。
func (s *SyncStore) ListSince(roomID, authToken string, sinceSeq int64, limit int) ([]SyncEnvelope, int64, error) {
	rec, err := s.authorizeRoom(roomID, authToken, true)
	if err != nil {
		return nil, 0, err
	}
	if limit <= 0 || limit > 500 {
		limit = 200
	}
	rec.mu.RLock()
	defer rec.mu.RUnlock()

	// rec.Envelopes 按 Seq 严格递增，二分查找起点直接切片拷贝
	lo, hi := 0, len(rec.Envelopes)
	for lo < hi {
		mid := int(uint(lo+hi) >> 1)
		if rec.Envelopes[mid].Seq <= sinceSeq {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	start := lo
	if len(rec.Envelopes)-start > limit {
		start = len(rec.Envelopes) - limit
	}
	count := len(rec.Envelopes) - start
	result := make([]SyncEnvelope, count)
	if count > 0 {
		copy(result, rec.Envelopes[start:])
	}
	return result, rec.NextSeq, nil
}

// Reconcile 执行摘要集合对账（Anti-Entropy）：
// - toClient：服务端比客户端更新或客户端缺失的完整信封；
// - missingIDs：客户端比服务端更新或服务端缺失的条目 ID（提示客户端补推）。
func (s *SyncStore) Reconcile(roomID, authToken string, clientManifest []ManifestEntry, maxItems int) ([]SyncEnvelope, []string, int64, error) {
	rec, err := s.authorizeRoom(roomID, authToken, true)
	if err != nil {
		return nil, nil, 0, err
	}
	if maxItems <= 0 || maxItems > 500 {
		maxItems = s.maxItemsPerRoom
		if maxItems <= 0 || maxItems > 500 {
			maxItems = 300
		}
	}
	// 无锁归一化客户端清单，防止恶意超大 manifest 持有房间读锁或放大内存分配。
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

	rec.mu.RLock()
	defer rec.mu.RUnlock()

	// 直接复用 rec.Envelopes 与 O(1) 索引 rec.byCanonID，避免每次 Reconcile 重建 serverMap
	toClient := make([]SyncEnvelope, 0, 16)
	for _, env := range rec.Envelopes {
		id := strings.TrimSpace(env.ID)
		if id == "" {
			continue
		}
		canonID := strings.ToLower(id)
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
		idx, hasServer := rec.byCanonID[canonID]
		var needUpload bool
		if !hasServer {
			// 服务端原本就不存在该条目时，不要求客户端补传孤儿 delete 墓碑（防挤占配额与误淘汰活记录）
			needUpload = c.Op != "delete"
		} else {
			srv := rec.Envelopes[idx]
			if srv.Op == "delete" {
				// 服务端墓碑粘性：绝不请求客户端以 upsert 复活已删条目
				needUpload = false
			} else {
				needUpload = c.Op == "delete" || c.UpdatedAt > srv.CreatedAt
			}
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
	rec, err := s.authorizeRoom(roomID, authToken, true)
	if err != nil {
		return nil, err
	}
	rec.mu.RLock()
	defer rec.mu.RUnlock()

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
	if _, err := s.authorizeRoom(roomID, authToken, true); err != nil {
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

// OpenBlob 打开已落盘的 Blob 文件供流式回传（纯读路径，绝不为不存在的房间自动建房）。
func (s *SyncStore) OpenBlob(roomID, authToken, blobID string) (*os.File, os.FileInfo, error) {
	if _, err := s.authorizeRoom(roomID, authToken, false); err != nil {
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

// persistRoomSnapshot 在极短 RLock 内拷贝待序列化快照，在无锁状态下完成 JSON 编码与原子写盘。
func (s *SyncStore) persistRoomSnapshot(rec *roomRecord) error {
	type diskRecord struct {
		RoomID    string         `json:"roomId"`
		AuthToken string         `json:"authToken"`
		NextSeq   int64          `json:"nextSeq"`
		Envelopes []SyncEnvelope `json:"envelopes"`
	}
	rec.mu.RLock()
	if !rec.dirty {
		rec.mu.RUnlock()
		return nil
	}
	envelopesCopy := make([]SyncEnvelope, len(rec.Envelopes))
	copy(envelopesCopy, rec.Envelopes)
	snap := diskRecord{
		RoomID:    rec.RoomID,
		AuthToken: rec.AuthToken,
		NextSeq:   rec.NextSeq,
		Envelopes: envelopesCopy,
	}
	rec.mu.RUnlock()

	raw, err := json.Marshal(snap)
	if err != nil {
		return err
	}
	dst := filepath.Join(s.dataDir, "rooms", snap.RoomID+".json")
	tmp := dst + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o640); err != nil {
		return err
	}
	if err := os.Rename(tmp, dst); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}
