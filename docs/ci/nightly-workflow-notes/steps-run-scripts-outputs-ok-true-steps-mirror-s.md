# nightly.yml: - if: steps.run-scripts.outputs.ok != 'true' && steps.mirror-scripts.outputs.ok != 'true'

Leo's checkout-429 order: 0 github.com git fetches per nightly; the checkout runs only when neither has it.
