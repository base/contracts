package main

import (
	"encoding/json"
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

func Test_justSemverLock_preservesWhitespaceOutPath(t *testing.T) {
	base := t.TempDir()

	// Place a sentinel file at the truncated prefix path that unquoted word splitting targets.
	sentinel := filepath.Join(base, "review")
	require.NoError(t, os.WriteFile(sentinel, []byte("keep-sentinel"), 0o644))

	outFile := filepath.Join(base, "review temp", "semver-lock.json")
	root := repoRoot(t)
	cmd := exec.Command(
		"just",
		"--justfile", filepath.Join(root, "justfile"),
		"--working-directory", root,
		"semver-lock-no-build", "-out", outFile,
	)
	out, err := cmd.CombinedOutput()
	require.NoError(t, err, "just failed: %s", string(out))

	// Sentinel outside the requested destination must remain intact.
	gotSentinel, err := os.ReadFile(sentinel)
	require.NoError(t, err)
	require.Equal(t, "keep-sentinel", string(gotSentinel))

	// Output file must be written at the full whitespace-bearing path as valid JSON.
	data, err := os.ReadFile(outFile)
	require.NoError(t, err)
	var parsed map[string]SemverLockOutput
	require.NoError(t, json.Unmarshal(data, &parsed))
}

func Test_run_rejectsInvalidArgs(t *testing.T) {
	tmp := t.TempDir()
	t.Chdir(tmp)

	defaultLock := filepath.Join(tmp, "snapshots", "semver-lock.json")
	explicitLock := filepath.Join(tmp, "out.json")
	require.NoError(t, os.MkdirAll(filepath.Dir(defaultLock), os.ModePerm))
	require.NoError(t, os.WriteFile(defaultLock, []byte("keep-default"), 0o644))
	require.NoError(t, os.WriteFile(explicitLock, []byte("keep-explicit"), 0o644))

	cases := []struct {
		name string
		args []string
	}{
		{name: "empty out", args: []string{"-out", ""}},
		{name: "whitespace out", args: []string{"-out", "   "}},
		{name: "positional arg", args: []string{"."}},
		{name: "trailing positional arg", args: []string{"-out", explicitLock, "extra"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := run(tc.args)
			require.Error(t, err)
		})
	}

	gotDefault, err := os.ReadFile(defaultLock)
	require.NoError(t, err)
	require.Equal(t, "keep-default", string(gotDefault))

	gotExplicit, err := os.ReadFile(explicitLock)
	require.NoError(t, err)
	require.Equal(t, "keep-explicit", string(gotExplicit))
}

func Test_run_writesSemverLockToWhitespaceOutPath(t *testing.T) {
	tmp := t.TempDir()
	t.Chdir(tmp)

	srcPath := filepath.Join(tmp, "src", "Sample.sol")
	require.NoError(t, os.MkdirAll(filepath.Dir(srcPath), os.ModePerm))
	require.NoError(t, os.WriteFile(srcPath, []byte("contract Sample {}\n"), 0o644))

	artifactPath := filepath.Join(tmp, "forge-artifacts", "Sample.sol", "Sample.json")
	require.NoError(t, os.MkdirAll(filepath.Dir(artifactPath), os.ModePerm))
	artifact := `{
		"bytecode": {"object": "0x6000"},
		"metadata": {"settings": {"compilationTarget": {"src/Sample.sol": "Sample"}}},
		"ast": {
			"nodes": [{
				"nodeType": "ContractDefinition",
				"name": "Sample",
				"nodes": [{
					"nodeType": "FunctionDefinition",
					"name": "version",
					"documentation": {"text": "@custom:semver 1.0.0"}
				}]
			}]
		}
	}`
	require.NoError(t, os.WriteFile(artifactPath, []byte(artifact), 0o644))

	outFile := filepath.Join(tmp, "out dir with spaces", "semver-lock.json")
	require.NoError(t, run([]string{"-out", outFile}))

	data, err := os.ReadFile(outFile)
	require.NoError(t, err)
	var parsed map[string]SemverLockOutput
	require.NoError(t, json.Unmarshal(data, &parsed))
	require.Contains(t, parsed, "src/Sample.sol:Sample")
}
