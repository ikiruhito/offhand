//go:build windows

// SPDX-License-Identifier: GPL-3.0-only
package main

import (
	"bytes"
	"encoding/binary"
	"encoding/xml"
	"flag"
	"fmt"
	"image"
	"image/jpeg"
	"io"
	"log"
	"net"
	"strconv"
	"strings"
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
	dibRGBColors = 0

	maxFrameLength = 32 * 1024 * 1024
	maxUSBPacket   = 32 * 1024 * 1024

	opText        = 0x01
	opKey         = 0x02
	opMouseMove   = 0x03
	opMouseButton = 0x04
	opWheel       = 0x05
	opStop        = 0x06
	opPing        = 0x07
	opScreenshot  = 0x08
	opPong        = 0x87
	opJPEG        = 0x88
)

var (
	user32 = syscall.NewLazyDLL("user32.dll")
	gdi32  = syscall.NewLazyDLL("gdi32.dll")

	procSendInput         = user32.NewProc("SendInput")
	procGetDC             = user32.NewProc("GetDC")
	procReleaseDC         = user32.NewProc("ReleaseDC")
	procGetSystemMetrics  = user32.NewProc("GetSystemMetrics")
	procCreateCompatibleDC = gdi32.NewProc("CreateCompatibleDC")
	procCreateCompatibleBitmap = gdi32.NewProc("CreateCompatibleBitmap")
	procSelectObject      = gdi32.NewProc("SelectObject")
	procBitBlt            = gdi32.NewProc("BitBlt")
	procGetDIBits         = gdi32.NewProc("GetDIBits")
	procDeleteObject      = gdi32.NewProc("DeleteObject")
	procDeleteDC          = gdi32.NewProc("DeleteDC")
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

func writeFrame(conn net.Conn, opcode byte, payload []byte) error {
	length := len(payload) + 1
	if length > maxFrameLength {
		return fmt.Errorf("帧过大: %d", length)
	}
	buf := make([]byte, 5+len(payload))
	binary.BigEndian.PutUint32(buf[:4], uint32(length))
	buf[4] = opcode
	copy(buf[5:], payload)
	return writeAll(conn, buf)
}

func readFrame(conn net.Conn) (byte, []byte, error) {
	header := make([]byte, 4)
	if _, err := io.ReadFull(conn, header); err != nil {
		return 0, nil, err
	}
	length := binary.BigEndian.Uint32(header)
	if length < 1 || length > maxFrameLength {
		return 0, nil, fmt.Errorf("非法帧长度: %d", length)
	}
	body := make([]byte, int(length))
	if _, err := io.ReadFull(conn, body); err != nil {
		return 0, nil, err
	}
	return body[0], body[1:], nil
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
			return err
		}
		if wantDown {
			s.mouse |= b.bit
		} else {
			s.mouse &^= b.bit
		}
	}
	return nil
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

