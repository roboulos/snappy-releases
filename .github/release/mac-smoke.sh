#!/usr/bin/env bash
set -euo pipefail
: "${RUNNER_TEMP:?}" "${TEAM:?}" "${PORT:?}" "${ARCHIVE:?}"
work=$(mktemp -d "${RUNNER_TEMP}/gate.XXXXXX") url="http://127.0.0.1:${PORT}"
daemon_pid="" app_pid="" ok=0
stop() { [[ -z $1 ]] || {
	kill "$1" 2>/dev/null || true
	wait "$1" 2>/dev/null || true
}; }
trap 'stop "${app_pid}"; stop "${daemon_pid}"' EXIT
swiftc -framework AppKit -framework ApplicationServices -o "${work}/ui-probe" - <<'SWIFT'
import AppKit; import ApplicationServices
guard CommandLine.arguments.count > 2, let pid = Int(CommandLine.arguments[1]) else { exit(2) }
let mode = CommandLine.arguments[2], tgt = NSRunningApplication(processIdentifier: pid_t(pid))
let sBad = ["problem report for snappy", "quit unexpectedly", "damaged and can't be opened",
  "cannot be verified", "malicious software"], uBad = ["http 404", "http 50", "is not a route",
  "tokenunreadable", "nodaemonaddress", "could not be read"]
func scan() -> (main: Bool, hud: Bool) {
  let ws = CGWindowListCopyWindowInfo([.optionOnScreenOnly], 0) as? [[String: Any]] ?? []
  var m = false, h = false; for w in ws {
    let t = "\(w[kCGWindowOwnerName as String] ?? "") \(w[kCGWindowName as String] ?? "")"
    if sBad.contains(where: { t.lowercased().contains($0) }) { exit(3) }
    guard w[kCGWindowOwnerPID as String] as? Int == pid, let b = w[kCGWindowBounds as String]
      as? [String: Any], let bw = (b["Width"] as? NSNumber)?.doubleValue,
      let bh = (b["Height"] as? NSNumber)?.doubleValue else { continue }
    let l = w[kCGWindowLayer as String] as? Int ?? -1; m = m || (l == 0 && bw >= 640 && bh >= 400)
    h = h || (l == 3 && bw >= 280 && bh >= 40) }; return (m, h) }
tgt?.activate(); RunLoop.current.run(until: Date().addingTimeInterval(0.25))
let s0 = scan(), pr = NSApplication.shared; guard s0.main && s0.hud else { exit(1) }
pr.setActivationPolicy(.regular); let wn = NSWindow(contentRect: .init(x: 9, y: 9, width: 99,
  height: 99), styleMask: .titled, backing: .buffered, defer: false); wn.makeKeyAndOrderFront(nil)
pr.activate(); RunLoop.current.run(until: Date().addingTimeInterval(0.35)); guard scan().hud else {
  FileHandle.standardError.write(Data("hud=0 act=\(tgt?.isActive ?? false)\n".utf8)); exit(4) }
if AXIsProcessTrusted() { var q = [AXUIElementCreateApplication(pid_t(pid))], n = 0
  var ids = Set<String>(); let ks = [kAXIdentifierAttribute, kAXTitleAttribute,
    kAXValueAttribute, kAXDescriptionAttribute]; while !q.isEmpty && n < 3000 {
    let e = q.removeFirst(); n += 1; for k in ks { var v: CFTypeRef?
      if AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success, let s = v as? String {
        if k == kAXIdentifierAttribute { ids.insert(s) }
        if uBad.contains(where: { s.lowercased().contains($0) }) { exit(3) } } }
    var c: CFTypeRef?; if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &c)
      == .success, let arr = c as? [AXUIElement] { q += arr } }
  if ids.contains("snappy.new.screen-problem") || ids.contains("snappy.composer.error") { exit(3) }
  let ok = (ids.contains("snappy.sidebar.new") || ids.contains("snappy.sidebar.sessions"))
    && (ids.contains("hud-composer") || ids.contains("hud-composer-field")) && (mode == "new"
    ? ids.contains("snappy.destination.new") : ids.contains("snappy.transcript.page"))
  if !ids.isEmpty && !ok { exit(1) } }; withExtendedLifetime(wn) { exit(0) }
