#!/bin/zsh
# Tests the pure logic of the recording pipeline: compiles the app sources listed below together with Tests/*.swift
# into build/tests and runs them. Nothing is launched, captured or recorded. Prints one line per test and a
# summary; exits non-zero when the build or any test fails. What the app code prints goes to build/tests/output.log.
# Usage: Tools/test.sh [-v] [word in the test names to run]
cd "$(dirname "$0")/.."
sources=(
  Holdfast/AppSettings.swift
  Holdfast/Loudness.swift
  Holdfast/MicConverter.swift
  Holdfast/MovieWriter.swift
  Holdfast/RecorderController.swift
  Holdfast/RecordingContext.swift
  Holdfast/RecordingFileStore.swift
  Holdfast/RecordingLogic.swift
  Holdfast/RecordingMixer.swift
  Holdfast/RecordingMonitor.swift
  Holdfast/RecordingRecovery.swift
  Holdfast/RecordingSession.swift
  Holdfast/StatusDisplay.swift
  Holdfast/SystemAudioSource.swift
  Holdfast/SystemAudioTap.swift
  Holdfast/Supports/DiskSpace.swift
  Tests/*.swift
)
mkdir -p build/tests
binary=build/tests/tests
# Link LAME when a Release build has already compiled it, so MP3 encoding tests run automatically without breaking clean checkouts
lame_args=()
lame_obj=build/Build/Products/Release/LAME.o
lame_map=build/Build/Intermediates.noindex/GeneratedModuleMaps/LAME.modulemap
lame_inc=build/SourcePackages/checkouts/SwiftLAME/Sources/LAME/include
if [[ -f $lame_obj && -f $lame_map && -d $lame_inc ]]; then
  lame_args=(-Xcc "-I$lame_inc" -Xcc "-fmodule-map-file=$lame_map" "$lame_obj")
fi
build_key="$sources $lame_args"
# Rebuilt when a source is newer than the binary or the list of sources/flags is not the one it was built from
# (a test file that was removed or renamed must not keep running from the old binary)
if [[ ! -x $binary || "$(<$binary.sources)" != "$build_key" || -n $(find $sources Tools/test.sh -newer $binary) ]] 2>/dev/null; then
  rm -f $binary $binary.sources
  swiftc -Onone -suppress-warnings -swift-version 5 -target arm64-apple-macosx15.0 -o $binary $sources "${lame_args[@]}" || { echo "TESTS FAILED TO BUILD"; exit 1 }
  print -r -- "$build_key" > $binary.sources
fi
exec $binary "$@"
