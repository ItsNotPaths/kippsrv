#!/bin/sh
# Start the daemon on its own source files, talk to it with socat, check what
# comes back. socat is a first-class client, so the checks use nothing else.
set -u
cd "$(dirname "$0")/.."

TOP=/tmp/kippsrv-check.$$
FAILS=0
SERVERS=""

cleanup() { kill $SERVERS 2>/dev/null; rm -rf "/tmp/kippsrv-check.$$"; }
trap cleanup EXIT

# A kippsrv with XDG folders under $1, so nothing of the session is read. The
# kippbus built in build/ is the one its sources run.
# Source files go in $1/data/kippsrv/sources.d, the system folder, or
# $1/config/kippsrv/sources.d, the user's.
folders() {
	mkdir -p "$1/run" "$1/config/kippsrv/sources.d" "$1/data/kippsrv/sources.d"
}
start() {
	PATH="$PWD/build:$PATH" XDG_RUNTIME_DIR="$1/run" XDG_CONFIG_HOME="$1/config" XDG_DATA_HOME="$1/home" \
		XDG_DATA_DIRS="$1/data" build/kippsrv 2>"$1/err" &
	SERVERS="$SERVERS $!"
	sleep 0.4
}

# A shipped file with its own one-line sources taken out and the one given put in.
adapter() {
	grep -v '^source' "sources.d/$1"
	printf '%s\n' "$2"
}

# Lines that do not name a client are sent as client "check".
ask() {
	case "$1" in
	connect*|'') printf '%s' "$1" ;;
	*)           printf 'connect\tcheck\n%s' "$1" ;;
	esac | timeout 2 socat -t1 - UNIX-CONNECT:"$SOCK" 2>/dev/null
}

want() {
	name=$1 pattern=$2 send=$3
	if ask "$send" | grep -q "$pattern"; then
		echo "ok    $name"
	else
		echo "FAIL  $name (no match for '$pattern')"
		FAILS=$((FAILS + 1))
	fi
}

want_none() {
	name=$1 pattern=$2 send=$3
	if ask "$send" | grep -q "$pattern"; then
		echo "FAIL  $name (got '$pattern')"
		FAILS=$((FAILS + 1))
	else
		echo "ok    $name"
	fi
}

said() {
	name=$1 pattern=$2
	if grep -q "$pattern" "$TOP/err"; then
		echo "ok    $name"
	else
		echo "FAIL  $name (stderr has no '$pattern')"
		FAILS=$((FAILS + 1))
	fi
}

folders "$TOP"
SYSTEM=$TOP/data/kippsrv/sources.d
USER=$TOP/config/kippsrv/sources.d
SOCK=$TOP/run/kippsrv.sock

# The source ends long before the consumer connects. Everything the consumer
# sees comes out of the store.
adapter wm-dwl.lua 'source { name = "wm", exec = "cat tests/fmt/dwl.txt",
         retains = {"tag/*", "focus", "layout/*", "title/*", "app/*"} }' > "$SYSTEM/wm-dwl.lua"

# A claim overlapping one already loaded refuses its file, and so does a taken
# name. Files load in name order, so a-owner is first.
echo 'source { name = "owner", retains = {"x/*"} }' > "$SYSTEM/a-owner.lua"
echo 'source { name = "greedy", exec = "true", retains = {"x/y/*"} }' > "$USER/b-greedy.lua"
echo 'source { name = "owner", exec = "true" }' > "$SYSTEM/c-twin.lua"

# The user's file replaces the system file of the same name.
echo 'source { name = "system-copy", exec = "true" }' > "$SYSTEM/d-same.lua"
echo 'source { name = "user-copy", exec = "true" }' > "$USER/d-same.lua"

# A request reaches the source that takes it, and its answer comes back as
# the source's own output.
cat > "$SYSTEM/f-echo.lua" <<'EOF2'
source { name = "echo", exec = "cat", takes = "echo/request", retains = "echo/*" }
function request(m)
	if not m.payload.word then return nil, "badarg", "word= is missing" end
	return "echo " .. m.payload.word .. "\n"
