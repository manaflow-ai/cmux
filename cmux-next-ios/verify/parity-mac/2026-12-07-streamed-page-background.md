# A streamed web page's own background around it (one steady color under the top bar, status bar, below and beside the page)

- Section: Browser
- Mac sends: `rb.page` `background` (`"#rrggbb"` or null until the page's document reports it): the page's own background property as the Mac's browser reads it (`<html>`'s, else `<body>`'s, else `theme-color`, else the color scheme's canvas), again on each change (navigation, theme switch)
- Phone: the streamed browser tab: the fill above, below and beside the picture, the status bar's and the top bar's light or dark
- State: works
- Notes: The Mac's own browser pane already shows the page's background around the page (the browser's canvas), so this brings the phone level with it. A Mac from before `background`: the phone reads one picture's top once per page load and holds it. Verified on iOS 26.5 and 27.2 simulators (`StreamPageBackgroundUITests`)
