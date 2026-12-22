#!/bin/bash
# macOS live test. Needs a built Groudig, signed-in agy and ffmpeg.
# Use production first-click planning. Rounds 1 / 2 swap the buttons,
# 3 tests a spoken correction and 4 waits for the entire request before seeing the window.
# 5 and 6 compare parallel and serial planning. 7 moves the target after the first click.
# 8–13 exercise scroll, hover and text entry paired with clicks in both orders.
# P3_WATCH=1 waits for automatic observations before and after the command.
set -eu
cd "$(dirname "$0")/../.."
if [[ ${1-} == --controls ]]; then shift; fi  # Previously experimental, now the default.
mkdir -p "$PWD/.build"
out=$(mktemp -d "$PWD/.build/p3-recording.XXXXXX")
echo "$out"
export P3_RUN="$out"
runner="$PWD/.build/BrowserDemo.app/Contents"
palette="$PWD/.build/P3Palette.app/Contents"
mkdir -p "$runner"/{MacOS,Frameworks,Resources} "$palette/MacOS"
cp Groudig.app/Contents/Frameworks/libvosk.dylib "$runner/Frameworks/"
cp Resources/desktop-guide.md Resources/research.md Resources/ax-preview.md Resources/screen-watch.md "$runner/Resources/"
cp Groudig.app/Contents/Resources/whisper-base.bin "$runner/Resources/"
ln -sfn "$PWD/Groudig.app/Contents/Resources/model" "$runner/Resources/model"
# Keep instrumentation and the route store out of the main app.
python3 - "$runner" "$palette" <<'PY'
from pathlib import Path
import os,sys,plistlib
out=Path(os.environ['P3_RUN'])
for root,exe,ident in [(sys.argv[1],'BrowserDemo','toptest'),(sys.argv[2],'P3Palette','p3palette')]:
    info=dict(CFBundleIdentifier='local.groudig.'+ident,CFBundleExecutable=exe,CFBundleName=exe,
              CFBundleVersion='1',CFBundlePackageType='APPL',NSHighResolutionCapable=True)
    (Path(root)/'Info.plist').write_bytes(plistlib.dumps(info))
def edit(s,src,dst):
    if s.count(src)!=1: raise SystemExit('Check instrumentation for '+src)
    return s.replace(src,dst)
store=Path('Sources/InterfaceMemory.swift').read_text()
(out/'Memory.swift').write_text(edit(store,'static let shared = InterfaceMemory()',
    'static let shared = InterfaceMemory(file:URL(fileURLWithPath:ProcessInfo.processInfo.environment["P3_RUN"]!+"/routes.json"))'))
