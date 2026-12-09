# Courier development commands.
# Set GODOT to your Godot 4.7 binary if it is not named `godot` in PATH:
#   PowerShell: $env:GODOT = "C:\path\to\Godot_v4.7.2-stable_win64.exe"
#   bash:       export GODOT=/path/to/godot

godot := env_var_or_default("GODOT", "godot")

default:
    @just --list

# Generate .godot/ and register the Courier global class (needed on a fresh clone).
import:
    "{{godot}}" --headless --path . --editor --quit

# Run the headless test suite.
test: import
    "{{godot}}" --headless --path . --script res://tests/run_tests.gd

# Build dist/courier-<version>.zip for the Asset Library.
build:
    "{{godot}}" --headless --path . --script res://tools/build.gd

# Compare the current hot path with the original gist prototype.
bench:
    rm -f bench/legacy_rpc_tmp.gd
    "{{godot}}" --headless --path . --editor --quit
    git show $(git rev-list --max-parents=0 HEAD):rpc.gd > bench/legacy_rpc_tmp.gd
    "{{godot}}" --headless --path . --script res://bench/bench.gd
    rm -f bench/legacy_rpc_tmp.gd

# Full check: tests + package.
check: test build

[windows]
clean:
    powershell -NoProfile -Command "Remove-Item -Recurse -Force .godot, dist -ErrorAction SilentlyContinue"

[unix]
clean:
    rm -rf .godot dist
