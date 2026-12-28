// Package keyholecore is the gomobile bridge that embeds the sing-box core
// inside the Keyhole dylib. It exposes a deliberately tiny API:
//
//	ParseSubscription(content) -> nodes JSON
//	BuildConfig(nodes, selected, socksPort, clashPort, secret) -> config JSON
//	Start(config) / Stop() / Running()
//
// The Clash API (experimental.clash_api) is what the Objective-C side talks to
// for node switching and latency tests, so no extra bridge code is needed for
// those.
package keyholecore

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"sync"

	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/json"
	"github.com/sagernet/sing/service/filemanager"
)

var (
	mu        sync.Mutex
	instance  *box.Box
	cancel    context.CancelFunc
	workDir   string
	tempDir   string
)

// Setup records the directories sing-box may use for its cache/temp files.
// Both should live inside the host app's container (NSTemporaryDirectory()).
func Setup(workingPath string, tempPath string) error {
	mu.Lock()
	defer mu.Unlock()
	workDir = workingPath
	tempDir = tempPath
	return nil
}

// coreLogPath is where sing-box writes its own log file (empty until Setup).
func coreLogPath() string {
	if workDir == "" {
		return ""
	}
	return filepath.Join(workDir, "sing-box.log")
}

// Version returns the embedded sing-box version.
func Version() string {
	return constant.Version
}

// Start parses configContent and starts the box. It blocks until the box is
// running (or failed). Starting twice is an error; call Stop first.
func Start(configContent string) error {
	mu.Lock()
	defer mu.Unlock()
	if instance != nil {
		return errors.New("core already running")
	}
	ctx := context.Background()
	if workDir != "" || tempDir != "" {
		ctx = filemanager.WithDefault(ctx, workDir, tempDir, os.Getuid(), os.Getgid())
	}
	ctx = box.Context(ctx,
		include.InboundRegistry(),
		include.OutboundRegistry(),
		include.EndpointRegistry(),
		include.DNSTransportRegistry(),
		include.ServiceRegistry(),
	)
	options, err := json.UnmarshalExtendedContext[option.Options](ctx, []byte(configContent))
	if err != nil {
		return err
	}
	ctx, cancelFunc := context.WithCancel(ctx)
	inst, err := box.New(box.Options{Context: ctx, Options: options})
	if err != nil {
		cancelFunc()
		return err
	}
	if err = inst.Start(); err != nil {
		cancelFunc()
		_ = inst.Close()
		return err
	}
	instance = inst
	cancel = cancelFunc
	return nil
}

// Stop stops the running box. Stopping when nothing runs is a no-op.
func Stop() error {
	mu.Lock()
	defer mu.Unlock()
	if instance == nil {
		return nil
	}
	inst := instance
	instance = nil
	cancelFunc := cancel
	cancel = nil
	closeErr := inst.Close()
	if cancelFunc != nil {
		cancelFunc()
	}
	return closeErr
}

// Running reports whether a box is currently started.
func Running() bool {
	mu.Lock()
	defer mu.Unlock()
	return instance != nil
}
