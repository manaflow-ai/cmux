# nightly.yml: the-mac-token-step-puts-github-token-on

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

The Mac token step puts github.token on every github.com fetch through GIT_CONFIG_COUNT, which git reads
after -c: its empty value drops our header and cmux-infra answers "repository not found". Our header alone.
