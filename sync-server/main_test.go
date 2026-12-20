package main

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// testWSClient 是一个轻量纯标准库 RFC 6455 测试客户端，用于验证服务端真实 WebSocket 行为。
type testWSClient struct {
	conn net.Conn
	br   *bufio.Reader
}

func dialTestWS(t *testing.T, wsURL string) *testWSClient {
	t.Helper()
	u, err := url.Parse(wsURL)
	if err != nil {
		t.Fatalf("解析 WS URL 失败: %v", err)
	}
	conn, err := net.DialTimeout("tcp", u.Host, 3*time.Second)
	if err != nil {
		t.Fatalf("连接测试服务器失败: %v", err)
	}
	keyBytes := make([]byte, 16)
	_, _ = rand.Read(keyBytes)
	wsKey := base64.StdEncoding.EncodeToString(keyBytes)
	path := u.RequestURI()
	req := "GET " + path + " HTTP/1.1\r\n" +
		"Host: " + u.Host + "\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Key: " + wsKey + "\r\n" +
		"Sec-WebSocket-Version: 13\r\n\r\n"
	if _, err := conn.Write([]byte(req)); err != nil {
		_ = conn.Close()
		t.Fatalf("发送 WS 握手失败: %v", err)
	}
	br := bufio.NewReader(conn)
	resp, err := http.ReadResponse(br, &http.Request{Method: http.MethodGet})
	if err != nil {
		_ = conn.Close()
		t.Fatalf("读取 WS 握手响应失败: %v", err)
	}
	if resp.StatusCode != http.StatusSwitchingProtocols {
		_ = conn.Close()
		t.Fatalf("期望 101 Switching Protocols，实际 %d", resp.StatusCode)
	}
	h := sha1.Sum([]byte(wsKey + wsGUID))
	expectedAccept := base64.StdEncoding.EncodeToString(h[:])
	if got := resp.Header.Get("Sec-WebSocket-Accept"); got != expectedAccept {
		_ = conn.Close()
		t.Fatalf("Sec-WebSocket-Accept 不匹配: got=%s want=%s", got, expectedAccept)
	}
	return &testWSClient{conn: conn, br: br}
}

func (c *testWSClient) Close() { _ = c.conn.Close() }

func (c *testWSClient) WriteJSON(t *testing.T, v any) {
	t.Helper()
	payload, err := json.Marshal(v)
	if err != nil {
		t.Fatalf("JSON 序列化失败: %v", err)
	}
	var mask [4]byte
	_, _ = rand.Read(mask[:])
	var hdr bytes.Buffer
	hdr.WriteByte(0x80 | wsOpText)
	n := len(payload)
	switch {
	case n < 126:
		hdr.WriteByte(0x80 | byte(n))
	case n <= 65535:
		hdr.WriteByte(0x80 | 126)
		var ext [2]byte
		binary.BigEndian.PutUint16(ext[:], uint16(n))
		hdr.Write(ext[:])
	default:
		hdr.WriteByte(0x80 | 127)
		var ext [8]byte
		binary.BigEndian.PutUint64(ext[:], uint64(n))
		hdr.Write(ext[:])
	}
	hdr.Write(mask[:])
	masked := make([]byte, n)
	for i := 0; i < n; i++ {
		masked[i] = payload[i] ^ mask[i%4]
	}
	hdr.Write(masked)
	if _, err := c.conn.Write(hdr.Bytes()); err != nil {
		t.Fatalf("写 WS 帧失败: %v", err)
	}
}

func (c *testWSClient) ReadMessage(t *testing.T, timeout time.Duration) wsOutboundMessage {
	t.Helper()
	_ = c.conn.SetReadDeadline(time.Now().Add(timeout))
	for {
		var h [2]byte
		if _, err := io.ReadFull(c.br, h[:]); err != nil {
			t.Fatalf("读 WS 帧头失败: %v", err)
		}
		op := h[0] & 0x0f
		length := uint64(h[1] & 0x7f)
		switch length {
		case 126:
			var ext [2]byte
			if _, err := io.ReadFull(c.br, ext[:]); err != nil {
				t.Fatalf("读 WS 16位长度失败: %v", err)
			}
			length = uint64(binary.BigEndian.Uint16(ext[:]))
		case 127:
			var ext [8]byte
			if _, err := io.ReadFull(c.br, ext[:]); err != nil {
				t.Fatalf("读 WS 64位长度失败: %v", err)
			}
			length = binary.BigEndian.Uint64(ext[:])
		}
		buf := make([]byte, length)
		if _, err := io.ReadFull(c.br, buf); err != nil {
			t.Fatalf("读 WS 载荷失败: %v", err)
		}
		if op == wsOpText {
			var msg wsOutboundMessage
			if err := json.Unmarshal(buf, &msg); err != nil {
				t.Fatalf("解析服务端 WS 消息失败: %v", err)
			}
			return msg
		}
	}
}

