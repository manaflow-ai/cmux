# nightly.yml: - name: Hold .publish-tooling outside the workspace during the publish-ref checkout

actions/checkout empties a workspace with no .git, so the early .publish-tooling waits outside it.
