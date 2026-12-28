//go:build tools

// Tool dependency pinned in go.mod so gobind can resolve the gomobile bind
// packages (they are loaded from the module cache, not from this module).
package tools

import (
	_ "github.com/sagernet/gomobile/bind"
	_ "github.com/sagernet/gomobile/bind/objc"
)
