package code

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

// writeEx writes src to a .ex file in a fresh temp dir and returns (file, dir).
// Centralizes the boilerplate the Elixir extractor tests share.
func writeEx(t *testing.T, name, src string) (string, string) {
	t.Helper()
	dir := t.TempDir()
	f := filepath.Join(dir, name)
	if err := os.WriteFile(f, []byte(src), 0o600); err != nil {
		t.Fatal(err)
	}
	return f, dir
}

// skipNoElixir skips when the elixir toolchain is absent so pure-Go CI stays green
// (mirrors the python3 skip in extract_py_test.go).
func skipNoElixir(t *testing.T) {
	t.Helper()
	if _, err := exec.LookPath(elixirBin()); err != nil {
		t.Skip("elixir not available")
	}
}

// TestExtractExBasic pins the spine: a def inside a defmodule becomes one FuncSig
// keyed Module.name/arity, with its emitted strings and called leaf names (local
// and remote) populated. Line is the def's source line.
func TestExtractExBasic(t *testing.T) {
	skipNoElixir(t)
	f, dir := writeEx(t, "greeter.ex", `defmodule Greeter do
  def greet(name) do
    IO.puts("Hello there")
    log_event(name)
  end
end
`)
	sigs, err := extractExBatch([]string{f}, dir)
	if err != nil {
		t.Fatalf("extractExBatch: %v", err)
	}
	g := sigByQual(sigs, "Greeter.greet/1")
	if g == nil {
		t.Fatalf("Greeter.greet/1 not extracted; got %d sigs: %+v", len(sigs), sigs)
	}
	if g.Name != "greet" {
		t.Errorf("name: want greet, got %q", g.Name)
	}
	if g.Line != 2 {
		t.Errorf("line: want 2, got %d", g.Line)
	}
	assertHas(t, "greet.strings", g.Strings, []string{"Hello there"})
	// Remote call leaf (IO.puts -> puts) and local call both land in calls.
	assertHas(t, "greet.calls", g.Calls, []string{"puts", "log_event"})
}

// TestExtractExReadsSkipsCallee mirrors TestExtractPyReadsSkipsCallee: a method
// call's leaf (compute in v.road.compute(v)) must NOT appear in reads — a call name
// is not a field read — while the call's receiver field (road) and a genuine field
// read (terrain.height plus the intermediate terrain) still contribute.
func TestExtractExReadsSkipsCallee(t *testing.T) {
	skipNoElixir(t)
	f, dir := writeEx(t, "vehicle.ex", `defmodule Vehicle do
  def derive(v) do
    w = v.road.compute(v)
    h = v.terrain.height
    %{w: w, h: h}
  end
end
`)
	sigs, err := extractExBatch([]string{f}, dir)
	if err != nil {
		t.Fatalf("extractExBatch: %v", err)
	}
	d := sigByQual(sigs, "Vehicle.derive/1")
	if d == nil {
		t.Fatalf("Vehicle.derive/1 not extracted; got %d sigs", len(sigs))
	}
	assertHas(t, "derive.reads", d.Reads, []string{"road", "terrain", "terrain.height"})
	for _, r := range d.Reads {
		if r == "road.compute" {
			t.Errorf("derive.reads must exclude the callee 'road.compute', got %v", d.Reads)
		}
	}
	assertHas(t, "derive.calls", d.Calls, []string{"compute"})
}

// TestExtractExConsts pins the const channel onto Elixir's module attributes (the
// language's named-constant idiom): a referenced @max_retries / @timeout lands in
// consts; their file-scope definitions land in decl_consts; reserved directive
// attributes (@moduledoc) are excluded from both.
func TestExtractExConsts(t *testing.T) {
	skipNoElixir(t)
	f, dir := writeEx(t, "config.ex", `defmodule Config do
  @moduledoc "ignored directive"
  @max_retries 5
  @timeout 30

  def retry?(count) do
    count < @max_retries and @timeout > 0
  end
end
`)
	sigs, err := extractExBatch([]string{f}, dir)
	if err != nil {
		t.Fatalf("extractExBatch: %v", err)
	}
	r := sigByQual(sigs, "Config.retry?/1")
	if r == nil {
		t.Fatalf("Config.retry?/1 not extracted; got %d sigs", len(sigs))
	}
	assertHas(t, "retry?.consts", r.Consts, []string{"max_retries", "timeout"})
	assertHas(t, "retry?.decl_consts", r.DeclConsts, []string{"max_retries", "timeout"})
	for _, c := range append(append([]string{}, r.Consts...), r.DeclConsts...) {
		if c == "moduledoc" {
			t.Errorf("reserved directive @moduledoc must not be a const, got consts=%v decl=%v", r.Consts, r.DeclConsts)
		}
	}
}

// TestExtractExWrites maps the write channel onto map/struct update syntax
// (%{state | field: ...}) — the explicit "change these fields of an existing value"
// operation, Elixir's closest analog to an attribute write.
func TestExtractExWrites(t *testing.T) {
	skipNoElixir(t)
	f, dir := writeEx(t, "updater.ex", `defmodule Updater do
  def bump(state) do
    %{state | count: state.count, name: "updated"}
  end
end
`)
	sigs, err := extractExBatch([]string{f}, dir)
	if err != nil {
		t.Fatalf("extractExBatch: %v", err)
	}
	b := sigByQual(sigs, "Updater.bump/1")
	if b == nil {
		t.Fatalf("Updater.bump/1 not extracted; got %d sigs", len(sigs))
	}
	assertHas(t, "bump.writes", b.Writes, []string{"count", "name"})
}