func (c *testWSClient) ReadUntilType(t *testing.T, wantType string, timeout time.Duration) wsOutboundMessage {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		msg := c.ReadMessage(t, time.Until(deadline))
		if msg.Type == wantType {
			return msg
		}
	}
	t.Fatalf("在超时时间内未收到类型 %s 的 WS 消息", wantType)
	return wsOutboundMessage{}
}

func newTestServer(t *testing.T, maxItems int, maxBlobBytes int64, accessKey string) (*httptest.Server, *SyncStore, string) {
	t.Helper()
	dir := t.TempDir()
	store, err := NewSyncStore(dir, maxItems, maxBlobBytes, 50*1024*1024)
	if err != nil {
		t.Fatalf("创建 SyncStore 失败: %v", err)
	}
	srv := NewSyncServer(store, accessKey)
	ts := httptest.NewServer(srv)
	t.Cleanup(func() {
		ts.Close()
		store.Close()
	})
	return ts, store, dir
}

func TestHealthAndPWAStaticRoutes(t *testing.T) {
	// RFC 6455 §4.2.2 官方握手向量回归校验
	sum := sha1.Sum([]byte("dGhlIHNhbXBsZSBub25jZQ==" + wsGUID))
	if got := base64.StdEncoding.EncodeToString(sum[:]); got != "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" {
		t.Fatalf("RFC 6455 wsGUID 校验失败: got=%s", got)
	}
	ts, _, _ := newTestServer(t, 100, 1024*1024, "")

	resp, err := http.Get(ts.URL + "/healthz")
	if err != nil {
		t.Fatalf("请求 /healthz 失败: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/healthz 状态码错误: %d", resp.StatusCode)
	}

	pairResp, err := http.Get(ts.URL + "/pair")
	if err != nil {
		t.Fatalf("请求 /pair 失败: %v", err)
	}
	defer pairResp.Body.Close()
	body, _ := io.ReadAll(pairResp.Body)
	if pairResp.StatusCode != http.StatusOK || !strings.Contains(string(body), "anShot") {
		t.Fatalf("配对引导页入口异常: status=%d", pairResp.StatusCode)
	}

	cryptoResp, err := http.Get(ts.URL + "/crypto.js")
	if err != nil {
		t.Fatalf("请求 /crypto.js 失败: %v", err)
	}
	defer cryptoResp.Body.Close()
	if cryptoResp.StatusCode != http.StatusOK {
		t.Fatalf("crypto.js 未正确嵌入: status=%d", cryptoResp.StatusCode)
	}

	profileResp, err := http.Get(ts.URL + "/api/v1/shortcuts/profile")
	if err != nil {
		t.Fatalf("请求 /api/v1/shortcuts/profile 失败: %v", err)
	}
	defer profileResp.Body.Close()
	var profile map[string]any
	_ = json.NewDecoder(profileResp.Body).Decode(&profile)
	if profileResp.StatusCode != http.StatusOK || !strings.Contains(profile["androidApkUrl"].(string), "github.com/zzhang-AL/anShot") {
		t.Fatalf("shortcuts profile 异常: status=%d body=%+v", profileResp.StatusCode, profile)
	}

	scResp, err := http.Get(ts.URL + "/shortcuts/anShot-Sync.shortcut")
	if err != nil {
		t.Fatalf("请求预签名快捷指令失败: %v", err)
	}
	defer scResp.Body.Close()
	scBytes, _ := io.ReadAll(scResp.Body)
	if scResp.StatusCode != http.StatusOK || len(scBytes) < 4 || string(scBytes[:4]) != "AEA1" {
		t.Fatalf("预签名快捷指令文件异常: status=%d len=%d", scResp.StatusCode, len(scBytes))
	}
	if !strings.Contains(scResp.Header.Get("Content-Disposition"), "attachment;") ||
		!strings.Contains(scResp.Header.Get("Content-Disposition"), "anShot-Sync.shortcut") {
		t.Fatalf("快捷指令响应缺少 attachment 头: %q", scResp.Header.Get("Content-Disposition"))
	}
	headResp, err := http.Head(ts.URL + "/shortcuts/anShot-Sync.shortcut")
	if err != nil {
		t.Fatalf("HEAD /shortcuts/anShot-Sync.shortcut 失败: %v", err)
	}
	defer headResp.Body.Close()
	if headResp.StatusCode != http.StatusOK || headResp.ContentLength <= 0 {
		t.Fatalf("HEAD 响应异常: status=%d len=%d", headResp.StatusCode, headResp.ContentLength)
	}

	// 验证 /healthz 挑战-响应发现证明（不泄露给未创建房间，对已建房返回精确 HMAC-SHA256）
	const roomID = "room_health_proof_01"
	const authTok = "tok_health_proof_secret_123456"
	const nonce = "a1b2c3d4e5f60708"
	unpairedHealth, err := http.Get(ts.URL + "/healthz?room=" + roomID + "&nonce=" + nonce)
	if err != nil {
		t.Fatalf("请求未建房 /healthz 失败: %v", err)
	}
	defer unpairedHealth.Body.Close()
	var unpairedObj map[string]any
	_ = json.NewDecoder(unpairedHealth.Body).Decode(&unpairedObj)
	if unpairedObj["roomActive"] != false || unpairedObj["roomProof"] != nil {
		t.Fatalf("未创建房间不应返回 roomProof: %+v", unpairedObj)
	}

	initReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/items", nil)
	initReq.Header.Set("X-Sync-Room", roomID)
	initReq.Header.Set("Authorization", "Bearer "+authTok)
	initResp, err := http.DefaultClient.Do(initReq)
	if err != nil {
		t.Fatalf("初始化房间失败: %v", err)
	}
	initResp.Body.Close()

	pairedHealth, err := http.Get(ts.URL + "/healthz?room=" + roomID + "&nonce=" + nonce)
	if err != nil {
		t.Fatalf("请求已建房 /healthz 失败: %v", err)
	}
	defer pairedHealth.Body.Close()
	var pairedObj map[string]any
	_ = json.NewDecoder(pairedHealth.Body).Decode(&pairedObj)
	wantProof := computeDiscoveryProof(roomID, authTok, nonce)
	if pairedObj["roomActive"] != true || pairedObj["roomProof"] != wantProof {
		t.Fatalf("/healthz roomProof 校验失败: got=%+v want=%s", pairedObj, wantProof)
	}
}

