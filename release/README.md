# Alias refresh marker

The legacy CLI and MCP aliases are copied into desktop releases from the newest complete agent release. If the scheduled
alias lag check reports that they are stale, the coordinator opens a refresh pull request by changing
`release/refresh-aliases.marker`. That marker selects the desktop train and requires the normal desktop qualification.
The merge then publishes a desktop release with the existing versioned agent pair copied byte for byte into the aliases.

## Intentional desktop release marker

Desktop and shared application changes merge without publishing a desktop release. To request a planned desktop release,
the coordinator changes `release/desktop-release.marker` in the release pull request. The merge selects the desktop train,
includes all desktop changes since the last successful desktop release, and requires normal desktop qualification. Security
releases can be selected with the security label without changing this marker.

Do not change either marker for an ordinary documentation update. A marker change is a release request and publishes the
desktop train on merge.
