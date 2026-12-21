# Contributing

Use macOS 14 or later, Swift 6.2 or later, and tmux 3.3 or later. Install
the Apple command-line developer tools and tmux if needed. Run `make run`
to try the app and `make verify` before opening a pull request. The
[architecture guide](docs/architecture.md) describes the terminal, updater,
and optional integrations.

Use four spaces for Swift indentation and aim for 120 columns. The Swift
formatter also sorts imports and splits semicolon-separated statements.
Run `make format` to apply the style and `make lint` to check it without
editing files. CI runs lint through `make verify`. If results differ, compare
`swift format --version` with the formatter bundled with CI's Xcode 26.6.

Open an issue for a bug or proposal. Include the app version, macOS version,
and steps to reproduce from a disposable checkout when possible. Explain
the expected result and include only sanitized snippets. Review screenshots,
logs, terminal output and prompts for credentials, private repository or
issue data, personal information and local paths before posting.

Keep pull requests focused. Describe the behavior change and the checks you
ran. Include a screenshot or recording when it helps reviewers evaluate a
visual change. Contributions are made under the [MIT license](LICENSE).

See the [code of conduct](CODE_OF_CONDUCT.md) for participation and the
[security policy](SECURITY.md) for reporting vulnerabilities.
