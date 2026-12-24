#!/usr/bin/env bats
# Tests for sign-packages.sh. The signing tools are replaced by stubs, so no keys are needed.

setup() {
	SCRIPTS=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
	STUBS=$BATS_TEST_TMPDIR/stubs
	export BASE_DIR=$BATS_TEST_TMPDIR/output
	export CALLS=$BATS_TEST_TMPDIR/calls
	export GPG_KEY=test-key
	unset FAIL_ON CORRUPT CHECKSUMS_ONLY
	mkdir -p "$STUBS" "$BASE_DIR"
	: >"$CALLS"

	# Each stub logs its call and changes the file like the real tool would
	cat >"$STUBS/rpm" <<-'EOF'
		#!/bin/bash
		file=${!#}
		echo "rpm $*" >>"$CALLS"
		[[ -n "${FAIL_ON:-}" && "$file" == *"$FAIL_ON"* ]] && exit 1
		case "$*" in
		*--addsign*) echo signed >>"$file" ;;
		*--delsign*) echo unsigned >>"$file" ;;
		esac
	EOF
	cat >"$STUBS/debsigs" <<-'EOF'
		#!/bin/bash
		file=${!#}
		echo "debsigs $*" >>"$CALLS"
		[[ -n "${FAIL_ON:-}" && "$file" == *"$FAIL_ON"* ]] && exit 1
		echo _gpgorigin >>"$file"
	EOF
	cat >"$STUBS/gpg" <<-'EOF'
		#!/bin/bash
		file=${!#}
		echo "gpg $*" >>"$CALLS"
		[[ -n "${FAIL_ON:-}" && "$file" == *"$FAIL_ON"* ]] && exit 1
		case "$*" in
		*--clear-sign*) cp "$file" "$file.asc" ;;
		*) cp "$file" "$file.gpg" ;;
		esac
		# Change a package after its checksum was written
		if [[ -n "${CORRUPT:-}" ]]; then
			echo changed >>"$CORRUPT"
		fi
	EOF
	chmod +x "$STUBS"/*
	export PATH=$STUBS:$PATH
}

add_package() {
	mkdir -p "$BASE_DIR/$(dirname "$1")"
	echo "$1" >"$BASE_DIR/$1"
}

sign() {
	run "$SCRIPTS/sign-packages.sh"
	echo "$output"
}

# Check every checksum against its package like a user would
check_checksums() {
	local checksum count=0
	while IFS= read -r -d '' checksum; do
		(cd "$(dirname "$checksum")" && sha256sum -c "$(basename "$checksum")")
		count=$((count + 1))
	done < <(find "$BASE_DIR" -name '*.sha256' -print0)
	[ "$count" -eq "$1" ]
}

@test "the checksums match the signed packages" {
	add_package package-debian-bookworm/agent_1.0_amd64.deb
	add_package package-almalinux-9/agent-1.0.x86_64.rpm
	add_package package-almalinux-8/agent-1.0.x86_64.rpm
	add_package windows/agent-1.0-win64.msi
	sign
	[ "$status" -eq 0 ]
	grep -q _gpgorigin "$BASE_DIR/package-debian-bookworm/agent_1.0_amd64.deb"
	grep -q signed "$BASE_DIR/package-almalinux-9/agent-1.0.x86_64.rpm"
	check_checksums 4
	# The signed checksums describe the signed packages too
	cmp "$BASE_DIR/package-debian-bookworm/agent_1.0_amd64.deb.sha256" "$BASE_DIR/package-debian-bookworm/agent_1.0_amd64.deb.sha256.asc"
	cmp "$BASE_DIR/package-almalinux-8/agent-1.0.x86_64.rpm.sha256" "$BASE_DIR/package-almalinux-8/agent-1.0.x86_64.rpm.sha256.gpg"
}

@test "the signature is removed from legacy packages of every architecture" {
	add_package package-almalinux-8/agent-1.0.x86_64.rpm
	add_package package-almalinux-8.arm64v8/agent-1.0.aarch64.rpm
	add_package package-centos-7.arm64v8/agent-1.0.aarch64.rpm
	add_package package-almalinux-9.arm64v8/agent-1.0.aarch64.rpm
	sign
	[ "$status" -eq 0 ]
	grep -q "rpm --delsign .*/package-almalinux-8/agent-1.0.x86_64.rpm" "$CALLS"
	grep -q "rpm --delsign .*/package-almalinux-8.arm64v8/agent-1.0.aarch64.rpm" "$CALLS"
	grep -q "rpm --delsign .*/package-centos-7.arm64v8/agent-1.0.aarch64.rpm" "$CALLS"
	run grep -q "rpm --delsign .*/package-almalinux-9" "$CALLS"
	[ "$status" -ne 0 ]
	check_checksums 4
}

