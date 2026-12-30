//go:build windows

// 本文件是 Offhand 有线版 Windows 接收端的一部分。
// 本文件依据 GNU 通用公共许可证第三版（GPL-3.0）授权发布。
// 你可以依照该许可证的规定使用、修改和再分发本文件；再分发时请保留许可证说明。
// 本文件按“原样”提供，不提供任何明示或默示的担保。

package main

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"time"
)

const (
	usbmuxAddress       = "127.0.0.1:27015"
	appleServiceName    = "Apple Mobile Device Service"
	itunesDownloadURL   = "https://www.apple.com/itunes/download/win64"
	wingetCommandHint   = "winget install --id 9NP83LWLPZ9K --source msstore --accept-source-agreements --accept-package-agreements"
	serviceQueryTimeout = 3 * time.Second
)

var serviceStatePattern = regexp.MustCompile(`(?i)STATE\s*:\s*([0-9]+)`)

// ensureDriver 在接收端启动前检查 usbmux 服务；必要时启动或引导安装苹果驱动。
func ensureDriver() {
	if canConnectUSBMux() {
		return
	}

	log.Printf("无法连接 %s，开始检查 Apple Mobile Device Service。", usbmuxAddress)

	serviceExists, queryOutput := queryAppleService()
	if serviceExists {
		if !isAppleServiceRunning(queryOutput) {
			log.Printf("Apple Mobile Device Service 已安装但未运行，正在尝试启动。")
			if err := runExternalCommand("net", "start", appleServiceName); err != nil {
				log.Printf("启动 Apple Mobile Device Service 失败：%v。该操作可能需要管理员权限，请右键本程序并选择“以管理员身份运行”，或手动在管理员终端执行 net start \"%s\"。", err, appleServiceName)
			}
			time.Sleep(serviceQueryTimeout)
		}

		if canConnectUSBMux() {
			log.Printf("Apple Mobile Device Service 已就绪，可以连接 %s。", usbmuxAddress)
			return
		}

		log.Printf("Apple Mobile Device Service 已存在，但 %s 仍不可连接。请在 services.msc 中检查并启动该服务，必要时以管理员身份运行本程序。", usbmuxAddress)
		log.Printf("如仍失败，请插拔数据线、在设备上确认“信任此电脑”，或重启电脑后再试。")
		os.Exit(1)
	}

	log.Printf("未检测到 Apple Mobile Device Service，当前电脑可能尚未安装苹果 USB 驱动。")
	log.Printf("苹果驱动不能打包进本程序。将从官方渠道优先安装最小组件 Apple Devices（微软商店版，包含所需驱动和服务），首选方案不安装完整 iTunes。")

	stdinInfo, statErr := os.Stdin.Stat()
	if statErr != nil || stdinInfo.Mode()&os.ModeCharDevice == 0 {
		log.Printf("当前不是交互式终端，不会等待输入。请手动执行以下命令安装驱动，然后重新运行本程序：")
		log.Printf("%s", wingetCommandHint)
		os.Exit(1)
	}

	fmt.Print("现在安装 Apple Devices？[输入 y 后回车确认，其他输入取消]：")
	answer, readErr := bufio.NewReader(os.Stdin).ReadString('\n')
	if readErr != nil && strings.TrimSpace(answer) == "" {
		log.Printf("读取确认输入失败：%v，取消安装。", readErr)
		os.Exit(1)
	}
	if !strings.EqualFold(strings.TrimSpace(answer), "y") {
		log.Printf("用户未确认安装，程序退出。可稍后手动执行：%s", wingetCommandHint)
		os.Exit(1)
	}

	log.Printf("正在通过 winget 从微软商店安装 Apple Devices，命令输出将直接显示在控制台。")
	if err := runExternalCommand(
		"winget",
		"install",
		"--id", "9NP83LWLPZ9K",
		"--source", "msstore",
		"--accept-source-agreements",
		"--accept-package-agreements",
	); err != nil {
		log.Printf("winget 不可用或安装失败：%v。将改用苹果官方下载页进行手动安装。", err)

		if openErr := runExternalCommand("rundll32", "url.dll,FileProtocolHandler", itunesDownloadURL); openErr != nil {
			log.Printf("无法自动打开苹果官方下载页：%v。请手动访问：%s", openErr, itunesDownloadURL)
		} else {
			log.Printf("已尝试打开苹果官方 iTunes 下载页：%s", itunesDownloadURL)
		}

		printManualInstallSteps()
	} else {
		log.Printf("winget 安装命令已执行完成，正在等待苹果驱动和服务就绪。")
	}

	log.Printf("正在轮询 %s，最长等待 60 秒；完成安装并连接设备后会自动继续。", usbmuxAddress)
	deadline := time.Now().Add(60 * time.Second)
	for {
		if canConnectUSBMux() {
			log.Printf("已成功连接 %s，苹果驱动和服务可用。", usbmuxAddress)
			return
		}

		remaining := time.Until(deadline)
		if remaining <= 0 {
			break
		}
		sleepFor := 2 * time.Second
		if remaining < sleepFor {
			sleepFor = remaining
		}
		time.Sleep(sleepFor)
	}

	log.Printf("等待 60 秒后仍无法连接 %s，请按以下顺序排障：", usbmuxAddress)
	log.Printf("1）使用数据线插接 iPhone/iPad，不要只使用无线连接；可更换数据线、USB 接口，并避免使用不稳定的转接器。")
	log.Printf("2）解锁设备，在设备上确认“信任此电脑”；如没有弹出提示，请拔插数据线并重新解锁设备。")
	log.Printf("3）安装若仍未完成，请完成安装后重新运行本程序；也可在管理员终端手动执行：%s", wingetCommandHint)
	log.Printf("4）确认 services.msc 中 Apple Mobile Device Service 正在运行；必要时重启电脑后再试。")
	os.Exit(1)
}

func canConnectUSBMux() bool {
	conn, err := net.DialTimeout("tcp", usbmuxAddress, time.Second)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

func queryAppleService() (bool, string) {
	var stdout bytes.Buffer

	cmd := exec.Command("sc", "query", appleServiceName)
	cmd.Stdin = os.Stdin
	// 同时透传并保留一份输出，以便在不隐藏控制台输出的情况下判断服务状态。
	cmd.Stdout = io.MultiWriter(os.Stdout, &stdout)
	cmd.Stderr = os.Stderr

	err := cmd.Run()
	return err == nil, stdout.String()
}

func isAppleServiceRunning(queryOutput string) bool {
	matches := serviceStatePattern.FindStringSubmatch(queryOutput)
	return len(matches) == 2 && matches[1] == "4"
}

func runExternalCommand(name string, args ...string) error {
	cmd := exec.Command(name, args...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	return cmd.Run()
}

func printManualInstallSteps() {
	log.Printf("手动安装步骤：")
	log.Printf("1）在已打开的苹果官方页面下载 64 位 Windows 版 iTunes 安装程序；若页面没有打开，请手动访问 %s。", itunesDownloadURL)
	log.Printf("2）运行官方安装程序并按向导完成安装。该安装器会包含 Apple Mobile Device Support、USB 驱动和 Apple Mobile Device Service。")
	log.Printf("3）如果安装器提供自定义安装选项，请保留 Apple Mobile Device Support 及驱动相关组件。仅想安装最小组件时，也可改用：%s", wingetCommandHint)
	log.Printf("4）安装完成后用数据线连接设备，解锁设备并点击“信任此电脑”。本程序会暂时继续等待，超时退出时重新双击本程序即可。")
}