func TestRoomAuthAndAccessKeyEnforcement(t *testing.T) {
	ts, _, _ := newTestServer(t, 100, 1024*1024, "secret-access-key")

	// 无 Access Key 拒绝
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/items", nil)
	req.Header.Set("X-Sync-Room", "room_test_00001")
	req.Header.Set("Authorization", "Bearer token_valid_1234567890")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("缺少 accessKey 应返回 403，实际 %d", resp.StatusCode)
	}

	// 首次携带正确 Access Key 绑定房间成功
	req.Header.Set("X-Access-Key", "secret-access-key")
	resp2, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("首次房间绑定应返回 200，实际 %d", resp2.StatusCode)
	}

	// 换错误房间令牌应返回 401
	badReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/items", nil)
	badReq.Header.Set("X-Access-Key", "secret-access-key")
	badReq.Header.Set("X-Sync-Room", "room_test_00001")
	badReq.Header.Set("Authorization", "Bearer token_wrong_9999999999")
	resp3, err := http.DefaultClient.Do(badReq)
	if err != nil {
		t.Fatal(err)
	}
	resp3.Body.Close()
	if resp3.StatusCode != http.StatusUnauthorized {
		t.Fatalf("错误房间令牌应返回 401，实际 %d", resp3.StatusCode)
	}
}

func TestWebSocketRealtimeBroadcastAndCatchUp(t *testing.T) {
	ts, _, _ := newTestServer(t, 100, 1024*1024, "")
	wsBase := "ws" + strings.TrimPrefix(ts.URL, "http")
	room := "0123456789abcdef0123456789abcdef"
	token := "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"

	mac := dialTestWS(t, wsBase+"/ws?room="+room+"&token="+token+"&deviceId=mac-1&deviceName=Mac&platform=macos")
	defer mac.Close()
	hello1 := mac.ReadUntilType(t, "hello", 2*time.Second)
	if hello1.Peers != 1 {
		t.Fatalf("期望 1 台在线设备，实际 %d", hello1.Peers)
	}

	phone := dialTestWS(t, wsBase+"/ws?room="+room+"&token="+token+"&deviceId=ios-1&deviceName=iPhone&platform=ios")
	defer phone.Close()
	hello2 := phone.ReadUntilType(t, "hello", 2*time.Second)
	if hello2.Peers != 2 {
		t.Fatalf("期望 2 台在线设备，实际 %d", hello2.Peers)
	}

	// Mac 推送一条加密信封，iPhone 应在极低延迟内收到 event
	start := time.Now()
	mac.WriteJSON(t, map[string]any{
		"type":      "push",
		"id":        "item-001",
		"op":        "upsert",
		"encrypted": true,
		"payload":   "ZW5jcnlwdGVkLXBheWxvYWQ=",
	})
	ack := mac.ReadUntilType(t, "ack", 2*time.Second)
	if ack.Seq != 1 {
		t.Fatalf("期望 ack seq=1，实际 %d", ack.Seq)
	}
	ev := phone.ReadUntilType(t, "event", 2*time.Second)
	elapsed := time.Since(start)
	if ev.Item == nil || ev.Item.ID != "item-001" || ev.Item.Payload != "ZW5jcnlwdGVkLXBheWxvYWQ=" {
		t.Fatalf("收到的广播内容异常: %+v", ev)
	}
	if elapsed > 200*time.Millisecond {
		t.Fatalf("本地广播延迟过高: %v", elapsed)
	}

	// 新设备携带 since=0 重连可立刻追平 seq=1 历史，携带 since=1 则无重复下发
	android := dialTestWS(t, wsBase+"/ws?room="+room+"&token="+token+"&since=0&deviceId=and-1&platform=android")
	defer android.Close()
	hello3 := android.ReadUntilType(t, "hello", 2*time.Second)
	if len(hello3.Items) != 1 || hello3.Items[0].ID != "item-001" {
		t.Fatalf("断线追平历史异常: %+v", hello3.Items)
	}

	androidCaughtUp := dialTestWS(t, wsBase+"/ws?room="+room+"&token="+token+"&since=1&deviceId=and-2&platform=android")
	defer androidCaughtUp.Close()
	hello4 := androidCaughtUp.ReadUntilType(t, "hello", 2*time.Second)
	if len(hello4.Items) != 0 || hello4.Seq != 1 {
		t.Fatalf("since=1 应返回空增量且 seq=1，实际 len=%d seq=%d", len(hello4.Items), hello4.Seq)
	}
}

