//go:build windows

// SPDX-License-Identifier: GPL-3.0-only
package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/xml"
	"flag"
	"fmt"
	"image"
	"image/jpeg"
	"io"
	"log"
	"net"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"
)

const (
	inputMouse    = 0
	inputKeyboard = 1

	keyEventfKeyUp   = 0x0002
	keyEventfUnicode = 0x0004

	mouseEventfMove       = 0x0001
	mouseEventfLeftDown   = 0x0002
	mouseEventfLeftUp     = 0x0004
	mouseEventfRightDown  = 0x0008
	mouseEventfRightUp    = 0x0010
	mouseEventfMiddleDown = 0x0020
	mouseEventfMiddleUp   = 0x0040
	mouseEventfWheel      = 0x0800

	srccopy      = 0x00CC0020
	captureblt   = 0x40000000
	dibRGBColors = 0

	smCXScreen        = 0
	smCYScreen        = 1
	smXVVirtualScreen = 76
	smYVVirtualScreen = 77
	smCXVirtualScreen = 78
	smCYVirtualScreen = 79

	maxFrameLength     = 32 * 1024 * 1024
	maxTextFrameLength = 256 * 1024
	maxUSBPacket       = 32 * 1024 * 1024
	maxWriteChunk      = 16 * 1024
	maxJPEGBytes       = 2 * 1024 * 1024

	maxCommandScriptBytes      = 64 * 1024
	minCommandFrameLength      = 1 + 6 + 1
	maxCommandFrameLength      = 1 + 6 + maxCommandScriptBytes
	maxCommandOutputBytes      = 256 * 1024
	maxConcurrentCommands      = 4
	defaultCommandTimeoutSec   = 60
	maxCommandTimeoutSec       = 600
	commandFlagTruncated       = 1
	powerShellOutputEncodingPs = "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; $OutputEncoding=[System.Text.Encoding]::UTF8; "

	opText          = 0x01
	opKey           = 0x02
	opMouseMove     = 0x03
	opMouseButton   = 0x04
	opWheel         = 0x05
	opStop          = 0x06
	opPing          = 0x07
	opScreenshot    = 0x08
	opRunCommand    = 0x09
	opPong          = 0x87
	opJPEG          = 0x88
	opCommandResult = 0x89
)

var (
	user32 = syscall.NewLazyDLL("user32.dll")
	gdi32  = syscall.NewLazyDLL("gdi32.dll")
)

var (
	procSetProcessDPIAware = user32.NewProc("SetProcessDPIAware")
	procSendInput          = user32.NewProc("SendInput")
	procGetDC              = user32.NewProc("GetDC")
	procReleaseDC          = user32.NewProc("ReleaseDC")
	procGetSystemMetrics   = user32.NewProc("GetSystemMetrics")
	procCreateCompatibleDC = gdi32.NewProc("CreateCompatibleDC")
	procCreateDIBSection   = gdi32.NewProc("CreateDIBSection")
	procSelectObject       = gdi32.NewProc("SelectObject")
	procBitBlt             = gdi32.NewProc("BitBlt")
	procGdiFlush           = gdi32.NewProc("GdiFlush")
	procDeleteObject       = gdi32.NewProc("DeleteObject")
	procDeleteDC           = gdi32.NewProc("DeleteDC")
)

var (
	writeFrameMu     sync.Mutex
	commandSemaphore = make(chan struct{}, maxConcurrentCommands)
)

type usbHeader struct {
	length  uint32
	version uint32
	message uint32
	tag     uint32
}

// writeAll 处理 TCP 短写。
func writeAll(w io.Writer, data []byte) error {
	for len(data) > 0 {
		n, err := w.Write(data)
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
		data = data[n:]
	}
	return nil
}

func writeUSBMessage(conn net.Conn, version, message, tag uint32, payload []byte) error {
	header := make([]byte, 16)
	binary.LittleEndian.PutUint32(header[0:4], uint32(16+len(payload)))
	binary.LittleEndian.PutUint32(header[4:8], version)
	binary.LittleEndian.PutUint32(header[8:12], message)
	binary.LittleEndian.PutUint32(header[12:16], tag)
	if err := writeAll(conn, header); err != nil {
		return err
	}
	return writeAll(conn, payload)
}

func readUSBMessage(conn net.Conn) (usbHeader, []byte, error) {
	var h usbHeader
	raw := make([]byte, 16)
	if _, err := io.ReadFull(conn, raw); err != nil {
		return h, nil, err
	}
	h.length = binary.LittleEndian.Uint32(raw[0:4])
	h.version = binary.LittleEndian.Uint32(raw[4:8])
	h.message = binary.LittleEndian.Uint32(raw[8:12])
	h.tag = binary.LittleEndian.Uint32(raw[12:16])
	if h.length < 16 || h.length > maxUSBPacket {
		return h, nil, fmt.Errorf("非法 usbmux 包长度: %d", h.length)
	}
	payload := make([]byte, int(h.length-16))
	if _, err := io.ReadFull(conn, payload); err != nil {
		return h, nil, err
	}
	return h, payload, nil
}

