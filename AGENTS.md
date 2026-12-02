## Swift Agent Skills

Use the installed project skills from `.agents/skills/`.

### Implementation

- Swift concurrency and thread safety: `swift-concurrency`.
- Test design and implementation: `swift-testing-pro`.

### Independent review

- Swift concurrency review: `swift-concurrency-pro`.
- Test coverage and correctness review: `swift-testing-pro`.

### Rules

- Load relevant skills before starting the corresponding task.
- Do not load unrelated skills unnecessarily.
- Subagents must load skills relevant to their assigned responsibilities.
- Resolve conflicting recommendations using official Apple documentation, installed SDK headers, compiler diagnostics, and reproducible experiments.
- Prefer modern APIs compatible with the project's deployment target.
- Do not introduce unnecessary abstractions, dependencies, concurrency, or architectural complexity.
- Treat skill recommendations as guidance rather than unquestionable requirements.
- Preserve the project's existing architectural decisions and validated technical contracts.

## Commits

Follow [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/#specification): `type(scope)!: description`, in English.

- Types: `feat`, `fix`, `refactor`, `perf`, `test`, `docs`, `build`, `chore`.
- Scopes match the code: `agent`, `supervisor`, `indicator`, `settings`, `autostart`, `channel`, `build`.
- Breaking change: `!` before the colon and a `BREAKING CHANGE:` footer.
