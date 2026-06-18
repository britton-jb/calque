package code

import (
	_ "embed"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
)

// exExtractor is the embedded Elixir AST extractor (extract_ex.exs). Elixir's own
// Code.string_to_quoted parses Elixir robustly (and ships in the toolchain that
// already builds the target code), so the Go binary shells out to it for .ex/.exs
// targets rather than embedding a parser — the same pattern as the python3 (.py)
// and node (.ts) paths. The script emits the same FuncSig JSON the go/ast extractor
// produces.
//
//go:embed extract_ex.exs
var exExtractor string

// elixirBin is the Elixir interpreter to run (CALQUE_ELIXIR override, else elixir).
func elixirBin() string {
	if e := os.Getenv("CALQUE_ELIXIR"); e != "" {
		return e
	}
	return "elixir"
}

// extractExBatch extracts FUNCTIONS from .ex/.exs paths (the code axis). It writes
// the embedded extractor to a temp .exs and runs it once over all paths — one elixir
// process per scan, not per file. A temp file (not `elixir -e`) is used so the root
// argument lands cleanly in System.argv, mirroring runTSExtractor.
func extractExBatch(paths []string, root string) ([]*FuncSig, error) {
	if len(paths) == 0 {
		return nil, nil
	}
	dir, err := os.MkdirTemp("", "calque-ex-")
	if err != nil {
		return nil, fmt.Errorf("elixir extractor: temp dir: %w", err)
	}
	defer os.RemoveAll(dir)
	script := filepath.Join(dir, "extract_ex.exs")
	if err := os.WriteFile(script, []byte(exExtractor), 0o600); err != nil {
		return nil, fmt.Errorf("elixir extractor: writing script: %w", err)
	}
	cmd := exec.Command(elixirBin(), script, root)
	return runJSONExtractor(cmd, paths, elixirBin(), "Elixir", "set CALQUE_ELIXIR or install elixir")
}
