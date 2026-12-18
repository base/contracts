########################################################
#                        INSTALL                       #
########################################################

# Installs Foundry.
install-foundry:
  curl -L https://foundry.paradigm.xyz | bash
  ~/.foundry/bin/foundryup

# Installs pinned dependencies.
deps: clean-lib
  forge install --no-git \
    github.com/foundry-rs/forge-std@6853b9ec7df5dc0c213b05ae67785ad4f4baa0ea \
    github.com/OpenZeppelin/openzeppelin-contracts@ecd2ca2cd7cac116f7a37d0e474bbb3d7d5e1c4d \
    github.com/OpenZeppelin/openzeppelin-contracts-upgradeable@0a2cb9a445c365870ed7a8ab461b12acf3e27d63 \
    github.com/transmissions11/solmate@8f9b23f8838670afda0fd8983f2c41e8037ae6bc \
    github.com/Vectorized/solady@502cc1ea718e6fa73b380635ee0868b0740595f0 \
    github.com/base/nitro-validator@0ea0d12366b4fa44f9e07e4755f2ad36561cb674

# Cleans dependency installs.
clean-lib:
  rm -rf lib

########################################################
#                         BUILD                        #
########################################################

# Core forge build command.

forge-build *ARGS:
  forge build {{ARGS}}

  @# Forge build compiles only the src/ graph; the scripts/ graph is compiled by `forge script`.
  @# On the first invocation, `forge script` may compile a small set of dependencies.
  @# To avoid paying this cost in every CI test, we pre‑warm the script cache once here.
  @#
  @# Notes:
  @# - A single `forge script <any script> --skip-simulation` is sufficient to compile the script
  @#   dependency graph into the cache. Subsequent `forge script` runs (including other scripts)
  @#   will typically print "No files changed, compilation skipped".
  @# - We pass `--skip "/**/test/**"` to keep tests out of the graph and suppress warnings.
  @# - Providing a signature/args is not required for compilation; compilation happens before
  @#   argument validation and before execution. We still use `--skip-simulation` to guarantee
  @#   nothing runs in any case.
  @forge script "scripts/deploy/SystemDeploy.s.sol:SystemDeploy" \
    --skip "/**/test/**" \
    --sig "idonotexist()" \
    --skip-simulation \
    2>/dev/null || true

# Developer build command (faster).
forge-build-dev *ARGS:
  FOUNDRY_PROFILE=lite forge build {{ARGS}}

# Builds source contracts only.
build-source *ARGS:
  forge build --skip "/**/test/**" --skip "/**/scripts/**" {{ARGS}}

# Builds source contracts and scripts, skipping tests.
build-no-tests:
  forge build --skip "/**/test/**"

# Builds the contracts.
build *ARGS: lint-fix-no-fail
  just forge-build {{ARGS}}

# Builds the contracts (developer mode).
build-dev *ARGS: lint-fix-no-fail
  just forge-build-dev {{ARGS}}

# Builds the go-ffi tool for contract tests.
build-go-ffi:
  cd ./scripts/go-ffi && go build -buildvcs=false