SWIFT
ours="=anchor apple generic and certificate leaf[subject.OU] = \"${TEAM}\""
signature() {
	local app=$1 h="${1}/Contents/Helpers/snappy" r="${1}/Contents/Resources/McpAppsHost" a
	test -x "${h}" && test -s "${r}/host.html" && test -s "${r}/host.js" &&
		codesign --verify --deep --strict --verbose=2 -R "${ours}" "${app}" &&
		a=$(spctl --assess --type execute --verbose=4 "${app}" 2>&1) &&
		grep -Fxq "source=Notarized Developer ID" <<<"${a}" && xcrun stapler validate "${app}" &&
		codesign --verify --deep --strict -R "${ours}" "${app}/Contents/MacOS/snappyd" &&
		codesign --verify --strict --check-notarization -R "=notarized" \
			"${app}/Contents/MacOS/snappyd" && codesign --verify --deep --strict -R "${ours}" "${h}" &&
		codesign --verify --strict --check-notarization -R "=notarized" "${h}"
}
boot_daemon() {
	local app=$1 home=$2 rev=$3 tok="$2/.snappy-skills/token" h=""
	ok=0
	env -i HOME="${home}" TMPDIR="${home}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
		"${app}/Contents/MacOS/snappyd" --listen "127.0.0.1:${PORT}" --token-file "${tok}" \
		--address-file "${home}/.snappy-skills/daemon.addr" --profile desktop >"$2/snappyd.log" 2>&1 &
	daemon_pid=$!
	for ((try = 0; try < 250; try++)); do
		kill -0 "${daemon_pid}" 2>/dev/null || break
		[[ -s ${tok} ]] && h=$(curl -fsS -m 2 -H "Authorization: Bearer $(<"${tok}")" \
			"${url}/health" 2>/dev/null || true)
		if [[ -n ${h} ]] && jq -e --argjson p "${daemon_pid}" --arg r "${rev}" \
			'.ok and .pid==$p and .revision==$r and (has("loading")|not)' <<<"${h}" >/dev/null 2>&1; then
			ok=1 && return 0
		fi
		sleep 0.2
	done
}
check_stage() {
	local rev=$2 mode=$3 rc=0 dp="" dk="" dw="" h="" auth="" door="$1/.snappy-skills/mac-door.json"
	local bad="NSException|dyld:|SIGABRT|SIGSEGV|RunnerError|is not a route|HTTP 50"
	ok=0 && auth="Authorization: Bearer $(<"$1/.snappy-skills/token")"
	for ((try = 0; try < 35; try++)); do
		kill -0 "${app_pid}" 2>/dev/null || break
		if [[ -s ${door} ]] && read -r dp dk < <(jq -r --argjson p "${app_pid}" \
			'select(.pid==$p and .port>0)|"\(.port) \(.key)"' "${door}" 2>/dev/null || true) &&
			[[ -n ${dp} && -n ${dk} ]]; then
			dw=$(curl -fsS -m 2 -H "x-snappy-mac-key: ${dk}" \
				"http://127.0.0.1:${dp}/mac/windows" 2>/dev/null || true)
			rc=0 && { "${work}/ui-probe" "${app_pid}" "${mode}" >>"$1/trace.log" 2>&1 || rc=$?; }
			((rc == 3 || rc == 4)) && break
			h=$(curl -fsS -m 2 -H "${auth}" "${url}/health" 2>/dev/null || true)
			if ((rc == 0)) && [[ -n ${dw} && -n ${h} ]] && jq -e --argjson p "${app_pid}" \
				'.ok and ([.windows[]|select(.pid==$p)]|length)>=2' <<<"${dw}" >/dev/null 2>&1 &&
				jq -e --argjson p "${daemon_pid}" --arg r "${rev}" \
					'.ok and .pid==$p and .revision==$r' <<<"${h}" >/dev/null 2>&1 &&
				! grep -Eiq "${bad}" "$1/app.log" "$1/snappyd.log"; then
				ok=1 && return 0
			fi
		fi
		sleep 1
	done
}
smoke_steps() {
	local app=$1 home=$2 rev cli auth="" body="" ad=""
	local s1="11111111-1111-1111-1111-111111111111" s2="22222222-2222-2222-2222-222222222222"
	local lsr="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework"
	local pf="$2/.claude/projects/smoke" && mkdir -p "$2/.snappy-skills" "${pf}"
	jq -nc --arg c "$2" '{type:"user",cwd:$c,message:{content:"Smoke"}}' |
		tee "${pf}/${s1}.jsonl" >"${pf}/${s2}.jsonl"
	rev=$(plutil -extract SnappyPairedDaemonRevision raw -o - "${app}/Contents/Info.plist") || return 1
	cli=$(env -i HOME="${home}" TMPDIR="${home}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
		"${app}/Contents/Helpers/snappy" --version) || return 1
	[[ ${cli} == *"${rev}"* ]] || return 1
	boot_daemon "${app}" "${home}" "${rev}"
	((ok == 1)) || return 1
	auth="Authorization: Bearer $(<"$2/.snappy-skills/token")"
	body=$(curl -fsS -m 5 -H "${auth}" "${url}/agents/registry") || return 1
	ad=$(jq -er '[.agents[].adapter|select(.checksum)|(.id+"-"+.version)][0]' <<<"${body}") || return 1
	stop "${daemon_pid}"
	ad="${home}/.snappy-skills/agents/${ad}" && mkdir -p "${ad}" && : >"${ad}/.verified"
	cat >"${ad}/claude-agent-acp" <<'PERL'
#!/usr/bin/perl
use strict; use JSON::PP; $| = 1; my @ss = map { $_ x 8 . "-" . ($_ x 4 . "-") x 3 . $_ x 12 } 1,2;
sub rp { print encode_json({jsonrpc=>"2.0",id=>$_[0],result=>$_[1]}), "\n" }
while (my $l = <STDIN>) { my $m = eval { decode_json($l) } || next;
  my ($i, $fn, $s) = ($m->{id}, $m->{method} // "", $m->{params}{sessionId} // $ss[0]);
  my $c = {loadSession=>JSON::PP::true,sessionCapabilities=>{list=>{}}};
  if ($fn eq "initialize") { rp($i, {protocolVersion=>1,agentCapabilities=>$c}); }
  elsif ($fn eq "session/list") { rp($i, {sessions=>[map {{sessionId=>$_,cwd=>$ENV{HOME}}} @ss]}); }
  elsif ($fn eq "session/load") {
    if (open my $f, ">>", "$ENV{HOME}/loaded") { print {$f} "$s\n"; close $f; }
    for my $p (["user_message_chunk","Smoke"],["agent_message_chunk","Ready"]) {
      my $q={sessionId=>$s,update=>{sessionUpdate=>$p->[0],content=>{type=>"text",text=>$p->[1]}}};
      print encode_json({jsonrpc=>"2.0",method=>"session/update",params=>$q}), "\n"; }
    rp($i, {}); } elsif (defined $i) { rp($i, {}); } }
PERL
	chmod +x "${ad}/claude-agent-acp"
	boot_daemon "${app}" "${home}" "${rev}"
	((ok == 1)) || return 1
	auth="Authorization: Bearer $(<"$2/.snappy-skills/token")"
	for ((try = 0; try < 30; try++)); do
		body=$(curl -fsS -m 6 -H "${auth}" "${url}/sessions/tree" 2>/dev/null || true)
		jq -e --arg a "${s1}" --arg b "${s2}" '([.[]|select(.session==$a or .session==$b)]|length)==2' \
			<<<"${body}" >/dev/null 2>&1 && break
		sleep 0.2
	done
	curl -fsS -m 4 -H "${auth}" "${url}/agents" >/dev/null &&
		curl -fsS -m 6 -H "${auth}" "${url}/acp/sessions/${s1}/watch" |
		jq -e '.ok and (.entries|length)>=2' >/dev/null && grep -Fxq "${s1}" "${home}/loaded" || return 1
	"${lsr}/Support/lsregister" -f "${app}" >/dev/null 2>&1 || true
	env -i HOME="${home}" CFFIXED_USER_HOME="${home}" TMPDIR="${home}" USER="${USER}" \
		LOGNAME="${USER}" PATH=/usr/bin:/bin:/usr/sbin:/sbin "${app}/Contents/MacOS/Snappy" \
		>>"${home}/app.log" 2>&1 &
	app_pid=$!
	check_stage "${home}" "${rev}" new
	((ok == 1)) && ! grep -Fxq "${s2}" "${home}/loaded" || return 1
	for ((try = 0; try < 30; try++)); do
		((try % 10 == 0)) && { /usr/bin/open -a "${app}" "snappy://open?session=${s2}" || true; }
		grep -Fxq "${s2}" "${home}/loaded" 2>/dev/null && break
		sleep 0.5
	done
	grep -Fxq "${s2}" "${home}/loaded" && sleep 1 || return 1
	check_stage "${home}" "${rev}" session
	((ok == 1)) || return 1
}
smoke() {
	local d status=0 && d=$(mktemp -d "${work}/home.XXXXXX")
	set +e && smoke_steps "$1" "${d}"
	status=$? && set -e
	((status == 0)) || tail -n 25 "${d}"/{loaded,trace.log,app.log,snappyd.log} >&2 2>/dev/null || true
	stop "${app_pid}"
	stop "${daemon_pid}"
	app_pid="" daemon_pid="" && return "${status}"
}
unpack() {
	local d
	d=$(mktemp -d "${work}/unpacked.XXXXXX")
	ditto -x -k "$1" "${d}"
	printf '%s\n' "${d}/Snappy.app"
}
pack() { ditto -c -k --sequesterRsrc --keepParent "$1" "$2"; }
gates() {
	local app && refused="" && app=$(unpack "$1")
	for gate in signature smoke; do "${gate}" "${app}" || refused+=" ${gate}"; done
	echo "${1##*/}:${refused:- none}"
}
gates "${ARCHIVE}"
[[ -z ${refused} ]] || exit 1
app=$(unpack "${ARCHIVE}")
perl -e 'open my $f,"+<",$ARGV[0] or die;read $f,my $b,1;seek $f,0,0;print {$f} chr(ord($b)^1)' \
	"${app}/Contents/Resources/McpAppsHost/host.js"
pack "${app}" "${work}/one-byte.zip"
gates "${work}/one-byte.zip"
[[ " ${refused} " == *" signature "* ]] || exit 1
app=$(unpack "${ARCHIVE}")
printf "#!/bin/sh\nexit 1\n" >"${app}/Contents/MacOS/snappyd"
pack "${app}" "${work}/daemon-exits.zip"
gates "${work}/daemon-exits.zip"
[[ " ${refused} " == *" smoke "* ]] || exit 1
