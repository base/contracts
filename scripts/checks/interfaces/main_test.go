package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestGetContractDefinition(t *testing.T) {
	artifact := &Artifact{
		AST: ArtifactAST{
			Nodes: []ASTNode{
				{NodeType: "ContractDefinition", ContractDefinition: ContractDefinition{ContractKind: "interface", Name: "ITest"}},
				{NodeType: "ContractDefinition", ContractDefinition: ContractDefinition{ContractKind: "contract", Name: "Test"}},
				{NodeType: "ContractDefinition", ContractDefinition: ContractDefinition{ContractKind: "library", Name: "TestLib"}},
			},
		},
	}

	tests := []struct {
		name         string
		contractName string
		want         *ContractDefinition
	}{
		{"Find interface", "ITest", &ContractDefinition{ContractKind: "interface", Name: "ITest"}},
		{"Find contract", "Test", &ContractDefinition{ContractKind: "contract", Name: "Test"}},
		{"Find library", "TestLib", &ContractDefinition{ContractKind: "library", Name: "TestLib"}},
		{"Not found", "NonExistent", nil},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			require.Equal(t, tt.want, getContractDefinition(artifact, tt.contractName))
		})
	}
}

func TestGetContractSemver(t *testing.T) {
	tests := []struct {
		name     string
		artifact *Artifact
		want     string
		wantErr  bool
	}{
		{
			name: "Valid semver",
			artifact: &Artifact{
				AST: ArtifactAST{
					Nodes: []ASTNode{
						{NodeType: "PragmaDirective", Literals: []string{"solidity", "^", "0.8.0"}},
					},
				},
			},
			want: "solidity^0.8.0",
		},
		{
			name: "Returns first pragma directive",
			artifact: &Artifact{
				AST: ArtifactAST{
					Nodes: []ASTNode{
						{NodeType: "PragmaDirective", Literals: []string{"solidity", "^", "0.8.0"}},
						{NodeType: "PragmaDirective", Literals: []string{"abicoder", "v2"}},
					},
				},
			},
			want: "solidity^0.8.0",
		},
		{
			name: "No semver",
			artifact: &Artifact{
				AST: ArtifactAST{
					Nodes: []ASTNode{
						{NodeType: "ContractDefinition"},
					},
				},
			},
			wantErr: true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := getContractSemver(tt.artifact)
			if tt.wantErr {
				require.Error(t, err)
				return
			}
			require.NoError(t, err)
			require.Equal(t, tt.want, got)
		})
	}
}

func TestContractNameFromArtifactPath(t *testing.T) {
	tests := []struct {
		name         string
		artifactPath string
		want         string
	}{
		{"Plain artifact", "forge-artifacts/ICrossDomainMessenger.sol/ICrossDomainMessenger.json", "ICrossDomainMessenger"},
		{"Versioned artifact", "forge-artifacts/ICrossDomainMessenger.sol/ICrossDomainMessenger.0.8.25.json", "ICrossDomainMessenger"},
		{"Profiled artifact", "forge-artifacts/Initializable.sol/Initializable.default.json", "Initializable"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			require.Equal(t, tt.want, contractNameFromArtifactPath(tt.artifactPath))
		})
	}
}

