public import CmuxNextCompat
import Foundation

/// The page scripts behind the media hub (cx-6qwm.2), the same in both
/// engines; no engine API reports media. `observerScript` runs in an isolated
/// world from document start in every frame: it watches media elements
/// (their events, in the capture phase) and `navigator.mediaSession`, and
/// posts `{frame, report}` when what plays changes (report null once
/// nothing does, or when the document goes). `frame` is an id the observer
/// picks for its document: the tab keeps one report per frame
/// (`BrowserMediaFrames`), so one frame's null never erases another frame's
/// report. A frame that never played posts nothing. `actionsScript` runs in the page's world: it records the page's
/// `mediaSession` action handlers so Previous and Next can call them
/// (handlers live in the page's world only); a page can see that wrapper,
/// so those two are best effort. Sound outside the document (a detached
/// `new Audio()`, a shadow root's element, Web Audio) comes from the page
/// world's `hiddenSoundScript` (`BrowserMediaState+HiddenSound`). A `cmux-media-mute` event mutes
/// (or unmutes) the frame's media elements, keeps muting the ones that play
/// next, and passes on to the frame's child frames. A video floating in
/// Picture in Picture is the one reported, playing or not, until it comes back.
/// The observer keeps a timer only while what it reported plays or, for at
/// most ten looks, while a report waits for the binding: an idle frame costs
/// its renderer no wakeup and no work per DOM change. A paused element the
/// page removes (its events fire on a detached node no listener here sees)
/// reports null at the next natural event: a media event, the page
/// showing again, or the hidden-tab freeze probe's `cmux-media-recheck`
/// (`BrowserPageBusy.fieldProbeScript`), so a stale paused report keeps no
/// hidden page awake.
nonisolated extension BrowserMediaState {
    /// WebKit's message handler and Chromium's binding.
    static let channel = "cmuxMedia"
    /// The isolated world the observer runs in.
    static let world = "cmux-media"

    /// The observer, posting with `post` (a JS expression taking `message`,
    /// `{frame, report}`) once `ready` (a JS expression) is true.
    static func observerScript(post: String, ready: String = "true") -> String {
        #"""
        (() => {
          if (window.__cmuxMedia) return;
          window.__cmuxMedia = true;
          let last = '', reported = false, pending = false, heartbeat = false, timer = 0, actions = '', tabMuted = false, seeked = false;
          // What the last look found playing, and the one-second look-again while it plays (`follow`).
          let playing = false, ticks = 0, ticker = 0;
          // Looks a report has waited for the binding; after `maxRetries` only a natural event retries.
          let retries = 0;
          const maxRetries = 10;
          // The element last reported: the page showing again checks it is still in the document.
          let held = null;
          // This document's id: the tab keeps one report per frame.
          const frame = Math.random().toString(36).slice(2) + Date.now().toString(36);
          // The elements the tab's mute muted, which Unmute unmutes.
          const hushed = new WeakSet();
          const media = (e) => !!e && (e.tagName === 'VIDEO' || e.tagName === 'AUDIO');
          const hasVideo = (e) => !!e && e.tagName === 'VIDEO' && (typeof e.videoWidth !== 'number' || (e.videoWidth > 0 && e.videoHeight > 0));
          const supportsPip = (e) => hasVideo(e) && !e.disablePictureInPicture && (
            (!!e.ownerDocument && !!e.ownerDocument.pictureInPictureEnabled && typeof e.requestPictureInPicture === 'function')
            || (typeof e.webkitSupportsPresentationMode === 'function' && e.webkitSupportsPresentationMode('picture-in-picture'))
          );
          const hush = (e) => { if (tabMuted && !e.muted) { e.muted = true; hushed.add(e); } };
          const send = (report) => {
            if (!(\#(ready))) { pending = true; return false; }
            pending = false;
            retries = 0;
            const message = { frame, report };
            try { \#(post); return true; } catch (_) { return false; }
          };
          // The video in Picture in Picture: Chromium's (and WebKit's) API, or WebKit's presentation mode.
          const floating = () => document.pictureInPictureElement
            || Array.from(document.querySelectorAll('video')).find((e) => e.webkitPresentationMode === 'picture-in-picture') || null;
          const active = () => {
            const shown = floating();
            if (shown) return shown;
            const all = Array.from(document.querySelectorAll('video, audio'));
            return all.find((e) => !e.paused && !e.ended) || all.find((e) => e.currentTime > 0 && !e.ended) || null;
          };
          const artwork = (meta) => {
            const list = meta && meta.artwork ? Array.from(meta.artwork) : [];
            const best = list[list.length - 1];
            try { return best ? new URL(best.src, location.href).href : ''; } catch (_) { return ''; }
          };
          // What `hiddenSoundScript` (the page's world) hears outside the document: it answers the ask at once.
          let hiddenSound = null;
          document.addEventListener('cmux-media-hidden', (event) => {
            try { hiddenSound = typeof event.detail === 'string' ? JSON.parse(event.detail) : null; } catch (_) { hiddenSound = null; }
          }, true);
          const askHidden = () => {
            hiddenSound = null;
            document.dispatchEvent(new CustomEvent('cmux-media-hidden-ask'));
            return hiddenSound && typeof hiddenSound === 'object' ? hiddenSound : null;
          };
          const look = () => {
            playing = false;
            const element = active();
            // An element in the document that plays (or floats) wins; else one that plays outside it
            // (a detached `new Audio()`, a shadow root's element), else the document's paused one,
            // else the hidden paused one. Other sound (Web Audio) is `sound` next to it, or alone `soundOnly`.
            const pip = !!element && floating() === element;
            const other = askHidden();
            const found = other && other.element && typeof other.element === 'object' ? other.element : null;
            const outside = found && !pip && (!element || ((element.paused || element.ended) && found.playing)) ? found : null;
            // A hidden element that plays but is not the one reported still sounds (beside a floating video).
            const sound = !!(other && other.sound) || !!(found && !outside && found.playing && !found.muted);
            const alone = !element && !outside && sound ? { playing: true } : null;
            if (!element && !outside && !alone) {
              if (reported && send(null)) { reported = false; last = ''; held = null; }
              return;
            }
            const from = outside || alone;
            const meta = navigator.mediaSession ? navigator.mediaSession.metadata : null;
            const state = {
              title: (meta && meta.title) || document.title || '',
              artist: (meta && meta.artist) || '', album: (meta && meta.album) || '',
              artwork: artwork(meta),
              playing: from ? !!from.playing : !element.paused && !element.ended,
              muted: from ? !!from.muted : element.muted || element.volume === 0,
              video: from ? !!from.video : hasVideo(element),
              canPip: !from && (pip || supportsPip(element)),
              pip: !from && pip, soundOnly: !!alone, sound,
              tabMuted, actions,
            };
            playing = state.playing;
            const position = from ? (typeof from.position === 'number' ? from.position : null) : element.currentTime;
            const duration = from ? (typeof from.duration === 'number' ? from.duration : null)
              : isFinite(element.duration) ? element.duration : null;
            // The position leaves the key: the heartbeat corrects its drift, and a seek reports at once.
            const key = JSON.stringify(state) + '#' + (duration === null ? '' : Math.round(duration))
              + (seeked && position !== null ? '#' + Math.round(position) : '');
            state.position = position;
            state.duration = duration;
            state.rate = from ? (typeof from.rate === 'number' ? from.rate : 1) : element.playbackRate;
            // Again every few seconds while it plays: the position the app runs on may have drifted.
            if (key === last && !heartbeat && !seeked) return;
            if (!send(state)) return;
            seeked = false;
            last = key;
            reported = true;
            held = from ? null : element;
          };
          // Metadata changes fire no event: look again every second while what this frame reported
          // plays (every third look sends it again with its position), and for at most `maxRetries`
          // looks while a report waits for the binding (an iframe made after the last binding add
          // never gets one: the next media event tries again). Nothing else keeps a timer, so a
          // frame with nothing playing (every idle page, hidden or shown) never wakes its renderer.
          const follow = () => {
            const on = (playing && reported) || (pending && retries < maxRetries);
            if (on && !ticker) {
              ticks = 0;
              ticker = setInterval(() => {
                ticks += 1;
                heartbeat = reported && ticks % 3 === 0;
                if (pending) retries += 1;
                schedule();
              }, 1000);
            } else if (!on && ticker) {
              clearInterval(ticker);
              ticker = 0;
            }
          };
          const report = () => {
            timer = 0;
            look();
            follow();
          };
          const schedule = () => { if (!timer) timer = setTimeout(report, 250); };
          for (const type of ['play', 'pause', 'ended', 'emptied', 'volumechange', 'loadedmetadata', 'loadeddata',
            'durationchange', 'resize', 'enterpictureinpicture', 'leavepictureinpicture', 'webkitpresentationmodechanged']) {
            addEventListener(type, schedule, true);
          }
          let stalled = false;
          for (const type of ['waiting', 'stalled']) {
            addEventListener(type, (event) => { if (media(event.target)) stalled = true; }, true);
          }
          addEventListener('playing', () => { if (stalled) { stalled = false; seeked = true; } schedule(); }, true);
          // The document goes (navigation, its frame removed): its report goes with it. A page
          // restored from the back-forward cache looks again.
          addEventListener('pagehide', () => {
            if (reported && send(null)) { reported = false; last = ''; held = null; }
            follow();
          }, true);
          addEventListener('pageshow', (event) => { if (event.persisted) schedule(); }, true);
          // The page shows again: a reported element the page removed meanwhile, or a report that
          // waits, looks again. One check per show, no DOM watch.
          addEventListener('visibilitychange', () => {
            if (document.visibilityState === 'hidden') return;
            if (pending || (reported && held && !held.isConnected)) schedule();
          }, true);
          // The hidden-tab freeze probe asks first (`BrowserPageBusy.fieldProbeScript`): a paused session keeps a
          // hidden page awake, so a reported element the page removed reports null now, before the probe's answer.
          addEventListener('cmux-media-recheck', () => {
            if (reported && held && !held.isConnected) report();
          }, true);
          for (const type of ['seeked', 'ratechange']) {
            addEventListener(type, () => { seeked = true; schedule(); }, true);
          }
          for (const type of ['play', 'volumechange', 'loadedmetadata']) {
            addEventListener(type, (event) => { if (media(event.target)) hush(event.target); }, true);
          }
          const muteTab = (on) => {
            tabMuted = on;
            for (const e of document.querySelectorAll('video, audio')) {
              if (on) { hush(e); } else if (hushed.has(e)) { hushed.delete(e); e.muted = false; }
            }
            for (let i = 0; i < frames.length; i++) {
              try { frames[i].postMessage({ cmuxMediaMute: on }, '*'); } catch (_) {}
            }
            schedule();
          };
          document.addEventListener('cmux-media-mute', (event) => {
            if (typeof event.detail === 'boolean') muteTab(event.detail);
          }, true);
          // A frame that loads after the mute hears it at once.
          addEventListener('load', (event) => {
            const frame = event.target;
            if (tabMuted && frame && (frame.tagName === 'IFRAME' || frame.tagName === 'FRAME')) {
              try { frame.contentWindow.postMessage({ cmuxMediaMute: true }, '*'); } catch (_) {}
            }
          }, true);
          addEventListener('message', (event) => {
            const data = event.data;
            if (window !== top && data && typeof data.cmuxMediaMute === 'boolean') muteTab(data.cmuxMediaMute);
          });
          document.addEventListener('cmux-media-hidden-changed', schedule, true);
          document.addEventListener('cmux-media-actions', (event) => {
            actions = typeof event.detail === 'string' ? event.detail : '';
            schedule();
          }, true);
        })();
        """#
    }

    /// The page-world recorder of `mediaSession` action handlers.
    static let actionsScript = #"""
    (() => {
      const key = Symbol.for('cmux.mediaAction');
      if (window[key] || typeof MediaSession === 'undefined') return;
      const handlers = new Map();
      const original = MediaSession.prototype.setActionHandler;
      const announce = () => document.dispatchEvent(new CustomEvent('cmux-media-actions', { detail: Array.from(handlers.keys()).join(',') }));
      Object.defineProperty(MediaSession.prototype, 'setActionHandler', {
        configurable: true, writable: true,
        value: function (action, handler) {
          if (handler) handlers.set(action, handler); else handlers.delete(action);
          announce();
          return original.call(this, action, handler);
        },
      });
      Object.defineProperty(window, key, {
        value: (action) => { const handler = handlers.get(action); if (!handler) return false; handler({ action }); return true; },
      });
    })();
    """#

}

nonisolated extension BrowserMediaCommand {
    /// The script that runs the command, and the world it needs.
    var script: (source: String, world: BrowserScriptWorld) {
        // The document's playing (or floating) element, else what plays outside the document
        // (`hiddenSoundScript` acts on it and cancels the event), else the document's element that
        // played, or its first.
        func element(_ hidden: String) -> String {
            "const all = Array.from(document.querySelectorAll('video, audio')); "
                + "const p = all.find((m) => !m.paused && !m.ended) || document.pictureInPictureElement "
                + "|| all.find((m) => m.webkitPresentationMode === 'picture-in-picture'); "
                + "if (!p && !document.dispatchEvent(new CustomEvent('cmux-media-hidden-command', { detail: '\(hidden)' + (all.some((m) => m.currentTime > 0 && !m.ended) ? '|started' : ''), cancelable: true }))) return true; "
                + "const e = p || all.find((m) => m.currentTime > 0) || all[0]; "
                + "if (!e) return false; "
        }
        switch self {
        case .playPause:
            return ("(() => { \(element("playPause"))if (e.paused) { e.play().catch(() => {}); } else { e.pause(); } return true; })()", .isolated)
        case .play:
            return ("(() => { \(element("play"))e.play().catch(() => {}); return true; })()", .isolated)
        case .pause:
            return ("(() => { \(element("pause"))e.pause(); return true; })()", .isolated)
        case .toggleMute:
            return ("(() => { \(element("toggleMute"))e.muted = !e.muted; return true; })()", .isolated)
        case .seek(let seconds):
            let to = seconds.isFinite ? max(0, seconds) : 0
            return ("(() => { \(element("seek:\(to)"))e.currentTime = \(to); return true; })()", .isolated)
        case .muteTab(let on):
            return ("(() => { document.dispatchEvent(new CustomEvent('cmux-media-mute', { detail: \(on) })); return true; })()", .isolated)
        case .previousTrack:
            return ("(() => { const f = window[Symbol.for('cmux.mediaAction')]; return !!f && f('previoustrack'); })()", .page)
        case .nextTrack:
            return ("(() => { const f = window[Symbol.for('cmux.mediaAction')]; return !!f && f('nexttrack'); })()", .page)
        case .pictureInPicture:
            return (Self.pictureInPictureScript, .page)
        }
    }

    /// Picture in Picture's toggle, in the page's world: both engines run a
    /// page-world script as a user gesture, which `requestPictureInPicture`
    /// needs. A video that floats comes back; else the playing video (or
    /// one played, or the largest loaded one) of the page and its
    /// same-origin frames floats, through the standard API (Chromium, and
    /// WebKit where it has it) or WebKit's presentation mode. The page's own
    /// `disablePictureInPicture` holds. Answers a ``BrowserPictureInPicture``.
    static let pictureInPictureScript = #"""
    (() => {
      const docs = [document];
      for (let i = 0; i < frames.length; i++) { try { if (frames[i].document) docs.push(frames[i].document); } catch (_) {} }
      for (const d of docs) {
        if (d.pictureInPictureElement) { d.exitPictureInPicture().catch(() => {}); return 'exited'; }
      }
      const videos = docs.flatMap((d) => Array.from(d.querySelectorAll('video')));
      const shown = videos.find((v) => v.webkitPresentationMode === 'picture-in-picture');
      if (shown) { shown.webkitSetPresentationMode('inline'); return 'exited'; }
      const hasVideo = (v) => typeof v.videoWidth !== 'number' || (v.videoWidth > 0 && v.videoHeight > 0);
      const playable = videos.filter(hasVideo);
      const eligible = playable.filter((v) => !v.disablePictureInPicture);
      const area = (v) => v.clientWidth * v.clientHeight;
      const pick = (list) => list.find((m) => !m.paused && !m.ended) || list.find((m) => m.currentTime > 0 && !m.ended)
        || list.filter((m) => m.readyState > 0).sort((a, b) => area(b) - area(a))[0];
      const v = pick(eligible) || pick(playable);
      if (!v) return 'noVideo';
      if (v.disablePictureInPicture) return 'unsupported';
      if (v.ownerDocument.pictureInPictureEnabled && typeof v.requestPictureInPicture === 'function') {
        v.requestPictureInPicture().catch(() => {});
        return 'entered';
      }
      if (typeof v.webkitSupportsPresentationMode === 'function' && v.webkitSupportsPresentationMode('picture-in-picture')) {
        v.webkitSetPresentationMode('picture-in-picture');
        return 'entered';
      }
      return 'unsupported';
    })()
    """#
}

extension BrowserTab {
    /// Runs a media hub command in the page (`BrowserMediaCommand.script`).
    public func media(_ command: BrowserMediaCommand) async {
        let script = command.script
        // Only a command that may start playback acts as the user (a page's play() needs the
        // activation): Play, Play/Pause, Next and Previous. Pause, seek and mute need none, and
        // macOS sends Pause on its own (headphones unplugged): they must not hand the page an activation.
        let gesture: BrowserScriptGesture = switch command {
        case .play, .playPause, .nextTrack, .previousTrack, .pictureInPicture: .agent
        case .pause, .toggleMute, .seek, .muteTab: .cmux
        }
        // A frozen page runs no script, so the person's Play from Now Playing or the media menu did nothing
        // (https://github.com/manaflow-ai/cmux/issues/51079): the command wakes it first, and the hidden-tab
        // planner freezes it again only once its probe allows.
        if let frozen = self as? any BrowserFreezeReporting, frozen.isFrozen { frozen.setFrozen(false) }
        _ = try? await evaluate(script.source, world: script.world, gesture: gesture)
    }

    /// Floats the page's video in Picture in Picture, or brings a floating
    /// one back (``BrowserMediaCommand/pictureInPicture``); nil when the
    /// page did not answer (closed, still loading).
    public func togglePictureInPicture() async -> BrowserPictureInPicture? {
        if let frozen = self as? any BrowserFreezeReporting, frozen.isFrozen { frozen.setFrozen(false) }
        let script = BrowserMediaCommand.pictureInPicture.script
        guard case .string(let answer)? = try? await evaluate(script.source, world: script.world, gesture: .agent) else { return nil }
        return BrowserPictureInPicture(rawValue: answer)
    }

    /// After the page's media report: a document or frame that has not
    /// heard the tab's mute yet (a new page, a new frame) hears it now.
    func keepAudioMute(after report: BrowserMediaState?) {
        guard let report, report.isTabMuted != state.isAudioMuted else { return }
        // Sends the state when it runs, so a quick Mute then Unmute ends right.
        Task { await media(.muteTab(state.isAudioMuted)) }
    }
}