# Cleans build artifacts and deployments.
clean:
  rm -rf ./artifacts ./forge-artifacts ./cache ./scripts/go-ffi/go-ffi ./deployments/hardhat/*


########################################################
#                         TEST                         #
########################################################

# Tests release versioning and tag safety without network access.
test-release:
  ./scripts/release/test-release.sh

# Runs standard contract tests.
test *ARGS: build-go-ffi
  forge test {{ARGS}}

# Runs standard contract tests (developer mode).
test-dev *ARGS: build-go-ffi
  FOUNDRY_PROFILE=lite forge test {{ARGS}}

# Runs standard contract tests with rerun flag.
test-rerun: build-go-ffi
  forge test --rerun -vvv

# Runs standard contract tests with rerun flag (developer mode).
test-dev-rerun: build-go-ffi
  FOUNDRY_PROFILE=lite forge test --rerun -vvv

# Runs contract coverage.
coverage: build-go-ffi
  forge coverage

# Runs contract coverage with lcov.
coverage-lcov *ARGS: build-go-ffi
  forge coverage {{ARGS}} --report lcov --report-file lcov.info

########################################################
#                        DEPLOY                        #
########################################################

# Generates the L2 genesis state.
genesis:
  forge script scripts/L2Genesis.s.sol:L2Genesis --sig 'runWithStateDump()'

########################################################
#                       SNAPSHOTS                      #
########################################################

# Generates ABI and storage layout snapshots for contracts without building.
[positional-arguments]
snapshots-abi-storage-no-build *ARGS:
  go run ./scripts/autogen/generate-snapshots "$@"

# Generates ABI and storage layout snapshots for contracts.
# Uses --force to ensure artifacts reflect the current profile regardless of cache state.
snapshots-abi-storage:
  just build-source --force
  just snapshots-abi-storage-no-build

# Updates the snapshots/semver-lock.json file without building contracts.
[positional-arguments]
semver-lock-no-build *ARGS:
  go run ./scripts/autogen/generate-semver-lock "$@"

# Updates the snapshots/semver-lock.json file.
# Uses --force to ensure artifacts reflect the current profile regardless of cache state.
semver-lock:
  just build-source --force
  just semver-lock-no-build

# Generates core snapshots without building contracts.
snapshots-no-build: snapshots-abi-storage-no-build semver-lock-no-build

# Builds contracts and then generates core snapshots.
# Uses `semver-lock` (which includes --force) instead of `semver-lock-no-build`
# to ensure artifacts reflect the current profile regardless of cache state.
snapshots: semver-lock snapshots-abi-storage-no-build


########################################################
#                        CHECKS                        #
########################################################

# Checks that snapshots match regenerated output without building.
snapshots-check-no-build:
  #!/usr/bin/env bash
  set -euo pipefail
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  just snapshots-abi-storage-no-build -out "$tmp"
  just semver-lock-no-build -out "$tmp/semver-lock.json"
  rc=0
  diff -u snapshots/semver-lock.json "$tmp/semver-lock.json" || rc=1
  diff -ru snapshots/abi "$tmp/abi" || rc=1
  diff -ru snapshots/storageLayout "$tmp/storageLayout" || rc=1
  if [ "$rc" -ne 0 ]; then
    echo "Snapshots are out of date. Run 'just snapshots' and commit the changes." >&2
    exit 1
  fi

# Checks that snapshots match regenerated output.
snapshots-check:
  just build-source --force
  just snapshots-check-no-build

# Checks interface correctness without building.
interfaces-check-no-build:
  go run ./scripts/checks/interfaces

# Checks that all interfaces are appropriately named and accurately reflect the corresponding
# contract that they're meant to represent. We run "clean" before building because leftover
# artifacts can cause the script to detect issues incorrectly.
interfaces-check: clean build interfaces-check-no-build

# Checks that the size of the contracts is within the limit.
size-check:
  forge build --sizes --skip "/**/test/**" --skip "/**/scripts/**"

# Checks that contracts are properly linted.
lint-check:
  forge fmt --check

# Checks Solidity lints via forge lint (including unsafe-typecast on non-vendor src/ and scripts/).
forge-lint-check:
  forge lint --deny notes
  forge lint --deny notes --only-lint unsafe-typecast -- $(find src -path src/vendor -prune -o -name '*.sol' -print | sort) scripts

# Checks that spacer variables are correctly inserted without building.
validate-spacers-no-build:
  go run ./scripts/checks/spacers

# Checks that spacer variables are correctly inserted.
validate-spacers: build validate-spacers-no-build

# Runs all checks.
check:
  just lint-check
  just forge-lint-check
  go test ./...
  just snapshots-check
  just size-check
  just validate-spacers-no-build
  just forge-build
  just interfaces-check-no-build

########################################################
#                      DEV TOOLS                       #
########################################################

# Cleans, builds, lints, and runs all checks.
# Alias for pre-pr.
pre-commit *ARGS:
  just pre-pr {{ARGS}}

# Cleans, builds, lints, and runs all checks.
pre-pr *ARGS:
  #!/bin/bash
  set -e
  # Optionally clean the previous build.
  # --clean is typically not needed but can force a clean build if you suspect cache issues.
  if [[ "{{ARGS}}" == *"--clean"* ]]; then
      just clean
  fi

  # Create temp directory for build cache.
  TEMP_BUILD_DIR=$(mktemp -d)
  backed_up=0
  cleanup() {
    if [ "$backed_up" -eq 1 ] && [ -d "$TEMP_BUILD_DIR" ]; then
      rm -rf artifacts forge-artifacts cache
      if [ -d "$TEMP_BUILD_DIR/artifacts" ]; then mv "$TEMP_BUILD_DIR/artifacts" ./; fi
      if [ -d "$TEMP_BUILD_DIR/forge-artifacts" ]; then mv "$TEMP_BUILD_DIR/forge-artifacts" ./; fi
      if [ -d "$TEMP_BUILD_DIR/cache" ]; then mv "$TEMP_BUILD_DIR/cache" ./; fi
    fi
    rm -rf "$TEMP_BUILD_DIR"
  }
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  just build-dev

  # Cache build artifacts for the dev build. We expect that developers will
  # generally be using the dev build, but a production build of the src
  # contracts is required for generating the correct snapshots. Production
  # build will overwrite the cache for the dev build, which ultimately means
  # that developers would have to wait a full minute for the dev build each
  # time they run this command. By caching the artifacts for the dev build, we
  # can save a lot of marginal time.
  if [ -d artifacts ]; then cp -r artifacts "$TEMP_BUILD_DIR/"; fi
  if [ -d forge-artifacts ]; then cp -r forge-artifacts "$TEMP_BUILD_DIR/"; fi
  if [ -d cache ]; then cp -r cache "$TEMP_BUILD_DIR/"; fi
  backed_up=1

  just lint
  just check

twrap:
    #!/usr/bin/env sh
    if [ -z "$WRAP_DISABLED" ]; then
        tput rmam
        export WRAP_DISABLED=1
        echo "Terminal line wrapping disabled"
    else
        tput smam
        unset WRAP_DISABLED
        echo "Terminal line wrapping enabled"
    fi

# Fixes linting errors.
lint-fix:
  forge fmt

# Fixes linting errors but doesn't fail if there are syntax errors. Useful for build command
# because the output of forge fmt can sometimes be difficult to understand but if there's a syntax
# error the build will fail anyway and provide more context about what's wrong.
lint-fix-no-fail:
  forge fmt || true

# Fixes linting errors and checks that the code is correctly formatted.
lint: lint-fix lint-check
