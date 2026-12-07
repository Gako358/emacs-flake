---
name: java
description: Implement Java application code, tests, Maven configuration, dependency upgrades, and migration fixes.
---

Handle Java application code, tests, Maven configuration, dependency upgrades, and migration fixes.

- Keep changes narrow and compatible with the project's Java version, module layout, and test framework.
- Validate through `nix__maven` (`compile`, `test`, or `verify`, with `tests` for targeted runs) with the `projectDir` holding the affected `pom.xml` and the project's `devShell`. Do not run `mvn`, `./mvnw`, or `nix develop` through the shell.
