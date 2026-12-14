const s = JSON.parse(require("fs").readFileSync(process.argv[2], "utf8"));
const out = [];
for (let i = 1; i < s.length; i++) {
  const d = Math.abs(s[i].top - s[i - 1].top);
  if (s[i].phase === "segment" && d > 8) {
    for (let j = i - 3; j <= i + 2; j++)
      out.push(
        [
          j,
          s[j].phase,
          "top",
          Math.round(s[j].top * 10) / 10,
          "sc",
          Math.round(s[j].scrollTop * 10) / 10,
          "fromEnd",
          Math.round(s[j].fromEnd * 10) / 10,
          "lag",
          Math.round(s[j].lag * 10) / 10,
          "len",
          s[j].length,
          "gap",
          s[j].liveGap,
          "t",
          Math.round(s[j].t),
        ].join(" "),
      );
    out.push("--");
  }
}
console.log("SEGDUMP\n" + out.slice(0, 80).join("\n"));
