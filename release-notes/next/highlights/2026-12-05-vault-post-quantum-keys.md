title: The vault's device keys are post-quantum
category: security
docs: https://cmux.com/docs/next/cli

New devices keep the vault key under ML-KEM-1024 with P-384, so a recording made today stays shut after quantum computers. Existing devices move on their next `cmux vault sync`, or with `cmux vault upgrade`.
