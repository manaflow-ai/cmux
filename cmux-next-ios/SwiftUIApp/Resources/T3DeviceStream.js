// Self-contained device stream viewer fallback for iOS builds without Node/vite-plus at Xcode build time.
window.T3DeviceStream = (function () {
  function post(message) {
    if (window.ReactNativeWebView && typeof window.ReactNativeWebView.postMessage === "function") {
      window.ReactNativeWebView.postMessage(JSON.stringify(message));
    }
  }
  return {
    start: function () {
      post({ type: "input", connected: false });
      post({
        type: "status",
        status: "error",
        detail: "Remote device streaming bundle is not enabled in this build.",
      });
    },
    stop: function () {},
    command: function () {},
  };
})();
