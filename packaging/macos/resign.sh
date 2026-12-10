#!/bin/bash
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
app=$1
parent=$2
lang=${3:-zh}
identifier=io.github.pengx17.PinShot

step() {
  if [[ "$lang" == en ]]; then stage=$2; else stage=$1; fi
}
failed() {
  local status=$?
  if (( status != 0 )); then
    osascript - "$stage" <<'APPLESCRIPT' || true
on run argv
  display alert "PinShot" message (item 1 of argv) as warning
end run
APPLESCRIPT
  fi
}
trap failed EXIT
step 'PinShot 未能退出。' 'PinShot did not exit.'
[[ "$parent" =~ ^[1-9][0-9]*$ ]]
for ((i=0; i<100; i++)); do
  kill -0 "$parent" 2>/dev/null || break
  sleep 0.1
done
if kill -0 "$parent" 2>/dev/null; then exit 1; fi

step '无法确认应用或读取构建签名身份。' 'Could not identify the app or read its build signing identity.'
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" == "$identifier" ]]
IFS= read -r identity < "$app/Contents/Resources/signing-identity"
[[ -n "$identity" ]]
step '重新签名失败，请检查应用写入权限和构建时使用的签名身份。' 'Signing failed. Check write access and the build signing identity.'
codesign --force --sign "$identity" "$app"
step '应用签名校验失败。' 'Signature verification failed.'
codesign --verify --deep --strict "$app"
step '屏幕录制权限重置失败。' 'Could not reset screen recording permission.'
reset_ok=1
tccutil reset ScreenCapture "$identifier" || reset_ok=0
step '无法重新打开 PinShot。' 'Could not reopen PinShot.'
open "$app"
step 'PinShot 已重启，但屏幕录制权限重置失败。' 'PinShot restarted, but the screen recording permission reset failed.'
(( reset_ok ))