func TestBlobStreamingLimitAndRetentionCleanup(t *testing.T) {
	// 故意设置单房间最多保留 2 条，单 Blob 上限 1024 字节
	ts, _, dataDir := newTestServer(t, 2, 1024, "")
	room := "room_blob_test_001"
	token := "token_blob_test_0123456789abcdef"

	// 上传合法加密 Blob
	blobData := bytes.Repeat([]byte{0x5A}, 512)
	putReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/api/v1/blobs/blob_first_0001", bytes.NewReader(blobData))
	putReq.Header.Set("X-Sync-Room", room)
	putReq.Header.Set("Authorization", "Bearer "+token)
	putResp, err := http.DefaultClient.Do(putReq)
	if err != nil {
		t.Fatal(err)
	}
	putResp.Body.Close()
	if putResp.StatusCode != http.StatusOK {
		t.Fatalf("上传 Blob 失败: %d", putResp.StatusCode)
	}

	// 下载校验内容完全一致
	getReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/blobs/blob_first_0001", nil)
	getReq.Header.Set("X-Sync-Room", room)
	getReq.Header.Set("Authorization", "Bearer "+token)
	getResp, err := http.DefaultClient.Do(getReq)
	if err != nil {
		t.Fatal(err)
	}
	gotBlob, _ := io.ReadAll(getResp.Body)
	getResp.Body.Close()
	if !bytes.Equal(gotBlob, blobData) {
		t.Fatalf("下载 Blob 数据不匹配")
	}

	// 超限 Blob 应被拒绝
	bigReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/api/v1/blobs/blob_too_big_01", bytes.NewReader(bytes.Repeat([]byte{1}, 2048)))
	bigReq.Header.Set("X-Sync-Room", room)
	bigReq.Header.Set("Authorization", "Bearer "+token)
	bigResp, err := http.DefaultClient.Do(bigReq)
	if err != nil {
		t.Fatal(err)
	}
	bigResp.Body.Close()
	if bigResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("超限 Blob 应返回 400，实际 %d", bigResp.StatusCode)
	}

	// 写入 3 条记录触发 maxItems=2 裁剪，第 1 条关联的 Blob 文件应自动从磁盘删除
	postItem := func(id, blobID string) {
		body, _ := json.Marshal(SyncEnvelope{ID: id, Encrypted: true, Payload: "e30=", BlobID: blobID, BlobSize: 512})
		r, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/items", bytes.NewReader(body))
		r.Header.Set("X-Sync-Room", room)
		r.Header.Set("Authorization", "Bearer "+token)
		r.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
	}
	postItem("it-1", "blob_first_0001")
	postItem("it-2", "")
	postItem("it-3", "")

	droppedPath := filepath.Join(dataDir, "blobs", room, "blob_first_0001.bin")
	if _, err := os.Stat(droppedPath); !os.IsNotExist(err) {
		t.Fatalf("被裁剪条目的关联 Blob 应已从磁盘清理，但仍存在: %s", droppedPath)
	}
}