// intAfterKey 只提取 plist XML 中指定 key 后面的 integer/string 值，避免引入第三方 plist 库。
func intAfterKey(data []byte, wanted string) (int64, bool, error) {
	dec := xml.NewDecoder(bytes.NewReader(data))
	for {
		tok, err := dec.Token()
		if err != nil {
			if err == io.EOF {
				return 0, false, nil
			}
			return 0, false, err
		}
		se, ok := tok.(xml.StartElement)
		if !ok || se.Name.Local != "key" {
			continue
		}
		var key string
		if err := dec.DecodeElement(&key, &se); err != nil {
			return 0, false, err
		}
		if strings.TrimSpace(key) != wanted {
			continue
		}
		for {
			tok, err = dec.Token()
			if err != nil {
				return 0, false, err
			}
			se, ok = tok.(xml.StartElement)
			if !ok {
				continue
			}
			if se.Name.Local != "integer" && se.Name.Local != "string" {
				return 0, false, fmt.Errorf("key %s 的值不是整数", wanted)
			}
			var value string
			if err := dec.DecodeElement(&value, &se); err != nil {
				return 0, false, err
			}
			n, err := strconv.ParseInt(strings.TrimSpace(value), 10, 64)
			if err != nil {
				return 0, false, err
			}
			return n, true, nil
		}
	}
}

// listDeviceID 使用临时 socket 查询设备。查询和连接分 socket 符合 usbmuxd 的常见用法。
func listDeviceID() (uint32, error) {
	conn, err := net.DialTimeout("tcp", "127.0.0.1:27015", 5*time.Second)
	if err != nil {
		return 0, fmt.Errorf("连接 AMDS 27015 失败: %w", err)
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(15 * time.Second)); err != nil {
		return 0, err
	}

	request := `<?xml version="1.0" encoding="UTF-8"?>` +
		`<plist version="1.0"><dict>` +
		`<key>MessageType</key><string>ListDevices</string>` +
		`<key>ClientVersionString</key><string>offhand-receiver</string>` +
		`<key>ProgName</key><string>offhand-receiver</string>` +
		`</dict></plist>`
	if err := writeUSBMessage(conn, 1, 8, 1, []byte(request)); err != nil {
		return 0, err
	}
	h, payload, err := readUSBMessage(conn)
	if err != nil {
		return 0, err
	}
	if h.message != 8 {
		return 0, fmt.Errorf("ListDevices 返回非 plist 消息: %d", h.message)
	}
	id, ok, err := intAfterKey(payload, "DeviceID")
	if err != nil {
		return 0, err
	}
	if !ok || id <= 0 || id > int64(^uint32(0)) {
		return 0, fmt.Errorf("未发现可用 iPhone，请检查 USB 数据线、Apple 驱动和设备信任")
	}
	return uint32(id), nil
}

func dialDeviceUSB(port int) (net.Conn, error) {
	deviceID, err := listDeviceID()
	if err != nil {
		return nil, err
	}

	conn, err := net.DialTimeout("tcp", "127.0.0.1:27015", 5*time.Second)
	if err != nil {
		return nil, fmt.Errorf("连接 AMDS 失败: %w", err)
	}
	if err := conn.SetDeadline(time.Now().Add(15 * time.Second)); err != nil {
		conn.Close()
		return nil, err
	}

	// usbmux 历史协议把端口按大端端口字节序放入整数；47821=0xBACD，交换后为 0xCDBA。
	p := port
	swappedPort := ((p & 0xff) << 8) | ((p >> 8) & 0xff)
	request := fmt.Sprintf(
		`<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>`+
			`<key>MessageType</key><string>Connect</string>`+
			`<key>DeviceID</key><integer>%d</integer>`+
			`<key>PortNumber</key><integer>%d</integer>`+
			`</dict></plist>`,
		deviceID, swappedPort,
	)
	if err := writeUSBMessage(conn, 1, 8, 1, []byte(request)); err != nil {
		conn.Close()
		return nil, err
	}
	h, payload, err := readUSBMessage(conn)
	if err != nil {
		conn.Close()
		return nil, err
	}

	var result uint32
	switch h.message {
	case 8:
		n, ok, err := intAfterKey(payload, "Number")
		if err != nil || !ok || n < 0 || n > int64(^uint32(0)) {
			conn.Close()
			return nil, fmt.Errorf("Connect 响应无效: Number=%d, 存在=%v, err=%v", n, ok, err)
		}
		result = uint32(n)
	case 1:
		// 兼容返回旧式 Result 包的实现。
		if len(payload) < 4 {
			conn.Close()
			return nil, fmt.Errorf("Connect Result 包长度不足")
		}
		result = binary.LittleEndian.Uint32(payload[:4])
	default:
		conn.Close()
		return nil, fmt.Errorf("Connect 返回未知消息类型: %d", h.message)
	}
	if result != 0 {
		conn.Close()
		return nil, fmt.Errorf("usbmux Connect 失败，结果码=%d（确认 App 正在监听 %d）", result, port)
	}

	// Connect 成功后不能再读写 usbmux 包头；此 socket 剩余字节就是手机端口 TCP 字节流。
	if err := conn.SetDeadline(time.Time{}); err != nil {
		conn.Close()
		return nil, err
	}
	log.Printf("已通过 usbmux 连接 DeviceID=%d 的手机端口 %d", deviceID, port)
	return conn, nil
}