@test "a failed signature fails the script" {
	add_package package-debian-bookworm/agent_1.0_amd64.deb
	add_package package-debian-trixie/agent_1.0_amd64.deb
	FAIL_ON=trixie sign
	[ "$status" -ne 0 ]
	add_package package-almalinux-9/agent-1.0.x86_64.rpm
	FAIL_ON=almalinux-9 sign
	[ "$status" -ne 0 ]
}

@test "a failed checksum signature fails the script" {
	add_package package-debian-bookworm/agent_1.0_amd64.deb
	FAIL_ON=.sha256 sign
	[ "$status" -ne 0 ]
}

@test "a missing signing tool fails the script when there is a key" {
	add_package package-debian-bookworm/agent_1.0_amd64.deb
	# Keep the system tools out of PATH but leave the basic commands
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	for tool in bash sh find sha256sum dirname basename cat cp rm mkdir mktemp; do
		ln -sf "$(command -v "$tool")" "$BATS_TEST_TMPDIR/bin/$tool"
	done
	for tool in rpm debsigs gpg; do
		mv "$STUBS/$tool" "$BATS_TEST_TMPDIR/$tool"
		PATH=$STUBS:$BATS_TEST_TMPDIR/bin sign
		[ "$status" -ne 0 ]
		[[ "$output" == *"$tool is required to sign packages"* ]]
		mv "$BATS_TEST_TMPDIR/$tool" "$STUBS/$tool"
	done
}

@test "a folder that cannot be searched fails the script" {
	add_package package-debian-bookworm/agent_1.0_amd64.deb
	GPG_KEY='' BASE_DIR=$BATS_TEST_TMPDIR/missing sign
	[ "$status" -ne 0 ]
	if [[ $(id -u) -ne 0 ]]; then
		mkdir "$BASE_DIR/package-unreadable"
		chmod 000 "$BASE_DIR/package-unreadable"
		GPG_KEY='' sign
		chmod 755 "$BASE_DIR/package-unreadable"
		[ "$status" -ne 0 ]
		[[ "$output" == *"cannot search"* ]]
	fi
}

@test "a checksum that does not match its package fails the script" {
	add_package package-debian-bookworm/agent_1.0_amd64.deb
	CORRUPT=$BASE_DIR/package-debian-bookworm/agent_1.0_amd64.deb sign
	[ "$status" -ne 0 ]
	[[ "$output" == *"checksum does not match"* ]]
}

@test "without a key the checksums are still generated" {
	add_package package-debian-bookworm/agent_1.0_amd64.deb
	GPG_KEY='' sign
	[ "$status" -eq 0 ]
	[ ! -s "$CALLS" ]
	check_checksums 1
}

@test "CHECKSUMS_ONLY must be true or false so that a typo cannot sign published packages" {
	add_package package-debian-bookworm/agent_1.0_amd64.deb
	CHECKSUMS_ONLY=yes sign
	[ "$status" -ne 0 ]
	[[ "$output" == *"CHECKSUMS_ONLY must be true or false"* ]]
	[ ! -s "$CALLS" ]
}

@test "checksums only without a key warns that the checksums are not signed" {
	add_package package-debian-bookworm/agent_1.0_amd64.deb
	CHECKSUMS_ONLY=true GPG_KEY='' sign
	[ "$status" -eq 0 ]
	[[ "$output" == *"the checksums will not be signed"* ]]
	check_checksums 1
}

@test "checksums only replaces the checksums of published packages and leaves the packages as they are" {
	add_package package-debian-bookworm/agent_1.0_amd64.deb
	add_package package-almalinux-8.arm64v8/agent-1.0.aarch64.rpm
	deb=$BASE_DIR/package-debian-bookworm/agent_1.0_amd64.deb
	# A published package with the checksum and signatures of the package before it was signed
	echo old >"$deb.sha256"
	echo old >"$deb.sha256.gpg"
	echo old >"$deb.sha256.asc"
	rpm=$BASE_DIR/package-almalinux-8.arm64v8/agent-1.0.aarch64.rpm
	before=$(cat "$deb" "$rpm" | sha256sum)
	CHECKSUMS_ONLY=true sign
	[ "$status" -eq 0 ]
	[ "$(cat "$deb" "$rpm" | sha256sum)" == "$before" ]
	run grep -qE '^(rpm|debsigs) ' "$CALLS"
	[ "$status" -ne 0 ]
	grep -q -- '--clear-sign' "$CALLS"
	check_checksums 2
	[ "$(cat "$deb.sha256.asc")" == "$(cat "$deb.sha256")" ]
}
