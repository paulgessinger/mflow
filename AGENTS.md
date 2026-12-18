# MFlow development

For every user-facing change, add a Markdown fragment in `changelog.d/` in the same commit. Name the file after the change, such as `changelog.d/automatic-updates.md`. Write one or more short `- ` bullets, each on a single line, describing what changed for users. Internal-only changes do not need a fragment.

Leave published fragments in place until `just set-version` clears them. See [the release guide](Design/github-releases.md) for the full workflow.

## iOS app

The `MFlowiOS` target also compiles the `Mac/` files listed in its `sources` in `project.yml`. Keep AppKit-only code in those files behind `#if os(macOS)`, and check that a change to one of them still passes `just test-ios`.

The `MFlowiOSTests` target reruns the `MacTests/` files listed in its `sources` on iOS. Keep tests that need AppKit or Mac-only views in those files behind `#if os(macOS)`.