// writeFrame 分块写帧，并为整次回写设置超时；函数返回前一定尝试清除写超时。
// 全局互斥覆盖加锁、写超时设置、所有分块写入以及写超时清除，避免并发回写交错。
func writeFrame(conn net.Conn, opcode byte, payload []byte) (retErr error) {
	writeFrameMu.Lock()
	defer writeFrameMu.Unlock()

	length := len(payload) + 1
	if length > maxFrameLength {
		return fmt.Errorf("帧过大: %d", length)
	}

	buf := make([]byte, 5+len(payload))
	binary.BigEndian.PutUint32(buf[:4], uint32(length))
	buf[4] = opcode
	copy(buf[5:], payload)

	if err := conn.SetWriteDeadline(time.Now().Add(30 * time.Second)); err != nil {
		return fmt.Errorf("设置写超时失败: %w", err)
	}
	defer func() {
		if err := conn.SetWriteDeadline(time.Time{}); err != nil && retErr == nil {
			retErr = fmt.Errorf("清除写超时失败: %w", err)
		}
	}()

	for offset := 0; offset < len(buf); {
		chunkEnd := offset + maxWriteChunk
		if chunkEnd > len(buf) {
			chunkEnd = len(buf)
		}
		for offset < chunkEnd {
			n, err := conn.Write(buf[offset:chunkEnd])
			if n > 0 {
				offset += n
			}
			if err != nil {
				return fmt.Errorf("写帧失败（opcode=0x%02X）: %w", opcode, err)
			}
			if n == 0 {
				return io.ErrShortWrite
			}
		}
	}
	return nil
}

// frameReader 为每个会话独占缓冲区。只有确认完整帧头合理后才按 length 读取 body，
// 因而文本内容里的任意字节都不会被当作新帧头扫描。
type frameReader struct {
	conn       net.Conn
	buf        []byte
	readBuf    []byte
	pendingErr error
	dropped    int64
}

func newFrameReader(conn net.Conn) *frameReader {
	return &frameReader{
		conn:    conn,
		readBuf: make([]byte, 32*1024),
	}
}

// fill 使用 conn.Read 填充缓冲区。读同时返回数据和错误时，先保留数据供帧解析使用。
func (r *frameReader) fill(n int) error {
	for len(r.buf) < n {
		if r.pendingErr != nil {
			return r.pendingErr
		}
		want := n - len(r.buf)
		if want < 4096 {
			want = 4096
		}
		if want > len(r.readBuf) {
			want = len(r.readBuf)
		}
		m, err := r.conn.Read(r.readBuf[:want])
		if m > 0 {
			r.buf = append(r.buf, r.readBuf[:m]...)
			if err != nil {
				r.pendingErr = err
			}
			continue
		}
		if err != nil {
			return err
		}
	}
	return nil
}

func (r *frameReader) dropByte() {
	r.buf = r.buf[1:]
	r.dropped++
}

func (r *frameReader) nextFrame() (byte, []byte, error) {
	for {
		if err := r.fill(4); err != nil {
			return 0, nil, err
		}
		length := binary.BigEndian.Uint32(r.buf[0:4])
		if length < 1 || length > maxFrameLength {
			r.dropByte()
			continue
		}

		if err := r.fill(5); err != nil {
			return 0, nil, err
		}
		opcode := r.buf[4]
		total := 0

		switch opcode {
		case opText:
			// length 包含 opcode 字节，文本 length 字段本身上限为 256 KiB。
			if length > maxTextFrameLength {
				r.dropByte()
				continue
			}
			total = 4 + int(length)
		case opKey:
			if length != 3 {
				r.dropByte()
				continue
			}
			total = 7
		case opMouseMove:
			if length != 5 {
				r.dropByte()
				continue
			}
			total = 9
		case opMouseButton:
			if length != 2 {
				r.dropByte()
				continue
			}
			total = 6
		case opWheel:
			if length != 3 {
				r.dropByte()
				continue
			}
			total = 7
		case opStop, opPing:
			if length != 1 {
				r.dropByte()
				continue
			}
			total = 5
		case opScreenshot:
			if length != 4 {
				r.dropByte()
				continue
			}
			total = 8
			// width 和 quality 位于截图请求的固定三字节负载中，收齐后再判定帧头。
			if err := r.fill(total); err != nil {
				return 0, nil, err
			}
			width := binary.BigEndian.Uint16(r.buf[5:7])
			quality := r.buf[7]
			if width > 4096 || quality > 100 {
				r.dropByte()
				continue
			}
		case opRunCommand:
			// length 含 opcode；payload 至少为固定 6 字节加一个非空命令字节。
			if length < minCommandFrameLength || length > maxCommandFrameLength {
				r.dropByte()
				continue
			}
			total = 4 + int(length)
		default:
			r.dropByte()
			continue
		}

		// 帧头合理但 body 尚未到齐时继续读取，不做重同步，也不扫描 body。
		if err := r.fill(total); err != nil {
			return 0, nil, err
		}
		payloadLen := int(length) - 1
		payload := make([]byte, payloadLen)
		copy(payload, r.buf[5:total])
		r.buf = r.buf[total:]

		if r.dropped > 0 {
			log.Printf("帧重同步完成：累计丢弃 %d 字节，恢复对齐到 opcode=0x%02X", r.dropped, opcode)
			r.dropped = 0
		}
		return opcode, payload, nil
	}
}

