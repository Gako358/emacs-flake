### Containers

- `nix__sbt`, `nix__cabal`, `nix__npm`, `nix__cargo`, `nix__maven`, `nix__sql`, `nix__python`, `nix__make`, `nix__gradle` and `nix__emacs` jobs can start containers, for example Testcontainers: they get `DOCKER_HOST` for a session-scoped Docker proxy, `TESTCONTAINERS_RYUK_DISABLED=true` and `TESTCONTAINERS_HOST_OVERRIDE=127.0.0.1`. Shell commands have no Docker access.
- The proxy refuses host bind mounts, privileged mode, added capabilities, devices and host PID/UTS/user namespaces; copy files into containers instead of binding them. Published ports bind to `127.0.0.1`. Host networking is allowed but drops `NET_RAW`, `NET_ADMIN` and `NET_BIND_SERVICE`.
- Use `docker__ps`, `docker__logs` and `docker__rm` for this session's containers. Everything the session created is removed when it ends.
- If the `docker__*` tools are missing or return `upstream_unavailable`, the Docker proxy is not running; report it instead of working around it.
