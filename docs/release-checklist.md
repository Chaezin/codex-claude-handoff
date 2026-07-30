# Release checklist

- [ ] Source allowlist has no missing or unexpected files.
- [ ] PowerShell, Node, portability, privacy, and clean-room tests pass.
- [ ] Source privacy scan has no BLOCK findings.
- [ ] Every REVIEW finding is recorded and judged.
- [ ] A private denylist outside the repository is used in release mode.
- [ ] New Git history contains no private runtime paths or author metadata.
- [ ] ZIP extraction passes the same allowlist and privacy scans.
- [ ] Original skill and kit hashes are unchanged.
- [ ] Original and backup remotes are unchanged.
- [ ] `gh api user` canonical identity is shown to the user.
- [ ] Candidate repository name is checked.
- [ ] Target owner and visibility are confirmed by the user.
- [ ] Commit is explicitly approved.
- [ ] Repository creation is explicitly approved.
- [ ] Push is explicitly approved.
- [ ] Release creation or file upload is explicitly approved.

If a leak is found after publication, restrict access first, revoke exposed credentials, and rebuild from clean history. Removing one commit does not remove reachable Git objects from every clone or cache.