// Windows INPUT 使用字节布局构造：x64 为 40 字节且联合体偏移 8，x86 为 28 字节且偏移 4。
// 鼠标联合体写 MOUSEINPUT，键盘联合体写 KEYBDINPUT，未使用字段保持零值。
func inputSizeAndOffset() (int, int) {
	if unsafe.Sizeof(uintptr(0)) == 8 {
		return 40, 8
	}
	return 28, 4
}

func sendKeyboardInput(vk, scan uint16, flags uint32) error {
	size, offset := inputSizeAndOffset()
	buf := make([]byte, size)
	binary.LittleEndian.PutUint32(buf[0:4], inputKeyboard)
	binary.LittleEndian.PutUint16(buf[offset:offset+2], vk)
	binary.LittleEndian.PutUint16(buf[offset+2:offset+4], scan)
	binary.LittleEndian.PutUint32(buf[offset+4:offset+8], flags)

	r, _, callErr := procSendInput.Call(
		1,
		uintptr(unsafe.Pointer(&buf[0])),
		uintptr(size),
	)
	if r != 1 {
		return fmt.Errorf("SendInput 键盘失败，返回值=%d: %v", r, callErr)
	}
	return nil
}

func sendVK(vk uint16, flags uint32) error {
	return sendKeyboardInput(vk, 0, flags)
}

func sendMouseInput(dx, dy int32, mouseData, flags uint32) error {
	size, offset := inputSizeAndOffset()
	buf := make([]byte, size)
	binary.LittleEndian.PutUint32(buf[0:4], inputMouse)
	binary.LittleEndian.PutUint32(buf[offset:offset+4], uint32(dx))
	binary.LittleEndian.PutUint32(buf[offset+4:offset+8], uint32(dy))
	binary.LittleEndian.PutUint32(buf[offset+8:offset+12], mouseData)
	binary.LittleEndian.PutUint32(buf[offset+12:offset+16], flags)

	r, _, callErr := procSendInput.Call(
		1,
		uintptr(unsafe.Pointer(&buf[0])),
		uintptr(size),
	)
	if r != 1 {
		return fmt.Errorf("SendInput 鼠标失败，返回值=%d: %v", r, callErr)
	}
	return nil
}

type inputState struct {
	mouse byte
	keys  map[uint16]bool
}

func newInputState() *inputState {
	return &inputState{keys: make(map[uint16]bool)}
}

func (s *inputState) pressKey(vk uint16) error {
	if err := sendVK(vk, 0); err != nil {
		return err
	}
	s.keys[vk] = true
	return nil
}

func (s *inputState) releaseKey(vk uint16) error {
	if err := sendVK(vk, keyEventfKeyUp); err != nil {
		return err
	}
	delete(s.keys, vk)
	return nil
}

func (s *inputState) setMouseMask(mask byte) error {
	mask &= 0x07
	oldMask := s.mouse
	type buttonDef struct {
		bit  byte
		down uint32
		up   uint32
	}
	buttons := []buttonDef{
		{1, mouseEventfLeftDown, mouseEventfLeftUp},
		{2, mouseEventfRightDown, mouseEventfRightUp},
		{4, mouseEventfMiddleDown, mouseEventfMiddleUp},
	}

	var firstErr error
	for _, b := range buttons {
		wasDown := s.mouse&b.bit != 0
		wantDown := mask&b.bit != 0
		if wasDown == wantDown {
			continue
		}
		flag := b.up
		if wantDown {
			flag = b.down
		}
		if err := sendMouseInput(0, 0, 0, flag); err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		if wantDown {
			s.mouse |= b.bit
		} else {
			s.mouse &^= b.bit
		}
	}

	if s.mouse != oldMask {
		log.Printf(
			"鼠标键状态变化：mask 0x%02X -> 0x%02X（左/右/中位=%d/%d/%d）",
			oldMask, s.mouse, s.mouse&1, (s.mouse>>1)&1, (s.mouse>>2)&1,
		)
	}
	return firstErr
}

func (s *inputState) combo(modifier, vk byte) error {
	// modifier 位定义：1=Ctrl，2=Shift，4=Alt，8=Win。
	var modifiers []uint16
	if modifier&1 != 0 {
		modifiers = append(modifiers, 0x11)
	}
	if modifier&2 != 0 {
		modifiers = append(modifiers, 0x10)
	}
	if modifier&4 != 0 {
		modifiers = append(modifiers, 0x12)
	}
	if modifier&8 != 0 {
		modifiers = append(modifiers, 0x5B)
	}

	for _, vkMod := range modifiers {
		if err := s.pressKey(vkMod); err != nil {
			s.releaseAll()
			return err
		}
	}
	if err := s.pressKey(uint16(vk)); err != nil {
		s.releaseAll()
		return err
	}
	if err := s.releaseKey(uint16(vk)); err != nil {
		s.releaseAll()
		return err
	}
	for i := len(modifiers) - 1; i >= 0; i-- {
		if err := s.releaseKey(modifiers[i]); err != nil {
			s.releaseAll()
			return err
		}
	}
	return nil
}

func sendUnicodeText(text string) error {
	// KEYEVENTF_UNICODE 使用 wScan 传 UTF-16 code unit；代理项对按顺序连续发送。
	units := utf16.Encode([]rune(text))
	for _, u := range units {
		if err := sendKeyboardInput(0, u, keyEventfUnicode); err != nil {
			return err
		}
		if err := sendKeyboardInput(0, u, keyEventfUnicode|keyEventfKeyUp); err != nil {
			sendKeyboardInput(0, u, keyEventfUnicode|keyEventfKeyUp)
			return err
		}
	}
	return nil
}