func TestNormalizeABI(t *testing.T) {
	tests := []struct {
		name string
		abi  string
		want string
	}{
		{
			name: "Replace interface types and add constructor",
			abi:  `[{"inputs":[{"internalType":"contract Test","name":"test","type":"address"}],"type":"function"}]`,
			want: `[{"inputs":[{"internalType":"contract ITest","name":"test","type":"address"}],"type":"function"},{"inputs":[],"stateMutability":"nonpayable","type":"constructor"}]`,
		},
		{
			name: "Convert __constructor__",
			abi:  `[{"type":"function","name":"__constructor__","inputs":[],"stateMutability":"nonpayable","outputs":[]}]`,
			want: `[{"type":"constructor","inputs":[],"stateMutability":"nonpayable"}]`,
		},
		{
			name: "Keep existing constructor",
			abi:  `[{"type":"constructor","inputs":[{"name":"param","type":"uint256"}]},{"type":"function","name":"test"}]`,
			want: `[{"type":"constructor","inputs":[{"name":"param","type":"uint256"}]},{"type":"function","name":"test"}]`,
		},
		{
			name: "Replace multiple interface types",
			abi:  `[{"inputs":[{"internalType":"contract Test1","name":"test1","type":"address"},{"internalType":"contract ITest2","name":"test2","type":"address"}],"type":"function"}]`,
			want: `[{"inputs":[{"internalType":"contract ITest1","name":"test1","type":"address"},{"internalType":"contract ITest2","name":"test2","type":"address"}],"type":"function"},{"inputs":[],"stateMutability":"nonpayable","type":"constructor"}]`,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := normalizeABI(json.RawMessage(tt.abi))
			require.NoError(t, err)
			gotJSON, err := json.Marshal(got)
			require.NoError(t, err)
			require.JSONEq(t, tt.want, string(gotJSON))
		})
	}
}

func TestCompareABIs(t *testing.T) {
	tests := []struct {
		name string
		abi1 string
		abi2 string
		want bool
	}{
		{
			name: "Identical ABIs",
			abi1: `[{"type":"function","name":"test","inputs":[],"outputs":[]}]`,
			abi2: `[{"type":"function","name":"test","inputs":[],"outputs":[]}]`,
			want: true,
		},
		{
			name: "Different ABIs",
			abi1: `[{"type":"function","name":"test1","inputs":[],"outputs":[]}]`,
			abi2: `[{"type":"function","name":"test2","inputs":[],"outputs":[]}]`,
			want: false,
		},
		{
			name: "Different order, same content",
			abi1: `[{"type":"function","name":"test1","inputs":[],"outputs":[]},{"type":"function","name":"test2","inputs":[],"outputs":[]}]`,
			abi2: `[{"type":"function","name":"test2","inputs":[],"outputs":[]},{"type":"function","name":"test1","inputs":[],"outputs":[]}]`,
			want: true,
		},
		{
			name: "Different input types",
			abi1: `[{"type":"function","name":"test","inputs":[{"type":"uint256"}],"outputs":[]}]`,
			abi2: `[{"type":"function","name":"test","inputs":[{"type":"uint128"}],"outputs":[]}]`,
			want: false,
		},
		{
			name: "Different output types",
			abi1: `[{"type":"function","name":"test","inputs":[],"outputs":[{"type":"uint256"}]}]`,
			abi2: `[{"type":"function","name":"test","inputs":[],"outputs":[{"type":"uint128"}]}]`,
			want: false,
		},
		{
			name: "Interface is strict subset of contract",
			abi1: `[{"type":"function","name":"a","inputs":[],"outputs":[]}]`,
			abi2: `[{"type":"function","name":"a","inputs":[],"outputs":[]},{"type":"function","name":"b","inputs":[],"outputs":[]}]`,
			want: false,
		},
		{
			name: "Contract is strict subset of interface",
			abi1: `[{"type":"function","name":"a","inputs":[],"outputs":[]},{"type":"function","name":"b","inputs":[],"outputs":[]}]`,
			abi2: `[{"type":"function","name":"a","inputs":[],"outputs":[]}]`,
			want: false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var abi1, abi2 []map[string]interface{}
			require.NoError(t, json.Unmarshal([]byte(tt.abi1), &abi1))
			require.NoError(t, json.Unmarshal([]byte(tt.abi2), &abi2))
			require.Equal(t, tt.want, compareABIs(abi1, abi2))
		})
	}
}

