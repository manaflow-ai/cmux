// Self-contained embedded content host for iOS builds without Node/vite-plus at Xcode build time.
window.t3Embedded = (function () {
  var activeFrame = null;
  var activeID = null;
  return {
    start: function (config) {
      if (activeFrame) {
        activeFrame.remove();
        activeFrame = null;
      }
      if (!config || !config.url) return;
      activeID = config.documentID || null;
      var frame = document.createElement("iframe");
      frame.setAttribute("sandbox", "allow-scripts allow-forms");
      frame.style.cssText = "border:0;width:100%;height:100%;display:block;background:#000";
      frame.src = config.url;
      document.body.replaceChildren(frame);
      activeFrame = frame;
    },
    reply: function () {},
    teardown: function () {
      if (activeFrame) {
        activeFrame.remove();
        activeFrame = null;
      }
      activeID = null;
      return Promise.resolve();
    },
  };
})();