// releaseAll 只释放 state 明确记录为按下的键和鼠标键；状态为空时绝不发送任何输入。
func (s *inputState) releaseAll() error {
	var firstErr error
	for vk := range s.keys {
		if err := s.releaseKey(vk); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	if err := s.setMouseMask(0); err != nil && firstErr == nil {
		firstErr = err
	}
	return firstErr
}

func systemMetric(index int) int {
	r, _, _ := procGetSystemMetrics.Call(uintptr(index))
	return int(int32(r))
}

func captureScreen() (*image.NRGBA, error) {
	originX := systemMetric(smXVVirtualScreen)
	originY := systemMetric(smYVVirtualScreen)
	w := systemMetric(smCXVirtualScreen)
	h := systemMetric(smCYVirtualScreen)

	// 虚拟屏原点可以为负；只有尺寸异常时才回退主屏，回退后源坐标也必须回到 (0,0)。
	if w <= 0 || h <= 0 || w > 20000 || h > 20000 {
		log.Printf("虚拟屏尺寸异常：%dx%d（原点 %d,%d），回退主屏", w, h, originX, originY)
		originX, originY = 0, 0
		w = systemMetric(smCXScreen)
		h = systemMetric(smCYScreen)
	}
	if w <= 0 || h <= 0 || w > 20000 || h > 20000 {
		return nil, fmt.Errorf("屏幕尺寸异常: %dx%d", w, h)
	}

	screenDC, _, _ := procGetDC.Call(0)
	if screenDC == 0 {
		return nil, fmt.Errorf("GetDC 失败")
	}
	defer procReleaseDC.Call(0, screenDC)

	memDC, _, _ := procCreateCompatibleDC.Call(screenDC)
	if memDC == 0 {
		return nil, fmt.Errorf("CreateCompatibleDC 失败")
	}
	defer procDeleteDC.Call(memDC)

	// BITMAPINFOHEADER=40 字节；负 biHeight 请求自顶向下的 32 位 BGRA，BI_RGB 表示无压缩。
	bmi := make([]byte, 40)
	binary.LittleEndian.PutUint32(bmi[0:4], 40)
	binary.LittleEndian.PutUint32(bmi[4:8], uint32(w))
	binary.LittleEndian.PutUint32(bmi[8:12], uint32(int32(-h)))
	binary.LittleEndian.PutUint16(bmi[12:14], 1)
	binary.LittleEndian.PutUint16(bmi[14:16], 32)
	binary.LittleEndian.PutUint32(bmi[16:20], 0)
	binary.LittleEndian.PutUint32(bmi[20:24], uint32(w*h*4))

	var bitsPtr unsafe.Pointer
	bitmap, _, callErr := procCreateDIBSection.Call(
		screenDC,
		uintptr(unsafe.Pointer(&bmi[0])),
		dibRGBColors,
		uintptr(unsafe.Pointer(&bitsPtr)),
		0,
		0,
	)
	if bitmap == 0 || bitsPtr == nil {
		if bitmap != 0 {
			procDeleteObject.Call(bitmap)
		}
		return nil, fmt.Errorf(
			"CreateDIBSection 失败（w=%d h=%d 原点=(%d,%d) bitmap=0x%X bitsPtr=%p）: %v",
			w, h, originX, originY, bitmap, bitsPtr, callErr,
		)
	}
	defer procDeleteObject.Call(bitmap)

	oldObject, _, callErr := procSelectObject.Call(memDC, bitmap)
	if oldObject == 0 {
		return nil, fmt.Errorf("SelectObject 选入位图失败（w=%d h=%d 原点=(%d,%d)）: %v", w, h, originX, originY, callErr)
	}
	selected := true
	defer func() {
		if selected {
			procSelectObject.Call(memDC, oldObject)
		}
	}()

	// 捕获整个虚拟屏，并使用 CAPTUREBLT 包含分层窗口。
	r, _, callErr := procBitBlt.Call(
		memDC, 0, 0, uintptr(w), uintptr(h),
		screenDC, uintptr(originX), uintptr(originY), srccopy|captureblt,
	)
	if r == 0 {
		return nil, fmt.Errorf("BitBlt 失败（源原点=%d,%d 尺寸=%dx%d）: %v", originX, originY, w, h, callErr)
	}

	// 先确保 GDI 将像素写入 DIB 内存，再把位图从内存 DC 中选出。
	procGdiFlush.Call()
	restored, _, selectErr := procSelectObject.Call(memDC, oldObject)
	if restored == 0 {
		return nil, fmt.Errorf("SelectObject 选出位图失败（w=%d h=%d 原点=(%d,%d)）: %v", w, h, originX, originY, selectErr)
	}
	selected = false

	// DeleteObject 前把 GDI 管理的像素复制到 Go 自己的内存，后续转换不再引用 DIB 内存。
	pixels := make([]byte, w*h*4)
	copy(pixels, unsafe.Slice((*byte)(bitsPtr), w*h*4))

	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for i := 0; i < w*h; i++ {
		s := i * 4
		img.Pix[s] = pixels[s+2]
		img.Pix[s+1] = pixels[s+1]
		img.Pix[s+2] = pixels[s]
		img.Pix[s+3] = 255
	}
	log.Printf("捕获成功 原屏=%dx%d 原点=(%d,%d) 方式=CreateDIBSection", w, h, originX, originY)
	return img, nil
}

func nearestScale(src *image.NRGBA, width, height int) *image.NRGBA {
	if width == src.Bounds().Dx() && height == src.Bounds().Dy() {
		return src
	}
	dst := image.NewNRGBA(image.Rect(0, 0, width, height))
	srcW := src.Bounds().Dx()
	srcH := src.Bounds().Dy()
	for y := 0; y < height; y++ {
		sy := y * srcH / height
		for x := 0; x < width; x++ {
			sx := x * srcW / width
			s := sy*src.Stride + sx*4
			d := y*dst.Stride + x*4
			copy(dst.Pix[d:d+4], src.Pix[s:s+4])
		}
	}
	return dst
}

func encodeJPEGAt(src *image.NRGBA, width, quality int) ([]byte, int, int, error) {
	srcW := src.Bounds().Dx()
	srcH := src.Bounds().Dy()
	height := srcH * width / srcW
	if height < 1 {
		height = 1
	}

	img := nearestScale(src, width, height)
	var out bytes.Buffer
	if err := jpeg.Encode(&out, img, &jpeg.Options{Quality: quality}); err != nil {
		return nil, width, height, err
	}
	return out.Bytes(), width, height, nil
}

func screenshotJPEG(requestWidth int, quality int) ([]byte, error) {
	started := time.Now()
	src, err := captureScreen()
	if err != nil {
		return nil, err
	}
	srcW := src.Bounds().Dx()
	srcH := src.Bounds().Dy()

	width := requestWidth
	if width == 0 {
		width = srcW
	}
	// 防止异常请求放大出超大位图；正常需求一般低于该上限。
	if width > 4096 {
		width = 4096
	}
	if width < 1 {
		width = 1
	}
	effectiveQuality := quality
	if effectiveQuality == 0 {
		effectiveQuality = 80
	}
	if effectiveQuality > 100 {
		effectiveQuality = 100
	}

	data, encodedW, encodedH, err := encodeJPEGAt(src, width, effectiveQuality)
	if err != nil {
		return nil, fmt.Errorf("首次 JPEG 编码失败: %w", err)
	}

	if len(data) > maxJPEGBytes {
		nextQuality := effectiveQuality / 2
		if nextQuality < 40 {
			nextQuality = 40
		}
		log.Printf("截图 JPEG=%d 字节超过 2MiB，quality 从 %d 降为 %d 重编码", len(data), effectiveQuality, nextQuality)
		effectiveQuality = nextQuality
		data, encodedW, encodedH, err = encodeJPEGAt(src, width, effectiveQuality)
		if err != nil {
			return nil, fmt.Errorf("降质量 JPEG 重编码失败: %w", err)
		}
	}

	if len(data) > maxJPEGBytes {
		log.Printf("降质量后 JPEG=%d 字节仍超过 2MiB，宽度降为 960 重编码", len(data))
		width = 960
		data, encodedW, encodedH, err = encodeJPEGAt(src, width, effectiveQuality)
		if err != nil {
			return nil, fmt.Errorf("降宽 JPEG 重编码失败: %w", err)
		}
	}

	log.Printf(
		"截图编码完成：请求宽=%d 请求质量=%d，原屏=%dx%d，编码尺寸=%dx%d 质量=%d，JPEG=%d 字节，捕获+编码耗时=%d ms",
		requestWidth, quality, srcW, srcH, encodedW, encodedH, effectiveQuality, len(data), time.Since(started).Milliseconds(),
	)
	return data, nil
}

// commandOutputBuffer 是有界且可并发使用的 stdout/stderr 合并捕获器。
// 达到上限后仍继续消费管道数据，防止子进程因管道写满而阻塞。
type commandOutputBuffer struct {
	mu        sync.Mutex
	data      []byte
	limit     int
	truncated bool
}

func (w *commandOutputBuffer) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()

	n := len(p)
	if n == 0 {
		return 0, nil
	}
	remaining := w.limit - len(w.data)
	if remaining <= 0 {
		w.truncated = true
		return n, nil
	}
	if len(p) > remaining {
		w.data = append(w.data, p[:remaining]...)
		w.truncated = true
		return n, nil
	}
	w.data = append(w.data, p...)
	return n, nil
}

