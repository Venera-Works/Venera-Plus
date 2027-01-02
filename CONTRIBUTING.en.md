# Contributing

Default Chinese version: [CONTRIBUTING.md](CONTRIBUTING.md)

Thank you for your interest in VeneraPlus. This repository is publicly hosted under the Venera-Works organization and maintains the reader itself. It does not provide, maintain, or troubleshoot comic sources.

## What to Submit

- Reader defects reproducible without a specific source site or title.
- Improvements to reading modes, local comics, WebDAV, archives, sync, settings, platform builds, and documentation.
- Feature proposals with a clear use case, implementation boundary, and verification approach.

## What Not to Submit

Do not report source-site content, search results, title availability, missing chapters, image availability, or copyright issues. Report those to the relevant extension, source site, or network provider.

## Development Requirements
> **Notice**: Application builds (including `flutter build`, `flutter run`, Gradle/CMake/MSBuild compilation, and packaging entry points) are prohibited without explicit user permission. Only code modifications and non-building static checks are permitted without authorization.


Use the repository's Flutter version and resolve dependencies from the lock file:

```bash
flutter pub get --enforce-lockfile
```

Run at least these checks before submitting:

```bash
python .github/scripts/check_structure_imports.py
python -m unittest discover -s .github/scripts/tests -p "test_*.py"
dart tool/check_git_dependencies.dart
flutter analyze --no-pub
flutter test --no-pub
git diff --check
```

New dependencies must document their source, version or commit, rationale, license, upstream status, and alternatives. Do not add `any` dependencies or unfixed Git branches. See [Dependency Governance](docs/development/dependencies.en.md).

Keep commits focused, use concise Conventional Commits-style messages, and update `CHANGELOG.md` for user-visible or repository-maintenance changes.

## Pull Requests

Use the [PR template](.github/pull_request_template.md) to describe the problem, approach, and affected areas. Include a rollback plan for data migrations, release process changes, or dependency upgrades.

List the test commands you ran, their results, the platforms and physical devices you checked, and any untested features or platforms. Distinguish results for the current commit from those for earlier integration builds. Explain any skipped tests.

Do not create public Issues for security vulnerabilities. See the [Security Policy](SECURITY.md) and follow the [Code of Conduct](CODE_OF_CONDUCT.md).

### AI-assisted contributions

VeneraPlus welcomes AI assistance and places no restrictions on models or tools. We apply the same quality standards to all contributions.

1. Select the one option in the PR template that best describes your contribution. A disclosure is required even if you used no AI or used it only for consultation, analysis, translation, or review.
2. If you used AI, add one row per model and tool. Include the model and version (Model), coding tool or agent framework (Harness), and specific tasks (Usage). Reasoning Effort is optional. Use `Auto` for automatic model selection or `Unknown` if you cannot determine the model. You do not need to share prompts or conversations.
3. Regardless of AI use, you must personally review and understand the changes, be able to explain key implementation decisions, and take responsibility for correctness, security, maintainability, and license compliance. Check the human review box once you have done so.

Complete the disclosure before marking a draft ready for review. The automated check only verifies that the disclosure and human review confirmation are complete. It skips drafts and PRs opened by Dependabot. Maintainers may request clarification or changes, or decline to merge a PR if the disclosure is incomplete, verification is insufficient, or the contributor cannot explain key implementation decisions.
