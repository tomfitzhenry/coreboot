// Command ums exposes a block device (such as NVMe or eMMC) as a USB Mass
// Storage device using the Linux kernel's configfs USB gadget subsystem,
// analogous to U-Boot's `ums` command.
package main

import (
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
)

const (
	configfsRoot = "/sys/kernel/config"
	udcClassDir  = "/sys/class/udc"
)

func main() {
	var (
		udcName      = flag.String("udc", "", "UDC name from /sys/class/udc (default: first available)")
		gadgetName   = flag.String("gadget", "linuxboot_ums", "configfs gadget name")
		vendorID     = flag.String("vendor", "0x1d6b", "USB idVendor")
		productID    = flag.String("product", "0x0104", "USB idProduct")
		manufacturer = flag.String("manufacturer", "LinuxBoot", "USB manufacturer string")
		productName  = flag.String("product-name", "LinuxBoot UMS", "USB product string")
		serial       = flag.String("serial", "linuxboot-ums", "USB serial number string")
		readOnly     = flag.Bool("ro", false, "expose block device read-only")
		removable    = flag.Bool("removable", true, "report medium as removable")
		detach       = flag.Bool("detach", false, "leave gadget bound and exit immediately")
		stop         = flag.Bool("stop", false, "unbind and remove an existing gadget")
	)
	flag.Usage = func() {
		fmt.Fprintf(os.Stderr, "Usage: %s [flags] <block-device>\n", os.Args[0])
		fmt.Fprintf(os.Stderr, "       %s -stop [-gadget <name>]\n", os.Args[0])
		flag.PrintDefaults()
	}
	flag.Parse()

	if err := ensureConfigFS(); err != nil {
		fatalf("configfs: %v", err)
	}

	gadgetDir := filepath.Join(configfsRoot, "usb_gadget", *gadgetName)

	if *stop {
		if err := teardownGadget(gadgetDir); err != nil {
			fatalf("teardown: %v", err)
		}
		fmt.Printf("ums: stopped gadget %s\n", *gadgetName)
		return
	}

	if flag.NArg() != 1 {
		flag.Usage()
		os.Exit(2)
	}
	backingFile := flag.Arg(0)

	if _, err := os.Stat(backingFile); err != nil {
		fatalf("backing file %s: %v", backingFile, err)
	}

	udc := *udcName
	if udc == "" {
		var err error
		udc, err = detectUDC()
		if err != nil {
			fatalf("detect UDC: %v", err)
		}
	}

	cfg := gadgetConfig{
		dir:          gadgetDir,
		udc:          udc,
		backingFile:  backingFile,
		vendorID:     *vendorID,
		productID:    *productID,
		manufacturer: *manufacturer,
		productName:  *productName,
		serial:       *serial,
		readOnly:     *readOnly,
		removable:    *removable,
	}

	if err := setupGadget(cfg); err != nil {
		_ = teardownGadget(gadgetDir)
		fatalf("setup gadget: %v", err)
	}

	fmt.Printf("ums: exposing %s via UDC %s (gadget %s)\n", backingFile, udc, *gadgetName)

	if *detach {
		return
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	sig := <-sigCh
	fmt.Printf("ums: received %s, tearing down gadget %s\n", sig, *gadgetName)
	if err := teardownGadget(gadgetDir); err != nil {
		fatalf("teardown: %v", err)
	}
}

type gadgetConfig struct {
	dir          string
	udc          string
	backingFile  string
	vendorID     string
	productID    string
	manufacturer string
	productName  string
	serial       string
	readOnly     bool
	removable    bool
}

func ensureConfigFS() error {
	gadgetRoot := filepath.Join(configfsRoot, "usb_gadget")
	if _, err := os.Stat(gadgetRoot); err == nil {
		return nil
	}
	if err := os.MkdirAll(configfsRoot, 0o755); err != nil {
		return err
	}
	if err := syscall.Mount("none", configfsRoot, "configfs", 0, ""); err != nil {
		if !errors.Is(err, syscall.EBUSY) {
			return fmt.Errorf("mount configfs on %s: %w", configfsRoot, err)
		}
	}
	if _, err := os.Stat(gadgetRoot); err != nil {
		return fmt.Errorf("%s unavailable (is CONFIG_USB_CONFIGFS enabled?): %w", gadgetRoot, err)
	}
	return nil
}

func detectUDC() (string, error) {
	entries, err := os.ReadDir(udcClassDir)
	if err != nil {
		return "", fmt.Errorf("read %s: %w", udcClassDir, err)
	}
	for _, e := range entries {
		name := strings.TrimSpace(e.Name())
		if name != "" {
			return name, nil
		}
	}
	return "", fmt.Errorf("no UDC found in %s", udcClassDir)
}

func writeAttr(path, value string) error {
	return os.WriteFile(path, []byte(value), 0o644)
}

func boolAttr(b bool) string {
	if b {
		return "1"
	}
	return "0"
}

func setupGadget(c gadgetConfig) error {
	dirs := []string{
		c.dir,
		filepath.Join(c.dir, "strings", "0x409"),
		filepath.Join(c.dir, "configs", "c.1"),
		filepath.Join(c.dir, "configs", "c.1", "strings", "0x409"),
		filepath.Join(c.dir, "functions", "mass_storage.usb0"),
	}
	for _, d := range dirs {
		if err := os.MkdirAll(d, 0o755); err != nil {
			return fmt.Errorf("mkdir %s: %w", d, err)
		}
	}

	attrs := [][2]string{
		{filepath.Join(c.dir, "idVendor"), c.vendorID},
		{filepath.Join(c.dir, "idProduct"), c.productID},
		{filepath.Join(c.dir, "bcdDevice"), "0x0100"},
		{filepath.Join(c.dir, "bcdUSB"), "0x0200"},
		{filepath.Join(c.dir, "strings", "0x409", "serialnumber"), c.serial},
		{filepath.Join(c.dir, "strings", "0x409", "manufacturer"), c.manufacturer},
		{filepath.Join(c.dir, "strings", "0x409", "product"), c.productName},
		{filepath.Join(c.dir, "configs", "c.1", "MaxPower"), "250"},
		{filepath.Join(c.dir, "configs", "c.1", "strings", "0x409", "configuration"), "UMS"},
		{filepath.Join(c.dir, "functions", "mass_storage.usb0", "stall"), "0"},
		{filepath.Join(c.dir, "functions", "mass_storage.usb0", "lun.0", "cdrom"), "0"},
		{filepath.Join(c.dir, "functions", "mass_storage.usb0", "lun.0", "ro"), boolAttr(c.readOnly)},
		{filepath.Join(c.dir, "functions", "mass_storage.usb0", "lun.0", "removable"), boolAttr(c.removable)},
		{filepath.Join(c.dir, "functions", "mass_storage.usb0", "lun.0", "file"), c.backingFile},
	}
	for _, kv := range attrs {
		if err := writeAttr(kv[0], kv[1]); err != nil {
			return fmt.Errorf("write %s=%q: %w", kv[0], kv[1], err)
		}
	}

	funcPath := filepath.Join(c.dir, "functions", "mass_storage.usb0")
	linkPath := filepath.Join(c.dir, "configs", "c.1", "mass_storage.usb0")
	if err := os.Symlink(funcPath, linkPath); err != nil {
		return fmt.Errorf("symlink %s -> %s: %w", linkPath, funcPath, err)
	}

	if err := writeAttr(filepath.Join(c.dir, "UDC"), c.udc); err != nil {
		return fmt.Errorf("bind UDC %s: %w", c.udc, err)
	}
	return nil
}

func teardownGadget(gadgetDir string) error {
	// Unbind UDC first; ignore error if already unbound or missing.
	_ = writeAttr(filepath.Join(gadgetDir, "UDC"), "\n")

	paths := []string{
		filepath.Join(gadgetDir, "configs", "c.1", "mass_storage.usb0"),
		filepath.Join(gadgetDir, "configs", "c.1", "strings", "0x409"),
		filepath.Join(gadgetDir, "configs", "c.1"),
		filepath.Join(gadgetDir, "functions", "mass_storage.usb0"),
		filepath.Join(gadgetDir, "strings", "0x409"),
		gadgetDir,
	}
	var firstErr error
	for _, p := range paths {
		if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

func fatalf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "ums: "+format+"\n", args...)
	os.Exit(1)
}
