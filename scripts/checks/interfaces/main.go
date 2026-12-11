package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"github.com/base/contracts/scripts/checks/common"
)

var internalTypeRegex = regexp.MustCompile(`(contract|struct|enum)\s+([^I]\w+|I[a-z]\w*)`)

func normalizeInternalType(internalType string) string {
	return internalTypeRegex.ReplaceAllString(internalType, "$1 I$2")
}

// excludeABICheck lists interfaces in interfaces/ whose ABIs intentionally differ from their
// corresponding src/ contract. Name ('I' prefix) and pragma (^0.8.0) checks still apply.
var excludeABICheck = []string{
	// Declares receive(); ResolvedDelegateProxy accepts ETH via its payable fallback.
	"IResolvedDelegateProxy",

	// ERC-165 interface checked onchain against deployed tokens. Must never become an ABI mirror,
	// since changing its functions changes the interface ID and strands existing tokens.
	"IOptimismMintableERC20",

	// Intentional 3-function subset for multisig scripts; CBMulticall exposes the full Multicall3 surface.
	"ICBMulticall",

	// Polymorphic verifier interface implemented via abstract base Verifier, which adds storage/errors/events.
	"IVerifier",

	// Inherits IDisputeGame for Solidity type compatibility; AggregateVerifier intentionally omits
	// IInitializable.initialize(), emits non-indexed Resolved(GameStatus), and uses unnamed returns.
	"IAggregateVerifier",
}

type ContractDefinition struct {
	ContractKind string `json:"contractKind"`
	Name         string `json:"name"`
}

type ASTNode struct {
	NodeType string   `json:"nodeType"`
	Literals []string `json:"literals,omitempty"`
	ContractDefinition
}

type ArtifactAST struct {
	AbsolutePath string    `json:"absolutePath"`
	Nodes        []ASTNode `json:"nodes"`
}

type Artifact struct {
	AST ArtifactAST     `json:"ast"`
	ABI json.RawMessage `json:"abi"`
}

var artifactsDir string

func main() {
	cwd, err := os.Getwd()
	if err != nil {
		fmt.Printf("error: %v\n", err)
		os.Exit(1)
	}
	artifactsDir = filepath.Join(cwd, "forge-artifacts")

	if _, err := common.ProcessFilesGlob(
		[]string{"forge-artifacts/**/*.json"},
		[]string{},
		processFile,
	); err != nil {
		fmt.Printf("error: %v\n", err)
		os.Exit(1)
	}
}

func processFile(artifactPath string) (*common.Void, []error) {
	contractName := contractNameFromArtifactPath(artifactPath)
	artifact, err := readArtifact(artifactPath)
	if err != nil {
		return nil, []error{fmt.Errorf("failed to read artifact: %w", err)}
	}

	if !strings.HasPrefix(artifact.AST.AbsolutePath, "interfaces/") {
		return nil, nil
	}

	contractDef := getContractDefinition(artifact, contractName)
	if contractDef == nil || contractDef.ContractKind != "interface" {
		return nil, nil
	}

	if !strings.HasPrefix(contractName, "I") {
		return nil, []error{fmt.Errorf("%s: interface does not start with 'I'", contractName)}
	}

	semver, err := getContractSemver(artifact)
	if err != nil {
		return nil, []error{fmt.Errorf("failed to get contract semver: %w", err)}
	}

	if semver != "solidity^0.8.0" {
		return nil, []error{fmt.Errorf("%s: interface does not have correct compiler version (MUST be exactly solidity ^0.8.0)", contractName)}
	}

	if slices.Contains(excludeABICheck, contractName) {
		return nil, nil
	}

	contractArtifact, err := findSrcContractArtifact(contractName[1:])
	if err != nil {
		return nil, []error{fmt.Errorf("failed to read corresponding contract artifact: %w", err)}
	}
	if contractArtifact == nil {
		return nil, nil
	}

	interfaceABI := artifact.ABI
	contractABI := contractArtifact.ABI

	normalizedInterfaceABI, err := normalizeABI(interfaceABI)
	if err != nil {
		return nil, []error{fmt.Errorf("failed to normalize interface ABI: %w", err)}
	}

	normalizedContractABI, err := normalizeABI(contractABI)
	if err != nil {
		return nil, []error{fmt.Errorf("failed to normalize contract ABI: %w", err)}
	}

	if !compareABIs(normalizedInterfaceABI, normalizedContractABI) {
		return nil, []error{fmt.Errorf("%s: ABI differs from contract", contractName)}
	}

	return nil, nil
}

func isCheckedSrcPath(absPath string) bool {
	return strings.HasPrefix(absPath, "src/") &&
		!strings.HasPrefix(absPath, "src/libraries/") &&
		!strings.HasPrefix(absPath, "src/vendor/")
}

func findSrcContractArtifact(contractBasename string) (*Artifact, error) {
	contractDir := filepath.Join(artifactsDir, contractBasename+".sol")
	candidates := []string{filepath.Join(contractDir, contractBasename+".json")}

	if versioned, err := filepath.Glob(filepath.Join(contractDir, contractBasename+".*.json")); err == nil {
		slices.Sort(versioned)
		candidates = append(candidates, versioned...)
	}

	for _, candidate := range candidates {
		artifact, err := readArtifact(candidate)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if isCheckedSrcPath(artifact.AST.AbsolutePath) {
			return artifact, nil
		}
	}

	return nil, nil
}

