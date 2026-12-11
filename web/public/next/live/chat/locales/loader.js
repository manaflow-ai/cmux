(function () {
  var known = ["en","ar","bs","da","de","es","fr","it","ja","km","ko","nb","pl","pt-BR","ru","th","tr","uk","vi","zh-Hans","zh-Hant"];
  window.__cmuxStringLocales = known;
  var chosen = window.__cmuxAppLanguage;
  var tag = (typeof chosen === "string" && chosen && chosen !== "system" ? chosen : navigator.language || "en").replace(/_/g, "-");
  var parts = tag.split("-"), lang = parts[0].toLowerCase(), rest = parts.slice(1);
  var candidates = [tag];
  if (lang === "zh") candidates.push(rest.some(function (p) { return /^(hant|tw|hk|mo)$/i.test(p); }) ? "zh-Hant" : "zh-Hans");
  if (lang === "pt") candidates.push("pt-BR");
  if (lang === "no" || lang === "nn") candidates.push("nb");
  candidates.push(lang);
  var locale = "en";
  for (var i = 0; i < candidates.length; i++) if (known.indexOf(candidates[i]) >= 0) { locale = candidates[i]; break; }
  document.documentElement.lang = locale;
  if (locale !== "en") {
    window["__cmuxPaneStringsReady"] = new Promise(function (resolve) {
      var s = document.createElement("script");
      s.src = "locales/" + locale + ".js";
      s.onload = s.onerror = function () { resolve(); };
      (document.head || document.documentElement).appendChild(s);
    });
  }
})();
