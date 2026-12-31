// Command iscsi-target exposes a block device (such as NVMe or SATA) as an
// iSCSI target using the Linux kernel's in-kernel LIO configfs interface.
// By default it binds only to 127.0.0.1:3260 so it is only reachable over an
// authenticated SSH port forward (`ssh -L 3260:127.0.0.1:3260`).
package main

import (
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
)

const configfsRoot = "/sys/kernel/config"

func main() {
	var (
		iqn    = flag.String("iqn", "iqn.2026-12.org.linuxboot:target0", "iSCSI Qualified Name")
		portal = flag.String("portal", "127.0.0.1:3260", "iSCSI network portal (host:port)")
		name   = flag.String("name", "disk0", "LIO iblock backstore name")
		detach = flag.Bool("detach", false, "leave target active and exit immediately")
		stop   = flag.Bool("stop", false, "tear down an existing target")
	)
	flag.Usage = func() {
		fmt.Fprintf(os.Stderr, "Usage: %s [flags] <block-device>\n", os.Args[0])
		fmt.Fprintf(os.Stderr, "       %s -stop [-iqn <iqn>] [-portal <host:port>] [-name <name>]\n", os.Args[0])
		flag.PrintDefaults()
	}
	flag.Parse()

	if err := ensureConfigFS(); err != nil {
		fatalf("configfs: %v", err)
	}

	if *stop {
		if err := teardownTarget(*iqn, *portal, *name); err != nil {
			fatalf("teardown: %v", err)
		}
		fmt.Printf("iscsi-target: stopped %s\n", *iqn)
		return
	}

	if flag.NArg() != 1 {
		flag.Usage()
		os.Exit(2)
	}
	backingDev := flag.Arg(0)

	if _, err := os.Stat(backingDev); err != nil {
		fatalf("backing device %s: %v", backingDev, err)
	}

	if err := setupTarget(backingDev, *iqn, *portal, *name); err != nil {
		_ = teardownTarget(*iqn, *portal, *name)
		fatalf("setup: %v", err)
	}

	fmt.Printf("iscsi-target: exposing %s as %s on %s\n", backingDev, *iqn, *portal)

	if *detach {
		return
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	sig := <-sigCh
	fmt.Printf("iscsi-target: received %s, tearing down %s\n", sig, *iqn)
	if err := teardownTarget(*iqn, *portal, *name); err != nil {
		fatalf("teardown: %v", err)
	}
}

func ensureConfigFS() error {
	targetRoot := filepath.Join(configfsRoot, "target")
	if _, err := os.Stat(targetRoot); err == nil {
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
	if _, err := os.Stat(targetRoot); err != nil {
		return fmt.Errorf("%s unavailable (is CONFIG_TARGET_CORE enabled?): %w", targetRoot, err)
	}
	return nil
}

func writeAttr(path, value string) error {
	return os.WriteFile(path, []byte(value), 0o644)
}

func setupTarget(backingDev, iqn, portal, name string) error {
	backstoreDir := filepath.Join(configfsRoot, "target", "core", "iblock_0", name)
	tpgtDir := filepath.Join(configfsRoot, "target", "iscsi", iqn, "tpgt_1")
	lunDir := filepath.Join(tpgtDir, "lun", "lun_0")
	portalDir := filepath.Join(tpgtDir, "np", portal)

	if err := os.MkdirAll(backstoreDir, 0o755); err != nil {
		return fmt.Errorf("mkdir %s: %w", backstoreDir, err)
	}
	if err := writeAttr(filepath.Join(backstoreDir, "control"), "udev_path="+backingDev); err != nil {
		return fmt.Errorf("set udev_path: %w", err)
	}
	if err := writeAttr(filepath.Join(backstoreDir, "enable"), "1"); err != nil {
		return fmt.Errorf("enable backstore: %w", err)
	}

	if err := os.MkdirAll(lunDir, 0o755); err != nil {
		return fmt.Errorf("mkdir %s: %w", lunDir, err)
	}
	if err := os.Symlink(backstoreDir, filepath.Join(lunDir, name)); err != nil {
		return fmt.Errorf("symlink lun: %w", err)
	}

	// Rely on SSH authentication (loopback portal) rather than iSCSI CHAP.
	attribs := [][2]string{
		{filepath.Join(tpgtDir, "attrib", "authentication"), "0"},
		{filepath.Join(tpgtDir, "attrib", "generate_node_acls"), "1"},
		{filepath.Join(tpgtDir, "attrib", "demo_mode_write_protect"), "0"},
		{filepath.Join(tpgtDir, "attrib", "cache_dynamic_acls"), "1"},
	}
	for _, kv := range attribs {
		if err := writeAttr(kv[0], kv[1]); err != nil {
			return fmt.Errorf("write %s=%s: %w", kv[0], kv[1], err)
		}
	}

	if err := os.MkdirAll(portalDir, 0o755); err != nil {
		return fmt.Errorf("mkdir portal %s: %w", portalDir, err)
	}
	if err := writeAttr(filepath.Join(tpgtDir, "enable"), "1"); err != nil {
		return fmt.Errorf("enable tpgt_1: %w", err)
	}
	return nil
}

func teardownTarget(iqn, portal, name string) error {
	tpgtDir := filepath.Join(configfsRoot, "target", "iscsi", iqn, "tpgt_1")
	_ = writeAttr(filepath.Join(tpgtDir, "enable"), "0")

	paths := []string{
		filepath.Join(tpgtDir, "np", portal),
		filepath.Join(tpgtDir, "lun", "lun_0", name),
		filepath.Join(tpgtDir, "lun", "lun_0"),
		tpgtDir,
		filepath.Join(configfsRoot, "target", "iscsi", iqn),
		filepath.Join(configfsRoot, "target", "core", "iblock_0", name),
		filepath.Join(configfsRoot, "target", "core", "iblock_0"),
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
	fmt.Fprintf(os.Stderr, "iscsi-target: "+format+"\n", args...)
	os.Exit(1)
}
