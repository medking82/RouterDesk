# scripts/ - payload embedding tooling

`install.sh` ships every router file as an embedded heredoc payload, generated
from the real repo files (`opt/**`, `webui/**`, `uninstall.sh`) - never hand-edit
the copies inside `install.sh`. Workflow: edit the source file, run
`python scripts/regen-payloads.py <name>` to re-embed it, then run
`python scripts/verify-payloads.py` - all 7 payloads must PASS before you commit.