func TestShortcutPushAndLatestEndpoints(t *testing.T) {
	ts, _, _ := newTestServer(t, 50, 1024*1024, "")
	room := "room_shortcut_001"
	token := "token_shortcut_0123456789abcdef"

	// 推送文本（模拟 iOS 快捷指令）
	pushReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/shortcuts/push", strings.NewReader("来自 iPhone 快捷指令的验证码 849201"))
	pushReq.Header.Set("X-Sync-Room", room)
	pushReq.Header.Set("Authorization", "Bearer "+token)
	pushReq.Header.Set("Content-Type", "text/plain; charset=utf-8")
	pushReq.Header.Set("X-Device-Name", "iPhone 16 Pro")
	pushResp, err := http.DefaultClient.Do(pushReq)
	if err != nil {
		t.Fatal(err)
	}
	pushResp.Body.Close()
	if pushResp.StatusCode != http.StatusOK {
		t.Fatalf("快捷指令文本推送失败: %d", pushResp.StatusCode)
	}

	// 拉取最新文本
	latestReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/shortcuts/latest", nil)
	latestReq.Header.Set("X-Sync-Room", room)
	latestReq.Header.Set("Authorization", "Bearer "+token)
	latestResp, err := http.DefaultClient.Do(latestReq)
	if err != nil {
		t.Fatal(err)
	}
	latestText, _ := io.ReadAll(latestResp.Body)
	latestResp.Body.Close()
	if string(latestText) != "来自 iPhone 快捷指令的验证码 849201" {
		t.Fatalf("快捷指令拉取结果异常: %q", string(latestText))
	}

	// 推送图片二进制（模拟 iOS 快捷指令带 application/octet-stream 依靠魔数自动识别 PNG）
	pngHeader := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0x03}
	imgReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/shortcuts/push", bytes.NewReader(pngHeader))
	imgReq.Header.Set("X-Sync-Room", room)
	imgReq.Header.Set("Authorization", "Bearer "+token)
	imgReq.Header.Set("Content-Type", "application/octet-stream")
	imgResp, err := http.DefaultClient.Do(imgReq)
	if err != nil {
		t.Fatal(err)
	}
	var saved SyncEnvelope
	_ = json.NewDecoder(imgResp.Body).Decode(&saved)
	imgResp.Body.Close()
	if imgResp.StatusCode != http.StatusOK || saved.BlobID == "" || saved.ContentType != "image/png" {
		t.Fatalf("快捷指令图片魔数推送失败: status=%d env=%+v", imgResp.StatusCode, saved)
	}

	// Mac 端更新纯内存最新热槽 → iOS 快捷指令 GET 直接拿回最新文本/图片
	putReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/api/v1/shortcuts/latest", strings.NewReader("来自 Mac 端复制的新文本"))
	putReq.Header.Set("X-Sync-Room", room)
	putReq.Header.Set("Authorization", "Bearer "+token)
	putReq.Header.Set("Content-Type", "text/plain; charset=utf-8")
	putResp, err := http.DefaultClient.Do(putReq)
	if err != nil {
		t.Fatal(err)
	}
	putResp.Body.Close()
	if putResp.StatusCode != http.StatusNoContent {
		t.Fatalf("更新快捷指令热槽失败: %d", putResp.StatusCode)
	}

	getLatest2, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/shortcuts/latest", nil)
	getLatest2.Header.Set("X-Sync-Room", room)
	getLatest2.Header.Set("Authorization", "Bearer "+token)
	latestResp2, err := http.DefaultClient.Do(getLatest2)
	if err != nil {
		t.Fatal(err)
	}
	latestBytes2, _ := io.ReadAll(latestResp2.Body)
	latestResp2.Body.Close()
	if string(latestBytes2) != "来自 Mac 端复制的新文本" {
		t.Fatalf("拉取 Mac 热槽文本异常: %q", string(latestBytes2))
	}
}

