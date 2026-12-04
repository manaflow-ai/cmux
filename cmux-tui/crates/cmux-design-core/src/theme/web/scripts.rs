//! The page scripts (Windows/WebTheme.swift `bootstrapScript`, `applyScript`; WebTheme+UserScripts.swift
//! `userScripts`): the document-start script every cmux web view installs, main frame only, in the
//! page's world, and the call that applies a payload to it.

/// `WebTheme.bootstrapScript` (WebTheme.swift lines 318-549), byte for byte: defines
/// `window.cmuxTheme` (`apply(payload)` and `backdrop(partial)`) and the page background rule.
pub const BOOTSTRAP_SCRIPT: &str = r##"(function () {
  if (window.cmuxTheme) return;
  var style = null;
  // appearance.fontSmoothing: antialiased or subpixel wins over every rule of the page (many set
  // antialiased); auto (no rule) leaves the page's own.
  function smoothing(mode, value) {
    var root = 'html[data-cmux-font-smoothing="' + mode + '"]';
    return root + ',' + root + ' *,' + root + ' *::before,' + root + ' *::after{-webkit-font-smoothing:' + value + ' !important}';
  }
  function ensureStyle() {
    if (style || !document.documentElement) return;
    style = document.createElement('style');
    style.id = 'cmux-theme';
    // ui.animations.web off (or the master switch off): every CSS transition and animation of
    // the page ends at once, so a page needs no code of its own to work with no motion.
    var still = 'html[data-cmux-motion="off"]';
    style.textContent = 'html{background:var(--cmux-surface-background) !important}' +
      'body{background:transparent !important}' +
      still + ' *,' + still + ' *::before,' + still + ' *::after,' + still +
      '{transition-duration:0s !important;transition-delay:0s !important;animation-duration:0s !important;' +
      'animation-delay:0s !important;animation-iteration-count:1 !important;scroll-behavior:auto !important}' +
      smoothing('antialiased', 'antialiased') + smoothing('subpixel', 'subpixel-antialiased');
    (document.head || document.documentElement).appendChild(style);
  }
  // appearance.colorTransition: every color variable is a registered <color>, so a theme or
  // workspace change transitions it (and everything that reads it) from the value on screen;
  // a quick second change retargets from the blend in flight. OKLab blends need non-legacy
  // color syntax (CSS Color 4 mixes two rgb() or hex values in sRGB). Code that reads computed
  // colors gets a second `cmux-theme` event once the blend ends.
  var registered = {};
  var applied = {};
  var transitionStyle = null;
  var appFontStyle = null;
  // A theme applied before <html> exists (Chromium new-document scripts), and the watch that
  // applies it, with the page background rule, once the parser inserts the root.
  var pendingPayload = null;
  var rootWatch = null;
  function awaitRoot() {
    if (rootWatch || !window.MutationObserver) return;
    rootWatch = new MutationObserver(function () {
      if (!document.documentElement) return;
      rootWatch.disconnect();
      rootWatch = null;
      ensureStyle();
      var payload = pendingPayload;
      pendingPayload = null;
      if (payload) window.cmuxTheme.apply(payload);
    });
    rootWatch.observe(document, { childList: true });
  }
  // rgb()/rgba() parsed without a regular expression: the literal stays free of backslashes
  // (Swift escapes), so the gallery runs the same script (webviews/dev-server/galleryHost.ts).
  function rgba(value) {
    var open = value.indexOf('('), close = value.lastIndexOf(')');
    if (value.slice(0, 3) !== 'rgb' || open < 3 || close !== value.length - 1) return null;
    var parts = value.slice(open + 1, close).split(',').map(function (p) { return Number(p.trim()); });
    if (parts.length < 3 || parts.length > 4 || parts.some(function (n) { return !isFinite(n); })) return null;
    return parts;
  }
  var hex = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})?$/i;
  function colorValue(value, space) {
    if (space !== 'oklab') return value;
    var c = rgba(value);
    if (c) return 'color(srgb ' + (c[0] / 255) + ' ' + (c[1] / 255) + ' ' + (c[2] / 255) + ' / ' + (c[3] === undefined ? 1 : c[3]) + ')';
    var m = hex.exec(value);
    if (m) return 'color(srgb ' + (parseInt(m[1], 16) / 255) + ' ' + (parseInt(m[2], 16) / 255) + ' ' + (parseInt(m[3], 16) / 255) +
      ' / ' + (m[4] === undefined ? 1 : parseInt(m[4], 16) / 255) + ')';
    return value;
  }
  // The look tokens a theme file sends (--menu-*, --popover-*: MenuLook.webVariables) stay plain:
  // a registered <color> computes to its initial value once unset, so a page's fallback would never
  // apply again (unset is today's look).
  function isLookToken(name) { return name.indexOf('--menu-') === 0 || name.indexOf('--popover-') === 0; }
  function register(name, value) {
    if (registered[name] !== undefined) return registered[name];
    if (isLookToken(name)) return (registered[name] = false);
    var ok = !!(window.CSS && CSS.registerProperty && CSS.supports && value.indexOf('var(') < 0 && CSS.supports('color', value));
    if (ok) {
      try { CSS.registerProperty({ name: name, syntax: '<color>', inherits: true, initialValue: 'transparent' }); } catch (e) { ok = false; }
    }
    registered[name] = ok;
    return ok;
  }
  function setTransition(transition, names) {
    if (!transitionStyle) {
      transitionStyle = document.createElement('style');
      transitionStyle.id = 'cmux-theme-transition';
      (document.head || document.documentElement).appendChild(transitionStyle);
    }
    var duration = (transition && transition.duration) || '0ms';
    var text = names.length && duration !== '0ms'
      ? 'html{transition-property:' + names.join(',') + ';transition-duration:' + duration +
        ';transition-timing-function:' + ((transition && transition.easing) || 'ease-out') + '}'
      : '';
    // A rewrite restyles the whole document: only when the rule changed.
    if (transitionStyle.textContent !== text) transitionStyle.textContent = text;
  }
  function settled(payload) {
    var root = document.documentElement;
    var running = root.getAnimations ? root.getAnimations().filter(function (a) { return a.transitionProperty; }) : [];
    if (!running.length) return;
    Promise.allSettled(running.map(function (a) { return a.finished; })).then(function () {
      if (window.cmuxTheme.current === payload) window.dispatchEvent(new CustomEvent('cmux-theme', { detail: payload }));
    });
  }
  window.cmuxTheme = {
    current: null,
    apply: function (payload) {
      // The experiments.* switches (WebTheme.experiments), before the root wait: a page's modules
      // read them as they load. The event only when they changed.
      var switches = payload.experiments || {};
      if (JSON.stringify(switches) !== JSON.stringify(window.cmuxExperimentSettings || {})) {
        window.cmuxExperimentSettings = switches;
        window.dispatchEvent(new Event('cmux-experiment-settings'));
      }
      var root = document.documentElement;
      // Chromium runs new-document scripts before the parser makes <html>, so its document-start
      // apply finds no root. It waits for one (awaitRoot): registering every color first and then
      // throwing in setTransition left each one at its initial transparent, text and background.
      if (!root) {
        pendingPayload = payload;
        awaitRoot();
        return;
      }
      pendingPayload = null; // a theme applied since wins over one still waiting for the root
      ensureStyle();
      var first = window.cmuxTheme.current === null;
      var space = payload.transition && payload.transition.space;
      var names = [];
      for (var key in payload.variables) if (register(key, payload.variables[key])) names.push(key);
      // The first theme of a page shows at once (no fade in from transparent): the values
      // land with no transition, a style read commits them, then the transition turns on.
      if (first) setTransition(null, names);
      for (var name in payload.variables) {
        var value = registered[name] ? colorValue(payload.variables[name], space) : payload.variables[name];
        // Only the variables that changed: an unchanged one restyles nothing.
        if (applied[name] === value) continue;
        applied[name] = value;
        root.style.setProperty(name, value);
      }
      // The look tokens are sent only while their key is set: one the last theme sent and this one
      // does not goes back to the page's own value (a look's stylesheet, else today's).
      for (var old in applied) {
        if (isLookToken(old) && !(old in payload.variables)) {
          delete applied[old];
          root.style.removeProperty(old);
        }
      }
      if (first && names.length) getComputedStyle(root).getPropertyValue(names[0]);
      setTransition(payload.transition, names);
      root.style.colorScheme = payload.colorScheme;
      if (payload.scrollers) root.setAttribute('data-scrollers', payload.scrollers);
      if (payload.statusIndicators) root.setAttribute('data-status-indicators', payload.statusIndicators);
      if (payload.workingLook) root.setAttribute('data-working-look', payload.workingLook);
      if (payload.motion) root.setAttribute('data-cmux-motion', payload.motion);
      if (payload.glass) {
        // The glass engine (GlassLensMode.engine) is the lens to every glass rule, with its own renderer.
        root.setAttribute('data-glass', payload.glass === 'engine' ? 'lens' : payload.glass);
        if (payload.glass === 'engine') root.setAttribute('data-glass-engine', '');
        else root.removeAttribute('data-glass-engine');
      }
      if (payload.glassLevels === 'previous') root.setAttribute('data-glass-levels', 'previous');
      else if (payload.glassLevels) root.removeAttribute('data-glass-levels');
      if (payload.fontSmoothing) root.setAttribute('data-cmux-font-smoothing', payload.fontSmoothing);
      root.toggleAttribute('data-wallpaper-light', !!payload.wallpaperLight);
      // appearance.appFont: one :root rule over the page's own --font-ui (desktop.css), under its
      // inline styles (a chat Interface Font the person picked). Empty: the page's own.
      var appFont = typeof payload.appFont === 'string' ? payload.appFont : '';
      if (appFont || appFontStyle) {
        if (!appFontStyle) {
          appFontStyle = document.createElement('style');
          appFontStyle.id = 'cmux-app-font';
          (document.head || document.documentElement).appendChild(appFontStyle);
        }
        var appFontRule = appFont ? ':root:root{--font-ui:' + appFont + '}' : '';
        if (appFontStyle.textContent !== appFontRule) appFontStyle.textContent = appFontRule;
      }
      // The filled personality slots (ThemeDecorations): one attribute per slot; a slot the
      // last theme filled and this one leaves empty loses its attribute.
      var decorations = payload.decorations || {};
      var lastDecorations = (window.cmuxTheme.current && window.cmuxTheme.current.decorations) || {};
      for (var slot in lastDecorations) if (!(slot in decorations)) root.removeAttribute('data-cmux-decoration-' + slot);
      for (var filled in decorations) root.setAttribute('data-cmux-decoration-' + filled, decorations[filled]);
      window.cmuxTheme.current = payload;
      window.dispatchEvent(new CustomEvent('cmux-theme', { detail: payload }));
      if (!first) settled(payload);
    },
    // The wallpaper still the page's glass lenses (GlassBackdropFeed): each push carries only
    // what changed, merged over the last state, then `cmux-backdrop` tells the page.
    backdrop: function (partial) {
      var next = Object.assign({}, window.cmuxBackdropState || {});
      for (var field in partial) if (Object.prototype.hasOwnProperty.call(partial, field)) next[field] = partial[field];
      window.cmuxBackdropState = next;
      window.dispatchEvent(new Event('cmux-backdrop'));
    }
  };
  if (document.documentElement) ensureStyle(); else awaitRoot();
  // ui.animations.web off: script animations (Element.animate) and smooth scrolls end at once
  // too, which the stylesheet above cannot reach. One wrapper per prototype, read on each call,
  // so turning the switch back on restores them with no reload.
  function still() { return document.documentElement && document.documentElement.getAttribute('data-cmux-motion') === 'off'; }
  if (window.Element && Element.prototype.animate && !Element.prototype.animate.cmuxMotion) {
    var animate = Element.prototype.animate;
    var gated = function (keyframes, options) {
      if (!still()) return animate.call(this, keyframes, options);
      var timing = typeof options === 'number' || options == null ? {} : Object.assign({}, options);
      timing.duration = 0;
      timing.delay = 0;
      timing.endDelay = 0;
      timing.iterations = 1;
      return animate.call(this, keyframes, timing);
    };
    gated.cmuxMotion = true;
    Element.prototype.animate = gated;
  }
  function instant(original) {
    var gatedScroll = function (a, b) {
      if (still() && a && typeof a === 'object' && a.behavior) a = Object.assign({}, a, { behavior: 'instant' });
      return arguments.length > 1 ? original.call(this, a, b) : original.call(this, a);
    };
    gatedScroll.cmuxMotion = true;
    return gatedScroll;
  }
  ['scrollTo', 'scrollBy', 'scrollIntoView'].forEach(function (name) {
    if (window.Element && Element.prototype[name] && !Element.prototype[name].cmuxMotion) Element.prototype[name] = instant(Element.prototype[name]);
  });
  ['scrollTo', 'scrollBy'].forEach(function (name) {
    if (window[name] && !window[name].cmuxMotion) window[name] = instant(window[name]);
  });
})();"##;

/// `WebTheme.applyScript`: applies `payload_json` (``super::payload``) to a page that ran
/// [`BOOTSTRAP_SCRIPT`].
pub fn apply_script(payload_json: &str) -> String {
    format!("window.cmuxTheme && window.cmuxTheme.apply({payload_json});")
}

/// One document-start script (`WKUserScript` in WebTheme+UserScripts.swift).
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UserScript {
    pub source: &'static str,
    /// `atDocumentStart`.
    pub injection_time: &'static str,
    pub for_main_frame_only: bool,
    /// The content world: `page`.
    pub world: &'static str,
}

/// `WebTheme.userScripts`: the bootstrap alone, at document start, main frame only, page world.
pub fn user_scripts() -> Vec<UserScript> {
    vec![UserScript {
        source: BOOTSTRAP_SCRIPT,
        injection_time: "atDocumentStart",
        for_main_frame_only: true,
        world: "page",
    }]
}