func TestNormalizeInternalType(t *testing.T) {
	tests := []struct {
		name         string
		internalType string
		want         string
	}{
		{"Replace contract X", "contract Test", "contract ITest"},
		{"Replace enum X", "enum MyEnum", "enum IMyEnum"},
		{"Replace struct I", "struct Whatever.MyStruct", "struct IWhatever.MyStruct"},
		{"Don't replace II", "contract IInternet", "contract IInternet"},
		{"Don't replace already-prefixed enum", "enum IMyEnum", "enum IMyEnum"},
		{"Don't replace already-prefixed dotted struct", "struct IWhatever.MyStruct", "struct IWhatever.MyStruct"},
		{"No replacement needed", "uint256", "uint256"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			require.Equal(t, tt.want, normalizeInternalType(tt.internalType))
		})
	}
}

func writeTestArtifact(t *testing.T, path string, artifact Artifact) {
	t.Helper()
	require.NoError(t, os.MkdirAll(filepath.Dir(path), 0755))
	data, err := json.Marshal(artifact)
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(path, data, 0644))
}

func makeArtifact(absPath, kind, name string, pragma []string, abiJSON string) Artifact {
	nodes := []ASTNode{}
	if len(pragma) > 0 {
		nodes = append(nodes, ASTNode{NodeType: "PragmaDirective", Literals: pragma})
	}
	nodes = append(nodes, ASTNode{
		NodeType:           "ContractDefinition",
		ContractDefinition: ContractDefinition{ContractKind: kind, Name: name},
	})
	return Artifact{
		AST: ArtifactAST{AbsolutePath: absPath, Nodes: nodes},
		ABI: json.RawMessage(abiJSON),
	}
}