end
function feed(line)
	local word = line:match("^echo (%S+)$")
	if word then k.retain("echo/" .. word, "seen=1") end
end
EOF2

# A file with no request speaks kipp, so its source is sent the line as it is.
cat > "$SYSTEM/g-pass.lua" <<'EOF2'
source { name = "pass", takes = "pass/request", retains = "pass/*",
         exec = [[awk -F'\t' '{ print "retain\tpass/got\t" $3; fflush() }']] }
EOF2

# A retain outside the source's claim is dropped.
cat > "$SYSTEM/e-stray.lua" <<'EOF2'
source { name = "stray", exec = "echo go", retains = {"y/*"} }
function feed(line) k.retain("z/1", "a=b") end
EOF2

start "$TOP"

want greeting   'version	2	broker=kippsrv'   ''
want dump       'retain	tag/0/1	state=occupied' 'subscribe	*
'
want urgent     'retain	tag/0/4	state=occupied,urgent' 'subscribe	*
'
want_none emptied '^retain	tag/0/3'          'subscribe	*
'
want late       'retain	layout/0'              'subscribe	*
'
want sync       '^sync	tag/\*$'              'subscribe	tag/*
'
want second_sub '^retain	layout'               'subscribe	tag/*
subscribe	layout/*
'
want_none only_match '^retain	tag/'           'subscribe	layout/*
'
want status     'retain	status/wm	state=online	retains=tag/\*,focus,' 'subscribe	status/*
'
if printf 'subscribe\t*\n' | timeout 2 socat -t1 - UNIX-CONNECT:"$SOCK" 2>/dev/null |
   grep -q 'error	noconnect'; then
	echo "ok    noconnect"
else
	echo "FAIL  noconnect (a line before connect was not refused)"
	FAILS=$((FAILS + 1))
fi
want no_forgery 'error	badtopic	topic=tag/0/9	msg=outside its claim' 'retain	tag/0/9	state=focused
'
want claimed    '^retain	x/1	v=1'          'connect	owner
subscribe	x/*
retain	x/1	v=1
'
ask 'connect	owner
will	retain	x/state	state=offline
' >/dev/null
want will       '^retain	x/state	state=offline' 'subscribe	x/*
'
want empty_retain 'error	badarg	topic=x/1	msg=retain needs a field, delete has none' 'connect	owner
retain	x/1
'
want deleted    '^delete	x/1$'             'connect	owner
subscribe	x/*
retain	x/1	v=1
delete	x/1
'
ask 'connect	owner
retain	x/gone	v=1
will	delete	x/gone
' >/dev/null
want_none will_delete '^retain	x/gone'      'subscribe	x/*
'
want request    '^retain	echo/hi	seen=1'   'subscribe	echo/*
publish	echo/request	word=hi
'
want passthrough '^retain	pass/got	word=hi'  'subscribe	pass/*
publish	pass/request	word=hi
'
want request_refused 'error	badarg	topic=echo/request	msg=word= is missing' 'publish	echo/request
'
want no_verb    'error	badverb	verb=TAG'      'TAG	9
'
want own_line   '^publish	key/x$'           'subscribe	key/*
publish	key/x
'
want_none unsubscribed '^publish'           'subscribe	key/*
unsubscribe	key/*
publish	key/x
'
want_none unheard '^publish'                'publish	key/x
'

said claim_refused   'b-greedy.lua was not loaded: .*a-owner.lua already claims'
want_none claim_gone 'status/greedy'        'subscribe	status/*
'
said name_refused    'c-twin.lua was not loaded: .*a-owner.lua already names a source "owner"'
want user_file       'status/user-copy'     'subscribe	status/*
'
want_none system_file 'status/system-copy'  'subscribe	status/*
'
said outside_claim   'source "stray" wrote "z/1", outside its claim'
want_none stray_dropped '^retain	z/'        'subscribe	*
'

# D-Bus needs a live session bus and gdbus. Missing either is a skip. Each
# server owns a test name, never the real one: taking that stops whatever
# holds it, which is not a thing a test does.
if command -v gdbus >/dev/null && [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
	B=$TOP/bus
	folders "$B"
	SOURCES=$B/data/kippsrv/sources.d
	TRAY=org.kippsrv.CheckTray.p$$
	NOTIFY=org.kippsrv.CheckNotify.p$$
	NPATH=/org/freedesktop/Notifications
	NIFACE=org.freedesktop.Notifications

	# A request answered with a call line reaches the bus. This one registers
	# an item with the tray below, so the tray's fact shows the call arrived.
	{ cat <<EOF2
source { name = "match", retains = "sig/*", takes = "sig/request",
         exec = [[kippbus match "type='signal',interface='org.kippsrv.Test'"]] }
function request(m)
	return "call\t$TRAY\t/StatusNotifierWatcher\torg.kde.StatusNotifierWatcher\t" ..
	       "RegisterStatusNotifierItem\ts\torg.test.Called\n"
end
EOF2
	  cat tests/lua/dbus_echo.lua; } > "$SOURCES/match.lua"
	adapter tray-snw.lua "source { name = \"tray\", exec = \"kippbus tray $TRAY\",
         retains = \"tray/*\", takes = \"tray/request\" }" > "$SOURCES/tray-snw.lua"
	adapter notify-fdo.lua "source { name = \"notify\", exec = \"kippbus notify $NOTIFY\",
         retains = \"notif/*\", takes = \"notif/request\" }" > "$SOURCES/notify-fdo.lua"
	CHOOSER=org.kippsrv.CheckChooser.p$$
	adapter filechooser-fdo.lua "source { name = \"filechooser\", exec = \"kippbus filechooser $CHOOSER\",
         retains = \"filechooser/kippbus/*\",
         takes = { \"filechooser/path\", \"filechooser/answer\", \"filechooser/cancel\" } }" \
		> "$SOURCES/filechooser-fdo.lua"

	MANAGER=org.kippsrv.CheckManager.p$$
	echo "source { name = \"filemanager\", exec = \"kippbus filemanager $MANAGER\" }" > "$SOURCES/filemanager.lua"

	# A name already on the bus at start is called with --each, and one that
	# leaves takes its fact with it.
	NAMES=org.kippsrv.CheckNames.p$$
	sleep 10 | build/kippbus notify "$NAMES.one" &
	NAMED=$!
	cat > "$SOURCES/names.lua" <<EOF2
source { name = "names", retains = "named/*",
         exec = [[kippbus match --names $NAMES --each "$NPATH $NIFACE GetServerInformation"]] }
function feed(line)
	local message = k.json(line)
	if not message then return end
	if message.type == "left" then k.delete("named/one") end
	if message.type == "method_return" then k.retain("named/one", "server=" .. message.body[1].data) end
end
EOF2
	sleep 0.3
	start "$B"
	SOCK=$B/run/kippsrv.sock
	STATE=$B/run/kippsrv.state

	gdbus emit --session --object-path /x --signal org.kippsrv.Test.Sig \
		"'hello'" "{'k1': <'v1'>, 'k2': <42>}" >/dev/null 2>&1
	sleep 0.4
	# a variant is collapsed the way busctl collapses it, so one adapter
	# works whether a fact was polled or pushed
	if grep -q 's=hello	k1=v1	k2=42' "$STATE"; then
		echo "ok    a signal reaches the adapter as busctl's JSON"
	else
		echo "FAIL  the signal did not reach the adapter"
		FAILS=$((FAILS + 1))
	fi

	if grep -q '^retain	named/one	server=kippbus' "$STATE"; then
		echo "ok    a name on the bus at start is called with --each"
	else
		echo "FAIL  the --each reply did not reach the adapter"
		FAILS=$((FAILS + 1))
	fi
	kill $NAMED
	sleep 0.4
	if ! grep -q '^retain	named/' "$STATE"; then
		echo "ok    a name that leaves drops its fact"
	else
		echo "FAIL  the name left and its fact stayed"
		FAILS=$((FAILS + 1))
	fi

	gdbus call --session --dest "$TRAY" --object-path /StatusNotifierWatcher \
		--method org.kde.StatusNotifierWatcher.RegisterStatusNotifierItem "'org.test.Item'" \
		>/dev/null 2>&1
	got=$(gdbus call --session --dest "$TRAY" --object-path /StatusNotifierWatcher \
		--method org.freedesktop.DBus.Properties.Get \
		"'org.kde.StatusNotifierWatcher'" "'RegisteredStatusNotifierItems'" 2>/dev/null)
	if printf '%s' "$got" | grep -q 'org.test.Item' &&
	   grep -q '^retain	tray/org.test.Item/StatusNotifierItem	state=registered' "$STATE"; then
		echo "ok    the tray owns a name and an item becomes a fact"
	else
		echo "FAIL  the tray did not register ($got)"
		FAILS=$((FAILS + 1))
	fi

	ask 'publish	sig/request
' >/dev/null
	sleep 0.4
	if grep -q '^retain	tray/org.test.Called/' "$STATE"; then
		echo "ok    a call line reaches the bus"
	else
		echo "FAIL  the call line did not reach the bus"
		FAILS=$((FAILS + 1))
	fi

	# The reply is the id, and the id is what everything else names.
	id=$(gdbus call --session --dest "$NOTIFY" --object-path "$NPATH" --method "$NIFACE.Notify" \
		"'grim'" "uint32 0" "'camera'" "'Screenshot saved'" "'body'" "@as []" \
		"{'urgency': <byte 2>}" "int32 0" 2>/dev/null | sed -n 's/^(uint32 \([0-9]*\),)$/\1/p')
	sleep 0.4
	line=$(grep '^retain	notif/' "$STATE" | head -1)
	if [ "$id" = "1" ] && printf '%s' "$line" | grep -q 'app=grim.*urgency=critical'; then
		echo "ok    Notify answers with an id, and a hint reaches the fact"
	else
		echo "FAIL  no usable notif fact ($id, $line)"
		FAILS=$((FAILS + 1))
	fi

	ask 'publish	notif/request	action=read
' >/dev/null
	sleep 0.4
	if grep '^retain	notif/' "$STATE" | grep -q 'read=1'; then
		echo "ok    a request reaches kippbus as kipp"
	else
		echo "FAIL  action=read left nothing read"
		FAILS=$((FAILS + 1))
	fi

	gdbus call --session --dest "$NOTIFY" --object-path "$NPATH" \
		--method "$NIFACE.CloseNotification" "uint32 ${id:-1}" >/dev/null 2>&1
	sleep 0.4
	if ! grep -q '^retain	notif/' "$STATE"; then
		echo "ok    closing one drops its fact"
	else
		echo "FAIL  the closed notification is still a fact"
		FAILS=$((FAILS + 1))
	fi

	# The file manager. A call becomes one line per folder.
	{ printf 'connect	watch\nsubscribe	filemanager/*\n'; sleep 30; } 2>/dev/null |
		socat -t1 - UNIX-CONNECT:"$SOCK" > "$B/shown" 2>/dev/null &
	SERVERS="$SERVERS $!"
	sleep 0.2
	manage() {
		gdbus call --session --timeout 5 --dest "$MANAGER" --object-path /org/freedesktop/FileManager1 \
			--method "org.freedesktop.FileManager1.$1" "$2" "''" >/dev/null 2>&1
	}
	if manage ShowItems "['file:///tmp/a%20b/100%25.txt', 'file:///tmp/a%20b/other', 'file://localhost/srv/x']" &&
	   manage ShowFolders "['file:///tmp/a%20b/']" &&
	   ! manage ShowItems "['https://example.org/x', 'file://elsewhere/x', 'file:///a%0Ab']" &&
	   sleep 0.4 &&
	   [ "$(grep '^publish' "$B/shown")" = "publish	filemanager/show	path=/tmp/a b/100%.txt
publish	filemanager/show	path=/srv/x
publish	filemanager/open	path=/tmp/a b" ]; then
		echo "ok    show in folder is one line per folder, and nothing local is an error"
	else
		echo "FAIL  show in folder ($(cat "$B/shown"))"
		FAILS=$((FAILS + 1))
	fi

	# The file chooser. A call becomes facts and an ask; kipp lines answer it.
	PORTAL=/org/freedesktop/portal/desktop
	{ printf 'connect	watch\nsubscribe	filechooser/ask\n'; sleep 30; } 2>/dev/null |
		socat -t1 - UNIX-CONNECT:"$SOCK" > "$B/asks" 2>/dev/null &
	SERVERS="$SERVERS $!"
	sleep 0.2

	passed() { echo "ok    $1"; }
	failed() { echo "FAIL  $1"; FAILS=$((FAILS + 1)); }

	# $1 is OpenFile or SaveFile. The handle's last part and the title are
	# both $2, so title=$2 finds its fact. $3 is the a{sv}, $4 the parent.
	choose() {
		gdbus call --session --timeout 10 --dest "$CHOOSER" --object-path "$PORTAL" \
			--method "org.freedesktop.impl.portal.FileChooser.$1" "$PORTAL/request/check/$2" \
			"'app'" "${4:-''}" "'$2'" "$3" > "$B/reply.$2" 2>&1 &
	}
	topic_of() {
		grep -E "^retain	filechooser/kippbus/[0-9]+-[0-9]+	.*title=$1$" "$STATE" | cut -f2
	}
	fact_of() {
		grep "^retain	$1	" "$STATE" | cut -f3-
	}
	# gdbus prints only when the reply comes.
	reply_of() {
		attempt=0
		while [ ! -s "$B/reply.$1" ] && [ "$attempt" -lt 30 ]; do
			sleep 0.1
			attempt=$((attempt + 1))
		done
		cat "$B/reply.$1"
	}
	# An ay holding text and its NUL. gdbus's b'...' is not used: some
	# builds corrupt it.
	bytes_of() {
		printf '[byte %s 0x00]' "$(printf '%s' "$1" | od -An -tx1 -v | sed 's/[0-9a-f][0-9a-f]/0x&,/g' | tr -d '\n')"
	}
	gone() {
		! grep -qE "	$1(/|	|$)" "$STATE"
	}
	CANCELLED='(uint32 1, @a{sv} {})'
	FAILED='(uint32 2, @a{sv} {})'

	# Two at once, answered in reverse order, their paths interleaved.
	choose SaveFile save "{'current_name': <'a b.txt'>, 'current_folder': <$(bytes_of /tmp/x)>,
		'filters': <[('Text', [(uint32 0, '*.txt'), (uint32 1, 'text/plain')]), ('All', [(uint32 0, '*')])]>,
		'current_filter': <('All', [(uint32 0, '*')])>}" "'wayland:abc'"
	choose OpenFile open "{'multiple': <true>}" "'x11:12'"
	sleep 0.6
	save=$(topic_of save)
	open=$(topic_of open)
	pid=$(pgrep -f "^kippbus filechooser $CHOOSER")
	if [ "${save%-*}" = "filechooser/kippbus/$pid" ] && [ "${open%-*}" = "filechooser/kippbus/$pid" ] &&
	   [ "$save" != "$open" ] &&
	   [ "$(fact_of "$save")" = "kind=save	filter=1	name=a b.txt	folder=/tmp/x	parent=abc	title=save" ] &&
	   [ "$(fact_of "$save/filter/0")" = "name=Text	globs=*.txt	mimes=text/plain" ] &&
	   [ "$(fact_of "$save/filter/1")" = "name=All	globs=*" ] &&
	   [ "$(fact_of "$open")" = "kind=open	multiple=1	title=open" ] &&
	   grep -qx "publish	filechooser/ask	topic=$save" "$B/asks" &&
	   grep -qx "publish	filechooser/ask	topic=$open" "$B/asks"; then
		passed "a SaveFile and an OpenFile become facts under <pid>-<count>, and asks"
	else
		failed "the chooser facts are wrong ($save: $(fact_of "$save"); $open: $(fact_of "$open"))"
	fi

	ask "publish	filechooser/path	topic=$open	path=/tmp/100%/é
publish	filechooser/path	topic=$save	path=/tmp/x/a b.txt
publish	filechooser/path	topic=$open	path=/tmp/y
publish	filechooser/answer	topic=$open	paths=2
publish	filechooser/answer	topic=$save	paths=1
" >/dev/null
	got_open=$(reply_of open)
	got_save=$(reply_of save)
	sleep 0.4
	if [ "$got_open" = "(uint32 0, {'uris': <['file:///tmp/100%25/%C3%A9', 'file:///tmp/y']>})" ] &&
	   [ "$got_save" = "(uint32 0, {'uris': <['file:///tmp/x/a%20b.txt']>})" ] &&
	   gone "$save" && gone "$open"; then
		passed "each answer replies with only its own paths as URIs, and its facts go"
	else
		failed "the answers crossed or stayed ($got_open; $got_save)"
	fi

	ask "publish	filechooser/answer	topic=$save	paths=1
publish	filechooser/answer	topic=filechooser/kippbus/0-0	paths=1
" >/dev/null
	sleep 0.2
	if [ "$(grep -c 'a filechooser request was dropped: topic= names no live request' "$B/err")" = 2 ]; then
		passed "an answer for a finished or never issued request is refused"
	else
		failed "an answer for a request that is not live was not refused"
	fi

	choose OpenFile cancel "{'directory': <true>}"
	sleep 0.4
	cancel=$(topic_of cancel)
	kind=$(fact_of "$cancel")
	ask "publish	filechooser/cancel	topic=$cancel
" >/dev/null
	got=$(reply_of cancel)
	sleep 0.4
	if [ "$kind" = "kind=open-folder	title=cancel" ] && [ "$got" = "$CANCELLED" ] && gone "$cancel"; then
		passed "a cancel replies 1 and drops the facts"
	else
		failed "the cancel went wrong ($kind; $got)"
	fi

	choose OpenFile close "@a{sv} {}"
	sleep 0.4
	close=$(topic_of close)
	kind=$(fact_of "$close")
	closed=$(gdbus call --session --dest "$CHOOSER" --object-path "$PORTAL/request/check/close" \
		--method org.freedesktop.impl.portal.Request.Close 2>&1)
	got=$(reply_of close)
	sleep 0.4
	if [ "$kind" = "kind=open	title=close" ] && [ "$closed" = "()" ] && [ "$got" = "$CANCELLED" ] &&
	   gone "$close"; then
		passed "no options leaves only kind, and Close() cancels"
	else
		failed "Close() went wrong ($kind; $closed; $got)"
	fi

	# Hostile options: each is left out, never mangled.
	globs=$(count=0; while [ "$count" -lt 200 ]; do printf "(uint32 0, '*.e%03d'), " "$count"; count=$((count + 1)); done)
	small=$(count=0; while [ "$count" -lt 70 ]; do printf ", ('F%d', [(uint32 0, '*.f')])" "$count"; count=$((count + 1)); done)
	choose OpenFile wrong "{'multiple': <'yes'>, 'directory': <uint32 1>, 'filters': <'x'>, 'current_filter': <[1]>,
		'current_name': <5>, 'current_folder': <'/tmp'>, 'current_file': <$(bytes_of /tmp/f)>}"
	choose OpenFile control "{'current_folder': <[byte 0x2f, 0x01, 0x00]>}"
	choose SaveFile unterminated "{'current_folder': <[byte 0x2f, 0x74]>}"
	choose SaveFile file "{'current_name': <'ignored'>, 'current_file': <$(bytes_of /srv/doc.txt)>}"
	choose OpenFile long "{'filters': <[('Big', [(uint32 0, '*.a b'), ${globs}(uint32 1, 'image/png')])$small]>}"
	sleep 0.6
	long=$(topic_of long)
	big=$(fact_of "$long/filter/0")
	if [ "$(fact_of "$(topic_of wrong)")" = "kind=open	title=wrong" ] &&
	   [ "$(fact_of "$(topic_of control)")" = "kind=open	title=control" ] &&
	   [ "$(fact_of "$(topic_of unterminated)")" = "kind=save	title=unterminated" ] &&
	   [ "$(fact_of "$(topic_of file)")" = "kind=save	name=doc.txt	folder=/srv	title=file" ]; then
		passed "wrong option types and bad byte paths are left out"
	else
		failed "a hostile option reached a fact"
	fi
	length=$(grep "^retain	$long/filter/0	" "$STATE" | awk '{ print length($0) }')
	if [ -n "$length" ] && [ "$length" -le 1023 ] && printf '%s' "$big" | grep -q '^name=Big	globs=\*\.e000 \*\.e001 ' &&
	   ! printf '%s' "$big" | grep -q 'a b' && [ -n "$(fact_of "$long/filter/63")" ] &&
	   [ -z "$(fact_of "$long/filter/64")" ]; then
		passed "a filter longer than a line drops what does not fit, and filters stop at 64"
	else
		failed "the long filter list is wrong ($length bytes)"
	fi
	for name in wrong control unterminated file long; do
		ask "publish	filechooser/cancel	topic=$(topic_of "$name")
" >/dev/null
	done

	choose OpenFile mismatch "@a{sv} {}"
	choose OpenFile relative "@a{sv} {}"
	choose OpenFile overflow "@a{sv} {}"
	sleep 0.4
	mismatch=$(topic_of mismatch)
	relative=$(topic_of relative)
	overflow=$(topic_of overflow)
	ask "publish	filechooser/path	topic=$mismatch	path=/a
publish	filechooser/answer	topic=$mismatch	paths=2
publish	filechooser/path	topic=$relative	path=rel/x
publish	filechooser/answer	topic=$relative	paths=1
" >/dev/null
	# In parts, so no pipe on the way fills and drops a line.
	{ printf 'connect	check\n'
	  for part in 0 1 2 3 4; do
		  awk -v topic="$overflow" -v part="$part" 'BEGIN {
			  for (count = 0; count < 820; count++)
				  printf "publish\tfilechooser/path\ttopic=%s\tpath=/p/%d\n", topic, part * 820 + count }'
		  sleep 0.2
	  done
	  printf 'publish	filechooser/answer	topic=%s	paths=4100\n' "$overflow"; } |
		timeout 5 socat -t1 - UNIX-CONNECT:"$SOCK" >/dev/null 2>&1
	if [ "$(reply_of mismatch)" = "$FAILED" ] && [ "$(reply_of relative)" = "$FAILED" ] &&
	   [ "$(reply_of overflow)" = "$FAILED" ] && grep -q 'over 4096 paths' "$B/err" &&
	   grep -q 'path= is not absolute' "$B/err"; then
		passed "a count mismatch, a relative path and too many paths each reply 2"
	else
		failed "a bad answer did not reply 2 ($(reply_of mismatch); $(reply_of relative); $(reply_of overflow))"
	fi

	# A real item needs a D-Bus server; tray_item.py is one, on PyGObject.
	if python3 -c 'from gi.repository import Gio' 2>/dev/null; then
		CLICKS=$B/clicks
		python3 -W ignore tests/tray_item.py "$TRAY" "$CLICKS" > "$B/item" &
		ITEMPID=$!
		SERVERS="$SERVERS $ITEMPID"
		sleep 0.8
		ITEM="$(head -1 "$B/item")/StatusNotifierItem"
		fact=$(grep "^retain	tray/$ITEM	" "$STATE")
		pixmap=$(printf '%s' "$fact" | sed -n 's/.*	pixmap=\([^	]*\).*/\1/p')
		# 18 header bytes, then BGRA: the first pixel is opaque red
		first=$(od -An -tu1 -j18 -N4 "$pixmap" 2>/dev/null | tr -s ' ')
		if printf '%s' "$fact" | grep -q 'icon=test-icon	icon_path=	pixmap=.*	title=Test Item	status=Active	is_menu=1' &&
		   [ "$(stat -c %s "$pixmap" 2>/dev/null)" = 34 ] && [ "$first" = " 0 0 255 255" ]; then
			echo "ok    an item's properties and pixmap reach its fact"
		else
			echo "FAIL  the item fact is wrong ($fact, $first)"
			FAILS=$((FAILS + 1))
		fi

		menu=$(grep "^retain	tray/$ITEM/menu/" "$STATE" | sort)
		expected="retain	tray/$ITEM/menu/1	parent=0	position=0	label=Open	enabled=1	kind=standard	toggle=none	state=0	submenu=0
