package openlistlib

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	log "github.com/sirupsen/logrus"
)

type driveTestSink struct{}

func (driveTestSink) OnLog(int16, int64, string) {}
func (driveTestSink) OnStartError(string, string) {}
func (driveTestSink) OnShutdown(string) {}
func (driveTestSink) OnProcessExit(int) {}

func TestDriveGuard(t *testing.T) {
	err := driveGuard(driveTestSink{}, func() error {
		log.Fatal("failed to connect database:fake-sensitive-value")
		return nil
	})
	if err == nil || !strings.Contains(err.Error(), "数据库") || strings.Contains(err.Error(), "sensitive") {
		t.Fatalf("unexpected guarded failure: %v", err)
	}
}

func TestDriveMove(t *testing.T) {
	dir := t.TempDir()
	cfg := filepath.Join(dir, "config.json")
	raw := []byte("{\"database\":{\"db_file\":\"/old/Library/Application Support/OpenList/data.db\"},\"bleve_dir\":\"/custom\",\"token\":\"example\"}")
	if err := os.WriteFile(cfg, raw, 0600); err != nil { t.Fatal(err) }
	if drivePrepare(dir) == nil { t.Fatal("should protect missing DB") }
	if err := os.WriteFile(filepath.Join(dir, "data.db"), nil, 0600); err != nil { t.Fatal(err) }
	if err := drivePrepare(dir); err != nil { t.Fatal(err) }
	after, err := os.ReadFile(cfg)
	if err != nil || strings.Contains(string(after), "/old/") || !strings.Contains(string(after), "/custom") || !strings.Contains(string(after), "example") {
		t.Fatal("migration lost configuration")
	}
}

func TestDriveBootstrap(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "Data", "Application", "guest", "Library", "Application Support", "OpenList")
	if err := os.MkdirAll(dir, 0700); err != nil { t.Fatal(err) }
	SetConfigData(dir)
	if err := DriveInit(driveTestSink{}, driveTestSink{}); err != nil { t.Fatal(err) }
	if _, err := os.Stat(filepath.Join(dir, "data.db")); err != nil { t.Fatal(err) }
	if token, err := AdminToken(); err != nil || token == "" { t.Fatal("missing session") }
}