func TestShortcutSmartSyncEndpoint(t *testing.T) {
	ts, _, _ := newTestServer(t, 50, 2*1024*1024, "")
	room := "room_smart_sync_01"
	token := "token_smart_sync_0123456789abcdef"

	callSync := func(body []byte, ct string, query string) (int, string, []byte) {
		t.Helper()
		req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/shortcuts/sync"+query, bytes.NewReader(body))
		req.Header.Set("X-Sync-Room", room)
		req.Header.Set("Authorization", "Bearer "+token)
		if ct != "" {
			req.Header.Set("Content-Type", ct)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		out, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, resp.Header.Get("X-AnShot-Action"), out
	}

	// 1) Mac 先更新最新文本 → 手机空剪贴板（含 {"text":""} JSON）同步应自动拉取，绝不误推送 JSON 字符串
	putReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/api/v1/shortcuts/latest", strings.NewReader("来自 Mac 的最新文本 A"))
	putReq.Header.Set("X-Sync-Room", room)
	putReq.Header.Set("Authorization", "Bearer "+token)
	putReq.Header.Set("Content-Type", "text/plain; charset=utf-8")
	resp, err := http.DefaultClient.Do(putReq)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()

	code, action, body := callSync([]byte(`{"text":""}`), "application/json", "")
	if code != 200 || action != "pulled" || string(body) != "来自 Mac 的最新文本 A" {
		t.Fatalf("空 JSON 剪贴板应拉取 Mac 文本，实际 code=%d action=%q body=%q", code, action, string(body))
	}

	// 2) 手机未变再触发 → 应返回哨兵 noop，绝不重复推送
	code, action, body = callSync([]byte(`{"text":"来自 Mac 的最新文本 A"}`), "application/json", "")
	if code != 200 || action != "noop" || string(body) != shortcutSyncedSentinel {
		t.Fatalf("相同内容应 noop，实际 code=%d action=%q body=%q", code, action, string(body))
	}

	// 3) 手机复制新 URL 通过 JSON 推送 → 原样保存 URL，不被抓成 HTML
	code, action, body = callSync([]byte(`{"text":"https://github.com/zzhang-AL/anShot"}`), "application/json", "")
	if code != 200 || action != "pushed" || string(body) != shortcutSyncedSentinel {
		t.Fatalf("手机 URL JSON 应自动推送，实际 code=%d action=%q body=%q", code, action, string(body))
	}

	// 4) Mac 更新为新文本 C，而手机剪贴板仍停留在旧的 URL → 自动拉取 C
	putReq2, _ := http.NewRequest(http.MethodPut, ts.URL+"/api/v1/shortcuts/latest", strings.NewReader("Mac 新复制内容 C"))
	putReq2.Header.Set("X-Sync-Room", room)
	putReq2.Header.Set("Authorization", "Bearer "+token)
	putReq2.Header.Set("Content-Type", "text/plain; charset=utf-8")
	resp2, err := http.DefaultClient.Do(putReq2)
	if err != nil {
		t.Fatal(err)
	}
	resp2.Body.Close()

	code, action, body = callSync([]byte(`{"text":"https://github.com/zzhang-AL/anShot"}`), "application/json", "")
	if code != 200 || action != "pulled" || string(body) != "Mac 新复制内容 C" {
		t.Fatalf("手机未变且 Mac 更新时应自动拉取，实际 code=%d action=%q body=%q", code, action, string(body))
	}

	// 5) 图片重编码防回环：Mac 放入 PNG，手机先拉取，再上传同一画面重编码后的 JPEG，应识别为同一张图返回 noop
	img := image.NewRGBA(image.Rect(0, 0, 64, 64))
	for y := 0; y < 64; y++ {
		for x := 0; x < 64; x++ {
			if x < 32 && y < 32 {
				img.Set(x, y, color.RGBA{R: 20, G: 30, B: 50, A: 255})
			} else {
				img.Set(x, y, color.RGBA{R: 230, G: 240, B: 250, A: 255})
			}
		}
	}
	var pngBuf, jpgBuf bytes.Buffer
	_ = png.Encode(&pngBuf, img)
	_ = jpeg.Encode(&jpgBuf, img, &jpeg.Options{Quality: 85})

	putImgReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/api/v1/shortcuts/latest", bytes.NewReader(pngBuf.Bytes()))
	putImgReq.Header.Set("X-Sync-Room", room)
	putImgReq.Header.Set("Authorization", "Bearer "+token)
	putImgReq.Header.Set("Content-Type", "image/png")
	respImg, err := http.DefaultClient.Do(putImgReq)
	if err != nil {
		t.Fatal(err)
	}
	respImg.Body.Close()

	code, action, body = callSync([]byte("Mac 新复制内容 C"), "text/plain; charset=utf-8", "")
	if code != 200 || action != "pulled" || len(body) != pngBuf.Len() {
		t.Fatalf("应拉取 Mac 新 PNG，实际 code=%d action=%q len=%d", code, action, len(body))
	}

	code, action, body = callSync(jpgBuf.Bytes(), "application/octet-stream", "")
	if code != 200 || action != "noop" || string(body) != shortcutSyncedSentinel {
		t.Fatalf("iOS 重编码同图应识别防回环返回 noop，实际 code=%d action=%q body=%q", code, action, string(body))
	}

	// 6) 共享菜单强制推送 force=push
	code, action, body = callSync([]byte("来自相册/浏览器共享直传"), "text/plain; charset=utf-8", "?force=push")
	if code != 200 || action != "pushed" || string(body) != shortcutSyncedSentinel {
		t.Fatalf("force=push 应强制推送，实际 code=%d action=%q", code, action)
	}

	// 7) v=2 协议返回区分哨兵（__ANSHOT_PUSHED__ / __ANSHOT_NOOP__），供新版 iOS 快捷指令展示精确横幅反馈
	code, action, body = callSync([]byte(`{"text":"来自 v2 快捷指令的新内容"}`), "application/json", "?v=2")
	if code != 200 || action != "pushed" || string(body) != shortcutPushedSentinel {
		t.Fatalf("v=2 推送应返回 __ANSHOT_PUSHED__，实际 code=%d action=%q body=%q", code, action, string(body))
	}
	code, action, body = callSync([]byte(`{"text":"来自 v2 快捷指令的新内容"}`), "application/json", "?v=2")
	if code != 200 || action != "noop" || string(body) != shortcutNoopSentinel {
		t.Fatalf("v=2 重复同步应返回 __ANSHOT_NOOP__，实际 code=%d action=%q body=%q", code, action, string(body))
	}
}

func TestShortcutPushUUIDAndDuplicateSuppression(t *testing.T) {
	ts, store, _ := newTestServer(t, 50, 1024*1024, "")
	room := "room_shortcut_dedup_01"
	token := "token_shortcut_dedup_0123456789"

	pushOnce := func(text string) SyncEnvelope {
		t.Helper()
		req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/shortcuts/push", strings.NewReader(text))
		req.Header.Set("X-Sync-Room", room)
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "text/plain; charset=utf-8")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("push 失败: %d", resp.StatusCode)
		}
		var env SyncEnvelope
		if err := json.NewDecoder(resp.Body).Decode(&env); err != nil {
			t.Fatalf("解码失败: %v", err)
		}
		return env
	}

	first := pushOnce("连点防重测试 9527")
	// 必须是标准 36 位带连字符 UUID，确保 macOS UUID(uuidString:) 可稳定解析
	if len(first.ID) != 36 || strings.Count(first.ID, "-") != 4 {
		t.Fatalf("服务端应生成标准 UUIDv4，实际 ID=%q", first.ID)
	}

	// 短时间内再次推送相同文本（含首尾空白差异）应复用同一信封，房间中仅存 1 条
	second := pushOnce("  连点防重测试 9527 \r\n")
	if second.ID != first.ID || second.Seq != first.Seq {
		t.Fatalf("短时重复推送应复用原信封，first=%+v second=%+v", first, second)
	}
	items, _, err := store.ListSince(room, token, 0, 50)
	if err != nil {
		t.Fatal(err)
	}
	if len(items) != 1 {
		t.Fatalf("房间内应只有 1 条去重后的记录，实际 %d 条", len(items))
	}
}