func contractNameFromArtifactPath(artifactPath string) string {
	artifactName := strings.TrimSuffix(filepath.Base(artifactPath), ".json")
	contractName, _, _ := strings.Cut(artifactName, ".")
	return contractName
}

func readArtifact(path string) (*Artifact, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, fmt.Errorf("failed to open artifact file: %w", err)
	}
	defer file.Close()

	var artifact Artifact
	if err := json.NewDecoder(file).Decode(&artifact); err != nil {
		return nil, fmt.Errorf("failed to parse artifact file: %w", err)
	}

	return &artifact, nil
}

func getContractDefinition(artifact *Artifact, contractName string) *ContractDefinition {
	for _, node := range artifact.AST.Nodes {
		if node.NodeType == "ContractDefinition" && node.Name == contractName {
			return &node.ContractDefinition
		}
	}
	return nil
}

func getContractSemver(artifact *Artifact) (string, error) {
	for _, node := range artifact.AST.Nodes {
		if node.NodeType == "PragmaDirective" {
			return strings.Join(node.Literals, ""), nil
		}
	}
	return "", errors.New("semver not found")
}

func normalizeABI(abi json.RawMessage) ([]map[string]interface{}, error) {
	var abiData []map[string]interface{}
	if err := json.Unmarshal(abi, &abiData); err != nil {
		return nil, err
	}

	hasConstructor := false
	for _, item := range abiData {
		normalizeInternalTypes(item)
		if item["type"] == "function" && item["name"] == "__constructor__" {
			item["type"] = "constructor"
			delete(item, "name")
			delete(item, "outputs")
		}
		if item["type"] == "constructor" {
			hasConstructor = true
		}
	}

	if !hasConstructor {
		abiData = append(abiData, map[string]interface{}{
			"type":            "constructor",
			"stateMutability": "nonpayable",
			"inputs":          []interface{}{},
		})
	}

	return abiData, nil
}

func normalizeInternalTypes(item map[string]interface{}) {
	for key, value := range item {
		switch v := value.(type) {
		case string:
			if key == "internalType" {
				item[key] = normalizeInternalType(v)
			}
		case map[string]interface{}:
			normalizeInternalTypes(v)
		case []interface{}:
			for _, elem := range v {
				if elemMap, ok := elem.(map[string]interface{}); ok {
					normalizeInternalTypes(elemMap)
				}
			}
		}
	}
}

func compareABIs(interfaceABI, contractABI []map[string]interface{}) bool {
	makeKey := func(item map[string]interface{}) string {
		inputs, _ := json.Marshal(item["inputs"])
		outputs, _ := json.Marshal(item["outputs"])
		return fmt.Sprintf("%s_%s_%s_%s", getString(item, "type"), getString(item, "name"), inputs, outputs)
	}

	indexBy := func(items []map[string]interface{}) map[string]map[string]interface{} {
		out := make(map[string]map[string]interface{}, len(items))
		for _, item := range items {
			out[makeKey(item)] = item
		}
		return out
	}

	interfaceItems := indexBy(interfaceABI)
	contractItems := indexBy(contractABI)

	isMatch := true
	for key, item := range interfaceItems {
		if _, exists := contractItems[key]; !exists {
			log.Printf("REMOVE %s from interface: %s", getString(item, "type"), formatABIItem(item))
			isMatch = false
		}
	}
	for key, item := range contractItems {
		if _, exists := interfaceItems[key]; !exists {
			log.Printf("ADD %s to interface: %s", getString(item, "type"), formatABIItem(item))
			isMatch = false
		}
	}

	return isMatch
}

func formatABIItem(item map[string]interface{}) string {
	itemType := getString(item, "type")
	itemName := getString(item, "name")
	inputStr := formatABIParams(item["inputs"])
	outputStr := formatABIParams(item["outputs"])

	switch itemType {
	case "function":
		returnStr := ""
		if len(outputStr) > 0 {
			returnStr = fmt.Sprintf(" returns (%s)", strings.Join(outputStr, ", "))
		}
		return fmt.Sprintf("function %s(%s)%s", itemName, strings.Join(inputStr, ", "), returnStr)
	case "event":
		return fmt.Sprintf("event %s(%s)", itemName, strings.Join(inputStr, ", "))
	case "constructor":
		return fmt.Sprintf("constructor(%s)", strings.Join(inputStr, ", "))
	default:
		return fmt.Sprintf("%s %s(%s)", itemType, itemName, strings.Join(inputStr, ", "))
	}
}

func formatABIParams(raw interface{}) []string {
	params, _ := raw.([]interface{})
	out := make([]string, 0, len(params))
	for _, p := range params {
		paramMap, ok := p.(map[string]interface{})
		if !ok {
			continue
		}
		paramType := getString(paramMap, "internalType")
		if parts := strings.Fields(paramType); len(parts) == 2 {
			paramType = parts[1]
		}
		if paramName := getString(paramMap, "name"); paramName != "" {
			out = append(out, fmt.Sprintf("%s %s", paramType, paramName))
		} else {
			out = append(out, paramType)
		}
	}
	return out
}

func getString(m map[string]interface{}, key string) string {
	if val, ok := m[key]; ok {
		if str, ok := val.(string); ok {
			return str
		}
	}
	return ""
}