s=Path('Sources/Session.swift').read_text()
s=edit(s,'let reqID=plan.beginRequest(kind:kind,text:text,at:sentAt)','let reqID=plan.beginRequest(kind:kind,text:text,at:sentAt);print("HE_SEND",sentAt,kind.tag,"req="+String(reqID),"count="+String(plan.requestCount),"replacing="+String(replacing),text);fflush(stdout)')
s=edit(s,'guard plan.applyResult(result,for:reqID) else {return}\n                if self.visualDraft===plan','print("HE_DRAFT",now(),kind.tag,"req="+String(reqID),text,result.decision as Any);fflush(stdout);guard plan.applyResult(result,for:reqID) else {return}\n                if self.visualDraft===plan')
s=edit(s,'guard plan.applyResult(result,for:reqID) else {return}\n            if let result','print("HE_DRAFT",now(),kind.tag,"req="+String(reqID),text,result?.decision as Any);fflush(stdout);guard plan.applyResult(result,for:reqID) else {return}\n            if let result')
s=edit(s,'_ = (waitBudget, now()-waitStart, now()-sentAt)','print("WAIT_END",now(),String(format:"budget=%.3f waited=%.3f elapsed=%.3f",waitBudget,now()-waitStart,now()-sentAt),"finished="+String(plan.finished));fflush(stdout)')
s=edit(s,'let fallbackSource=hadEarlyRequest ? "resend":"direct"','let fallbackSource=hadEarlyRequest ? "resend":"direct";print("HE_RESEND",now(),"source="+fallbackSource,"keepEarly="+String(keepEarly),"earlyReqs="+String(plan?.requestCount ?? 0),"resends="+String(plan?.resendCount ?? 0));fflush(stdout)')
s=edit(s,'private func recordFirstClickCommit(_ plan:VisualDraft?,source:String) {','private func recordFirstClickCommit(_ plan:VisualDraft?,source:String) {\n        print("HE_COMMIT",now(),"source="+source,"earlyReqs="+String(plan?.requestCount ?? 0),"resends="+String(plan?.resendCount ?? 0));fflush(stdout)')
s=edit(s,'private var mayPlanAhead=false','var serialTest=false\n    private var mayPlanAhead=false')
s=edit(s,'mayPlanAhead=steering==nil','mayPlanAhead = !serialTest && steering==nil')
s=edit(s,'forecast(in:snap,words:text,alternative:nil,draft:plan)','if !serialTest {forecast(in:snap,words:text,alternative:nil,draft:plan)}')
s=edit(s,'trace.append(Entry','print("TRACE",now(),s);fflush(stdout);trace.append(Entry')
s=edit(s,'let words=revised ?? sample.free','print("TRANSCRIPT",now(),sample.free,revised ?? "-");let words=revised ?? sample.free')
(out/'Session.swift').write_text(s+'\n'+Path('Test/P3Live/Run.swift').read_text())
PY
opts=(-swift-version 5 -target arm64-apple-macos14 -module-cache-path "$PWD/.build/ModuleCache")
swiftc "${opts[@]}" Test/P3Live/Palette.swift -o "$palette/MacOS/P3Palette"
codesign --force --sign - "$palette/.."
files=()
for f in Sources/*.swift; do
    case "$f" in Sources/App.swift|Sources/Check.swift|Sources/Session.swift|Sources/InterfaceMemory.swift) continue;; esac
    files+=("$f")
done
swiftc -O "${opts[@]}" -parse-as-library -import-objc-header Sources/Vosk.h "${files[@]}" "$out"/*.swift "$runner/Frameworks/libvosk.dylib" -o "$runner/MacOS/BrowserDemo"
codesign --force --sign - "$runner/.."
if [[ ${1-} == --build-only ]]; then exit 0; fi
ff=$(command -v ffmpeg || true)
if [[ -z "$ff" ]]; then
    ff_candidates=(.build/voice-tools/imageio_ffmpeg/binaries/ffmpeg-*)
    if [[ -e "${ff_candidates[0]}" ]]; then
        ff="${ff_candidates[0]}"
    fi
fi
[[ -x "$ff" ]] || { echo 'ffmpeg unavailable'; exit 1; }
if [[ $# == 0 ]]; then set -- 1 2; fi
for n in "$@"; do
    case $n in
        1|2|4) audio=Test/Independent.aiff;;
        3) audio="$out/correction.aiff"; say -v Tingting -r 190 -o "$audio" '请点击屏幕上紫色的按钮，不对，请点击绿色的按钮。';;
        5|6|7) audio="$out/sequence.aiff"
            if [[ ! -f "$audio" ]]; then say -v Tingting -r 190 -o "$audio" '请点击紫色的按钮，然后点击绿色的按钮。'; fi;;
        8|9|10|11|12|13)
            case $n in
                8) phrase='请向下滚动，然后点击绿色的按钮。';;
                9) phrase='请点击绿色的按钮，然后向下滚动。';;
                10) phrase='请把光标移到绿色按钮上，然后点击蓝色按钮。';;
                11) phrase='请点击搜索框，然后输入北京天气。';;
                12) phrase='在搜索框里输入北京天气，然后点击绿色的按钮。';;
                13) phrase='请点击绿色按钮，然后把光标移到蓝色按钮上。';;
            esac
            audio="$out/voice$n.aiff"
            say -v Tingting -r 190 -o "$audio" "$phrase";;
        *) exit 2;;
    esac
    mkdir "$out/P3Live$n-frames"
    : > "$out/P3Live$n-events.log"
    tailtime=$("$ff" -nostdin -hide_banner -i "$audio" -af silencedetect=noise=-40dB:d=0.12 -f null - 2>&1 | awk '/silence_start:/{t=$NF}END{print t}')
    [[ -n "$tailtime" ]]
    export "P3_AUDIO_END_$n=$tailtime" "P3_AUDIO_$n=$audio"
done
status=0
"$runner/MacOS/BrowserDemo" "$@" > "$out/live.log" 2>&1 || status=$?
for n in "$@"; do
    prefix="$out/P3Live$n"
    awk -v n="$n" '/^BEGIN /{take=($2==n)}take' "$out/live.log" > "$prefix.log"
    cat "$prefix-events.log" >> "$prefix.log"
    if ! grep -q '^recorded ' "$prefix.log"; then
        echo "Round $n interrupted. See $prefix.log"
        status=1
        continue
    fi
    python3 - "$prefix" <<'PY'
from pathlib import Path
import os, sys
p=sys.argv[1]
frames=sorted(Path(p+'-frames').glob('*.jpg'))
if not frames: raise SystemExit('No video frames')
prev=frames[0]
for i in range(int(frames[-1].stem)+1):
    dst=prev.with_name(f'{i:05d}.jpg')
    if not dst.exists(): os.link(prev,dst)
    prev=dst
PY
    var=P3_AUDIO_$n
    audio=${!var}
    delay=$(awk '/ AUDIO$/{print int($1*1000);exit}' "$prefix.log")
    delay=${delay:-0}
    "$ff" -loglevel error -framerate 25 -i "$prefix-frames/%05d.jpg" -i "$audio" \
        -filter_complex "[1:a]adelay=${delay}:all=1,apad[a]" -map 0:v -map '[a]' \
        -c:v libx264 -preset veryfast -crf 15 -vf 'pad=ceil(iw/2)*2:ceil(ih/2)*2' -pix_fmt yuv420p \
        -c:a aac -ar 44100 -shortest -movflags +faststart "$prefix.mp4"
    awk '/^VOICE_START/{start=$2} /^AUDIO_TAIL/{tail=$2} /NSEventType down/{printf "%.0f ms\n",($1-start-tail)*1000} /^SELECT/{print}' "$prefix.log"
done
if [[ $status != 0 ]]; then tail -n 8 "$out/live.log"; fi
exit "$status"
