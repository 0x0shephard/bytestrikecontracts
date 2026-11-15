# audit-2026-11-bytestrike-part-2

## Getting Started
Clone the repository:

```bash
git clone --recurse-submodules [repository-url]
```
The source code for all audit target repositories has been merged into this repository using git subtree, ensuring that all code and history is preserved even if the original repositories are moved or deleted.

## Findings
Each finding is a GitHub issue with a `Severity:` label, one `Cyfrin:` label and, once the protocol team has responded, one `Protocol:` label. Adding a `Cyfrin:` or `Protocol:` label automatically removes the previous one.

- `Cyfrin:` labels are set by Cyfrin: `Draft` → `Peer Reviewed` → `Resolved` / `Partially Resolved` / `Acknowledged`
- `Protocol:` labels are set by the protocol team: `Will Fix`, `Proposed Fix`, `Acknowledged`, `Proposed Invalid`. `Needs Response` is added automatically to peer-reviewed findings without a response, and replaced by the response

- [Findings to review](https://github.com/Cyfrin/audit-2026-11-bytestrike-part-2/issues?q=is%3Aissue+is%3Aopen+label%3A%22Protocol%3A+Needs+Response%22+sort%3Acreated-asc) - peer-reviewed findings awaiting a protocol team response
- [All peer-reviewed findings](https://github.com/Cyfrin/audit-2026-11-bytestrike-part-2/issues?q=is%3Aissue+is%3Aopen+-label%3A%22Cyfrin%3A+Draft%22+sort%3Acreated-asc) - every finding except drafts
- [Fixes awaiting verification](https://github.com/Cyfrin/audit-2026-11-bytestrike-part-2/issues?q=is%3Aissue+is%3Aopen+label%3A%22Cyfrin%3A+Peer+Reviewed%22+label%3A%22Protocol%3A+Proposed+Fix%22+sort%3Acreated-asc) - proposed fixes Cyfrin hasn't verified yet
- [Disputed findings](https://github.com/Cyfrin/audit-2026-11-bytestrike-part-2/issues?q=is%3Aissue+is%3Aopen+label%3A%22Cyfrin%3A+Peer+Reviewed%22+label%3A%22Protocol%3A+Proposed+Invalid%22+sort%3Acreated-asc) - findings the protocol team proposed as invalid
- [Drafts awaiting peer review](https://github.com/Cyfrin/audit-2026-11-bytestrike-part-2/issues?q=is%3Aissue+is%3Aopen+label%3A%22Cyfrin%3A+Draft%22+sort%3Acreated-asc) - unreviewed findings, which may turn out to be invalid