func TestWebSocketManifestReconcileAndPeerLanAnnounce(t *testing.T) {
	ts, _, _ := newTestServer(t, 100, 1024*1024, "")
	wsBase := "ws" + strings.TrimPrefix(ts.URL, "http")
	room := "room_reconcile_demo_001"
	token := "token_reconcile_demo_0123456789abcdef"

	mac := dialTestWS(t, wsBase+"/ws?room="+room+"&token="+token+"&deviceId=mac-1&deviceName=Mac&platform=macos")
	defer mac.Close()
	_ = mac.ReadUntilType(t, "hello", 2*time.Second)

	phone := dialTestWS(t, wsBase+"/ws?room="+room+"&token="+token+"&deviceId=and-1&deviceName=Pixel&platform=android")
	defer phone.Close()
	_ = phone.ReadUntilType(t, "hello", 2*time.Second)
	// 新连入客户端已在 hello 帧拿到最新 peers，不再向其重复下发首帧 presence；但已在线的 mac 会收到 phone 加入的 presence
	_ = mac.ReadUntilType(t, "presence", 2*time.Second)

	// 1) Mac 通过 announce 上报局域网直传端点（同时混入非法公网/回环/带路径/https 地址，服务端必须严格过滤只保留私网 http IPv4）
	mac.WriteJSON(t, map[string]any{
		"type": "announce",
		"lanEndpoints": []string{
			"http://192.168.31.20:8787/",
			"http://127.0.0.1:8787",
			"https://evil.example.com:8787",
			"http://192.168.31.21:8787/evil?q=1",
			"http://169.254.169.254:80",
			"http://100.64.0.1:8787",
		},
	})
	pres := phone.ReadUntilType(t, "presence", 2*time.Second)
	if pres.PeerLanEndpoints == nil || len(*pres.PeerLanEndpoints) != 1 || (*pres.PeerLanEndpoints)[0].DeviceID != "mac-1" {
		t.Fatalf("手机应收到 Mac 的局域网直传端点，实际: %+v", pres.PeerLanEndpoints)
	}
	if len((*pres.PeerLanEndpoints)[0].Endpoints) != 1 || (*pres.PeerLanEndpoints)[0].Endpoints[0] != "http://192.168.31.20:8787" {
		t.Fatalf("服务端应过滤公网/回环/带路径地址只保留私网 LAN URL，实际: %+v", (*pres.PeerLanEndpoints)[0].Endpoints)
	}

	// 2) 服务端写入 2 条记录（大写 UUID 与删除墓碑），验证 manifest 大小写无关对账、墓碑粘性与忽略客户端孤儿墓碑
	now := time.Now().UnixMilli()
	mac.WriteJSON(t, map[string]any{
		"type": "push",
		"item": map[string]any{
			"id":        "550E8400-E29B-41D4-A716-446655440000",
			"op":        "upsert",
			"encrypted": true,
			"payload":   "c2VydmVyLW9ubHk=",
			"createdAt": now,
		},
	})
	_ = mac.ReadUntilType(t, "ack", 2*time.Second)
	_ = phone.ReadUntilType(t, "event", 2*time.Second)

	mac.WriteJSON(t, map[string]any{
		"type": "push",
		"item": map[string]any{
			"id":        "item-server-only",
			"op":        "upsert",
			"encrypted": true,
			"payload":   "c2VydmVyLW9ubHk=",
			"createdAt": now,
		},
	})
	_ = mac.ReadUntilType(t, "ack", 2*time.Second)
	_ = phone.ReadUntilType(t, "event", 2*time.Second)

	mac.WriteJSON(t, map[string]any{
		"type": "push",
		"item": map[string]any{
			"id":        "item-deleted",
			"op":        "delete",
			"encrypted": false,
			"createdAt": now + 100,
		},
	})
	_ = mac.ReadUntilType(t, "ack", 2*time.Second)
	_ = phone.ReadUntilType(t, "event", 2*time.Second)

	// 即使客户端以更大时间戳尝试 upsert 复活已删除墓碑，服务端必须拒绝且不广播
	mac.WriteJSON(t, map[string]any{
		"type": "push",
		"item": map[string]any{
			"id":        "item-deleted",
			"op":        "upsert",
			"encrypted": true,
			"payload":   "em9tYmll",
			"createdAt": now + 9999,
		},
	})
	ackZombie := mac.ReadUntilType(t, "ack", 2*time.Second)
	if ackZombie.Item == nil || ackZombie.Item.Op != "delete" {
		t.Fatalf("已删除墓碑不得被更大时间戳 upsert 复活，实际: %+v", ackZombie.Item)
	}

	// 模拟手机在断网期间产生了 item-offline-lan、有孤儿删除墓碑 client-orphan-del、小写匹配已知 UUID、仍持有未删的 item-deleted 且缺少 item-server-only
	phone.WriteJSON(t, map[string]any{
		"type": "manifest",
		"manifest": []map[string]any{
			{"id": "550e8400-e29b-41d4-a716-446655440000", "updatedAt": now, "op": "upsert"},
			{"id": "item-deleted", "updatedAt": now + 5000, "op": "upsert"},
			{"id": "item-offline-lan", "updatedAt": now + 200, "op": "upsert"},
			{"id": "client-orphan-del", "updatedAt": now + 300, "op": "delete"},
		},
	})
	rec := phone.ReadUntilType(t, "reconcile", 2*time.Second)
	if len(rec.Items) != 2 {
		t.Fatalf("reconcile.items 应仅补发 item-server-only 与 item-deleted 墓碑（跳过大小写匹配已知 UUID），实际 %+v", rec.Items)
	}
	if len(rec.MissingIDs) != 1 || rec.MissingIDs[0] != "item-offline-lan" {
		t.Fatalf("reconcile.missingIds 应仅要求补推 item-offline-lan（跳过孤儿 delete 与已删墓碑），实际 %+v", rec.MissingIDs)
	}

	// 3) Mac 清空 announce 后，服务端必须显式下发非 nil 的空数组 peerLanEndpoints:[] 以通知客户端清理缓存
	mac.WriteJSON(t, map[string]any{
		"type":         "announce",
		"lanEndpoints": []string{},
	})
	clearedPres := phone.ReadUntilType(t, "presence", 2*time.Second)
	if clearedPres.PeerLanEndpoints == nil || len(*clearedPres.PeerLanEndpoints) != 0 {
		t.Fatalf("清空局域网端点后服务端应显式下发空数组 [] 而非省略字段，实际: %+v", clearedPres.PeerLanEndpoints)
	}
}

