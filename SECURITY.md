# Security and privacy

## Reporting a vulnerability

If this repository has GitHub private vulnerability reporting enabled, use **Security → Report a vulnerability**. Otherwise, open an issue containing only a request for a private reporting channel. Do not post credentials, private agent content, executable exploits, or personal identifiers in a public issue.

Include the affected version or commit, macOS version, a minimal reproduction using synthetic data, and the expected versus observed behavior. Do not attach real prompts, source code from private projects, serial numbers, hardware UUIDs, or complete home-directory paths. The project does not currently promise a response-time SLA.

## Boundaries

- LidGlow does not upload agent events, collect telemetry, or require model API credentials. Its only network request is the optional update check: an HTTPS GET for a JSON manifest (and, if you choose to install, the signed DMG) that sends no personal or agent data and can be turned off. Updates are accepted only if the download's size, SHA-256 and Ed25519 signature (against the public key embedded in the app) match, the app inside has the expected bundle identifier and build, and its code signature verifies. Feedback only opens a prefilled page in your browser. Its snapshot format contains only an agent source, a SHA-256-derived session identifier, a status, and a timestamp. Session hashes are pseudonymous identifiers, not encryption.
- The native signal writer runs briefly when an agent hook fires. Input is capped at 1 MiB, session identifiers at 4,096 Unicode scalars, and each stored snapshot is small. Unchanged working signals are coalesced for 30 seconds. Normal operation retains at most 256 snapshots and prunes snapshots older than 24 hours when writes occur.
- Signal failures exit successfully and print nothing. They cannot grant permissions or decide whether an agent tool runs. Contended locks and an input producer that never closes stdin have bounded wait times.
- Agent hooks write local files under the user's application support directory. Hook management changes only LidGlow's handlers and saves private backups of existing settings before changes. Those backups can contain other agent settings and remain in the user's agent configuration directory.
- Existing symlinked paths and nonregular files are rejected. Settings updates use atomic replacement and check for concurrent changes immediately before replacement. Locks coordinate LidGlow's own installers; an unrelated editor that ignores the lock can still race the final check and rename.
- The event directory and URL actions are local automation interfaces, not an authentication boundary against another process running as the same user. A same-user process can submit synthetic activity or change lighting settings. URL actions do not execute shell commands. `lidglow://on` enables LidGlow and `lidglow://off` restores Mac automatic lighting; mode and focus actions adjust the selection.
- Hardware access uses private macOS interfaces. LidGlow defaults On in version 0.1.1 and remembers later Off choices. Preview mode does not control the logo, and pending recovery blocks automatic acquisition. Automatic Mac lighting and normal Quit restore the saved mode; a crash, forced termination, or private-API change can interrupt restoration. There is no privileged daemon or administrator command.
- The first normal launch registers the main app as a login item through Apple's Service Management API, subject to macOS approval. The footer toggle unregisters it; later launches respect changes made in System Settings. Preview and headless checks do not register real login items.

CI uses isolated configuration directories and never enables hardware control. Developer builds are ad-hoc signed; public binaries need an appropriate release signing and notarization process before they can claim that status.
