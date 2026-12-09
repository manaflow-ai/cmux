// New Tab's `onAsk` held until acpmux's handshake (App.tsx `withSubmitAfterHandshake`). The held call answers
// with what the real `onAsk` answered: New Tab reads `reroutedToAgyTerminal` from it to clear its draft.
export function askAfterHandshake<Args extends unknown[]>(
  onAsk: (...args: Args) => unknown,
  whenHandshaken: (run: () => void) => void,
): (...args: Args) => Promise<unknown> {
  return (...args) =>
    new Promise<unknown>((resolve, reject) => {
      whenHandshaken(() => {
        try {
          Promise.resolve(onAsk(...args)).then(resolve, reject);
        } catch (error) {
          reject(error);
        }
      });
    });
}
