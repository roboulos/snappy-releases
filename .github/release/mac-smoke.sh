#!/usr/bin/env bash
set -euo pipefail
: "${RUNNER_TEMP:?}" "${TEAM:?}" "${PORT:?}" "${ARCHIVE:?}"
work=$(mktemp -d "${RUNNER_TEMP}/gate.XXXXXX")
daemon_pid='' app_pid=''
stop() {
	[[ -n $1 ]] || return 0
	kill "$1" 2>/dev/null || true
	wait "$1" 2>/dev/null || true
}
trap 'stop "${app_pid}"; stop "${daemon_pid}"' EXIT
swiftc -o "${work}/has-window" - <<'SWIFT'
import CoreGraphics
import Foundation

guard CommandLine.arguments.count > 1,
  let pid = Int(CommandLine.arguments[1])
else { exit(2) }
let bad = [
  "problem report for snappy",
  "quit unexpectedly",
  "damaged and can't be opened",
  "cannot be verified",
  "malicious software",
]
let raw = CGWindowListCopyWindowInfo(
  [.optionOnScreenOnly], kCGNullWindowID
) as? [[String: Any]] ?? []
for win in raw {
  let title = (win[kCGWindowName as String] as? String ?? "").lowercased()
  let owner = (win[kCGWindowOwnerName as String] as? String ?? "").lowercased()
  if bad.contains(where: { title.contains($0) || owner.contains($0) }) {
    fputs("FAIL banner: \(owner): \(title)\n", stderr)
    exit(3)
  }
}
let found = raw.contains { win in
  guard win[kCGWindowOwnerPID as String] as? Int == pid,
    win[kCGWindowLayer as String] as? Int == 0,
    let bounds = win[kCGWindowBounds as String] as? [String: Any],
    let w = (bounds["Width"] as? NSNumber)?.doubleValue,
    let h = (bounds["Height"] as? NSNumber)?.doubleValue
  else { return false }
  return w >= 320 && h >= 200
}
exit(found ? 0 : 1)
SWIFT
ours="=anchor apple generic and certificate leaf[subject.OU] = \"${TEAM}\""
signature() {
	local app=$1 assessed
	test -x "${app}/Contents/Helpers/snappy" &&
		test -s "${app}/Contents/Resources/McpAppsHost/host.html" &&
		test -s "${app}/Contents/Resources/McpAppsHost/host.js" &&
		codesign --verify --deep --strict --verbose=2 -R "${ours}" "${app}" &&
		assessed=$(spctl --assess --type execute --verbose=4 "${app}" 2>&1) &&
		printf '%s\n' "${assessed}" &&
		grep -Fxq 'source=Notarized Developer ID' <<<"${assessed}" &&
		xcrun stapler validate "${app}" &&
		codesign --verify --deep --strict --verbose=2 \
			-R "${ours}" "${app}/Contents/MacOS/snappyd" &&
		codesign --verify --strict --check-notarization \
			-R "=notarized" --verbose=2 "${app}/Contents/MacOS/snappyd" &&
		codesign --verify --deep --strict --verbose=2 \
			-R "${ours}" "${app}/Contents/Helpers/snappy" &&
		codesign --verify --strict --check-notarization \
			-R "=notarized" --verbose=2 "${app}/Contents/Helpers/snappy"
}
daemon_health() {
	local home=$1 rev=$2 health=''
	local tok="${home}/.snappy-skills/daemon.token"
	[[ -s ${tok} ]] &&
		health=$(curl -fsS -m 2 -H "Authorization: Bearer $(<"${tok}")" \
			"http://127.0.0.1:${PORT}/health" 2>/dev/null) &&
		jq -e --argjson pid "${daemon_pid}" --arg revision "${rev}" \
			'.ok and .pid == $pid and .revision == $revision
        and (has("loading") | not)' <<<"${health}" >/dev/null
}
daemon_answers() {
	local app=$1 home=$2 rev=$3 rc=0
	local tok="${home}/.snappy-skills/daemon.token"
	local addr="${home}/.snappy-skills/daemon.addr"
	env -i HOME="${home}" TMPDIR="${home}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
		"${app}/Contents/MacOS/snappyd" --listen "127.0.0.1:${PORT}" \
		--token-file "${tok}" --address-file "${addr}" --profile desktop \
		>"${home}/snappyd.log" 2>&1 &
	daemon_pid=$!
	for ((try = 0; try < 300; try++)); do
		kill -0 "${daemon_pid}" 2>/dev/null || break
		set +e
		daemon_health "${home}" "${rev}"
		rc=$?
		set -e
		if ((rc == 0)); then
			echo "ok snappyd ${daemon_pid}"
			return 0
		fi
		sleep 0.2
	done
	echo "FAIL snappyd" >&2
	tail -n 40 "${home}/snappyd.log"
	return 1
}
first_window() {
	local app=$1 home=$2 rev=$3 rc=0 hrc=0
	local bad_log='fatalError|NSException|dyld:|Symbol not found|Library not loaded|SIGABRT|SIGSEGV'
	env -i HOME="${home}" CFFIXED_USER_HOME="${home}" \
		TMPDIR="${home}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
		USER="${USER}" LOGNAME="${USER}" \
		"${app}/Contents/MacOS/Snappy" >"${home}/app.log" 2>&1 &
	app_pid=$!
	for ((try = 0; try < 60; try++)); do
		kill -0 "${app_pid}" 2>/dev/null || break
		rc=0
		"${work}/has-window" "${app_pid}" || rc=$?
		if ((rc == 0)); then
			if grep -Eq "${bad_log}" "${home}/app.log"; then
				echo "FAIL fatal log line" >&2
				tail -n 40 "${home}/app.log"
				return 1
			fi
			set +e
			daemon_health "${home}" "${rev}"
			hrc=$?
			set -e
			if ((hrc != 0)); then
				echo "FAIL daemon unhealthy after UI launch" >&2
				return 1
			fi
			echo "ok Snappy ${app_pid} (zero-banner canary)"
			return 0
		fi
		((rc != 3)) || return 1
		sleep 1
	done
	echo "FAIL no window" >&2
	tail -n 40 "${home}/app.log"
	return 1
}
smoke() {
	local app=$1 home rev cli_out status=0
	home=$(mktemp -d "${work}/home.XXXXXX")
	mkdir "${home}/.snappy-skills"
	rev=$(plutil -extract SnappyPairedDaemonRevision raw \
		-o - "${app}/Contents/Info.plist") || return 1
	cli_out=$(env -i HOME="${home}" TMPDIR="${home}" \
		PATH=/usr/bin:/bin:/usr/sbin:/sbin \
		"${app}/Contents/Helpers/snappy" --version) || return 1
	[[ ${cli_out} == *"${rev}"* ]] || {
		echo "FAIL snappy CLI revision: ${cli_out}" >&2
		return 1
	}
	set +e
	daemon_answers "${app}" "${home}" "${rev}"
	status=$?
	if ((status == 0)); then
		stop "${daemon_pid}"
		daemon_answers "${app}" "${home}" "${rev}"
		status=$?
		if ((status == 0)); then
			first_window "${app}" "${home}" "${rev}"
			status=$?
		fi
	fi
	set -e
	stop "${app_pid}"
	stop "${daemon_pid}"
	app_pid='' daemon_pid=''
	return "${status}"
}
unpack() {
	local d
	d=$(mktemp -d "${work}/unpacked.XXXXXX")
	ditto -x -k "$1" "${d}"
	printf '%s\n' "${d}/Snappy.app"
}
pack() { ditto -c -k --sequesterRsrc --keepParent "$1" "$2"; }
gates() {
	echo "== ${1##*/}"
	local app
	app=$(unpack "$1")
	refused=''
	for gate in signature smoke; do
		"${gate}" "${app}" || refused+=" ${gate}"
	done
	echo "${1##*/}:${refused:- none}"
}
must_refuse() {
	gates "$2"
	[[ " ${refused} " == *" $1 "* ]] || {
		echo "$1: ${2##*/}" >&2
		exit 1
	}
}
gates "${ARCHIVE}"
[[ -z ${refused} ]] || {
	echo "refused:${refused}" >&2
	exit 1
}
app=$(unpack "${ARCHIVE}")
target="${app}/Contents/Resources/McpAppsHost/host.js"
cp "${target}" "${work}/original"
perl -e '
  open my $f, "+<", $ARGV[0] or die;
  read $f, my $b, 1; seek $f, 0, 0;
  print {$f} chr(ord($b) ^ 1)
' "${target}"
n=$({ cmp -l "${work}/original" "${target}" || true; } | wc -l)
((n == 1)) || {
	echo "${n} bytes not 1" >&2
	exit 1
}
pack "${app}" "${work}/one-byte.zip"
must_refuse signature "${work}/one-byte.zip"
app=$(unpack "${ARCHIVE}")
printf '#!/bin/sh\nexit 1\n' >"${app}/Contents/MacOS/snappyd"
pack "${app}" "${work}/daemon-exits.zip"
must_refuse smoke "${work}/daemon-exits.zip"