// releaseAll 无条件释放三种鼠标键，并释放所有记录的键盘键。
func (s *inputState) releaseAll() error {
	var firstErr error
	for vk := range s.keys {
		if err := sendVK(vk, keyEventfKeyUp); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	s.keys = make(map[uint16]bool)

	mouseUps := []uint32{mouseEventfLeftUp, mouseEventfRightUp, mouseEventfMiddleUp}
	for _, flag := range mouseUps {
		if err := sendMouseInput(0, 0, 0, flag); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	s.mouse = 0
	return firstErr
}

func captureScreen() (*image.NRGBA, error) {
	w := func() int { r, _, _ := procGetSystemMetrics.Call(0); return int(r) }() // SM_CXSCREEN
	h := func() int { r, _, _ := procGetSystemMetrics.Call(1); return int(r) }() // SM_CYSCREEN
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

	bitmap, _, _ := procCreateCompatibleBitmap.Call(screenDC, uintptr(w), uintptr(h))
	if bitmap == 0 {
		return nil, fmt.Errorf("CreateCompatibleBitmap 失败")
	}
	defer procDeleteObject.Call(bitmap)

	oldObject, _, _ := procSelectObject.Call(memDC, bitmap)
	defer procSelectObject.Call(memDC, oldObject)

	r, _, callErr := procBitBlt.Call(
		memDC, 0, 0, uintptr(w), uintptr(h),
		screenDC, 0, 0, srccopy,
	)
	if r == 0 {
		return nil, fmt.Errorf("BitBlt 失败: %v", callErr)
	}

	// BITMAPINFOHEADER=40 字节；负 biHeight 请求自顶向下的 32 位 BGRA。
	bmi := make([]byte, 40)
	binary.LittleEndian.PutUint32(bmi[0:4], 40)
	binary.LittleEndian.PutUint32(bmi[4:8], uint32(w))
	binary.LittleEndian.PutUint32(bmi[8:12], uint32(int32(-h)))
	binary.LittleEndian.PutUint16(bmi[12:14], 1)
	binary.LittleEndian.PutUint16(bmi[14:16], 32)
	binary.LittleEndian.PutUint32(bmi[16:20], 0)
	binary.LittleEndian.PutUint32(bmi[20:24], uint32(w*h*4))

	pixels := make([]byte, w*h*4)
	rows, _, callErr := procGetDIBits.Call(
		memDC, bitmap, 0, uintptr(h),
		uintptr(unsafe.Pointer(&pixels[0])),
		uintptr(unsafe.Pointer(&bmi[0])),
		dibRGBColors,
	)
	if rows == 0 {
		return nil, fmt.Errorf("GetDIBits 失败: %v", callErr)
	}

	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for i := 0; i < w*h; i++ {
		s := i * 4
		img.Pix[s] = pixels[s+2]
		img.Pix[s+1] = pixels[s+1]
		img.Pix[s+2] = pixels[s]
		img.Pix[s+3] = 255
	}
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

func screenshotJPEG(requestWidth int, quality int) ([]byte, error) {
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
	height := srcH * width / srcW
	if height < 1 {
		height = 1
	}
	if quality == 0 {
		quality = 80
	}
	if quality > 100 {
		quality = 100
	}

	img := nearestScale(src, width, height)
	var out bytes.Buffer
	if err := jpeg.Encode(&out, img, &jpeg.Options{Quality: quality}); err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}

func handleFrame(state *inputState, conn net.Conn, opcode byte, payload []byte) error {
	switch opcode {
	case opText:
		if err := sendUnicodeText(string(payload)); err != nil {
			state.releaseAll()
			return err
		}
		log.Printf("已注入 UTF-8 文本，%d 字节", len(payload))

	case opKey:
		if len(payload) != 2 {
			return fmt.Errorf("0x02 帧负载长度必须为 2")
		}
		if payload[1] == 0 {
			return fmt.Errorf("VK 码不能为 0")
		}
		if err := state.combo(payload[0], payload[1]); err != nil {
			return err
		}

	case opMouseMove:
		if len(payload) != 4 {
			return fmt.Errorf("0x03 帧负载长度必须为 4")
		}
		dx := int32(int16(binary.BigEndian.Uint16(payload[0:2])))
		dy := int32(int16(binary.BigEndian.Uint16(payload[2:4])))
		return sendMouseInput(dx, dy, 0, mouseEventfMove)

	case opMouseButton:
		if len(payload) != 1 {
			return fmt.Errorf("0x04 帧负载长度必须为 1")
		}
		return state.setMouseMask(payload[0])

	case opWheel:
		if len(payload) != 2 {
			return fmt.Errorf("0x05 帧负载长度必须为 2")
		}
		delta := int32(int16(binary.BigEndian.Uint16(payload[0:2])))
		return sendMouseInput(0, 0, uint32(delta), mouseEventfWheel)

	case opStop:
		if err := state.releaseAll(); err != nil {
			return err
		}
		log.Println("收到停止帧，已执行全释放")

	case opPing:
		return writeFrame(conn, opPong, nil)

	case opScreenshot:
		if len(payload) != 3 {
			return fmt.Errorf("0x08 帧负载长度必须为 3")
		}
		width := int(binary.BigEndian.Uint16(payload[0:2]))
		quality := int(payload[2])
		jpegData, err := screenshotJPEG(width, quality)
		if err != nil {
			return err
		}
		if err := writeFrame(conn, opJPEG, jpegData); err != nil {
			return err
		}
		log.Printf("已回传截图：JPEG=%d 字节", len(jpegData))

	default:
		return fmt.Errorf("未知 opcode: 0x%02X", opcode)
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
			log.Printf("断连释放时出现错误: %v", err)
		}
	}()

	log.Println("隧道已建立，开始接收控制帧")
	for {
		opcode, payload, err := readFrame(conn)
		if err != nil {
			return err
		}
		if err := handleFrame(state, conn, opcode, payload); err != nil {
			return err
		}
	}
}

func main() {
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
			log.Printf("会话结束: %v；已尝试释放输入状态", err)
		}
		time.Sleep(3 * time.Second)
	}
}
