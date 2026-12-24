#!/usr/bin/env bats
# Tests for the release workflow that need no build.

setup() {
	WORKFLOW="$BATS_TEST_DIRNAME/../../.github/workflows/release-build.yaml"
}

# The release step attaches the SBOM files itself. If the SBOM action also
# uploaded them, a re-run of a failed release would try to replace the assets
# of the existing release, which the workflow token may not do, and the
# package upload after it would be skipped.
@test "the SBOM steps do not upload release assets" {
	run awk '
		/^ *- [a-z-]+:/ { if (sbom && !off) bad++; sbom = 0; off = 0 }
		/^ *(- )?uses: anchore\/sbom-action@/ { sbom = 1; steps++ }
		/^ *upload-release-assets: *false *$/ { off = 1 }
		END { if (sbom && !off) bad++; printf "%d %d\n", steps + 0, bad + 0 }
	' "$WORKFLOW"
	[ "$status" -eq 0 ]
	read -r steps bad <<<"$output"
	[ "$steps" -gt 0 ]
	[ "$bad" -eq 0 ]
}