retain	tray/$ITEM/menu/2	parent=0	position=1	label=	enabled=1	kind=separator	toggle=none	state=0	submenu=0
retain	tray/$ITEM/menu/3	parent=0	position=2	label=Check	enabled=1	kind=standard	toggle=check	state=1	submenu=0
retain	tray/$ITEM/menu/4	parent=0	position=3	label=More	enabled=1	kind=standard	toggle=none	state=0	submenu=1
retain	tray/$ITEM/menu/5	parent=4	position=0	label=Inner	enabled=0	kind=standard	toggle=none	state=0	submenu=0"
		if [ "$menu" = "$expected" ]; then
			echo "ok    the menu is one fact per shown entry"
		else
			echo "FAIL  the menu facts are wrong:"
			printf '%s\n' "$menu"
			FAILS=$((FAILS + 1))
		fi

		gdbus call --session --dest "${ITEM%%/*}" --object-path /Test \
			--method org.kippsrv.TestItem.Change >/dev/null 2>&1
		sleep 0.4
		if grep -q "^retain	tray/$ITEM/menu/1	.*label=Renamed" "$STATE" &&
		   ! grep -q "^retain	tray/$ITEM/menu/2	" "$STATE" &&
		   grep -q "^retain	tray/$ITEM/menu/3	" "$STATE"; then
			echo "ok    a new layout changes and deletes only what moved"
		else
			echo "FAIL  the new layout did not land"
			FAILS=$((FAILS + 1))
		fi

		ask "publish	tray/request	action=click	item=$ITEM	entry=3
" >/dev/null
		sleep 0.4
		if grep -q '^clicked 3$' "$CLICKS" 2>/dev/null; then
			echo "ok    a click reaches the item as Event"
		else
			echo "FAIL  the click did not reach the item"
			FAILS=$((FAILS + 1))
		fi

		kill $ITEMPID
		sleep 0.4
		if ! grep -q "^retain	tray/$ITEM" "$STATE" && [ ! -e "$pixmap" ]; then
			echo "ok    an item that exits takes its menu and pixmap with it"
		else
			echo "FAIL  the item left facts or its pixmap behind"
			FAILS=$((FAILS + 1))
		fi
	else
		echo "skip  tray item (no PyGObject)"
	fi
	SOCK=$TOP/run/kippsrv.sock
else
	echo "skip  bus (no gdbus or no session bus)"
fi

if [ -s "$TOP/run/kippsrv.state" ]; then
	echo "ok    projection written"
else
	echo "FAIL  projection missing or empty"
	FAILS=$((FAILS + 1))
fi

[ "$FAILS" -eq 0 ] && echo "kippsrv ok" || echo "$FAILS failed"
exit "$FAILS"
