#!/usr/bin/env bash

# Seeding replaces the simulator library. Never guess between multiple devices.
screenshot_simulator() {
  if [[ -n "${1:-}" ]]; then
    printf '%s\n' "$1"
    return
  fi
  xcrun simctl list devices booted | awk -F '[()]' '
    /^-- / { ios = /^-- iOS / }
    ios && /\(Booted\)/ { id = $(NF-3); count++ }
    END {
      if (!count) print "No booted iOS Simulator found." > "/dev/stderr"
      else if (count > 1) print "Multiple iOS simulators are running. Pass a simulator UDID." > "/dev/stderr"
      else { print id; exit }
      exit 1
    }'
}