// TestExtractExRetKeys pins the returned-keys channel onto a function's tail map
// literal (Elixir's implicit return) — a plain %{...}, not an update.
func TestExtractExRetKeys(t *testing.T) {
	skipNoElixir(t)
	f, dir := writeEx(t, "builder.ex", `defmodule Builder do
  def build(x) do
    %{width: x, height: x, label: "box"}
  end
end
`)
	sigs, err := extractExBatch([]string{f}, dir)
	if err != nil {
		t.Fatalf("extractExBatch: %v", err)
	}
	b := sigByQual(sigs, "Builder.build/1")
	if b == nil {
		t.Fatalf("Builder.build/1 not extracted; got %d sigs", len(sigs))
	}
	assertHas(t, "build.ret_keys", b.RetKeys, []string{"width", "height", "label"})
}

// TestExtractExDelegates marks defdelegate as forwarding to a wrapped impl — the
// idiomatic Elixir delegation form — so the scorer treats it as an adapter, not a
// reimplementation (mirrors the Python delegationRoots flag).
func TestExtractExDelegates(t *testing.T) {
	skipNoElixir(t)
	f, dir := writeEx(t, "facade.ex", `defmodule Facade do
  defdelegate process(data), to: Worker
end
`)
	sigs, err := extractExBatch([]string{f}, dir)
	if err != nil {
		t.Fatalf("extractExBatch: %v", err)
	}
	p := sigByQual(sigs, "Facade.process/1")
	if p == nil {
		t.Fatalf("Facade.process/1 not extracted; got %d sigs", len(sigs))
	}
	if !p.Delegates {
		t.Errorf("defdelegate process must set Delegates=true")
	}
}

// TestExtractExNestedModuleAndDefp pins two structural rules: a nested defmodule
// contributes its dotted prefix to the qualname, and defp (private) functions are
// extracted just like def.
func TestExtractExNestedModuleAndDefp(t *testing.T) {
	skipNoElixir(t)
	f, dir := writeEx(t, "nested.ex", `defmodule Outer do
  defmodule Inner do
    defp helper(x) do
      x + 1
    end
  end
end
`)
	sigs, err := extractExBatch([]string{f}, dir)
	if err != nil {
		t.Fatalf("extractExBatch: %v", err)
	}
	if sigByQual(sigs, "Outer.Inner.helper/1") == nil {
		t.Fatalf("nested defp Outer.Inner.helper/1 not extracted; got %d sigs: %+v", len(sigs), sigs)
	}
}

// TestExtractDispatchesElixir pins the registration surface: the repo-walking
// Extract entry point routes .ex/.exs files to the Elixir extractor (not counted as
// skipped code), and skips Elixir build/dep dirs (_build, deps).
func TestExtractDispatchesElixir(t *testing.T) {
	skipNoElixir(t)
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "thing.ex"),
		[]byte("defmodule Thing do\n  def go(x), do: x\nend\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	// A .exs file is also Elixir.
	if err := os.WriteFile(filepath.Join(dir, "script.exs"),
		[]byte("defmodule Script do\n  def main(a), do: a\nend\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	// A file under _build must be skipped, not extracted.
	build := filepath.Join(dir, "_build", "dev")
	if err := os.MkdirAll(build, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(build, "compiled.ex"),
		[]byte("defmodule Compiled do\n  def hidden(x), do: x\nend\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	sigs, st, err := Extract(dir, nil)
	if err != nil {
		t.Fatalf("Extract: %v", err)
	}
	if sigByQual(sigs, "Thing.go/1") == nil {
		t.Errorf("Extract did not route .ex through the Elixir extractor; got %+v", sigs)
	}
	if sigByQual(sigs, "Script.main/1") == nil {
		t.Errorf("Extract did not route .exs through the Elixir extractor")
	}
	if sigByQual(sigs, "Compiled.hidden/1") != nil {
		t.Errorf("Extract walked into _build; it must be a skipped dir")
	}
	if st.SkippedExts[".ex"] != 0 {
		t.Errorf(".ex must not be counted as skipped code, got %d", st.SkippedExts[".ex"])
	}
}

// TestExtractExBatchSurvivesBrokenFile pins resilience: an unparseable file is
// skipped (no error) and good files in the same batch still extract — matching the
// other extractors' batch behavior.
func TestExtractExBatchSurvivesBrokenFile(t *testing.T) {
	skipNoElixir(t)
	dir := t.TempDir()
	good := filepath.Join(dir, "good.ex")
	bad := filepath.Join(dir, "bad.ex")
	if err := os.WriteFile(good, []byte("defmodule Good do\n  def g(x), do: x\nend\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(bad, []byte("defmodule Bad do\n  def oops( do\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	sigs, err := extractExBatch([]string{bad, good}, dir)
	if err != nil {
		t.Fatalf("extractExBatch must not error on a broken file: %v", err)
	}
	if sigByQual(sigs, "Good.g/1") == nil {
		t.Error("good file's function dropped when batched with a broken file")
	}
}