func TestWave1APerformanceAndSecurityContracts(t *testing.T) {
	ts, store, _ := newTestServer(t, 100, 1024*1024, "")

	// 1) 嵌入式 PWA 静态资源应支持 ETag / 304 Not Modified 与预压缩 gzip
	req1, _ := http.NewRequest(http.MethodGet, ts.URL+"/m/crypto.js", nil)
	req1.Header.Set("Accept-Encoding", "gzip")
	transport := &http.Transport{DisableCompression: true}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport}
	resp1, err := client.Do(req1)
	if err != nil {
		t.Fatal(err)
	}
	body1, _ := io.ReadAll(resp1.Body)
	resp1.Body.Close()
	if resp1.StatusCode != http.StatusOK {
		t.Fatalf("期望 200，实际 %d", resp1.StatusCode)
	}
	etag := resp1.Header.Get("ETag")
	if etag == "" {
		t.Fatalf("静态资源缺少 ETag 响应头")
	}
	if resp1.Header.Get("Content-Encoding") != "gzip" || len(body1) < 2 || body1[0] != 0x1f || body1[1] != 0x8b {
		t.Fatalf("期望返回 gzip 预压缩载荷，实际 Content-Encoding=%q len=%d", resp1.Header.Get("Content-Encoding"), len(body1))
	}

	req304, _ := http.NewRequest(http.MethodGet, ts.URL+"/m/crypto.js", nil)
	req304.Header.Set("If-None-Match", etag)
	resp304, err := client.Do(req304)
	if err != nil {
		t.Fatal(err)
	}
	resp304.Body.Close()
	if resp304.StatusCode != http.StatusNotModified {
		t.Fatalf("带匹配 ETag 应返回 304，实际 %d", resp304.StatusCode)
	}

	// 2) GET /api/v1/blobs/{id} 对不存在的房间不得隐式创建垃圾房间
	blobReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/blobs/nonexistent_blob_1", nil)
	blobReq.Header.Set("X-Sync-Room", "ghost_room_00001")
	blobReq.Header.Set("Authorization", "Bearer ghost_token_0123456789abcdef")
	blobResp, err := http.DefaultClient.Do(blobReq)
	if err != nil {
		t.Fatal(err)
	}
	blobResp.Body.Close()
	if blobResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("不存在房间的 Blob GET 应返回 401（拒绝且不泄露房间是否存在），实际 %d", blobResp.StatusCode)
	}
	store.mu.RLock()
	_, created := store.rooms["ghost_room_00001"]
	store.mu.RUnlock()
	if created {
		t.Fatalf("只读 Blob GET 不得在内存中创建不存在的垃圾房间")
	}
}