func (w *commandOutputBuffer) snapshot() ([]byte, bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	return append([]byte(nil), w.data...), w.truncated
}

func normalizeCommandTimeout(timeoutSec uint16) int {
	if timeoutSec == 0 {
		return defaultCommandTimeoutSec
	}
	if timeoutSec > maxCommandTimeoutSec {
		return maxCommandTimeoutSec
	}
	return int(timeoutSec)
}

func commandPreview(script string) string {
	runes := []rune(script)
	if len(runes) > 120 {
		runes = runes[:120]
	}
	return string(runes)
}

// buildCommandOutput 保证最终输出不超过 256 KiB，并优先保留超时或启动失败原因。
func buildCommandOutput(raw []byte, truncated bool, reason string) ([]byte, byte) {
	for {
		extra := ""
		if truncated {
			extra += "\n[输出超过 256 KiB，已截断]"
		}
		if reason != "" {
			extra += "\n" + reason
		}

		maxRaw := maxCommandOutputBytes - len(extra)
		if maxRaw < 0 {
			maxRaw = 0
		}
		keep := len(raw)
		if keep > maxRaw {
			keep = maxRaw
		}
		if keep < len(raw) && !truncated {
			// 为附加提示或原因腾出空间时也发生了截断，需要同时设置标志和中文提示。
			truncated = true
			continue
		}

		out := make([]byte, 0, keep+len(extra))
		out = append(out, raw[:keep]...)
		out = append(out, extra...)
		if len(out) > maxCommandOutputBytes {
			out = out[:maxCommandOutputBytes]
		}
		flags := byte(0)
		if truncated {
			flags |= commandFlagTruncated
		}
		return out, flags
	}
}

