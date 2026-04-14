# Contributing to LaraC2 Shell

Thank you for your interest in contributing. This document provides guidelines for contributing to LaraC2 Shell.

## Getting Started

1. **Fork** the repository
2. **Clone** your fork locally
3. **Create a branch** for your changes: `git checkout -b feature/my-feature`
4. **Make your changes** and add tests
5. **Run tests** to verify nothing is broken
6. **Commit** with a clear message
7. **Push** and open a Pull Request

## Development Setup

```powershell
# Prerequisites: PowerShell Core 7.0+, Pester 5.x, PSScriptAnalyzer
Install-Module -Name Pester              -MinimumVersion 5.0 -Scope CurrentUser
Install-Module -Name PSScriptAnalyzer    -Scope CurrentUser

# Run offline tests (no MDE tenant needed)
pwsh -NoProfile -Command "Invoke-Pester -Path tests/shell/LaraC2Shell.Offline.Tests.ps1 -Output Detailed"

# Run the same lint CI runs
pwsh -NoProfile -Command "Invoke-ScriptAnalyzer -Path ./shell -Recurse -Settings ./.config/PSScriptAnalyzerSettings.psd1"
```

## Code Style

- Follow existing patterns in the codebase
- Use `[CmdletBinding()]` and proper parameter validation
- Include `.SYNOPSIS` and `.PARAMETER` documentation for public functions
- Private helper functions use `_` prefix (e.g., `_Out-Info`, `_Parse-Response`)
- PSScriptAnalyzer runs on every PR -- check `.config/PSScriptAnalyzerSettings.psd1` for rules

## Testing

- **All PRs must pass offline tests** (712+ tests, no credentials needed) and the PSScriptAnalyzer lint job
- Add tests for new features or bug fixes
- Test files go in `tests/shell/` following the existing naming convention
- Online tests require an MDE tenant and are run separately

## Pull Request Process

1. Ensure all offline tests pass
2. Update documentation if your change affects user-facing behavior
3. Keep PRs focused -- one feature or fix per PR
4. Describe what your PR does and why in the description

## Reporting Issues

- Use GitHub Issues with the provided templates
- Include: PowerShell version, OS, error messages, steps to reproduce
- For security vulnerabilities, follow [SECURITY.md](../SECURITY.md) -- do not open a public issue

## License

By contributing, you agree that your contributions will be licensed under the MIT License.