func TestProcessFile(t *testing.T) {
	validPragma := []string{"solidity", "^", "0.8.0"}
	pinnedPragma := []string{"solidity", "0.8.15"}
	abiA := `[{"type":"function","name":"foo","inputs":[],"outputs":[]}]`
	abiB := `[{"type":"function","name":"bar","inputs":[],"outputs":[]}]`

	setup := func(t *testing.T) string {
		t.Helper()
		prevArtifacts := artifactsDir
		artifactsDir = filepath.Join(t.TempDir(), "forge-artifacts")
		t.Cleanup(func() {
			artifactsDir = prevArtifacts
		})
		return artifactsDir
	}

	t.Run("ignores artifacts outside interfaces/", func(t *testing.T) {
		dir := setup(t)
		cases := []struct {
			relPath  string
			artifact Artifact
		}{
			{"Vm.sol/Vm.json", makeArtifact("lib/forge-std/src/Vm.sol", "interface", "Vm", pinnedPragma, abiA)},
			{"IHelper.sol/IHelper.json", makeArtifact("scripts/IHelper.sol", "interface", "IHelper", pinnedPragma, abiA)},
			{"BalanceTracker.sol/BalanceTracker.json", makeArtifact("src/L1/BalanceTracker.sol", "contract", "BalanceTracker", pinnedPragma, abiA)},
		}
		for _, tc := range cases {
			p := filepath.Join(dir, tc.relPath)
			writeTestArtifact(t, p, tc.artifact)
			_, errs := processFile(p)
			require.Empty(t, errs, tc.relPath)
		}
	})

	t.Run("rejects interface missing I prefix", func(t *testing.T) {
		dir := setup(t)
		p := filepath.Join(dir, "BadName.sol", "BadName.json")
		writeTestArtifact(t, p, makeArtifact("interfaces/L1/BadName.sol", "interface", "BadName", validPragma, abiA))

		_, errs := processFile(p)
		require.Len(t, errs, 1)
		require.ErrorContains(t, errs[0], "does not start with 'I'")
	})

	t.Run("rejects interface with wrong pragma", func(t *testing.T) {
		dir := setup(t)
		p := filepath.Join(dir, "IBadPragma.sol", "IBadPragma.json")
		writeTestArtifact(t, p, makeArtifact("interfaces/L1/IBadPragma.sol", "interface", "IBadPragma", pinnedPragma, abiA))

		_, errs := processFile(p)
		require.Len(t, errs, 1)
		require.ErrorContains(t, errs[0], "compiler version")
	})

	t.Run("enforces pragma check on ABI-excluded interface", func(t *testing.T) {
		dir := setup(t)
		p := filepath.Join(dir, "IOptimismMintableERC20.sol", "IOptimismMintableERC20.json")
		writeTestArtifact(t, p, makeArtifact("interfaces/universal/IOptimismMintableERC20.sol", "interface", "IOptimismMintableERC20", pinnedPragma, abiA))

		_, errs := processFile(p)
		require.Len(t, errs, 1)
		require.ErrorContains(t, errs[0], "compiler version")
	})

	t.Run("skips ABI comparison for excluded interface with valid name and pragma", func(t *testing.T) {
		dir := setup(t)
		ifacePath := filepath.Join(dir, "IOptimismMintableERC20.sol", "IOptimismMintableERC20.json")
		writeTestArtifact(t, ifacePath, makeArtifact("interfaces/universal/IOptimismMintableERC20.sol", "interface", "IOptimismMintableERC20", validPragma, abiA))
		writeTestArtifact(t, filepath.Join(dir, "OptimismMintableERC20.sol", "OptimismMintableERC20.json"), makeArtifact("src/universal/OptimismMintableERC20.sol", "contract", "OptimismMintableERC20", pinnedPragma, abiB))

		_, errs := processFile(ifacePath)
		require.Empty(t, errs)
	})

	t.Run("passes when interface matches src contract ABI", func(t *testing.T) {
		dir := setup(t)
		ifacePath := filepath.Join(dir, "IFoo.sol", "IFoo.json")
		writeTestArtifact(t, ifacePath, makeArtifact("interfaces/L1/IFoo.sol", "interface", "IFoo", validPragma, abiA))
		writeTestArtifact(t, filepath.Join(dir, "Foo.sol", "Foo.json"), makeArtifact("src/L1/Foo.sol", "contract", "Foo", pinnedPragma, abiA))

		_, errs := processFile(ifacePath)
		require.Empty(t, errs)
	})

	t.Run("detects ABI mismatch against versioned src contract artifact", func(t *testing.T) {
		dir := setup(t)
		ifacePath := filepath.Join(dir, "IProxyAdminOwnedBase.sol", "IProxyAdminOwnedBase.json")
		writeTestArtifact(t, ifacePath, makeArtifact("interfaces/L1/IProxyAdminOwnedBase.sol", "interface", "IProxyAdminOwnedBase", validPragma, abiA))
		writeTestArtifact(t, filepath.Join(dir, "ProxyAdminOwnedBase.sol", "ProxyAdminOwnedBase.0.8.15.json"), makeArtifact("src/universal/ProxyAdminOwnedBase.sol", "contract", "ProxyAdminOwnedBase", pinnedPragma, abiB))

		_, errs := processFile(ifacePath)
		require.Len(t, errs, 1)
		require.ErrorContains(t, errs[0], "ABI differs from contract")
	})

	t.Run("ignores corresponding contracts in src/vendor/ or lib/", func(t *testing.T) {
		dir := setup(t)
		initIface := filepath.Join(dir, "IInitializable.sol", "IInitializable.json")
		writeTestArtifact(t, initIface, makeArtifact("interfaces/L1/proofs/IInitializable.sol", "interface", "IInitializable", validPragma, abiA))
		writeTestArtifact(t, filepath.Join(dir, "Initializable.sol", "Initializable.json"), makeArtifact("src/vendor/Initializable.sol", "contract", "Initializable", pinnedPragma, abiB))

		ownableIface := filepath.Join(dir, "IOwnable.sol", "IOwnable.json")
		writeTestArtifact(t, ownableIface, makeArtifact("interfaces/universal/IOwnable.sol", "interface", "IOwnable", validPragma, abiA))
		writeTestArtifact(t, filepath.Join(dir, "Ownable.sol", "Ownable.json"), makeArtifact("lib/openzeppelin-contracts/contracts/access/Ownable.sol", "contract", "Ownable", pinnedPragma, abiB))

		_, errs := processFile(initIface)
		require.Empty(t, errs)
		_, errs = processFile(ownableIface)
		require.Empty(t, errs)
	})
}