func runPowerShellCommand(script string, timeoutSec int) (int32, []byte, byte) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutSec)*time.Second)
	defer cancel()

	fullScript := powerShellOutputEncodingPs + script
	cmd := exec.CommandContext(
		ctx,
		"powershell.exe",
		"-NoProfile",
		"-NonInteractive",
		"-ExecutionPolicy",
		"Bypass",
		"-Command",
		fullScript,
	)
	// 隐藏 PowerShell 窗口，不抢前台焦点，也不干扰 SolidWorks 中的鼠标键盘。
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}

	capture := &commandOutputBuffer{limit: maxCommandOutputBytes}
	cmd.Stdout = capture
	cmd.Stderr = capture
	err := cmd.Run()
	raw, truncated := capture.snapshot()

	exitCode := int32(0)
	reason := ""
	switch {
	case err == nil:
	case ctx.Err() == context.DeadlineExceeded:
		exitCode = -1
		reason = fmt.Sprintf("命令执行超时（%d 秒），进程已终止", timeoutSec)
	default:
		if exitErr, ok := err.(*exec.ExitError); ok {
			// 子进程正常启动但返回非零退出码时，保留它自己的退出码和输出。
			exitCode = int32(exitErr.ExitCode())
		} else {
			exitCode = -1
			reason = fmt.Sprintf("命令启动失败或无法执行：%v", err)
		}
	}

	output, flags := buildCommandOutput(raw, truncated, reason)
	return exitCode, output, flags
}

func sendCommandResult(conn net.Conn, id uint32, exitCode int32, flags byte, output []byte) {
	if len(output) > maxCommandOutputBytes {
		output = output[:maxCommandOutputBytes]
		flags |= commandFlagTruncated
	}

	payload := make([]byte, 9+len(output))
	binary.BigEndian.PutUint32(payload[0:4], id)
	binary.BigEndian.PutUint32(payload[4:8], uint32(exitCode))
	payload[8] = flags
	copy(payload[9:], output)

	// 会话断开期间命令仍可能结束；这里只记录回写失败，不 panic，也不影响其他会话。
	if err := writeFrame(conn, opCommandResult, payload); err != nil {
		log.Printf("回写命令结果失败：id=%d exitCode=%d 输出字节=%d: %v", id, exitCode, len(output), err)
	}
}

// executeRemoteCommand 在独立 goroutine 中运行；信号量采用非阻塞获取，绝不排队等待。
func executeRemoteCommand(conn net.Conn, id uint32, timeoutSec uint16, script string) {
	started := time.Now()
	normalizedTimeout := normalizeCommandTimeout(timeoutSec)
	log.Printf("远程命令开始：id=%d 超时=%d 秒，命令前120字=%q", id, normalizedTimeout, commandPreview(script))

	exitCode := int32(-1)
	var output []byte
	var flags byte

	switch {
	case strings.TrimSpace(script) == "":
		output = []byte("命令为空，未执行")
	case len(script) > maxCommandScriptBytes:
		output = []byte("命令长度超过 65536 字节，未执行")
	default:
		select {
		case commandSemaphore <- struct{}{}:
			exitCode, output, flags = runPowerShellCommand(script, normalizedTimeout)
			<-commandSemaphore
		default:
			exitCode = -1
			output = []byte("命令并发执行数已满（上限 4），请稍后重试")
		}
	}

	log.Printf(
		"远程命令结束：id=%d exitCode=%d 输出字节=%d 耗时=%d ms",
		id, exitCode, len(output), time.Since(started).Milliseconds(),
	)
	sendCommandResult(conn, id, exitCode, flags, output)
}

