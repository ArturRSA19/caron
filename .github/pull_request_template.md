## Summary

<!-- Briefly describe what changed and why. -->

## Type of Change

- [ ] Bug fix
- [ ] New feature
- [ ] Shell / Terminal compatibility
- [ ] Performance improvement
- [ ] Documentation / CI

## Verification Checklist

- [ ] `swift build` compiles cleanly under Swift 6 strict concurrency (zero warnings)
- [ ] `swift test` passes all tests (new tests added for the change)
- [ ] `swift run -c release caron-bench --check` passes all 16 benchmark checks
- [ ] Shell guarantees preserved: Enter rule, instant Esc, non-blocking when offline/frozen, user bindings/hooks preserved
- [ ] Privacy preserved: no command buffer logging, no telemetry, no unsolicited network requests
- [ ] No private keys, Apple credentials, or personal paths committed
