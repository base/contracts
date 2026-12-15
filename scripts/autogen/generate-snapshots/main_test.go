package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func repoRoot(t *testing.T) string {
	t.Helper()
	root, err := filepath.Abs(filepath.Join("..", "..", ".."))
	require.NoError(t, err)
	return root
}

func Test_justSnapshotsAbiStorage_preservesWhitespaceOutPath(t *testing.T) {
	base := t.TempDir()

	// Place sentinel files at the truncated prefix path that unquoted word splitting targets.
	sentinelABI := filepath.Join(base, "review", "abi", "sentinel.json")
	sentinelStorage := filepath.Join(base, "review", "storageLayout", "sentinel.json")
	require.NoError(t, os.MkdirAll(filepath.Dir(sentinelABI), os.ModePerm))
	require.NoError(t, os.MkdirAll(filepath.Dir(sentinelStorage), os.ModePerm))
	require.NoError(t, os.WriteFile(sentinelABI, []byte(`"keep-abi"`), 0o644))
	require.NoError(t, os.WriteFile(sentinelStorage, []byte(`"keep-storage"`), 0o644))

	outDir := filepath.Join(base, "review temp", "output")
	root := repoRoot(t)
	cmd := exec.Command(
		"just",
		"--justfile", filepath.Join(root, "justfile"),
		"--working-directory", root,
		"snapshots-abi-storage-no-build", "-out", outDir,
	)
	out, err := cmd.CombinedOutput()
	require.NoError(t, err, "just failed: %s", string(out))

	// Sentinels outside the requested destination must remain intact.
	gotABI, err := os.ReadFile(sentinelABI)
	require.NoError(t, err)
	require.Equal(t, `"keep-abi"`, string(gotABI))

	gotStorage, err := os.ReadFile(sentinelStorage)
	require.NoError(t, err)
	require.Equal(t, `"keep-storage"`, string(gotStorage))

	// Output subdirectories must be created under the full whitespace-bearing path.
	require.DirExists(t, filepath.Join(outDir, "abi"))
	require.DirExists(t, filepath.Join(outDir, "storageLayout"))
}

func Test_run_rejectsInvalidArgs(t *testing.T) {
	tmp := t.TempDir()
	t.Chdir(tmp)

	// Pre-populate directories that buggy flag handling would wipe or overwrite.
	for _, p := range []string{
		filepath.Join(tmp, "abi", "keep.json"),
		filepath.Join(tmp, "storageLayout", "keep.json"),
		filepath.Join(tmp, "snapshots", "abi", "keep.json"),
		filepath.Join(tmp, "out", "abi", "keep.json"),
	} {
		require.NoError(t, os.MkdirAll(filepath.Dir(p), os.ModePerm))
		require.NoError(t, os.WriteFile(p, []byte("keep"), 0o644))
	}

	cases := []struct {
		name string
		args []string
	}{
		{name: "empty out", args: []string{"-out", ""}},
		{name: "whitespace out", args: []string{"-out", "   "}},
		{name: "positional arg", args: []string{"."}},
		{name: "trailing positional arg", args: []string{"-out", filepath.Join(tmp, "out"), "extra"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := run(tc.args)
			require.Error(t, err)
		})
	}

	// None of the guarded files should have been removed.
	for _, p := range []string{
		filepath.Join(tmp, "abi", "keep.json"),
		filepath.Join(tmp, "storageLayout", "keep.json"),
		filepath.Join(tmp, "snapshots", "abi", "keep.json"),
		filepath.Join(tmp, "out", "abi", "keep.json"),
	} {
		require.FileExists(t, p)
	}
}

func Test_run_writesSnapshotsToWhitespaceOutPath(t *testing.T) {
	tmp := t.TempDir()
	t.Chdir(tmp)

	artifactPath := filepath.Join(tmp, "forge-artifacts", "Sample.sol", "Sample.json")
	require.NoError(t, os.MkdirAll(filepath.Dir(artifactPath), os.ModePerm))
	artifact := `{
		"abi": [{"type": "function", "name": "ping", "inputs": [], "outputs": [], "stateMutability": "pure"}],
		"ast": {
			"absolutePath": "src/Sample.sol",
			"nodes": [{"nodeType": "ContractDefinition", "name": "Sample", "contractKind": "contract", "abstract": false}]
		},
		"storageLayout": {
			"storage": [{"label": "value", "offset": 0, "slot": "0", "type": "t_uint256"}],
			"types": {"t_uint256": {"label": "uint256", "numberOfBytes": "32"}}
		}
	}`
	require.NoError(t, os.WriteFile(artifactPath, []byte(artifact), 0o644))

	outDir := filepath.Join(tmp, "out dir with spaces", "snaps")
	require.NoError(t, run([]string{"-out", outDir}))

	require.FileExists(t, filepath.Join(outDir, "abi", "Sample.json"))
	require.FileExists(t, filepath.Join(outDir, "storageLayout", "Sample.json"))
}