// handleFrame 只有 pong/JPEG 的网络回写失败才返回错误；其它错误记录日志后继续读帧。
func handleFrame(state *inputState, conn net.Conn, opcode byte, payload []byte) error {
	switch opcode {
	case opText:
		if err := sendUnicodeText(string(payload)); err != nil {
			log.Printf("文本注入失败（payload=%d 字节）: %v", len(payload), err)
			return nil
		}
		log.Printf("已注入 UTF-8 文本，%d 字节", len(payload))

	case opKey:
		if len(payload) != 2 {
			log.Printf("0x02 帧负载长度错误：得到 %d，期望 2", len(payload))
			return nil
		}
		if payload[1] == 0 {
			log.Println("0x02 帧 VK 码为 0，已忽略")
			return nil
		}
		if err := state.combo(payload[0], payload[1]); err != nil {
			log.Printf("组合键注入失败 modifier=0x%02X VK=0x%02X: %v", payload[0], payload[1], err)
			return nil
		}

	case opMouseMove:
		if len(payload) != 4 {
			log.Printf("0x03 帧负载长度错误：得到 %d，期望 4", len(payload))
			return nil
		}
		dx := int32(int16(binary.BigEndian.Uint16(payload[0:2])))
		dy := int32(int16(binary.BigEndian.Uint16(payload[2:4])))
		if err := sendMouseInput(dx, dy, 0, mouseEventfMove); err != nil {
			log.Printf("鼠标相对移动失败 dx=%d dy=%d: %v", dx, dy, err)
			return nil
		}

	case opMouseButton:
		if len(payload) != 1 {
			log.Printf("0x04 帧负载长度错误：得到 %d，期望 1", len(payload))
			return nil
		}
		if err := state.setMouseMask(payload[0]); err != nil {
			log.Printf("鼠标按键状态设置失败（请求 mask=0x%02X）: %v", payload[0]&0x07, err)
			return nil
		}

	case opWheel:
		if len(payload) != 2 {
			log.Printf("0x05 帧负载长度错误：得到 %d，期望 2", len(payload))
			return nil
		}
		delta := int32(int16(binary.BigEndian.Uint16(payload[0:2])))
		if err := sendMouseInput(0, 0, uint32(delta), mouseEventfWheel); err != nil {
			log.Printf("滚轮注入失败 delta=%d: %v", delta, err)
			return nil
		}

	case opStop:
		if len(payload) != 0 {
			log.Printf("停止帧 payload 长度异常：得到 %d，仍执行停止处理", len(payload))
		}
		if err := state.releaseAll(); err != nil {
			log.Printf("收到停止帧：部分记录中的按键释放失败: %v", err)
			return nil
		}
		log.Println("收到停止帧：已只针对 state 记录中的按下状态执行释放")

	case opPing:
		if len(payload) != 0 {
			log.Printf("ping 帧负载长度异常：得到 %d，仍回 pong", len(payload))
		}
		if err := writeFrame(conn, opPong, nil); err != nil {
			return fmt.Errorf("回写 pong 失败: %w", err)
		}
		log.Println("ping/pong：收到 ping，已回写 0x87 pong")

	case opScreenshot:
		if len(payload) != 3 {
			log.Printf("0x08 帧负载长度错误：得到 %d，期望 3", len(payload))
			return nil
		}
		width := int(binary.BigEndian.Uint16(payload[0:2]))
		quality := int(payload[2])
		started := time.Now()
		jpegData, err := screenshotJPEG(width, quality)
		if err != nil {
			log.Printf(
				"截图失败：请求宽=%d 请求质量=%d，耗时=%d ms，原因：%v",
				width, quality, time.Since(started).Milliseconds(), err,
			)
			return nil
		}
		if err := writeFrame(conn, opJPEG, jpegData); err != nil {
			return fmt.Errorf("回写 JPEG 失败（%d 字节）: %w", len(jpegData), err)
		}
		log.Printf("截图已回传：请求宽=%d 请求质量=%d，JPEG=%d 字节", width, quality, len(jpegData))

	case opRunCommand:
		if len(payload) < 6 {
			log.Printf("0x09 帧负载长度错误：得到 %d，至少需要固定 6 字节", len(payload))
			return nil
		}
		id := binary.BigEndian.Uint32(payload[0:4])
		timeoutSec := binary.BigEndian.Uint16(payload[4:6])
		script := string(payload[6:])
		// 不在帧循环里获取信号量、启动进程或等待结果，保证 ping/截图/键鼠照常处理。
		go executeRemoteCommand(conn, id, timeoutSec, script)
		return nil

	default:
		log.Printf("未知 opcode=0x%02X，payload=%d 字节，已忽略", opcode, len(payload))
	}
	return nil
}

func serve(port int) error {
	conn, err := dialDeviceUSB(port)
	if err != nil {
		return err
	}
	defer conn.Close()

	state := newInputState()
	defer func() {
		if err := state.releaseAll(); err != nil {
			log.Printf("断连释放记录中的按键时出现错误: %v", err)
		}
	}()

	reader := newFrameReader(conn)
	log.Println("隧道已建立，开始接收控制帧")
	for {
		opcode, payload, err := reader.nextFrame()
		if err != nil {
			return fmt.Errorf("连接读取结束: %w", err)
		}

		if opcode == opText {
			log.Printf("收到帧：opcode=0x%02X，文本 payload 字节数=%d", opcode, len(payload))
		} else {
			log.Printf("收到帧：opcode=0x%02X，payload=%d 字节", opcode, len(payload))
		}
		if err := handleFrame(state, conn, opcode, payload); err != nil {
			return err
		}
	}
}

func main() {
	// 在首次截图前尝试启用 DPI 感知；已经设置过或系统不支持时均忽略失败。
	procSetProcessDPIAware.Call()

	port := flag.Int("port", 47821, "iPhone 上 WiredServer 监听的端口")
	flag.Parse()
	if *port < 1 || *port > 65535 {
		log.Fatalf("端口超出范围: %d", *port)
	}

	log.SetFlags(log.LstdFlags | log.Lmicroseconds)
	ensureDriver()
	log.Printf("Offhand 接收端启动，目标为 AMDS 127.0.0.1:27015，手机端口 %d", *port)
	for {
		if err := serve(*port); err != nil {
			log.Printf("会话结束: %v；已尝试释放记录中的输入状态", err)
		}
		time.Sleep(3 * time.Second)
	}
}
