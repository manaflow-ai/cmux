// The frontmost application every 100 ms, for migration_fixture.py: one JSON line per sample,
// {"unix_ms": ..., "pid": ..., "name": ...}. Needs no grant.
//   osascript -l JavaScript front_app_sampler.js SECONDS OUT.jsonl
ObjC.import('Cocoa');

function run(argv) {
  const seconds = parseFloat(argv[0]);
  const path = argv[1];
  $.NSFileManager.defaultManager.createFileAtPathContentsAttributes(path, $(), $());
  const out = $.NSFileHandle.fileHandleForWritingAtPath(path);
  const start = Date.now();
  while (Date.now() - start < seconds * 1000) {
    const front = $.NSWorkspace.sharedWorkspace.frontmostApplication;
    const row = front.isNil() ? {unix_ms: Date.now(), pid: null} :
      {unix_ms: Date.now(), pid: front.processIdentifier, name: ObjC.unwrap(front.localizedName)};
    out.writeData($(JSON.stringify(row) + '\n').dataUsingEncoding($.NSUTF8StringEncoding));
    $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.1));
  }
  out.closeFile;
  return 'done';
}
