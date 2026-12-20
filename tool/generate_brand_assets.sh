#!/bin/sh
set -eu

root="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

render_svg() {
  source="$1"
  input="$work/$(basename "$source")"
  cp "$source" "$input"
  qlmanage -t -s 1024 -o "$work" "$input" >/dev/null 2>&1
  printf '%s/%s.png' "$work" "$(basename "$source")"
}

render_transparent_svg() {
  source="$1"
  output="$work/$(basename "$source").png"
  sips -s format png "$source" --out "$output" >/dev/null
  printf '%s' "$output"
}

resize() {
  sips -z "$2" "$2" "$1" --out "$3" >/dev/null
}

swiftc "$root/tool/flatten_png.swift" -o "$work/flatten_png"

resize_opaque() {
  "$work/flatten_png" "$1" "$3" "$2"
}

mark="$(render_svg "$root/assets/brand/trickle-mark.svg")"
launch="$(render_transparent_svg "$root/assets/brand/trickle-launch.svg")"
ios="$root/ios/Runner/Assets.xcassets/AppIcon.appiconset"

# The 20, 29 and 40 point icons each ship at all three scales.
for points in 20 29 40; do
  for scale in 1 2 3; do
    resize_opaque "$mark" "$((points * scale))" "$ios/Icon-App-${points}x${points}@${scale}x.png"
  done
done
resize_opaque "$mark" 1024 "$ios/Icon-App-1024x1024@1x.png"
resize_opaque "$mark" 120 "$ios/Icon-App-60x60@2x.png"
resize_opaque "$mark" 180 "$ios/Icon-App-60x60@3x.png"
resize_opaque "$mark" 76 "$ios/Icon-App-76x76@1x.png"
resize_opaque "$mark" 152 "$ios/Icon-App-76x76@2x.png"
resize_opaque "$mark" 167 "$ios/Icon-App-83.5x83.5@2x.png"

while read -r density pixels; do
  resize "$launch" "$pixels" "$root/android/app/src/main/res/mipmap-$density/ic_launcher.png"
done <<'DENSITIES'
mdpi 48
hdpi 72
xhdpi 96
xxhdpi 144
xxxhdpi 192
DENSITIES

resize_opaque "$mark" 512 "$root/store/trickle-icon-512.png"

launch_set="$root/ios/Runner/Assets.xcassets/TrickleLaunchMark.imageset"
resize "$launch" 96 "$launch_set/TrickleLaunchMark.png"
resize "$launch" 192 "$launch_set/TrickleLaunchMark@2x.png"
resize "$launch" 288 "$launch_set/TrickleLaunchMark@3x.png"
resize "$launch" 288 "$root/assets/brand/trickle-launch.png"
