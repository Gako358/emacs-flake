## Unjailed session

ECA sessions normally run in a sandbox. If `/run/eca-jail` does not exist, the user started this session unjailed on purpose and you have their full file system and credential access. Stay inside the workspace roots unless the user asks otherwise, and never read credentials, `~/.ssh`, password stores, or other projects.
