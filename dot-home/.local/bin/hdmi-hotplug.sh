#!/usr/bin/env bash
# Display hotplug handler. Usage: hdmi-hotplug.sh [mirror|off]
# 默认: 外屏扩展到内屏右侧；mirror: 镜像；off: 只用内屏

export DISPLAY=${DISPLAY:-:0}
export XAUTHORITY=${XAUTHORITY:-$HOME/.Xauthority}

LOG=/tmp/hotplug.log
STAMP=/tmp/hdmi-hotplug-$UID.stamp
LOCK=/tmp/hdmi-hotplug-$UID.lock
mode=${1:-none}

[[ -n $HOTPLUG_DEBUG ]] && { exec 2>> /tmp/hotplug-debug.log; set -x; }
printf '%(%T)T start mode=%s\n' -1 "$mode" >> "$LOG"

# 只保留最新事件：新事件写入 stamp，旧事件在轮询时发现被取代就退出
my_id="$$-$EPOCHREALTIME"
echo "$my_id" > "$STAMP"

# 串行执行
exec 9> "$LOCK"
flock -w 10 9 || exit 1

# 一次 xrandr 查询，输出三类行：
#   C <name> <mode>  已连接，mode 为首选(带 +)模式，没有则取第一个
#   X <name>         已连接但模式列表还没出来（未就绪）
#   D <name>         未连接（可能还占着 CRTC，需要 --off）
probe() {
    xrandr 2>/dev/null | awk '
        function flush() { if (n != "") { if (f == "") print "X", n; else print "C", n, (p != "" ? p : f) } n = f = p = "" }
        $2 == "connected"    { flush(); n = $1; next }
        $2 == "disconnected" { flush(); print "D", $1; next }
        n != "" && $1 ~ /^[0-9]+x[0-9]+/ { if (f == "") f = $1; if (p == "" && $0 ~ /\+/) p = $1 }
        END { flush() }'
}

# 轮询直到状态就绪且连续两次一致（通常 0.1~0.3 秒），最多约 4 秒
prev= out=
for _ in {1..40}; do
    [[ $(< "$STAMP") == "$my_id" ]] || { printf '%(%T)T superseded\n' -1 >> "$LOG"; exit 0; }
    out=$(probe)
    if [[ -n $out && $'\n'$out != *$'\nX '* && $out == "$prev" ]]; then break; fi
    prev=$out
    sleep 0.1
done

declare -A M
all=() intern= extern= hdmi= dp=
while read -r t n m; do
    all+=("$n")
    [[ $t == C ]] || continue
    M[$n]=$m
    case $n in
        eDP*)   : "${intern:=$n}" ;;
        HDMI-*) : "${hdmi:=$n}" ;;
        DP-*)   : "${dp:=$n}" ;;
    esac
done <<< "$out"
extern=${hdmi:-$dp}

# 先关掉除内/外屏以外的所有 output（包括已拔掉的残留）
args=()
for n in "${all[@]}"; do
    [[ $n == "$intern" || $n == "$extern" ]] || args+=(--output "$n" --off)
done

if [[ -n $intern && -n $extern ]]; then
    [[ ${M[$intern]} =~ ^([0-9]+)x([0-9]+) ]]
    ires=${BASH_REMATCH[1]}x${BASH_REMATCH[2]} iw=${BASH_REMATCH[1]}
    in_args=(--output "$intern" --primary --mode "${M[$intern]}" --pos 0x0 --scale 1x1)
    case $mode in
        mirror)
            args+=("${in_args[@]}" --output "$extern" --mode "${M[$extern]}" --pos 0x0 --scale-from "$ires")
            label="$extern[*],$intern[*]" ;;
        off)
            args+=("${in_args[@]}" --output "$extern" --off)
            label="$extern,$intern[*]" ;;
        *)
            args+=(--output "$intern" --mode "${M[$intern]}" --pos 0x0 --scale 1x1
                   --output "$extern" --primary --mode "${M[$extern]}" --pos "${iw}x0" --scale-from "$ires")
            label="$extern[*],$intern" ;;
    esac
elif [[ -n $intern ]]; then
    args+=(--output "$intern" --primary --mode "${M[$intern]}" --pos 0x0 --scale 1x1)
    label="$intern[*]"
elif [[ -n $extern ]]; then
    args+=(--output "$extern" --primary --mode "${M[$extern]}" --pos 0x0 --scale 1x1)
    label="$extern[*]"
else
    printf '%(%T)T no connected display\n' -1 >> "$LOG"
    exit 1
fi

pkill -u "$UID" -x polybar

if ! xrandr "${args[@]}"; then
    sleep 0.3
    xrandr "${args[@]}" || printf '%(%T)T xrandr failed: %s\n' -1 "${args[*]}" >> "$LOG"
fi
printf '%(%T)T applied: %s\n' -1 "${args[*]}" >> "$LOG"

# 状态栏和通知放后台，不阻塞；9>&- 防止常驻进程继承锁
( gtk4-launch org.ray.desktop.statusbar
  notify-send -u low -t 5000 "Display Changed ($mode)" "$label" ) 9>&- >/dev/null 2>&1 &
