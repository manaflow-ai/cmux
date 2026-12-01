// Self-contained browser stream viewer fallback for iOS builds without Node/vite-plus at Xcode build time.
window.T3BrowserStream = (function () {
  function post(message) {
    if (window.ReactNativeWebView && typeof window.ReactNativeWebView.postMessage === "function") {
      window.ReactNativeWebView.postMessage(JSON.stringify(message));
    }
  }
  return {
    start: function () {
      post({
        type: "status",
        status: "error",
        detail: "Live browser streaming bundle is not enabled in this build.",
      });
    },
    stop: function () {},
    command: function () {},
  };
})();
